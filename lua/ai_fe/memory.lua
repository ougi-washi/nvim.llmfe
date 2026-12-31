local uv = vim.uv
local M = {}
local Record = {}
Record.__index = Record

local function read(path)
  local stat = uv.fs_lstat(path)
  if not stat or stat.type ~= 'file' or stat.size > 1024 * 1024 then return end
  local fd = uv.fs_open(path, 'r', 0)
  if not fd then return end
  local raw = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  local ok, value = pcall(vim.json.decode, raw or '')
  if
    ok
    and type(value) == 'table'
    and value.version == 1
    and vim.islist(value.decisions)
    and type(value.sessions) == 'table'
  then
    return value
  end
end

function M.open(root, config)
  local dir = vim.fn.stdpath('state') .. '/ai_fe'
  local file = dir .. '/' .. vim.fn.sha256(root) .. '.json'
  local data = config.memory.persist and read(file) or nil
  local name = type(config.provider) == 'string' and config.provider or 'custom'
  local profile = vim.fn.sha256(vim.json.encode({
    name,
    config.model or '',
    config.effort or '',
    config.url or '',
    config.command or {},
    config.memory.instructions or '',
    config.memory.conventions or '',
  }))
  return setmetatable({
    path = file,
    dir = dir,
    persist = config.memory.persist,
    profile = profile,
    data = data or { version = 1, decisions = {}, sessions = vim.empty_dict() },
  }, Record)
end

function Record:save()
  if not self.persist then return true end
  local ok = pcall(vim.fn.mkdir, self.dir, 'p', 448)
  if not ok or (uv.fs_lstat(self.dir) or {}).type ~= 'directory' then return nil, 'state' end
  local encoded, bytes = pcall(vim.json.encode, self.data)
  if not encoded then return nil, 'state' end
  local fd, tmp = uv.fs_mkstemp(self.path .. '.XXXXXX')
  if not fd then return nil, 'state' end
  local written = uv.fs_write(fd, bytes, 0)
  uv.fs_close(fd)
  if written ~= #bytes or not uv.fs_rename(tmp, self.path) then
    uv.fs_unlink(tmp)
    return nil, 'state'
  end
  return true
end

function Record:id()
  local id = self.data.sessions[self.profile]
  return type(id) == 'string' and id or nil
end

function Record:set_id(id)
  if type(id) == 'string' and #id <= 4096 and self:id() ~= id then
    self.data.sessions[self.profile] = id
    return self:save()
  end
  return true
end

function Record:history(exclude)
  local scope = require('ai_fe.scope')
  local records = {}
  for _, r in ipairs(self.data.decisions) do
    if
      type(r) == 'table'
      and type(r.path) == 'string'
      and (r.path == '' or not scope.excluded(r.path, exclude))
    then
      records[#records + 1] = r
    end
  end
  return records
end

function M.recent(records) return #records > 32 and vim.list_slice(records, #records - 31) or records end

function Record:append(decision)
  local records = self.data.decisions
  records[#records + 1] = decision
  self.data.decisions = M.recent(records)
  return self:save()
end

function Record:forget()
  if uv.fs_lstat(self.path) and not uv.fs_unlink(self.path) then return nil, 'state' end
  return true
end

return M
