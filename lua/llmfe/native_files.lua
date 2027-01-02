-- Linux-only file primitives for the workspace worker. Provider commands
-- can replace a directory between scan and read. Pin every parent and
-- never follow a symlink, even through a newly created subdirectory.
local uv = vim.uv
local scope = require('llmfe.scope')
local stamp = require('llmfe.inventory').stamp
local M = {}
local nofollow = uv.constants.O_NOFOLLOW or (jit and jit.arch:match('^arm') and 32768 or 131072)
local flags = nofollow + uv.constants.O_NONBLOCK + uv.constants.O_RDONLY
M.read_flags = flags

-- A visible unsaved file can have an entire directory missing from disk.
-- Validate through the first existing ancestor without creating anything.
function M.permitted(root, path, exclude, absent)
  local valid, reason = scope.allowed(root, path, exclude, absent)
  if valid or not absent or reason ~= 'path' then return valid, reason end
  if scope.excluded(scope.relative(root, path), exclude) then return false, reason end
  local parent = vim.fs.dirname(path)
  while parent ~= root and not uv.fs_lstat(parent) do
    parent = vim.fs.dirname(parent)
  end
  if uv.fs_realpath(parent) ~= parent or (uv.fs_stat(parent) or {}).type ~= 'directory' then
    return false, reason
  end
  return true
end

local function pinned(path, callback)
  local fd = assert(uv.fs_open(path, flags, 0))
  local info = uv.fs_fstat(fd)
  if not info or info.type ~= 'directory' then
    uv.fs_close(fd)
    error('unsafe directory', 0)
  end
  local ok, result = pcall(callback, '/proc/self/fd/' .. fd)
  uv.fs_close(fd)
  if not ok then error(result, 0) end
  return result
end
M.pinned = pinned

function M.at(root, name, create, callback)
  local function enter(parent, rest)
    local head, tail = rest:match('^([^/]+)/(.+)$')
    if not head then return callback(parent .. '/' .. rest) end
    local next_dir = parent .. '/' .. head
    if create and not uv.fs_lstat(next_dir) then assert(uv.fs_mkdir(next_dir, 493)) end
    return pinned(next_dir, function(dir) return enter(dir, tail) end)
  end
  return pinned(root, function(dir)
    local expected = root:match('^/proc/%d+/root(/tmp/llmfe%-native%-%w+/project)$') or root
    if uv.fs_readlink(dir) ~= expected then error('workspace root changed', 0) end
    return enter(dir, name)
  end)
end

function M.visit(root, allowed, each, source)
  local function walk(dir, prefix)
    local scan = assert(uv.fs_scandir(dir))
    while true do
      local base = uv.fs_scandir_next(scan)
      if not base then break end
      local name, path = prefix .. base, dir .. '/' .. base
      if allowed(name) then
        local stat = uv.fs_lstat(path)
        if stat and stat.type == 'directory' then
          pinned(path, function(child) walk(child, name .. '/') end)
        elseif stat and stat.type == 'file' and (source or stat.nlink == 1) then
          each(name, path, stat)
        elseif stat and not source then
          error('unsupported link or special file ' .. name, 0)
        end
      end
    end
  end
  pinned(root, function(dir) walk(dir, '') end)
end

-- Register a directory before walking its children so a concurrent move
-- into an existing subtree also wakes the editor.
function M.directories(root, start, allowed, register)
  local function walk(path, prefix)
    pinned(path, function(dir)
      if not register(dir, prefix) then return end
      local scan = assert(uv.fs_scandir(dir))
      while true do
        local base, kind = uv.fs_scandir_next(scan)
        if not base then break end
        local name = prefix .. base
        if kind == 'directory' and allowed(name) then walk(dir .. '/' .. base, name .. '/') end
      end
    end)
  end
  if start == '' then return walk(root, '') end
  M.at(root, start, false, function(path) walk(path, start .. '/') end)
end

function M.read(path, expected)
  local fd = assert(uv.fs_open(path, flags, 0))
  local info = uv.fs_fstat(fd)
  local raw
  if info and info.type == 'file' and stamp(info) == expected then
    raw = uv.fs_read(fd, info.size + 1, 0)
    if not raw or #raw ~= info.size or stamp(uv.fs_fstat(fd)) ~= expected then raw = nil end
  end
  uv.fs_close(fd)
  if not raw then error('file changed while reading', 0) end
  return raw
end

function M.write(path, raw, mode)
  local fd = assert(uv.fs_open(path, 'wx', 384))
  local count = uv.fs_write(fd, raw, 0)
  local ok = uv.fs_fchmod(fd, mode)
  uv.fs_close(fd)
  if count ~= #raw or not ok then error('workspace write failed', 0) end
end

function M.create(path, raw, mode)
  local parent = vim.fs.dirname(path)
  if not uv.fs_stat(parent) then vim.fn.mkdir(parent, 'p', 448) end
  M.write(path, raw, mode)
end

local function check(path, key)
  local info, _, code = uv.fs_lstat(path)
  if (not info and code ~= 'ENOENT') or stamp(info) ~= key then error('stale file', 0) end
end

-- Confirmed operations only. New destinations use a no-overwrite link.
-- Stage bytes on the destination filesystem before touching a source.
local function replace(path, raw, mode, expected)
  local fd, temp = uv.fs_mkstemp(vim.fs.dirname(path) .. '/.llmfe-XXXXXX')
  assert(fd, temp)
  local written = uv.fs_write(fd, raw, 0)
  local ready = written == #raw and uv.fs_fchmod(fd, mode) and uv.fs_fsync(fd)
  uv.fs_close(fd)
  local ok, err = pcall(function()
    assert(ready, 'write failed')
    check(path, expected)
    if expected == '-' then
      assert(uv.fs_link(temp, path))
    else
      assert(uv.fs_rename(temp, path))
    end
  end)
  if not ok or expected == '-' then uv.fs_unlink(temp) end
  if not ok then error(err, 0) end
end

function M.apply(root, op, raw)
  M.at(root, op.path, op.new, function(path)
    check(path, op.stamp)
    if op.kind == 'delete' then
      assert(uv.fs_unlink(path))
    elseif op.kind == 'mode' then
      local fd = assert(uv.fs_open(path, flags, 0))
      local info = uv.fs_fstat(fd)
      local ok = stamp(info) == op.stamp and info.nlink == 1 and uv.fs_fchmod(fd, op.mode)
      uv.fs_close(fd)
      assert(ok, 'stale mode')
    elseif op.kind == 'rename' then
      M.at(root, op.to, true, function(destination)
        -- Renames are byte-identical. Linking first preserves the original
        -- inode and ACLs and atomically refuses an occupied destination.
        check(path, op.stamp)
        assert(uv.fs_link(path, destination))
        local from, to = uv.fs_lstat(path), uv.fs_lstat(destination)
        if not from or not to or from.dev ~= to.dev or from.ino ~= to.ino then
          error('rename changed on disk', 0)
        end
        local ok, err = uv.fs_unlink(path)
        if not ok then
          if stamp(uv.fs_lstat(destination)) == stamp(to) then uv.fs_unlink(destination) end
          error(err, 0)
        end
      end)
    elseif op.kind == 'binary' then
      replace(path, raw, op.mode, op.stamp)
    else
      error('unsupported operation', 0)
    end
  end)
end

return M
