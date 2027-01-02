local collect = require('llmfe.context').collect
local exploration = require('llmfe.exploration')
local grounding = require('llmfe.grounding')
local diagnostics = require('llmfe.diagnostics')
local prompt = require('llmfe.prompt')
local protocol = require('llmfe.protocol')
local range = require('llmfe.range')
local report = require('llmfe.report')
local validation = require('llmfe.validation')
local verify = require('llmfe.verify')
local M, Job = {}, {}
Job.__index = Job

function Job:close_reviewer()
  if self.actor ~= self.session then self.actor:stop() end
  self.actor = self.session
end

function Job:stop()
  if self.finished then return end
  self.finished = true
  if self.cancel_check then self.cancel_check() end
  if self.cancel_collect then self.cancel_collect() end
  self:close_reviewer()
  self.session:cancel(self.plan.request_id)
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
      lookup_misses = r.metrics.misses, verified = r.status == 'complete' and 1 or 0,
      regressions = r.metrics.regressions or 0,
    })
    if not ex.record:save() then self.session.warning = 'state' end
  end
  self:stop()
  self.callback(err, self.proposal, ex.refs, self.checked, r)
end

function Job:show(stage, query)
  self.report.stage = stage
  self.progress(stage, self.ex.refs, self.report, query)
end

local function reviewing(stage) return stage == 'independent_review' or stage == 'self_review' end

-- Local checks use complete files. Without discovery reviewers may only
-- see the ranges the user made editable.
local function payload(plan, checked, discovery)
  local out, by_id = {}, {}
  for _, t in ipairs(plan.targets) do by_id[t.id] = t end
  for _, file in ipairs(checked.files) do
    local target = by_id[file.id]
    if discovery or target.kind == 'new' or target.kind == 'file' and not target.revision then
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
  if not r.model and self.config.model then r.model = require('llmfe.model').label(self.config, true) end
  local m = r.metrics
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
  local batch = ex.enabled and { results = ex.results } or nil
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
    phase.files = payload(self.plan, self.checked, ex.enabled)
  end
  if details then
    phase.diagnostics, phase.approved, phase.questions = details.diagnostics, details.approved, details.questions
  end
  self.stage, self.last_actor, self.continuing = stage, actor, false
  self:show(reviewing(stage) and 'reviewing' or stage == 'correct' and 'correcting' or 'generating')
  local req = { id = self.plan.request_id, policy = ex.policy, round = m.rounds, detached = fresh }
  req.lookup = batch and #batch.results > 0 and self.lookup_stage == stage and ex.lookup or nil
  local start, changed, streaming
  if self.activity then
    req.on_activity = function(action, detail)
      if streaming and not self.finished then
        self.activity:native(fresh and 'reviewer' or self.activity.provider, {
          action = action, detail = detail,
        })
      end
    end
    local function output(text, kind)
      if streaming and not self.finished then self.activity:append(text, kind) end
    end
    req.on_output = function(text, kind)
      if vim.in_fast_event() then return vim.schedule(function() output(text, kind) end) end
      output(text, kind)
    end
  end
  actor:request(self.plan.root, req, function(err, output)
    streaming = false
    if self.finished then return end
    if changed then return self:refresh() end
    if start then m.model_ms = m.model_ms + report.now() - start end
    if fresh and err == 'review' then
      self:close_reviewer()
      return self:no_reviewer()
    end
    if err then return self:finish(err) end
    r.capabilities = self.session.caps
    local value, problem = protocol.decode(output, self.plan.targets)
    if self.activity then self.activity:answer(value, output) end
    if not value then return self:finish(problem) end
    if value.queries then return self:query(value.queries, stage, details) end
    self:receive(value)
  end, function(dispatch)
    ex:check(function(err, refresh)
      if self.finished then return end
      changed = refresh
      if err or refresh then return dispatch(err or 'context') end
      local body, usage = prompt.build(req.id, self.plan, context, history, revision,
        self.config.memory, batch, phase)
      for k, v in pairs(body) do req[k] = v end
      m.prompt_bytes = m.prompt_bytes + usage.bytes
      m.retrieved_bytes = m.retrieved_bytes + usage.context
      m.peak_retrieved_bytes = math.max(m.peak_retrieved_bytes or 0, usage.context)
      if self.activity then self.activity:start(stage, self.plan.targets) end
      start, streaming = report.now(), true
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
  self:show(count == 0 and 'searching' or ('reading %d file%s'):format(count, count == 1 and '' or 's'), queries[1])
  self.ex:query(queries, { reader = stage, replaying = self.replaying }, function(err)
    if err then return self:finish(err) end
    self.asked = {}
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

local function checked_status(checked)
  return { syntax = checked.syntax, semantic = checked.semantic, fingerprint = checked.fingerprint,
    stale = checked.stale, diagnostics = checked.diagnostics }
end

function Job:receive(value)
  local r, ex = self.report, self.ex
  local targets = value.required_targets or {}
  if #targets > 0 then r.required_targets = targets end
  if value.status == 'invalid' then return self:finish('invalid') end
  if reviewing(self.stage) and #value.proposal.edits > 0 then return self:finish('schema') end
  if #targets > 0 and (not ex.enabled or self.revision) then return self:finish('scope') end
  for _, assumption in ipairs(value.assumptions or {}) do
    if not self.assumptions[assumption] then
      self.assumptions[assumption] = true
      r.assumptions[#r.assumptions + 1] = assumption
    end
  end
  r.questions = value.questions or {}
  if ex:unresolved() then
    -- A directory listing cannot resolve a requested read. An unambiguous
    -- moved file may be inspected automatically before asking for a revision.
    if self.session.caps.review then
      local reads = {}
      for name, candidates in pairs(ex.missing) do
        local choices = vim.tbl_keys(candidates)
        if #choices == 2 then
          reads[#reads + 1] = { op = 'read', path = choices[1] == name and choices[2] or choices[1] }
        end
      end
      if #reads > 0 then
        local parsed = protocol.decode({ queries = reads })
        if parsed then return self:query(parsed.queries, self.stage) end
      end
    end
    return self:finish('context')
  end
  if #r.questions > 0 and #targets == 0 then
    ex:save()
    local questions = vim.list_extend({}, r.questions)
    table.sort(questions)
    local signature = self.stage .. vim.fn.sha256(vim.json.encode(questions))
    if self.asked[signature] then return self:finish('cycle') end
    self.asked[signature] = true
    self.continuing = true
    return self:ask(self.stage, { questions = r.questions })
  end
  ex:check(function(err, changed)
    if err then return self:finish(err) end
    if changed then return self:refresh() end
    if #targets > 0 then return self:expand(targets) end
    if reviewing(self.stage) then return self:findings(value) end
    self.proposal = value.proposal
    ex.project:run(function()
      return validation.check(self.plan, self.proposal, self.config, ex.project)
    end, function(checked, problem, diagnostics)
      self.checked = checked
      if not checked then
        r.diagnostics = diagnostics
        if vim.tbl_contains({ 'syntax', 'semantic', 'deletion', 'format', 'match', 'ambiguous', 'overlap' },
          problem) then return self:correct(problem, diagnostics) end
        return self:finish(problem)
      end
      r.validation = checked_status(checked)
      if checked.stale then return self:finish('stale') end
      -- Coverage refers to this candidate, including after a correction
      -- or a newly approved range replaces the previous proposal.
      r.coverage.gaps = {}
      self.criteria = report.trace(r, self.plan, value, checked)
      r.risk = report.risk(value, checked, ex.project.evidence)
      r.recurrences = require('llmfe.memory').recurrences(checked.hunks, ex.history)
      if r.recurrences > 0 then r.risk = 'uncertain' end
      r.partial = value.status == 'partial'
      self:findings(value)
    end)
  end)
end

function Job:findings(value)
  local ex, r = self.ex, self.report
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
    -- Reviewers can flag gaps even when the generator already supplied
    -- criteria. Do not replace existing check associations in that case.
    if value.invalid_verification then report.gap(r, 'invalid verification entry ignored') end
    if value.unmapped then report.gap(r, 'unmapped verification target') end
    if reviewing(self.stage) then
      -- New witnesses from a reviewer's own lookups can raise risk even
      -- when the provider continues to describe a small change as low risk.
      if r.risk == 'low' or value.risk == 'high' then
        r.risk = report.risk(value, self.checked, ex.project.evidence)
      end
      if value.status == 'partial' then r.partial = true end
      if #self.criteria == 0 and #(value.verification or {}) > 0 then
        self.criteria = report.trace(r, self.plan, value, self.checked)
      end
      if self.stage == 'self_review' then
        r.reviews.self = 'reviewed'
        return self:independent()
      end
      r.reviews.independent = 'reviewed'
      self:close_reviewer()
      return self:present()
    end
    self:investigate_impact()
  end)
end

function Job:expand(items)
  local ex = self.ex
  if not self.approve then return self:finish('scope') end
  self:close_reviewer()
  ex.project:run(function() return grounding.prepare(ex.project, self.plan, items) end,
    function(pending, problem)
      if not pending then return self:finish(problem) end
      self.report.stage = 'approval'
      self.approve(items, function(yes, reason)
        if self.finished then return end
        if not yes then return self:finish(reason or 'scope') end
        ex.project:run(function()
          if not ex.project:index() or ex.project.policy ~= ex.policy then return nil, 'context' end
          return grounding.approve(ex.project, self.plan, pending)
        end, function(ok, err)
          if not ok then return self:finish(err) end
          self.report.required_targets = {}
          self.failed, self.asked, ex.requested = {}, {}, {}
          ex:add(pending, true)
          self.proposal, self.checked = nil, nil
          self:ask('generate', { approved = items })
        end)
      end, pending)
    end)
end

-- Search direct consumers only for removed or changed declarations.
-- Absence of a consumer is not proof that the change is compatible.
function Job:investigate_impact()
  local r, ex = self.report, self.ex
  if #self.checked.hunks == 0 then
    report.gap(r, 'no changes')
    return self:finish(r.metrics.corrections > 0 and 'blocked' or nil)
  end
  if not self.session.caps.review or not ex.enabled then return self:verify() end
  ex.project:run(function() return diagnostics.consumers(self.checked, ex.project) end, function(queries, positions)
    if not queries then return self:finish(positions) end
    if #queries == 0 then return self:verify() end
    local parsed = protocol.decode({ queries = queries })
    if not parsed then return self:finish('schema') end
    self:show('searching', parsed.queries[1])
    ex:query(parsed.queries, { optional = true, reader = 'impact', positions = positions }, function(err)
      if err and err ~= 'context' then return self:finish(err) end
      if ex.policy ~= ex.project.policy then return self:finish('context') end
      diagnostics.references(self.checked, self.plan)
      if r.risk == 'low' then r.risk = report.risk({}, self.checked, ex.project.evidence) end
      self:verify()
    end)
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

-- Invalid proposals can fail before reconstruction. Canonicalize their edits
-- independently of object key order and the order of disjoint replacements.
local function proposal_fingerprint(proposal)
  local edits = {}
  for i, edit in ipairs(proposal.edits) do
    edits[i] = vim.fn.sha256(table.concat({ edit.target, edit.before, edit.after }, '\0'))
  end
  table.sort(edits)
  return vim.fn.sha256(table.concat(edits))
end

function Job:correct(reason, items)
  local r, m = self.report, self.report.metrics
  if not self.session.caps.review then
    return self:finish(reason)
  end
  -- A change in wording or timestamp alone is not a new correction.
  local fingerprint = self.checked and self.checked.fingerprint or proposal_fingerprint(self.proposal)
  local signature = reason .. ':' .. fingerprint
  if self.failed[signature] then return self:finish('cycle') end
  self.failed[signature] = true
  -- A new candidate can require another independent look at the same source.
  -- The lookup cache remains valid, but the previous review's cycle does not.
  self.asked, self.assumptions, self.ex.requested = {}, {}, {}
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
  if #self.criteria == 0 then report.gap(r, 'criteria unavailable') end
  -- The editor may have moved since reconstruction, including while a
  -- verifier was running. Never attach passing evidence to a different file.
  local project = self.ex.project
  project:run(function()
    return validation.check(self.plan, self.proposal, self.config, project)
  end, function(current, err)
    if not current then return self:finish(err) end
    if not current.stale and current.fingerprint ~= self.checked.fingerprint then return self:finish('stale') end
    self.checked = current
    r.validation = checked_status(current)
    for _, d in ipairs(current.diagnostics) do
      if d.source == 'references' then report.gap(r, 'consumer compatibility') end
    end
    self:finish(current.stale and 'stale' or nil)
  end)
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
  self.failed, self.asked, self.assumptions = {}, {}, {}
  m.refreshes = (m.refreshes or 0) + 1
  self:close_reviewer()
  self.cancel_collect()
  self.proposal, self.checked, self.guard, self.continuing = nil, nil, nil, false
  r.reviews, r.verification = { self = 'skipped', independent = 'skipped' }, { status = 'skipped', checks = {} }
  r.assumptions, r.questions, r.findings, r.coverage.gaps = {}, {}, {}, {}
  self:collect()
end

function M.start(config, session, origin, plan, revision, progress, cb, approve, activity)
  local job = setmetatable({
    config = config, session = session, actor = session, plan = plan, revision = revision, origin = origin,
    progress = progress, callback = cb, approve = approve, activity = activity, started = report.now(), failed = {},
    report = report.new(plan.request_id), asked = {}, assumptions = {},
  }, Job)
  job:collect()
  return function() job:stop() end
end

return M
