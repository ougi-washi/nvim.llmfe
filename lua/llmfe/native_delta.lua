local ffi, uv = require('ffi'), vim.uv
local files = require('llmfe.native_files')
local sensitive = require('llmfe.project').sensitive_asset
local stamp = require('llmfe.inventory').stamp
ffi.cdef([[
int fcntl(int fd, int cmd, ...);
ssize_t getxattr(const char *path, const char *name, void *value, size_t size);
ssize_t lgetxattr(const char *path, const char *name, void *value, size_t size);
]])

local signal
local setlease, read_lock = 1024, ffi.new('int', 0)
local function writing(path)
  if not signal then
    signal = assert(uv.new_signal())
    assert(signal:start(uv.constants.SIGIO, function() end))
    signal:unref()
  end
  local fd = assert(uv.fs_open(path, files.read_flags, 0))
  local result = ffi.C.fcntl(fd, setlease, read_lock)
  local err = ffi.errno()
  uv.fs_close(fd)
  if result == 0 then return false end
  if err ~= 11 then error('cannot check workspace writer (errno ' .. err .. ')', 0) end
  return true
end

local function opaque(dir)
  local value = ffi.new('char[1]')
  return ffi.C.getxattr(dir, 'user.overlay.opaque', value, 1) == 1 and value[0] == string.byte('y')
end

local function preserve(s, name, implicit)
  local original = s.original[name]
  if not original or original.raw then return true end
  local path = s.base .. '/' .. name
  local stat, _, reason = uv.fs_lstat(path)
  if reason == 'ENOENT' then
    if implicit then return false end
    error('excluded ' .. name, 0)
  end
  local ok, raw = pcall(files.read, path, stamp(stat))
  if not ok then error('stale ' .. name, 0) end
  original.raw = raw
  if not original.overlay then s.rollback_bytes = (s.rollback_bytes or 0) + #raw end
  return true
end

local function read(s, name, upper, key, final)
  local cached = s.cache[name]
  if cached and cached.upper_key == key then return cached end
  if writing(upper) then
    if final then error('unfinished write ' .. name, 0) end
    return cached
  end
  if not s.original[name] and not s.written[name] and uv.fs_lstat(s.root .. '/' .. name) then
    error('stale ' .. name, 0)
  end
  return files.at(s.path, name, false, function(path)
    local stat = assert(uv.fs_lstat(path))
    if stat.type ~= 'file' or stat.nlink ~= 1 then error('unsupported link or special file ' .. name, 0) end
    local revision = stamp(stat)
    local raw = files.read(path, revision)
    if stamp(uv.fs_lstat(upper)) ~= key then error('file changed while reading ' .. name, 0) end
    if sensitive(raw) then error('excluded content ' .. name, 0) end
    return {
      key = revision,
      upper_key = key,
      mode = bit.band(stat.mode, 511),
      ino = stat.ino,
      size = stat.size,
      raw = raw,
    }
  end)
end

return function(s, allowed, paths, final)
  if paths and not next(paths) then return false end
  if paths then
    for name in pairs(paths) do
      if s.parents[name] then
        paths = nil
        break
      end
    end
  end
  local current, hidden, present = {}, {}, {}
  local walk
  local function inspect(name, path)
    if not allowed(name) then return end
    local stat, err, reason = uv.fs_lstat(path)
    if not stat then
      if reason == 'ENOENT' then
        if paths and s.original[name] then
          if s.locked[name] then error('reference changed ' .. name, 0) end
          files.at(s.path, name, false, function(merged)
            local info, problem, code = uv.fs_lstat(merged)
            if code == 'ENOENT' then
              preserve(s, name)
              current[name] = false
            elseif not info then
              error(problem, 0)
            end
          end)
        end
        return
      end
      error(err, 0)
    end
    if s.locked[name] then error('reference changed ' .. name, 0) end
    if stat.type == 'directory' then
      if s.original[name] then current[name] = false end
      files.pinned(path, function(dir)
        if s.parents[name] and opaque(dir) then hidden[name] = true end
        walk(dir, name .. '/')
      end)
    elseif stat.type == 'char' and stat.rdev == 0
      or stat.type == 'file' and stat.size == 0 and ffi.C.lgetxattr(path, 'user.overlay.whiteout', nil, 0) >= 0
    then
      if s.parents[name] then hidden[name] = true end
      if s.original[name] then current[name] = false end
    elseif stat.type == 'file' and stat.nlink == 1 then
      present[name] = true
      current[name] = read(s, name, path, stamp(stat), final)
    else
      error('unsupported link or special file ' .. name, 0)
    end
    if current[name] ~= nil then preserve(s, name) end
  end
  function walk(dir, prefix)
    local scan = assert(uv.fs_scandir(dir))
    while true do
      local base = uv.fs_scandir_next(scan)
      if not base then return end
      inspect(prefix .. base, dir .. '/' .. base)
    end
  end

  if paths then
    for name in pairs(paths) do
      if allowed(name) then
        files.at(s.upper, name, false, function(path) inspect(name, path) end)
      end
    end
  else
    files.pinned(s.upper, function(dir) walk(dir, '') end)
  end
  if next(hidden) then
    for name in pairs(s.original) do
      local dir = name:match('^(.+)/')
      while dir and not present[name] do
        if hidden[dir] then
          if s.locked[name] then error('reference changed ' .. name, 0) end
          if preserve(s, name, true) then current[name] = false end
          break
        end
        dir = dir:match('^(.+)/')
      end
    end
  end
  local changed = false
  if paths then
    for name in pairs(paths) do
      if s.cache[name] ~= current[name] then
        changed = true
        s.cache[name] = current[name]
      end
    end
  else
    for name, file in pairs(current) do
      if s.cache[name] ~= file then changed = true break end
    end
    if not changed then
      for name in pairs(s.cache) do
        if current[name] == nil then changed = true break end
      end
    end
    s.cache = current
  end
  return changed
end
