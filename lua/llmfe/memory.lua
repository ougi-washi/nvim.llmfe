local uv = vim.uv
local state = require('llmfe.state')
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
    and (value.version == 1 or value.version == 2)
    and vim.islist(value.decisions)
    and type(value.sessions) == 'table'
  then
    if value.version == 1 then
      value.sessions, value.version = vim.empty_dict(), 2
    end
    return value
  end
end

function M.open(root, config)
  local dir, file = state.record(root, config.memory.persist)
  local data = config.memory.persist and read(file) or nil
  local name = type(config.provider) == 'string' and config.provider or 'custom'
  local profile = vim.fn.sha256(vim.json.encode({
    'investigation-v2',
    name,
    config.model or '',
    config.effort or '',
    tostring(config.fast),
    config.exclude or {},
    config.context_bytes == 0,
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
    data = data or { version = 2, decisions = {}, sessions = vim.empty_dict() },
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

function Record:key(policy) return policy and vim.fn.sha256(self.profile .. policy) or self.profile end

function Record:id(policy)
  local id = self.data.sessions[self:key(policy)]
  return type(id) == 'string' and id or nil
end

function Record:set_id(id, policy)
  if type(id) == 'string' and #id <= 4096 and self:id(policy) ~= id then
    self.data.sessions[self:key(policy)] = id
    return self:save()
  end
  return true
end

function Record:history(exclude, project)
  local scope = require('llmfe.scope')
  local records = {}
  local function allowed(path)
    return type(path) == 'string'
      and (
        path == ''
        or (
          not scope.excluded(path, exclude)
          and (not project or (project.names[path] and project:locate(path) ~= nil))
        )
      )
  end
  for _, r in ipairs(self.data.decisions) do
    if type(r) == 'table' and allowed(r.path) then
      local record = vim.deepcopy(r)
      if record.references then
        record.references = vim.tbl_filter(function(ref) return allowed(ref.path) end, record.references)
      end
      records[#records + 1] = record
    end
  end
  return records
end

function M.references(refs)
  local result, seen = {}, {}
  local function remember(ref)
    local key = ref.path .. '\0' .. ref.line
    if #result < 12 and not seen[key] and #ref.path <= 512 then
      result[#result + 1] = ref
      seen[key] = true
    end
  end
  -- Keep the most recent lookups, then the highest-ranked automatic matches.
  for i = #refs, 1, -1 do
    if refs[i].explicit then remember(refs[i]) end
  end
  for _, ref in ipairs(refs) do
    remember(ref)
  end
  return result
end

function M.recent(records) return #records > 32 and vim.list_slice(records, #records - 31) or records end

function Record:append(decision)
  local records = self.data.decisions
  records[#records + 1] = decision
  self.data.decisions = M.recent(records)
  return self:save()
end

function Record:forget()
  for _, dir in ipairs({ state.paths() }) do
    local path = dir .. '/' .. vim.fs.basename(self.path)
    if (uv.fs_lstat(dir) or {}).type == 'directory' and uv.fs_lstat(path) and not uv.fs_unlink(path) then
      return nil, 'state'
    end
  end
  return true
end

return M
