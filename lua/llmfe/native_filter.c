#define _GNU_SOURCE
#define FUSE_USE_VERSION 31
#include <errno.h>
#include <fuse3/fuse.h>
#include <linux/openat2.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

struct entry {
    const char *name;
    struct stat info;
    int fd;
    int opening;
};

typedef int (*lookup_fn)(const char *, size_t, struct entry *);
static lookup_fn lookup;
static int roots[2];
static uint64_t *bytes;

static int pinned(int dir, const char *name, int flags) {
    struct open_how how = {
        .flags = flags | O_CLOEXEC,
        .resolve = RESOLVE_NO_SYMLINKS | (dir == AT_FDCWD ? 0 : RESOLVE_BENEATH),
    };
    return syscall(SYS_openat2, dir, name, &how, sizeof(how));
}

void llmfe_count(size_t amount) {
    *bytes += amount;
}

struct stat *llmfe_freeze(struct entry *file) {
    struct stat *saved = malloc(sizeof(*saved));
    if (saved)
        *saved = file->info;
    return saved;
}

int llmfe_pin(struct entry *file, const char *name, int dirty, int mode, uint64_t ino,
              const struct stat *saved) {
    const char *slash = strrchr(name, '/');
    file->name = slash ? slash + 1 : name;
    struct stat *st = &file->info;
    if (saved && !file->opening) {
        *st = *saved;
    } else if (mode < 0) {
        st->st_mode = S_IFDIR | 0700;
        st->st_nlink = 2;
    } else {
        file->fd = pinned(roots[dirty], name, O_RDONLY | O_NONBLOCK);
        if (file->fd < 0 || fstat(file->fd, st) || !S_ISREG(st->st_mode))
            return -ESTALE;
        st->st_mode = S_IFREG | mode;
        st->st_nlink = 1;
    }
    st->st_ino = ino;
    st->st_uid = getuid();
    st->st_gid = getgid();
    return file->fd;
}

static void release(struct entry *file) {
    if (file->fd >= 0)
        close(file->fd);
}

static int attributes(const char *path, struct stat *st, struct fuse_file_info *fi) {
    (void)fi;
    struct entry file = {.fd = -1};
    int err = lookup(path + 1, 0, &file);
    if (!err)
        *st = file.info;
    release(&file);
    return err;
}

static int listing(const char *path, void *buf, fuse_fill_dir_t fill, off_t offset,
                   struct fuse_file_info *fi, enum fuse_readdir_flags flags) {
    (void)fi;
    (void)flags;
    if (offset < 0)
        return -EINVAL;
    if (!offset && fill(buf, ".", NULL, 1, 0))
        return 0;
    if (offset <= 1 && fill(buf, "..", NULL, 2, 0))
        return 0;
    for (size_t index = offset > 2 ? (size_t)offset - 1 : 1;; ++index) {
        struct entry file = {.fd = -1};
        int err = lookup(path + 1, index, &file);
        release(&file);
        if (err == -ENOENT || err == -ESTALE)
            continue;
        if (err)
            return err > 0 ? 0 : err;
        if (fill(buf, file.name, &file.info, index + 2, 0))
            return 0;
    }
}

static int open_file(const char *path, struct fuse_file_info *fi) {
    if ((fi->flags & O_ACCMODE) != O_RDONLY)
        return -EROFS;
    struct entry *file = calloc(1, sizeof(*file));
    if (!file)
        return -ENOMEM;
    file->fd = -1;
    file->opening = 1;
    int err = lookup(path + 1, 0, file);
    if (err || file->fd < 0) {
        release(file);
        free(file);
        return err ? err : -EISDIR;
    }
    fi->fh = (uintptr_t)file;
    return 0;
}

static int current(struct entry *file) {
    struct stat st;
    const struct stat *before = &file->info;
    return !fstat(file->fd, &st) && st.st_size == before->st_size &&
           st.st_mtim.tv_sec == before->st_mtim.tv_sec && st.st_mtim.tv_nsec == before->st_mtim.tv_nsec &&
           st.st_ctim.tv_sec == before->st_ctim.tv_sec && st.st_ctim.tv_nsec == before->st_ctim.tv_nsec;
}

static int read_file(const char *path, char *data, size_t size, off_t offset, struct fuse_file_info *fi) {
    (void)path;
    struct entry *file = (void *)(uintptr_t)fi->fh;
    if (!current(file))
        return -ESTALE;
    ssize_t n = pread(file->fd, data, size, offset);
    if (n < 0)
        return -errno;
    llmfe_count(n);
    return current(file) ? (int)n : -ESTALE;
}

static int close_file(const char *path, struct fuse_file_info *fi) {
    (void)path;
    struct entry *file = (void *)(uintptr_t)fi->fh;
    release(file);
    free(file);
    return 0;
}

static void *init(struct fuse_conn_info *connection, struct fuse_config *config) {
    (void)connection;
    config->use_ino = 1;
    config->entry_timeout = 0;
    config->attr_timeout = 0;
    return NULL;
}

int llmfe_mount(const char *root, const char *dirty, const char *mount, int counter, int owner, lookup_fn fn) {
    if (prctl(PR_SET_PDEATHSIG, SIGKILL) || getppid() != owner) {
        fputs("workspace worker disconnected\n", stderr);
        return -1;
    }
    lookup = fn;
    roots[0] = pinned(AT_FDCWD, root, O_PATH | O_DIRECTORY);
    roots[1] = pinned(AT_FDCWD, dirty, O_PATH | O_DIRECTORY);
    bytes = mmap(NULL, sizeof(*bytes), PROT_WRITE | PROT_READ, MAP_SHARED, counter, 0);
    if (roots[0] < 0 || roots[1] < 0 || bytes == MAP_FAILED) {
        perror("cannot pin workspace directories using openat2");
        return -1;
    }

    char *argv[] = {"llmfe", "-o", "ro,auto_unmount,default_permissions"};
    struct fuse_args args = FUSE_ARGS_INIT(3, argv);
    const struct fuse_operations ops = {
        .init = init,
        .getattr = attributes,
        .readdir = listing,
        .open = open_file,
        .read = read_file,
        .release = close_file,
    };
    struct fuse *fs = fuse_new(&args, &ops, sizeof(ops), NULL);
    fuse_opt_free_args(&args);
    if (!fs)
        return -1;
    int err = fuse_mount(fs, mount);
    if (!err) {
        puts("ready");
        fflush(stdout);
        err = fuse_loop(fs);
        fuse_unmount(fs);
    }
    fuse_destroy(fs);
    return err;
}
