local collect = require('llmfe.context').collect
local exploration = require('llmfe.exploration')
local grounding = require('llmfe.grounding')
local prompt = require('llmfe.prompt')
local protocol = require('llmfe.protocol')
local range = require('llmfe.range')
local report = require('llmfe.report')
local validation = require('llmfe.validation')
local verify = require('llmfe.verify')
local M, Job = {}, {}
Job.__index = Job

function Job:timer(ms)
  if self.clock and not self.clock:is_closing() then self.clock:close() end
  self.clock = nil
  if not ms then return end
  self.deadline = report.now() + ms
  self.clock = vim.defer_fn(function() self:finish('timeout') end, math.max(1, math.floor(ms)))
end

function Job:close_reviewer()
  if self.actor ~= self.session then self.actor:stop() end
  self.actor = self.session
end

function Job:stop(timeout)
  if self.finished then return end
  self.finished = true
  self:timer()
  if self.cancel_check then self.cancel_check() end
  if self.cancel_collect then self.cancel_collect() end
  self:close_reviewer()
  self.session:cancel(self.plan.request_id, timeout)
end

function Job:finish(err)
  if self.finished then return end
  local r, ex = self.report, self.ex
  r.stage, r.status = err and 'stopped' or 'preview', report.status(r, err)
  r.metrics.elapsed_ms = report.now() - self.started
  if ex.project then
    r.metrics.retrieval = vim.deepcopy(ex.project.stats)
    r.metrics.cache_hits = r.metrics.cache_hits + (ex.project.stats.cache_hits or 0)
    r.coverage.unresolved = vim.tbl_keys(ex.missing)
  end
  if not err then ex:clear() end
  if self.checked then r.decisions.remaining = #self.checked.hunks end
  if r.metrics.rounds > 0 then
    r.totals = ex.record:measure({
      requests = 1, proposals = err and 0 or 1, corrections = r.metrics.corrections,
      first_pass_previews = not err and r.metrics.corrections == 0 and 1 or 0,
      lookup_misses = r.metrics.misses, verified = r.verification.status == 'passed' and 1 or 0,
      regressions = r.metrics.regressions or 0,
    })
    if not ex.record:save() then self.session.warning = 'state' end
  end
  self:stop(err == 'timeout')
  self.callback(err, self.proposal, ex.refs, self.checked, r)
end

function Job:show(stage)
  self.report.stage = stage
  self.progress(stage, self.ex.refs, self.report)
end

local function reviewing(stage) return stage == 'independent_review' or stage == 'self_review' end

-- Always validate complete buffers locally. For a small selection cap
-- additional surrounding source sent to the reviewer at the context budget.
local function payload(plan, checked, budget)
  local out, by_id = {}, {}
  for _, t in ipairs(plan.targets) do by_id[t.id] = t end
  for _, file in ipairs(checked.files) do
    local extra = #file.before
    for _, id in ipairs(file.ids) do extra = extra - #by_id[id].text end
    if extra <= budget or by_id[file.id].kind == 'file' and not by_id[file.id].revision then
      budget = math.max(0, budget - math.max(0, extra))
      out[#out + 1] = { path = file.path, before = file.before, after = file.after, ids = file.ids }
    else
      for _, id in ipairs(file.ids) do
        local t = by_id[id]
        local span = t.span.mark and range.position(t.span) or t.span
        out[#out + 1] = { path = file.path, before = t.text, after = checked.replacements[t],
          ids = { id }, scoped = true, line = span.row + 1, col = span.col + 1 }
      end
    end
  end
  return out
end

function Job:ask(stage, details)
  if self.finished then return end
  local r, ex, actor = self.report, self.ex, self.actor
  local m = r.metrics
  if m.rounds >= self.config.review.max_rounds then return self:finish('limit') end
  m.rounds = m.rounds + 1
  local phase = { stage = stage }
  local fresh = stage == 'independent_review'
  local continuing = self.continuing and actor.retains_context
  local context, history, revision = ex.context, ex.history, self.revision
  if fresh then
    history, revision = {}, nil
    if self.revision then phase.original_instruction = self.revision.original end
  else
    phase.checkpoint = ex.checkpoint
  end
  if continuing then context, history = {}, {} end
  local batch = ex.enabled and { paths = ex.paths, results = ex.results } or nil
  if fresh and not self.review_lookup and batch then
    -- Only excerpts, never implementation-model commentary or arguments.
    batch = { results = {} }
    context = vim.list_extend({}, ex.context)
    for _, result in ipairs(ex.results) do
      for _, item in ipairs(result.items) do
        if item.text then context[#context + 1] = item end
      end
    end
  end
  local query_round = self.continuing and self.stage == stage and self.last_actor == actor
  phase.incremental = query_round and actor.caps and actor.caps.incremental
  if not phase.incremental and (reviewing(stage) or stage == 'correct') and self.checked then
    phase.files = payload(self.plan, self.checked, self.config.context_bytes)
  end
  if details then
    phase.diagnostics, phase.approved, phase.questions = details.diagnostics, details.approved, details.questions
  end
  self.stage, self.last_actor, self.continuing = stage, actor, false
  self:show(reviewing(stage) and 'reviewing' or stage == 'correct' and 'correcting' or 'generating')
  local req = { id = self.plan.request_id, policy = ex.policy, round = m.rounds, detached = fresh }
  req.lookup = batch and #batch.results > 0 and self.lookup_stage == stage and ex.lookup or nil
  local start, changed
  actor:request(self.plan.root, req, function(err, output)
    if self.finished then return end
    if changed then return self:refresh() end
    if start then m.model_ms = m.model_ms + report.now() - start end
    if fresh and err == 'review' then
      self:close_reviewer()
      return self:no_reviewer()
    end
    if err then return self:finish(err) end
    r.capabilities = self.session.caps
    local value, problem = protocol.decode(output, self.config.max_bytes)
    if not value then return self:finish(problem) end
    if value.queries then return self:query(value.queries, stage, details) end
    self:receive(value)
  end, function(dispatch)
    ex:check(function(err, refresh)
      if self.finished then return end
      changed = refresh
      if err or refresh then return dispatch(err or 'context') end
      phase.input_bytes = actor.caps.input_bytes
      local body, problem, usage = prompt.build(req.id, self.plan, context, history, revision,
        self.config.memory, batch, phase)
      if not body then return dispatch(problem) end
      for k, v in pairs(body) do req[k] = v end
      m.prompt_bytes = m.prompt_bytes + usage.bytes
      m.context_bytes = m.context_bytes + usage.context
      m.peak_context_bytes = math.max(m.peak_context_bytes or 0, usage.context)
      m.context_budget = self.config.context_bytes
      if phase.input_bytes then
        ex.room = math.min(m.context_budget, phase.input_bytes - usage.bytes + usage.context)
        m.omitted = (m.omitted or 0) + usage.omitted
        if usage.omitted > 0 then report.gap(r, 'context budget') end
      end
      start = report.now()
      dispatch()
    end)
  end)
end

function Job:query(queries, stage, details)
  local files = {}
  for _, q in ipairs(queries) do
    if q.op == 'read' or q.op == 'expand' or q.op == 'history' then files[q.path] = true end
  end
  local count = vim.tbl_count(files)
  self:show(count == 0 and 'searching' or ('reading %d file%s'):format(count, count == 1 and '' or 's'))
  self.ex:query(queries, { reader = stage }, function(err)
    if err then return self:finish(err) end
    self.continuing = not self.replaying
    self.lookup_stage = stage
    if stage == 'independent_review' then self.review_lookup = true end
    self.replaying = nil
    self:ask(stage, details)
  end)
end

local function has_error(items)
  for _, item in ipairs(items) do if item.severity == 'error' then return true end end
end

function Job:receive(value)
  local r, ex = self.report, self.ex
  local targets = value.required_targets or {}
  if #targets > 0 then r.required_targets = targets end
  if value.status == 'invalid' then return self:finish('invalid') end
  if reviewing(self.stage) and #value.proposal.edits > 0 then return self:finish('schema') end
  if #targets > 0 and (not ex.enabled or self.revision) then return self:finish('scope') end
  for _, assumption in ipairs(value.assumptions or {}) do
    if #r.assumptions < 32 and not vim.tbl_contains(r.assumptions, assumption) then
      r.assumptions[#r.assumptions + 1] = assumption
    end
  end
  r.questions = value.questions or {}
  if ex:unresolved() then
    -- A directory listing cannot resolve a requested read. An unambiguous
    -- moved file may be inspected automatically before asking for a revision.
    if self.session.caps.review and not self.recovered then
      local reads = {}
      for name, candidates in pairs(ex.missing) do
        local choices = vim.tbl_keys(candidates)
        if #choices == 2 and #reads < 8 then
          reads[#reads + 1] = { op = 'read', path = choices[1] == name and choices[2] or choices[1] }
        end
      end
      if #reads > 0 then
        self.recovered = true
        local parsed = protocol.decode({ queries = reads }, self.config.max_bytes)
        if parsed then return self:query(parsed.queries, self.stage) end
      end
    end
    return self:finish('context')
  end
  if #r.questions > 0 and #targets == 0 then
    ex:save()
    if self.asked or not ex.enabled then return self:finish('context') end
    self.asked = true
    self.continuing = true
    return self:ask(self.stage, { questions = r.questions })
  end
  ex:check(function(err, changed)
    if err then return self:finish(err) end
    if changed then return self:refresh() end
    if #targets > 0 then return self:expand(targets) end
    local review = reviewing(self.stage)
    if not review then
      self.proposal = value.proposal
      local checked, problem, diagnostics = validation.check(self.plan, self.proposal, self.config)
      self.checked = checked
      if not checked then
        r.diagnostics = diagnostics
        if vim.tbl_contains({ 'syntax', 'semantic', 'deletion', 'format', 'match', 'ambiguous', 'overlap' },
          problem) then return self:correct(problem, diagnostics) end
        return self:finish(problem)
      end
      r.validation = { syntax = checked.syntax, semantic = checked.semantic, fingerprint = checked.fingerprint,
        stale = checked.stale, diagnostics = checked.diagnostics }
      if checked.stale then return self:finish('stale') end
      local ok, reason = report.trace(r, self.plan, value.verification, checked)
      if not ok then return self:finish(reason) end
      r.risk = report.risk(value, checked, ex.project.evidence)
      r.recurrences = require('llmfe.memory').recurrences(checked.hunks, ex.history)
      if r.recurrences > 0 then r.risk = 'uncertain' end
      self.criteria = value.verification or {}
      r.partial = value.status == 'partial'
    end
    ex.project:run(function()
      return grounding.findings(ex.project, self.checked.files, value.findings)
    end, function(found, issue)
      if issue then return self:finish(issue) end
      for _, f in ipairs(found) do
        f.stage = self.stage
        r.findings[#r.findings + 1] = f
      end
      if has_error(found) then return self:correct('finding', found) end
      if value.status == 'blocked' then return self:finish('blocked') end
      if review then
        if value.status == 'partial' then r.partial = true end
        if #self.criteria == 0 and #(value.verification or {}) > 0 then
          local ok, reason = report.trace(r, self.plan, value.verification, self.checked)
          if not ok then return self:finish(reason) end
          self.criteria = value.verification
        end
        if self.stage == 'self_review' then
          r.reviews.self = 'reviewed'
          if value.risk and value.risk ~= 'low' then r.risk = value.risk end
          return self:independent()
        end
        r.reviews.independent = 'reviewed'
        self:close_reviewer()
        return self:present()
      end
      self:investigate_impact()
    end)
  end)
end

function Job:expand(items)
  local ex = self.ex
  if not self.approve or self.expansions >= 3 then return self:finish('scope') end
  self:close_reviewer()
  ex.project:run(function() return grounding.prepare(ex.project, self.plan, items, self.config) end,
    function(pending, problem)
      if not pending then return self:finish(problem) end
      self.expansions = self.expansions + 1
      local remaining = self.deadline - report.now()
      self:timer()
      self.report.stage = 'approval'
      self.approve(items, function(yes)
        if self.finished then return end
        if not yes then return self:finish('scope') end
        self:timer(remaining)
        ex.project:run(function()
          if not ex.project:index() or ex.project.policy ~= ex.policy then return nil, 'context' end
          return grounding.approve(ex.project, self.plan, pending, self.config)
        end, function(ok, err)
          if not ok then return self:finish(err) end
          self.report.required_targets = {}
          ex:add(pending, true)
          self.proposal, self.checked = nil, nil
          self:ask('generate', { approved = items })
        end)
      end)
    end)
end

-- Search consumers of identifiers removed by a significant proposal.
-- Absence of a consumer is not proof that the change is compatible.
function Job:investigate_impact()
  local r, ex = self.report, self.ex
  if #self.checked.hunks == 0 then
    report.gap(r, 'no changes')
    return self:finish(r.metrics.corrections > 0 and 'blocked' or nil)
  end
  if not self.session.caps.review or not ex.enabled or r.risk == 'low' then return self:verify() end
  local words, queries = {}, {}
  for _, h in ipairs(self.checked.hunks) do
    local after = table.concat(h.variants[1], '\n')
    for word in table.concat(h.old, '\n'):gmatch('[%a_\128-\255][%w_\128-\255]*') do
      if #word >= 2 and #word <= 256 and not words[word] and not after:find(word, 1, true) then
        words[word] = true
        queries[#queries + 1] = { op = 'consumers', query = word }
        if #queries >= 8 then break end
      end
    end
    if #queries >= 8 then break end
  end
  if #queries == 0 then return self:verify() end
  local parsed = protocol.decode({ queries = queries }, self.config.max_bytes)
  if not parsed then return self:finish('schema') end
  self:show('searching')
  ex:query(parsed.queries, { optional = true, reader = 'impact' }, function(err)
    if err and err ~= 'context' then return self:finish(err) end
    if ex.policy ~= ex.project.policy then return self:finish('context') end
    self:verify()
  end)
end

function Job:verify(final)
  local r, ex = self.report, self.ex
  self:show('checking')
  self.verified_queries, self.verified_criteria = r.metrics.queries, self.criteria
  self.cancel_check = verify.run(self.config, ex.project, self.checked.files, function(result, guard)
    if self.finished then return end
    self.cancel_check = nil
    self.guard = guard
    report.verified(r, result)
    if result.status == 'stale' then return self:finish('stale') end
    if result.status == 'failed' then
      r.metrics.regressions = (r.metrics.regressions or 0) + (result.regressions or 0)
      if not result.preexisting and result.required_failed then
        return self:correct('verification', result.diagnostics or {})
      end
    end
    if result.required_failed then return self:finish(result.status) end
    if final then return self:present() end
    if not self.session.caps.review then
      r.reviews.self = 'unavailable'
      report.gap(r, 'model review unavailable')
      if self.config.review.independent == 'required' then return self:finish('review') end
      return self:present()
    end
    local concerns = {}
    if r.recurrences > 0 then concerns.repeated_rejection = true end
    if #self.checked.diagnostics > 0 then concerns.diagnostics = self.checked.diagnostics end
    self:ask('self_review', next(concerns) and { diagnostics = concerns } or nil)
  end, ex.refs, self.criteria)
end

function Job:independent()
  local policy = self.config.review.independent
  if not policy or (policy == 'auto' and self.report.risk == 'low') then return self:present() end
  self.actor = self.session:reviewer()
  if not self.actor then
    self.actor = self.session
    return self:no_reviewer()
  end
  self.review_lookup = false
  self:ask('independent_review')
end

function Job:no_reviewer()
  self.report.reviews.independent = 'unavailable'
  report.gap(self.report, 'fresh review unavailable')
  if self.config.review.independent == 'required' then return self:finish('review') end
  self:present()
end

function Job:correct(reason, items)
  local r, m = self.report, self.report.metrics
  if not self.session.caps.review or m.corrections >= self.config.review.max_corrections then
    return self:finish(reason)
  end
  local fingerprint = self.checked and self.checked.fingerprint or vim.fn.sha256(vim.json.encode(self.proposal))
  local diagnostics = {}
  for _, d in ipairs(items) do
    diagnostics[#diagnostics + 1] = table.concat({ d.path or '', d.line or 0, d.message or d.cause or reason }, '\0')
  end
  table.sort(diagnostics)
  local signature = vim.fn.sha256(reason .. '\0' .. table.concat(diagnostics, '\n'))
  if self.failed[fingerprint] or self.failed[signature] then return self:finish('cycle') end
  self.failed[fingerprint], self.failed[signature] = true, true
  m.corrections = m.corrections + 1
  for _, finding in ipairs(r.findings) do finding.superseded = true end
  self:close_reviewer()
  r.reviews = { self = 'skipped', independent = 'skipped' }
  r.assumptions, r.questions, r.diagnostics = {}, {}, nil
  self:ask('correct', { diagnostics = { reason = reason, issues = items, proposal = self.proposal } })
end

function Job:present()
  local r = self.report
  if self.config.verification and (self.verified_queries ~= r.metrics.queries
      or self.verified_criteria ~= self.criteria) then
    return self:verify(true)
  end
  if self.guard and r.reviews.self == 'reviewed' then
    local guard, project = self.guard, self.ex.project
    self.guard = nil
    return project:run(function()
      local view = require('llmfe.verify_snapshot')
      return view.current(project, guard)
    end, function(current)
      if current then return self:present() end
      r.verification.status = 'stale'
      for _, req in ipairs(r.requirements) do req.checks = {} end
      return self:finish('stale')
    end)
  end
  for _, d in ipairs(self.checked.diagnostics) do
    if d.source == 'references' then report.gap(r, 'consumer compatibility') end
  end
  if #self.criteria == 0 then report.gap(r, 'criteria unavailable') end
  if r.verification.status == 'passed' then
    for _, req in ipairs(r.requirements) do
      if #req.checks == 0 or #req.locations == 0 then report.gap(r, 'unmapped behavior') end
    end
  end
  -- The editor may have moved since reconstruction, including while a
  -- verifier was running. Never attach passing evidence to a different file.
  local current, err = validation.check(self.plan, self.proposal, self.config)
  if not current then return self:finish(err) end
  if not current.stale and current.fingerprint ~= self.checked.fingerprint then return self:finish('stale') end
  self.checked = current
  return self:finish(current.stale and 'stale' or nil)
end

function Job:collect()
  local job, config, plan, session = self, self.config, self.plan, self.session
  local start = report.now()
  local ex = exploration.new(config, plan, session, job.report)
  job.ex = ex
  job:show('searching')
  job.cancel_collect = collect(config, job.origin, plan, function(parts, err, project)
    if job.finished then return end
    if err then return job:finish(err) end
    local resume = ex:begin(project, parts)
    local m = job.report.metrics
    m.retrieval_ms = m.retrieval_ms + report.now() - start
    if resume then
      job.replaying = true
      return job:query(resume, 'generate')
    end
    job:ask('generate')
  end)
end

function Job:refresh()
  local r = self.report
  local m = r.metrics
  if (m.refreshes or 0) >= 2 then return self:finish('context') end
  m.refreshes = (m.refreshes or 0) + 1
  self:close_reviewer()
  self.cancel_collect()
  self.proposal, self.checked, self.guard, self.continuing = nil, nil, nil, false
  r.reviews, r.verification = { self = 'skipped', independent = 'skipped' }, { status = 'skipped', checks = {} }
  r.assumptions, r.questions, r.findings, r.coverage.gaps = {}, {}, {}, {}
  self:collect()
end

function M.start(config, session, origin, plan, revision, progress, cb, approve)
  local job = setmetatable({
    config = config, session = session, actor = session, plan = plan, revision = revision, origin = origin,
    progress = progress, callback = cb, approve = approve, started = report.now(), failed = {},
    report = report.new(plan.request_id), expansions = 0,
  }, Job)
  job:timer(config.timeout)
  job:collect()
  return function() job:stop() end
end

return M
