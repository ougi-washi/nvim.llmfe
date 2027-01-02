local ffi, uv = require('ffi'), vim.uv
local files = require('llmfe.native_files')
ffi.cdef([[
int inotify_init1(int flags);
int inotify_add_watch(int fd, const char *path, unsigned int mask);
struct llmfe_event { int wd; unsigned int mask, cookie, len; };
]])

local modify, attrib, close_write, moved_from, moved_to, create, delete = 2, 4, 8, 64, 128, 256, 512
local overflow, ignored, directory = 0x4000, 0x8000, 0x40000000
local watch_mask = bit.bor(modify, attrib, close_write, moved_from, moved_to, create, delete, 0x01000000)
local event_size = ffi.sizeof('struct llmfe_event')
local function has(mask, flag) return bit.band(mask, flag) ~= 0 end

return function(root, allowed, notify)
  local fd = ffi.C.inotify_init1(uv.constants.O_NONBLOCK + (uv.constants.O_CLOEXEC or 524288))
  if fd < 0 then return end
  local poll = uv.new_poll(fd)
  if not poll then
    uv.fs_close(fd)
    return
  end
  local closed, scheduled, resync = false, false, true
  local dirs, pending = {}, {}
  local function stop()
    if closed then return end
    closed = true
    poll:stop()
    poll:close()
    uv.fs_close(fd)
  end
  local function register(dir, prefix)
    local wd = ffi.C.inotify_add_watch(fd, dir, watch_mask)
    if wd < 0 then
      resync = true
      return false
    end
    dirs[wd] = prefix
    return true
  end
  local function subscribe()
    if not pcall(files.directories, root, '', allowed, register) then resync = true end
  end

  local function drain()
    while not closed do
      local raw, _, code = uv.fs_read(fd, 65536, -1)
      if not raw then
        if code ~= 'EAGAIN' then stop() end
        return
      end
      local offset = 0
      while offset + event_size <= #raw do
        local ptr = ffi.cast('const char *', raw) + offset
        local event = ffi.cast('const struct llmfe_event *', ptr)
        local mask, wd = event.mask, event.wd
        offset = offset + event_size + event.len
        if has(mask, overflow) then
          resync = true
        elseif has(mask, ignored) then
          dirs[wd] = nil
        elseif dirs[wd] and event.len > 0 then
          if has(mask, directory) then
            resync = true
          else
            pending[dirs[wd] .. ffi.string(ptr + event_size)] = true
          end
        end
      end
    end
  end
  local function take()
    drain()
    if closed then return end
    local paths = pending
    pending = {}
    if not resync then return paths end
    resync = false
    subscribe()
  end
  local function read(err)
    if err then return stop() end
    drain()
    if closed or scheduled or not (resync or next(pending)) then return end
    scheduled = true
    vim.schedule(function()
      scheduled = false
      if not closed and (resync or next(pending)) then notify() end
    end)
  end
  if not poll:start('r', read) then
    stop()
    return
  end
  subscribe()
  return stop, take
end
