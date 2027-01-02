local uv, ffi = vim.uv, require('ffi')
local ENOENT, EIO, ENOMEM, ENOTDIR, ESTALE = -2, -5, -12, -20, -116
local script = assert(uv.fs_realpath(debug.getinfo(1, 'S').source:sub(2)))

local function read(path)
  local fd = assert(uv.fs_open(path, 'r', 0))
  local data = uv.fs_read(fd, uv.fs_fstat(fd).size, 0)
  uv.fs_close(fd)
  return assert(data)
end

local function serve(library, private, owner)
  package.path = vim.fs.dirname(vim.fs.dirname(script)) .. '/?.lua;' .. package.path
  local sensitive = require('llmfe.sensitive')
  local stamp = require('llmfe.inventory').stamp
  ffi.cdef([[
    struct entry;
    typedef int (*lookup_fn)(const char *, size_t, struct entry *);
    void llmfe_count(size_t amount);
    void free(void *p);
    struct stat *llmfe_freeze(struct entry *file);
    int llmfe_pin(struct entry *file, const char *name, int dirty, int mode, uint64_t ino, const struct stat *saved);
    int llmfe_mount(const char *root, const char *dirty, const char *mount, int counter, int owner, lookup_fn fn);
  ]])
  local lib = ffi.load(library)
  local manifest = private .. '/manifest'
  local root, files = unpack(vim.mpack.decode(read(manifest)))
  assert(uv.fs_unlink(manifest))
  local dirs = { [''] = { name = '', mode = -1, id = 1 } }
  local next_id = 2
  local function register(name, record)
    local parent = name:match('^(.*)/') or ''
    local dir = dirs[parent]
    if not dir then
      dir = { mode = -1 }
      dirs[parent] = dir
      register(parent, dir)
    end
    record.name, record.id = name, next_id
    next_id = next_id + 1
    dir[#dir + 1] = record
  end
  for name, record in pairs(files) do
    register(name, record)
  end

  local function lookup(path, index, out)
    local name = ffi.string(path)
    local item
    if index > 0 then
      local dir = dirs[name]
      if not dir then return ENOTDIR end
      item = dir[tonumber(index)]
      if not item then return 1 end
    else
      item = files[name] or dirs[name]
    end
    if not item or item.hidden then return ENOENT end
    local fd = lib.llmfe_pin(out, item.name, item.overlay and 1 or 0, item.mode, item.id, item.saved)
    if fd == -1 then return 0 end
    if fd < 0 then return fd end
    if stamp(uv.fs_fstat(fd)) ~= item.key then return ESTALE end
    if not item.saved then
      local scanner, offset, hidden = sensitive.asset_scanner(), 0, false
      while offset < item.size do
        local chunk = uv.fs_read(fd, math.min(262144, item.size - offset), offset)
        if not chunk or #chunk == 0 then return ESTALE end
        lib.llmfe_count(#chunk)
        offset = offset + #chunk
        if scanner:update(chunk) then
          hidden = true
          break
        end
      end
      if not hidden then hidden = scanner:finish() end
      if stamp(uv.fs_fstat(fd)) ~= item.key then return ESTALE end
      item.hidden = hidden
      if item.hidden then return ENOENT end
      item.saved = ffi.gc(lib.llmfe_freeze(out), ffi.C.free)
      if item.saved == nil then return ENOMEM end
    end
    return 0
  end
  local function resolve(...)
    local ok, result = pcall(lookup, ...)
    return ok and result or EIO
  end
  local counter = assert(uv.fs_open(private .. '/read', 'r+', 0))
  local result = lib.llmfe_mount(root, private .. '/dirty', private .. '/base', counter, owner, resolve)
  uv.fs_close(counter)
  if result ~= 0 then error('cannot mount filtered project with libfuse3', 0) end
end

if ... == nil then return serve(arg[1], arg[2], tonumber(arg[3])) end

local function trusted(path, kind)
  local info = assert(uv.fs_lstat(path))
  if info.type ~= kind or info.uid ~= uv.getuid() or bit.band(info.mode, 18) ~= 0 then
    error('unsafe helper cache ' .. path, 0)
  end
end

local function cache_dir(root)
  local within = require('llmfe.scope').within
  local cache = vim.fs.normalize(vim.fn.stdpath('cache') .. '/llmfe')
  local ancestor = cache
  while not uv.fs_lstat(ancestor) do
    ancestor = vim.fs.dirname(ancestor)
  end
  local real = assert(uv.fs_realpath(ancestor)) .. cache:sub(#ancestor + 1)
  if within(root, cache) or within(root, real) then error('helper cache inside project', 0) end
  vim.fn.mkdir(real, 'p', 448)
  if uv.fs_realpath(real) ~= real then error('invalid helper cache ' .. real, 0) end
  trusted(real, 'directory')
  return real
end

local compile = [[
out=$(mktemp -- "$1.XXXXXX")
trap 'rm -f -- "$out"' EXIT
trap 'exit 1' HUP INT TERM
cc -std=c11 -D_FILE_OFFSET_BITS=64 -O1 -fPIC -shared -x c - -o "$out" -lfuse3 -pthread
chmod 600 "$out"
mv -fT -- "$out" "$1"
]]

local function prepare(s)
  if not uv.fs_access('/dev/fuse', 'rw') or vim.fn.executable('/usr/bin/fusermount3') ~= 1 then
    error('install fuse3 and allow access to /dev/fuse', 0)
  end
  local path = script:gsub('%.lua$', '.c')
  if uv.fs_realpath(path) ~= path then error('missing or invalid bundled native_filter.c', 0) end
  local stamp = require('llmfe.inventory').stamp
  local source = require('llmfe.native_files').read(path, stamp(uv.fs_lstat(path)))
  local key = vim.fn.sha256(source .. jit.arch .. stamp(uv.fs_stat('/usr/include/fuse3/fuse.h')))
  s.library = cache_dir(s.root) .. '/filter-' .. key .. '.so'
  if uv.fs_lstat(s.library) then return end
  if vim.fn.executable('/usr/bin/cc') ~= 1 then error('install a C compiler and libfuse3 headers', 0) end
  s.compiler = vim.system({ '/usr/bin/sh', '-ec', compile, 'build', s.library }, {
    cwd = '/',
    clear_env = true,
    env = { PATH = '/usr/bin:/bin' },
    stdin = source,
    detach = true,
  })
end

local function mount(s)
  if not s.library then prepare(s) end
  if s.compiler then
    local compiled = s.compiler:wait()
    s.compiler = nil
    if compiled.code ~= 0 then
      error('check your C compiler and libfuse3 headers: ' .. vim.trim(compiled.stderr), 0)
    end
  end
  trusted(s.library, 'file')
  local files = require('llmfe.native_files')
  files.write(s.private .. '/manifest', vim.mpack.encode({ s.root, s.original }), 384)
  local counter = s.private .. '/read'
  files.write(counter, ('\0'):rep(8), 384)
  local ready, exit
  local child = vim.system({
    vim.v.progpath, '--headless', '-u', 'NONE', '-n', '-i', 'NONE', '-l', script, s.library, s.private,
    tostring(uv.os_getpid()),
  }, {
    cwd = '/',
    clear_env = true,
    env = { PATH = '/usr/bin:/bin', HOME = '/', NVIM_LOG_FILE = '/dev/null' },
    stdout = function(_, chunk)
      if chunk then ready = true end
    end,
  }, function(result) exit = result end)
  while not ready and not exit do
    vim.wait(1000, function() return ready or exit end, 1)
  end
  if exit then error('FUSE failed ' .. vim.trim(exit.stderr), 0) end
  return {
    close = function()
      if not child:is_closing() then child:kill(9) end
      child:wait()
      local info = uv.fs_lstat(s.base)
      if not info or info.dev ~= uv.fs_lstat(s.private).dev then
        vim.system({ '/usr/bin/fusermount3', '-uz', s.base }, { cwd = '/' }):wait()
      end
    end,
    bytes = function()
      local value = ffi.new('uint64_t[1]')
      ffi.copy(value, read(counter), 8)
      return tonumber(value[0])
    end,
  }
end

local function checked(fn, s)
  local ok, result = pcall(fn, s)
  if not ok then error('Bubblewrap filtered workspace: ' .. tostring(result), 0) end
  return result
end

return {
  prepare = function(s) return checked(prepare, s) end,
  mount = function(s) return checked(mount, s) end,
}
