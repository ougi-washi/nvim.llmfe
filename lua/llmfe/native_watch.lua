-- Linux inotify can distinguish a completed write from an open file
-- being truncated and filled. A watch is only a wake-up hint. Checkpoints
-- and the final full scan work without LuaJIT or available kernel watches.
local ffi, uv = require('ffi'), vim.uv
local files = require('llmfe.native_files')
ffi.cdef([[
int inotify_init1(int flags);
int inotify_add_watch(int fd, const char *path, unsigned int mask);
int fcntl(int fd, int cmd, ...);
struct llmfe_event { int wd; unsigned int mask, cookie, len; };
]])

local modify, close_write, moved_from, moved_to, create, delete = 0x02, 0x08, 0x40, 0x80, 0x100, 0x200
local overflow, ignored, directory = 0x4000, 0x8000, 0x40000000
local watch_mask = bit.bor(modify, close_write, moved_from, moved_to, create, delete, 0x01000000)
local event_size = ffi.sizeof('struct llmfe_event')
local function has(mask, flag) return bit.band(mask, flag) ~= 0 end

-- A new directory can already contain files when we subscribe. A Linux
-- read lease fails if any writer still holds this private file. Release
-- it immediately by closing the descriptor. Never inspect other processes.
local setlease, read_lock = 1024, ffi.new('int', 0)
local function has_writer(path)
  local fd = uv.fs_open(path, files.read_flags, 0)
  if not fd then return true end
  local info = uv.fs_fstat(fd)
  local busy = not info or info.type ~= 'file' or ffi.C.fcntl(fd, setlease, read_lock) ~= 0
  uv.fs_close(fd)
  return busy
end

return function(root, allowed, notify)
  local fd = ffi.C.inotify_init1(uv.constants.O_NONBLOCK + (uv.constants.O_CLOEXEC or 524288))
  if fd < 0 then return end
  local poll = uv.new_poll(fd)
  if not poll then
    uv.fs_close(fd)
    return
  end
  local closed, scheduled, lost = false, false, false
  local dirs, pending, added, writing = {}, {}, {}, {}
  -- A racing open may signal a lease break before close. Handle SIGIO
  -- only in this worker. Without leases, wait for close or the final scan.
  local signal = uv.new_signal()
  if signal and (not uv.constants.SIGIO or not signal:start(uv.constants.SIGIO, function() end)) then
    signal:close()
    signal = nil
  end
  local function stop()
    if closed then return end
    closed = true
    if signal then
      signal:stop()
      signal:close()
    end
    poll:stop()
    poll:close()
    uv.fs_close(fd)
  end
  local function register(dir, prefix)
    local wd = ffi.C.inotify_add_watch(fd, dir, watch_mask)
    if wd < 0 then return false end
    dirs[wd] = prefix
    return true
  end
  local function subscribe(name)
    -- Directory renames and removals can race with watch registration.
    pcall(files.directories, root, name, allowed, register)
  end
  local function flush()
    if closed then return end
    scheduled = false
    local changed = lost
    if lost then
      writing = {}
      subscribe('')
    end
    for name in pairs(added) do
      if allowed(name) then
        subscribe(name)
        changed = true
      end
    end
    for name in pairs(pending) do
      if allowed(name) then
        changed = true
        break
      end
    end
    pending, added, lost = {}, {}, false
    if changed then notify() end
  end
  local function read(err)
    if closed then return end
    if err then return stop() end
    local raw = uv.fs_read(fd, 65536, -1)
    if not raw then return end
    local offset = 0
    while offset + event_size <= #raw do
      local ptr = ffi.cast('const char *', raw) + offset
      local event = ffi.cast('const struct llmfe_event *', ptr)
      local mask, wd = event.mask, event.wd
      offset = offset + event_size + event.len
      if has(mask, overflow) then
        lost = true
      elseif has(mask, ignored) then
        dirs[wd] = nil
      elseif dirs[wd] and event.len > 0 then
        local name = dirs[wd] .. ffi.string(ptr + event_size)
        if has(mask, directory) and has(mask, create + moved_to) then added[name] = true end
        if not has(mask, directory) and has(mask, create + modify) then
          writing[name] = true
        elseif not has(mask, create) then
          writing[name] = nil
          if has(mask, close_write) then writing[name] = false end
          pending[name] = true
        end
      end
    end
    if not scheduled then
      scheduled = true
      vim.schedule(flush)
    end
  end
  if not poll:start('r', read) then
    stop()
    return
  end
  subscribe('')
  return stop,
    function(name, path, new)
      if closed then return false end
      if writing[name] ~= nil then return writing[name] end
      return new and (not signal or has_writer(path))
    end
end
