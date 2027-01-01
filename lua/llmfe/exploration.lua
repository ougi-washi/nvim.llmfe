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

local function revision(stamp)
  return stamp:match('^b:') and stamp or vim.fn.sha256(stamp)
end

function M.new(config, plan, session, job)
  local record = session:project(plan.root)
  return setmetatable({
    enabled = config.discovery ~= false,
    plan = plan, session = session, job = job, record = record,
    key = record:task_key(plan), refs = {}, context = {}, history = {}, results = {},
    requested = {}, missing = {}, queries = {}, ref_index = {}, sources = {},
  }, M)
end

function M:add(parts, explicit)
  for _, item in ipairs(parts) do
    if item.text and item.path ~= '' then
      -- The first revision supplied to the model stays authoritative until
      -- discovery restarts. A later read can replace a displayed reference,
      -- but cannot vouch for the rest of an older, wider excerpt.
      local source = self.sources[item.path]
      if not source then
        source = { revision = item.snapshot and revision(self.project.versions[item.path]) or item.revision }
        self.sources[item.path] = source
      end
      if item.snapshot then source.history = true end
      local last = item.last or item.line + select(2, item.text:gsub('\n', ''))
      local ref = {
        path = item.path, line = item.line, last = last, offset = item.offset,
        explicit = explicit or item.relation == 'requested' or item.relation == 'previous lookup',
        revision = item.revision, relation = item.relation or 'lookup', snapshot = item.snapshot,
        epoch = item.revision and item.revision:match('^b:') and require('llmfe.inventory').epoch or nil,
        symbol = item.symbol, method = item.method, distance = item.distance,
        fingerprint = item.fingerprint or vim.fn.sha256(item.text),
      }
      local id = key(ref)
      local index = self.ref_index[id] or #self.refs + 1
      local old = self.refs[index]
      if old then
        local requested = ref.explicit or old.explicit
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
        ref.explicit = requested
      end
      self.refs[index], self.ref_index[id] = ref, index
    end
  end
end

function M:begin(project, parts)
  self.project, self.context = project, parts
  self.policy = project.policy
  self.plan.evidence, self.plan.policy = project.evidence, project.policy
  self.history = self.session:history(self.plan.root, self.plan.exclude, project, self.plan)
  self:add(parts, false)
  self.git_revision = project.git_revision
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
  local parsed = lookup.decode({ queries = old.queries, edits = {} })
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
  for _, saved in ipairs(self.queries) do
    local q = saved.query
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

-- Retain previously supplied evidence for stateless providers. A shorter
-- follow-up read must not displace a wider range at the same location.
function M:refresh(results)
  local keep, seen, revisions, indexes = {}, {}, {}, {}
  local function covered(item)
    local id = key(item)
    local last = item.last or item.line + select(2, item.text:gsub('\n', ''))
    if seen[id] and seen[id] >= last then return true end
    seen[id] = last
  end
  for _, result in ipairs(results) do
    for _, item in ipairs(result.items) do
      if item.text then covered(item) end
    end
  end
  local function add(item)
    self.project:checkpoint()
    if not item.text or item.path == '' or covered(item) then return end
    if item.snapshot then
      if self.git_revision ~= self.project.git_revision then return end
    else
      local path = item.path
      local stamp = self.project.versions[path]
      if not stamp then return end
      -- An unrelated edit should not cause a full file scan per match.
      -- check() will restart discovery for any stale dependency.
      revisions[path] = revisions[path] or revision(stamp)
      if revisions[path] ~= item.revision then return end
    end
    local id = key(item)
    local index = indexes[id] or #keep + 1
    local ref = self.refs[self.ref_index[id]]
    if ref and ref.symbols then item.symbols = ref.symbols end
    keep[index], indexes[id] = item, index
  end
  for _, result in ipairs(self.results) do
    for _, item in ipairs(result.items) do add(item) end
  end
  for _, part in ipairs(self.context) do add(part) end
  self.context = keep
end

local function is_read(op) return op == 'read' or op == 'expand' end

function M:observe(queries, results)
  local metrics = self.job.metrics
  for i, result in ipairs(results) do
    local q = queries[i]
    local item = result.items[1]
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
end

function M:unresolved()
  if next(self.missing) then return true end
  for _, item in ipairs(self.project.evidence.unresolved) do
    if item.required and (not item.path or item.path == '' or self.missing[item.path]) then return true end
  end
  return false
end

function M:query(queries, options, done)
  if not self.enabled then return done('context') end
  local started = report.now()
  local metrics, project = self.job.metrics, self.project
  local ask, replay, seen = {}, {}, {}
  for i, query in ipairs(queries) do
    ask[i] = vim.tbl_extend('force', {}, query)
    ask[i].signature = nil
    if not options.optional then
      seen[query.signature] = true
      replay[i] = { signature = query.signature, query = ask[i] }
    end
  end
  -- Checkpoint the requested operations before any I/O can suspend. Replay
  -- the pending batch first, then recover earlier evidence in request order.
  if not options.optional then
    for _, q in ipairs(self.queries) do
      if not seen[q.signature] then replay[#replay + 1] = q end
    end
    self.queries = replay
    if not options.replaying then self:save() end
  end
  lookup.batch(project, ask, function(results, err)
    if project.stopped then return end
    if err or project.policy ~= self.policy then return done(err or 'context') end
    local fresh, batch = {}, {}
    project:run(function()
      local allowed, problem = project:authorize(self.plan.targets, true)
      if not allowed then return nil, problem end
      for i, result in ipairs(results) do
        local signature = queries[i].signature
        local key = options.reader .. '\0' .. signature
        if self.requested[key] ~= project.revision then
          self.requested[key] = project.revision
          fresh[#fresh + 1] = ask[i]
          result.index = #fresh
          batch[#batch + 1] = result
          if result.cached then metrics.cache_hits = metrics.cache_hits + 1 end
          self:add(result.items, not options.optional)
        else
          metrics.cache_hits = metrics.cache_hits + 1
        end
        project:checkpoint()
      end
      if #fresh == 0 then return nil, 'context' end
      metrics.queries = metrics.queries + #fresh
      if options.optional then
        -- Automatic impact searches are context, not a batch the model
        -- requested. Merge overlapping evidence across all removed symbols.
        vim.list_extend(self.results, batch)
        batch = {}
      else
        self:observe(fresh, batch)
      end
      self:refresh(batch)
      return true
    end, function(ok, reason)
      if not ok then return done(reason) end
      metrics.retrieval_ms = metrics.retrieval_ms + report.now() - started
      self.results = batch
      self.lookup = not options.optional and vim.json.encode({ queries = fresh, edits = {} }) or nil
      done()
    end)
  end, options)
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
      for path, source in pairs(self.sources) do
        -- A working-copy diff depends on both the Git objects and the live
        -- file, even when no ordinary excerpt of that file was requested.
        if source.history or not targets[path] then
          local entry = project:locate(path)
          if not entry then return nil, 'context' end
          if source.revision ~= revision(entry.key)
            or source.history and self.git_revision ~= project.git_revision then changed = true end
        end
        project:checkpoint()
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
