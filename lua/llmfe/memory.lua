local uv = vim.uv
local M = {}
local Record = {}
Record.__index = Record
local limit = 1024 * 1024

local function valid_decision(row)
  if type(row) ~= 'table' or type(row.path) ~= 'string' or type(row.accepted) ~= 'boolean' then return false end
  if row.identity and type(row.identity) ~= 'string' then return false end
  if row.references then
    if not vim.islist(row.references) then return false end
    for _, ref in ipairs(row.references) do
      if type(ref) ~= 'table' or type(ref.path) ~= 'string' or type(ref.line) ~= 'number'
        or ref.line < 1 or ref.line % 1 ~= 0 or ref.revision and type(ref.revision) ~= 'string'
        or ref.snapshot and type(ref.snapshot) ~= 'string' then return false end
    end
  end
  return true
end

local function read(path)
  local stat = uv.fs_lstat(path)
  if not stat or stat.type ~= 'file' or stat.size > limit then return end
  local fd = uv.fs_open(path, 'r', 0)
  if not fd then return end
  local raw = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  local ok, value = pcall(vim.json.decode, raw or '')
  if
    ok
    and type(value) == 'table'
    and value.version == 2
    and vim.islist(value.decisions)
    and type(value.sessions) == 'table'
  then
    local data = { version = 2, sessions = vim.empty_dict(), decisions = {}, totals = {} }
    for key, id in pairs(value.sessions) do
      if type(key) == 'string' and type(id) == 'string' and #id <= 4096 then data.sessions[key] = id end
      if vim.tbl_count(data.sessions) >= 16 then break end
    end
    for _, row in ipairs(M.recent(value.decisions)) do
      if valid_decision(row) then data.decisions[#data.decisions + 1] = row end
    end
    if type(value.totals) == 'table' then
      for name, n in pairs(value.totals) do
        if type(name) == 'string' and type(n) == 'number' and n >= 0 and n % 1 == 0 then data.totals[name] = n end
      end
    end
    if vim.islist(value.investigations) then
      data.investigations = vim.tbl_filter(function(job)
        return type(job) == 'table' and type(job.key) == 'string' and type(job.state) == 'table'
      end, value.investigations)
    end
    return data
  end
end

function M.open(root, config)
  local dir = vim.fn.stdpath('state') .. '/llmfe'
  local file = dir .. '/' .. vim.fn.sha256(root) .. '.json'
  local data = config.memory.persist and read(file) or nil
  local name = type(config.provider) == 'string' and config.provider or 'custom'
  local profile = vim.fn.sha256(vim.json.encode({
    'investigation-v3',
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
  while encoded and #bytes > limit and #self.data.decisions > 1 do
    table.remove(self.data.decisions, 1)
    encoded, bytes = pcall(vim.json.encode, self.data)
  end
  if not encoded or #bytes > limit then return nil, 'state' end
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
    local key = self:key(policy)
    if not self.data.sessions[key] and vim.tbl_count(self.data.sessions) >= 16 then
      self.data.sessions[next(self.data.sessions)] = nil
    end
    self.data.sessions[key] = id
    return self:save()
  end
  return true
end

-- Match formatting variants without collapsing distinct word boundaries.
-- This is a recurrence signal, never proof of equivalent behavior.
function M.identity(before, after)
  local function tokens(s)
    return vim.trim(s):gsub('([%p])', ' %1 '):gsub('%s+', ' ')
  end
  return vim.fn.sha256(tokens(before) .. '\n' .. tokens(after))
end

-- Preserve attributable constraints and observations, without embedding
-- commands, source excerpts or a model's claim that anything was executed.
function M.summary(report, path)
  if not report or not report.metrics then return end
  local function small(s)
    if not s or require('llmfe.project').sensitive(s) then return end
    return vim.fn.strcharpart(s, 0, 160)
  end
  local info = { verified = {}, requirements = {}, unresolved = {}, assumptions = {} }
  for _, item in ipairs(report.requirements or {}) do
    if #info.requirements < 6 and item.path == path and item.condition then
      info.requirements[#info.requirements + 1] = {
        kind = item.kind, requirement = small(item.requirement), condition = small(item.condition),
      }
    end
  end
  -- Passing evidence can be attached only after the user has chosen the
  -- final subset. A persisted intermediate choice carries no check results.
  for _, finding in ipairs(report.findings) do
    if finding.path == path and #info.unresolved < 4 and not finding.superseded then
      info.unresolved[#info.unresolved + 1] = small(finding.consequence)
    end
  end
  for _, item in ipairs(report.assumptions) do
    if #info.assumptions < 4 then info.assumptions[#info.assumptions + 1] = small(item) end
  end
  if #info.verified + #info.requirements + #info.unresolved + #info.assumptions == 0 then return end
  info.proposal = report.validation and report.validation.fingerprint
  return info
end

function M.recurrences(hunks, history)
  local rejected, seen = {}, {}
  for _, record in ipairs(history) do
    if record.identity then
      rejected[record.path .. '\0' .. record.identity] = not record.accepted
    end
  end
  for _, h in ipairs(hunks) do
    local change = M.identity(table.concat(h.old, '\n'), table.concat(h.variants[h.variant], '\n'))
    local key = h.target.relative .. '\0' .. change
    if rejected[key] then seen[key] = true end
  end
  return vim.tbl_count(seen)
end

local function source_id(t)
  if t.kind == 'file' and not t.revision then return vim.fn.sha256(t.text) end
  local buf = t.buf or t.span and t.span.buf
  if buf and vim.api.nvim_buf_is_loaded(buf) then
    if vim.api.nvim_buf_get_offset(buf, vim.api.nvim_buf_line_count(buf)) > 1024 * 1024 then return end
    return vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
  end
end

function Record:history(exclude, project, plan)
  local scope = require('llmfe.scope')
  local records, current = {}, {}
  local instruction = plan and vim.fn.sha256(plan.instruction)
  if plan then
    for _, t in ipairs(plan.targets) do current[t.relative or ''] = source_id(t) end
  end
  local function applicable(r)
    if not plan then return true end
    if not current[r.path] or r.instruction_hash ~= instruction then return false end
    return current[r.path] == r.fingerprint or current[r.path] == r.source
  end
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
    if type(r) == 'table' and allowed(r.path) and applicable(r) then
      local record = vim.deepcopy(r)
      if record.references then
        record.references = vim.tbl_filter(function(ref)
          if not allowed(ref.path) then return false end
          if not project or not ref.revision then return true end
          if ref.revision:match('^b:') and ref.epoch ~= require('llmfe.inventory').epoch then return false end
          local src = project:locate(ref.path)
          local revision = src and (src.key:match('^b:') and src.key or vim.fn.sha256(src.key))
          return revision == ref.revision
        end, record.references)
        if #record.references < #r.references then record.context = nil end
      end
      records[#records + 1] = record
    end
  end
  return records
end

-- Interrupted jobs retain query plans and locations, never raw retrieved
-- files. Replaying the queries through the inventory enforces today's
-- permissions and refreshes editor revisions independently of model history.
function Record:task_key(plan)
  local key = { self.profile, plan.instruction, plan.exclude, plan.references or {} }
  for _, t in ipairs(plan.targets) do
    local s = t.span
    key[#key + 1] = { t.relative, t.kind, s and s.row, s and s.col, s and s.end_row, s and s.end_col }
  end
  return vim.fn.sha256(vim.json.encode(key))
end

function Record:checkpoint(key, state)
  local jobs = self.data.investigations or {}
  for i = #jobs, 1, -1 do
    if jobs[i].key == key then table.remove(jobs, i) end
  end
  if state and #vim.json.encode(state) <= 49152 then
    jobs[#jobs + 1] = { key = key, state = state }
  end
  if #jobs > 5 then table.remove(jobs, 1) end
  self.data.investigations = #jobs > 0 and jobs or nil
  return self:save()
end

function Record:resume(key)
  for _, job in ipairs(self.data.investigations or {}) do
    if job.key == key and type(job.state) == 'table' then return vim.deepcopy(job.state) end
  end
end

function Record:measure(values)
  local totals = self.data.totals or {}
  for name, count in pairs(values) do
    totals[name] = (totals[name] or 0) + count
  end
  self.data.totals = totals
  return vim.deepcopy(totals)
end

function M.references(refs)
  local result, seen = {}, {}
  local function remember(ref)
    local key = ref.path .. '\0' .. ref.line .. '\0' .. (ref.snapshot or '')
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
  if uv.fs_lstat(self.path) and not uv.fs_unlink(self.path) then return nil, 'state' end
  return true
end

return M
