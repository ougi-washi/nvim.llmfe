local uv = vim.uv
local M = {}
local Record = {}
Record.__index = Record

-- Evict old local history without trimming any decision in an active review.
local function recent(records) return #records > 32 and vim.list_slice(records, #records - 31) or records end

-- A review can have thousands of choices for one instruction and evidence
-- set. Keep each shared value once, relative to this particular list (the
-- persisted history and the full compaction need not start at the same row).
local shared = { 'instruction', 'references' }
function M.pack(records)
  local seen, packed = { instruction = {}, references = {} }, {}
  for i, record in ipairs(records) do
    local item = vim.tbl_extend('force', {}, record)
    for _, field in ipairs(shared) do
      local value = record[field]
      if value then
        local first = seen[field][value]
        if first then
          item[field], item[field .. '_from'] = nil, first
        else
          seen[field][value] = i
        end
      end
    end
    packed[i] = item
  end
  return packed
end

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
  if not stat or stat.type ~= 'file' then return end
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
      if type(key) == 'string' and type(id) == 'string' then data.sessions[key] = id end
      if vim.tbl_count(data.sessions) >= 16 then break end
    end
    for i, row in ipairs(value.decisions) do
      if type(row) == 'table' then
        for _, field in ipairs(shared) do
          local key = field .. '_from'
          local from = row[key]
          if from ~= nil then
            local first = type(from) == 'number' and from < i and value.decisions[from]
            if type(first) ~= 'table' or not first[field] then return end
            row[field], row[key] = first[field], nil
          end
        end
      end
    end
    for _, row in ipairs(recent(value.decisions)) do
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
    'investigation-v4',
    name,
    config.model or '',
    config.effort or '',
    tostring(config.fast),
    config.exclude or {},
    config.discovery ~= false,
    config.url or '',
    config.command or {},
    config.memory.instructions or '',
    config.memory.conventions or '',
  }))
  return setmetatable({
    path = file,
    dir = dir,
    persist = config.memory.persist,
    discovery = config.discovery ~= false,
    profile = profile,
    data = data or { version = 2, decisions = {}, sessions = vim.empty_dict() },
  }, Record)
end

function Record:save()
  if not self.persist then return true end
  local ok = pcall(vim.fn.mkdir, self.dir, 'p', 448)
  if not ok or (uv.fs_lstat(self.dir) or {}).type ~= 'directory' then return nil, 'state' end
  local stored = vim.tbl_extend('force', self.data, { decisions = M.pack(self.data.decisions) })
  local encoded, bytes = pcall(vim.json.encode, stored)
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
  if type(id) == 'string' and self:id(policy) ~= id then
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
  local function safe(s)
    if not s or require('llmfe.project').sensitive(s) then return end
    return s
  end
  local info = { verified = {}, requirements = {}, unresolved = {}, assumptions = {} }
  for _, item in ipairs(report.requirements or {}) do
    if item.path == path and item.condition then
      info.requirements[#info.requirements + 1] = {
        kind = item.kind, requirement = safe(item.requirement), condition = safe(item.condition),
      }
    end
  end
  -- Passing evidence can be attached only after the user has chosen the
  -- final subset. A persisted intermediate choice carries no check results.
  for _, finding in ipairs(report.findings) do
    if finding.path == path and not finding.superseded then
      info.unresolved[#info.unresolved + 1] = safe(finding.consequence)
    end
  end
  for _, item in ipairs(report.assumptions) do
    info.assumptions[#info.assumptions + 1] = safe(item)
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
  if not next(rejected) then return 0 end
  for _, h in ipairs(hunks) do
    local change = M.identity(table.concat(h.old, '\n'), table.concat(h.variants[h.variant], '\n'))
    local key = h.target.relative .. '\0' .. change
    if rejected[key] then seen[key] = true end
  end
  return vim.tbl_count(seen)
end

local function source_id(t)
  if t.source_fingerprint then return t.source_fingerprint end
  if t.kind == 'file' and not t.revision then return vim.fn.sha256(t.text) end
  local buf = t.buf or t.span and t.span.buf
  if buf and vim.api.nvim_buf_is_loaded(buf) then
    return vim.fn.sha256(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
  end
end

-- A file fingerprint identifies a revision, not which part of that
-- revision the user selected. Don't replay wider or disjoint decisions.
function M.selection(t)
  local s = t.span
  if not s then return end
  if not t.selection_id then
    t.selection_id = table.concat({
      s.row, s.col, s.end_row, s.end_col, s.linewise and 'lines' or 'chars', vim.fn.sha256(t.text),
    }, ':')
  end
  return t.selection_id
end

function Record:history(exclude, project, plan)
  local scope = require('llmfe.scope')
  local records, current, selections = {}, {}, {}
  local instruction = plan and vim.fn.sha256(plan.instruction)
  if plan then
    for _, t in ipairs(plan.targets) do
      local path = t.relative or ''
      current[path] = source_id(t)
      if not self.discovery then selections[path] = M.selection(t) end
    end
  end
  local function applicable(r)
    if not plan then return true end
    if not current[r.path] or r.instruction_hash ~= instruction then return false end
    if selections[r.path] and r.selection ~= selections[r.path] then return false end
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
  local filtered = {}
  local function permitted(ref)
    if not allowed(ref.path) then return false end
    if not project or not ref.revision then return true end
    if ref.revision:match('^b:') and ref.epoch ~= require('llmfe.inventory').epoch then return false end
    local src = project:locate(ref.path)
    local revision = src and (src.key:match('^b:') and src.key or vim.fn.sha256(src.key))
    return revision == ref.revision
  end
  for _, r in ipairs(self.data.decisions) do
    if type(r) == 'table' and allowed(r.path) and applicable(r) then
      local record = vim.tbl_extend('force', {}, r)
      record.selection, record.references = nil, nil
      record = vim.deepcopy(record)
      local refs = r.references
      -- Previous lookups belong to the local decision record. A new task
      -- can reuse the choice without replaying its list of dependencies.
      if refs and (not plan or record.context) then
        filtered[refs] = filtered[refs] or vim.deepcopy(vim.tbl_filter(permitted, refs))
        if not plan then record.references = filtered[refs] end
        if #filtered[refs] < #refs then record.context = nil end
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
  if state then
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
    local key = table.concat({ ref.path, ref.line, ref.last or '', ref.offset or '', ref.snapshot or '' }, '\0')
    if not seen[key] then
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

function Record:append(decision, previous)
  local records = self.data.decisions
  if previous then
    for i, record in ipairs(records) do
      if record == previous then table.remove(records, i) break end
    end
  end
  records[#records + 1] = decision
  self.data.decisions = recent(records)
  return self:save()
end

function Record:forget()
  if uv.fs_lstat(self.path) and not uv.fs_unlink(self.path) then return nil, 'state' end
  return true
end

return M
