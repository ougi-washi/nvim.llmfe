-- All investigations, including independent reviews, read through the
-- same per-request project permissions. Conversation history is optional.
local lookup = require('llmfe.lookup')
local scope = require('llmfe.scope')
local project_api = require('llmfe.project')
local report = require('llmfe.report')
local M = {}
M.__index = M

local function key(item)
  return table.concat({ item.path, item.line, item.offset or 0, item.snapshot or '' }, '\0')
end

function M.new(config, plan, session, job)
  local record = session:project(plan.root)
  return setmetatable({
    enabled = config.context_bytes > 0,
    config = config, plan = plan, session = session, job = job, record = record,
    key = record:task_key(plan), refs = {}, context = {}, history = {}, results = {},
    requested = {}, missing = {}, recent = {}, misses = 0,
  }, M)
end

function M:add(parts, explicit)
  for _, item in ipairs(parts) do
    if item.text and item.path ~= '' then
      local last = item.last or item.line + select(2, item.text:gsub('\n', ''))
      local ref = {
        path = item.path, line = item.line, last = last, offset = item.offset,
        explicit = explicit or item.relation == 'requested' or item.relation == 'previous lookup',
        revision = item.revision, relation = item.relation or 'lookup', snapshot = item.snapshot,
        epoch = item.revision and item.revision:match('^b:') and require('llmfe.inventory').epoch or nil,
        symbol = item.symbol, method = item.method, distance = item.distance,
        fingerprint = item.fingerprint or vim.fn.sha256(item.text),
      }
      for i = #self.refs, 1, -1 do
        local old = self.refs[i]
        if key(old) == key(ref) then
          if old.revision == ref.revision then
            local names = old.symbols or {}
            for _, part in ipairs({ old, item }) do
              if part.symbol and not vim.tbl_contains(names, part.symbol) then
                names[#names + 1] = part.symbol
              end
            end
            if old.last > last then ref = old end
            if #names > 0 then ref.symbols, ref.symbol = names, names[1] end
          end
          ref.explicit = ref.explicit or old.explicit or explicit
          table.remove(self.refs, i)
        end
      end
      self.refs[#self.refs + 1] = ref
      if #self.refs > 256 then table.remove(self.refs, 1) end
    end
  end
end

function M:begin(project, parts)
  self.project, self.context = project, parts
  self.paths, self.policy = project.preview, project.policy
  self.plan.evidence, self.plan.policy = project.evidence, project.policy
  self.history = self.session:history(self.plan.root, self.plan.exclude, project, self.plan)
  self:add(parts, false)
  self.initial, self.git_revision = project.revision, project.git_revision
  self.job.coverage.references = self.refs
  self.job.coverage.evidence = project.evidence
  if not self.enabled then return end
  local old = self.record:resume(self.key)
  if not old or old.policy ~= project.policy or not vim.islist(old.queries) then return end
  if old.revision == project.revision and vim.islist(old.questions) and vim.islist(old.unresolved) then
    self.checkpoint = { questions = old.questions, unresolved = old.unresolved }
  end
  if #old.queries == 0 then
    self.job.resumed = self.checkpoint ~= nil
    return
  end
  local parsed = lookup.decode({ queries = old.queries, edits = {} }, self.config.max_bytes)
  if not parsed or not parsed.queries then return end
  self.job.resumed = true
  return parsed.queries
end

function M:save()
  if not self.enabled then return end
  local queries, questions, unresolved = {}, {}, {}
  local function safe(path)
    return path == '' or not scope.excluded(path, self.plan.exclude) and not project_api.sensitive(path)
  end
  for _, q in ipairs(self.recent) do
    if safe(q.path) and not project_api.sensitive(q.query) then queries[#queries + 1] = q end
  end
  for _, question in ipairs(self.job.questions) do
    if not project_api.sensitive(question) then questions[#questions + 1] = question end
  end
  for name in pairs(self.missing) do if safe(name) then unresolved[#unresolved + 1] = name end end
  if #queries == 0 and #questions == 0 and #unresolved == 0 then return end
  self.saved = true
  local state = {
    policy = self.policy, revision = self.project.revision,
    queries = queries, references = require('llmfe.memory').references(self.refs),
    questions = questions, unresolved = unresolved,
  }
  if not self.record:checkpoint(self.key, state) then self.session.warning = 'state' end
end

function M:clear()
  if self.job.resumed or self.saved then
    if not self.record:checkpoint(self.key) then self.session.warning = 'state' end
  end
end

-- Re-read only still permitted evidence. The current batch gets first
-- claim on the available bytes. Never replace a historical image with HEAD.
function M:refresh(results, include_previous)
  local budget = self.config.context_bytes
  local keep, seen = {}, {}
  for _, result in ipairs(results) do
    for _, item in ipairs(result.items) do
      budget = budget - #(item.text or item.path)
      if item.text then seen[key(item)] = true end
    end
  end
  local function add(item)
    if not item.text or item.path == '' or budget <= 0 or seen[key(item)] then return end
    local count = 1 + select(2, item.text:gsub('\n', ''))
    local current
    if item.snapshot then
      if self.initial == self.project.revision and #item.text <= budget then current = item end
    else
      current = self.project:read(item.path, item.line, count, budget, item.offset)
    end
    if current then
      current.relation = item.relation
      seen[key(item)] = true
      keep[#keep + 1] = current
      budget = budget - #current.text
    end
  end
  if include_previous then
    for _, result in ipairs(self.results) do
      for _, item in ipairs(result.items) do add(item) end
    end
  end
  for _, part in ipairs(self.context) do add(part) end
  self.context = keep
end

local function is_read(op) return op == 'read' or op == 'expand' end

function M:observe(queries, results)
  local found, metrics = false, self.job.metrics
  for i, result in ipairs(results) do
    local q = queries[i]
    local item = result.items[1]
    if item then found = true end
    if not item or result.alternative then metrics.misses = metrics.misses + 1 end
    if is_read(q.op) and not (item and item.text) then
      local candidates = { [q.path] = true }
      for _, other in ipairs(result.items) do candidates[other.path] = true end
      self.missing[q.path] = candidates
    end
  end
  for _, result in ipairs(results) do
    if is_read(result.op) then
      for _, item in ipairs(result.items) do
        for path, candidates in pairs(self.missing) do
          if candidates[item.path] or vim.fs.basename(path) == vim.fs.basename(item.path) then
            self.missing[path] = nil
          end
        end
      end
    end
  end
  self.misses = found and 0 or self.misses + 1
end

function M:unresolved()
  if self.misses > 0 or next(self.missing) then return true end
  for _, item in ipairs(self.project.evidence.unresolved) do
    if item.required and (not item.path or item.path == '' or self.missing[item.path]) then return true end
  end
  return false
end

function M:query(queries, options, done)
  if not self.enabled then return done('context') end
  local started = report.now()
  local metrics, project = self.job.metrics, self.project
  local ask, signatures = {}, {}
  for i, query in ipairs(queries) do
    signatures[i] = query.signature
    ask[i] = vim.tbl_extend('force', {}, query)
    ask[i].signature = nil
  end
  lookup.batch(project, ask, self.room or self.config.context_bytes, function(results, err)
    if project.stopped then return end
    if err or project.policy ~= self.policy then return done(err or 'context') end
    local fresh, keys, batch = {}, {}, {}
    for i, result in ipairs(results) do
      local q = ask[i]
      local signature = (options.reader or '') .. (signatures[i] or vim.json.encode(q))
      if self.requested[signature] ~= project.revision then
        keys[#keys + 1] = signature
        fresh[#fresh + 1] = q
        result.index = #fresh
        batch[#batch + 1] = result
      else
        metrics.cache_hits = metrics.cache_hits + 1
      end
    end
    if #fresh == 0 then return done('context') end
    for _, k in ipairs(keys) do self.requested[k] = project.revision end
    metrics.queries = metrics.queries + #fresh
    for i, result in ipairs(batch) do
      if result.cached then metrics.cache_hits = metrics.cache_hits + 1 end
      self:add(result.items, true)
      if not options.optional then
        self.recent[#self.recent + 1] = fresh[i]
        if #self.recent > 8 then table.remove(self.recent, 1) end
      end
    end
    if not options.optional then
      self:observe(fresh, batch)
      self:save()
    end
    if self.misses >= 2 then return done('context') end
    project:run(function()
      local allowed, problem = project:authorize(self.plan.targets, true)
      if not allowed then return nil, problem end
      self:refresh(batch, true)
      return true
    end, function(ok, reason)
      if not ok then return done(reason) end
      metrics.retrieval_ms = metrics.retrieval_ms + report.now() - started
      self.paths, self.results = nil, batch
      self.lookup = vim.json.encode({ queries = fresh, edits = {} })
      done()
    end)
  end)
end

-- A changed permission policy invalidates provider history as well as
-- local excerpts. No follow-up payload is sent after such a change.
function M:check(done)
  local project, started = self.project, report.now()
  project:run(function()
    local changed = false
    if self.enabled then
      local ok, err = project:recheck()
      if not ok or project.policy ~= self.policy then return nil, err or 'context' end
      local targets = {}
      for _, t in ipairs(self.plan.targets) do targets[t.relative] = true end
      for _, ref in ipairs(self.refs) do
        if ref.snapshot then
          if not project:locate(ref.path) then return nil, 'context' end
          if self.git_revision ~= project.git_revision then changed = true end
        elseif not targets[ref.path] and ref.revision then
          local entry = project:locate(ref.path)
          if not entry then return nil, 'context' end
          local id = entry.key:match('^b:') and entry.key or vim.fn.sha256(entry.key)
          if id ~= ref.revision then changed = true end
        end
      end
    else
      project.rules = {}
    end
    local ok, reason = project:authorize(self.plan.targets, self.enabled)
    if not ok then return nil, reason end
    return true, changed
  end, function(ok, result)
    local metrics = self.job.metrics
    metrics.retrieval_ms = metrics.retrieval_ms + report.now() - started
    if not ok then return done(result) end
    done(nil, result)
  end)
end

return M
