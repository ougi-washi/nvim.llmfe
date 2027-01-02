-- Private, project-local JSON lines. A single append keeps concurrent Neovim
-- instances from overwriting each other's entries. Never rewrite the backlog.
local uv, flags = vim.uv, vim.uv.constants
local Journal = {}
Journal.__index = Journal

function Journal.open(root, kind)
  assert(kind:match('^%w+$'))
  local dir = vim.fn.stdpath('state') .. '/llmfe'
  local path = dir .. '/' .. vim.fn.sha256(root) .. '.' .. kind
  return setmetatable({ dir = dir, path = path }, Journal)
end

function Journal.selection()
  local dir = vim.fn.stdpath('state') .. '/llmfe'
  return setmetatable({ dir = dir, path = dir .. '/model.json' }, Journal)
end

local function private(stat, kind, mask)
  return stat and stat.type == kind
    and (not uv.getuid or (stat.uid == uv.getuid() and bit.band(stat.mode, mask) == 0))
end

-- A sibling can create any missing parent between our check and mkdir.
-- EEXIST at one level must not abort creation of the remaining levels.
local function mkdir(path)
  local ok, _, code = uv.fs_mkdir(path, 448)
  if code == 'ENOENT' then
    local parent = vim.fs.dirname(path)
    if not parent or parent == path or not mkdir(parent) then return false end
    ok, _, code = uv.fs_mkdir(path, 448)
  end
  return ok or code == 'EEXIST'
end

local function directory(self, create)
  local stat, _, code = uv.fs_lstat(self.dir)
  if not stat and code == 'ENOENT' then
    if not create then return nil, code end
    if not mkdir(self.dir) then return end
    stat = uv.fs_lstat(self.dir)
  end
  return private(stat, 'directory', 18) -- no group or world writes
end

local function file(self, append)
  local ok, reason = directory(self, append)
  if not ok then return nil, reason end
  local mode = append and bit.bor(flags.O_RDWR, flags.O_APPEND) or flags.O_RDONLY
  mode = bit.bor(mode, flags.O_NONBLOCK or 0, flags.O_NOFOLLOW or 0)
  if append then
    local fd, _, code = uv.fs_open(self.path, bit.bor(mode, flags.O_CREAT, flags.O_EXCL), 384)
    if fd then return fd, 0 end
    if code ~= 'EEXIST' then return end
  end
  local info, _, code = uv.fs_lstat(self.path)
  if not info then return nil, code end
  if not private(info, 'file', 63) or info.nlink ~= 1 then return end
  local fd = uv.fs_open(self.path, mode, 0)
  if not fd then return end
  local stat = uv.fs_fstat(fd)
  if private(stat, 'file', 63) and stat.nlink == 1 and stat.dev == info.dev and stat.ino == info.ino then
    return fd, stat.size
  end
  uv.fs_close(fd)
end

function Journal:append(item)
  local ok, line = pcall(vim.json.encode, item)
  if not ok then return nil, 'state' end
  local fd, size = file(self, true)
  if not fd then return nil, 'state' end
  -- Isolate a torn final record so it cannot swallow the next good entry.
  if size > 0 and uv.fs_read(fd, 1, size - 1) ~= '\n' then line = '\n' .. line end
  local written = uv.fs_write(fd, line .. '\n', -1)
  local closed = uv.fs_close(fd)
  if not closed or written ~= #line + 1 then return nil, 'state' end
  return true
end

function Journal:replace(item)
  if not directory(self, true) then return nil, 'state' end
  local ok, line = pcall(vim.json.encode, item)
  if not ok then return nil, 'state' end
  local fd, path = uv.fs_mkstemp(self.path .. '.XXXXXX')
  if not fd then return nil, 'state' end
  local size = uv.fs_write(fd, line .. '\n', 0)
  local closed = uv.fs_close(fd)
  if closed and size == #line + 1 and uv.fs_rename(path, self.path) then return true end
  uv.fs_unlink(path)
  return nil, 'state'
end

local function scan(fd, size, consume)
  local pos, parts = 0, {}
  local function emit()
    local ok, value = pcall(vim.json.decode, table.concat(parts))
    if ok then consume(value) end
    parts = {}
  end
  while pos < size do
    local chunk = uv.fs_read(fd, math.min(65536, size - pos), pos)
    if not chunk or chunk == '' then return false end
    pos = pos + #chunk
    local first = 1
    while first <= #chunk do
      local last = chunk:find('\n', first, true)
      parts[#parts + 1] = chunk:sub(first, last and last - 1 or -1)
      if not last then break end
      emit()
      first = last + 1
    end
  end
  if #parts > 0 then emit() end
  return true
end

function Journal:read(consume)
  local fd, size = file(self)
  if not fd and size == 'ENOENT' then return true end
  if not fd then return nil, 'state' end
  local ok, result = pcall(scan, fd, size, consume)
  uv.fs_close(fd)
  if not ok then error(result, 0) end
  if not result then return nil, 'state' end
  return true
end

function Journal:forget()
  local safe, reason = directory(self)
  if not safe and reason == 'ENOENT' then return true end
  if not safe then return nil, 'state' end
  local ok, _, code = uv.fs_unlink(self.path)
  if ok or code == 'ENOENT' then return true end
  return nil, 'state'
end

return Journal
