-- A request owns one private tree and one editing conversation. Every
-- revision is inspected by a new read-only agent and by local checks.
local api = vim.api
local scope = require('llmfe.scope')
local range = require('llmfe.range')
local buffers = require('llmfe.native.buffers')
local disk = require('llmfe.native.disk')
local checks = require('llmfe.native.checks')
local evidence = require('llmfe.native.evidence')
local prompts = require('llmfe.native.prompts')
local questions = require('llmfe.native.questions')
local isolate = require('llmfe.native_isolate')
local report = require('llmfe.report')
local model = require('llmfe.model')
local M, Run = {}, {}
Run.__index = Run

function M.release(state)
  if not state then return end
  checks.release(state)
  disk.release(state)
end

function M.enabled(config)
  local name = config.provider
  return config.discovery and (name == 'codex' or name == 'opencode')
end

function Run:log(prefix, value)
  if self.cancelled then return end
  self.activity.log:event(prefix, value)
  require('llmfe.inspector').refresh(self.edit.workspace, self.activity.log)
end

function Run:show(actor, action, detail) self.activity:native(actor, { action = action, detail = detail }) end

local function stop(object, field)
  local fn = object[field]
  object[field] = nil
  if fn then pcall(fn) end
end

function Run:detach(cancelled)
  if self.cancelled then return end
  self.cancelled = true
  local edit = self.edit
  questions.cancel(self)
  for _, field in ipairs({
    'stop_turn',
    'stop_watch',
    'stop_scan',
    'stop_patch',
    'stop_syntax',
    'stop_verify',
  }) do
    stop(self, field)
  end
  if self.reviewer then self.reviewer:close() end
  if self.agent then self.agent:close() end
  if self.ws then
    if cancelled then
      disk.update(self, {})
      self.ws:close()
    else
      disk.finish(self)
    end
  else
    stop(self, 'stop_open')
  end
  self.sessions[self] = nil
  self.progress:clear()
  edit.cancel_io, edit.run = nil, nil
  if cancelled then
    self.report.stage, self.report.status = 'cancelled', 'unverified'
    if self.report.reviews.independent == 'running' then self.report.reviews.independent = 'incomplete' end
    self.activity:finish('cancelled')
  end
end

local function failure_code(err)
  if type(err) == 'string' and err:match('^[%w_.-]+$') then return err end
  if type(err) == 'string' and err:match('^Bubblewrap') then return 'Bubblewrap' end
  return 'native'
end

function Run:finish(err)
  if self.cancelled then return end
  local edit, r = self.edit, self.report
  local foreground = edit.phase == 'review' or edit.phase == 'generating' and not edit:background()
  -- A failed scan, repeated revision or incomplete review must not mask
  -- the error that ended the editing turn.
  local cause = self.edit_error or err
  local reason = cause and failure_code(cause)
  if err then self:log('! ', model.explain(self.provider, tostring(err))) end
  if not reason and r.reviews.independent ~= 'reviewed' then reason = 'review' end
  if self.problems and #self.problems > 0 then reason = reason or 'buffer' end
  if not reason and r.verification.required_failed then reason = 'verification' end
  r.stage, r.error = 'finished', reason
  local native = edit.plan.native
  local operations = #native.operations
  r.status = reason and (edit.hunks or operations > 0) and 'partial' or report.status(r, reason)
  native.hunks = edit.hunks
  edit.workspace.inspections[edit.plan.root] = r
  edit:report(edit.plan.root, self.refs)
  self:detach(false)
  self.activity:finish(
    reason and '! ' .. reason or edit.hunks and 'review' or operations > 0 and 'disk' or '∅'
  )
  edit.issue = reason
  if not edit.hunks then
    if operations > 0 then
      local workspace, order = edit.workspace, edit.order
      if reason then
        edit:result(reason, self.activity.log)
      else
        edit:reset()
      end
      if foreground then
        require('llmfe.inspector').open(workspace, 'changes', nil, { pending_disk = order })
      end
      return
    end
    return edit:result(reason, self.activity.log)
  end
  if reason and self.refined and not next(self.seen) then
    -- The previous version still owns its original evidence and decision.
    -- Let the user inspect and retry the refinement that produced no edit.
    self.refined.retry = { instruction = self.refinement, log = self.activity.log, report = r }
  end
  if not reason and #edit.decisions == #edit.hunks then return edit:finish() end
  if not foreground or edit.workspace.panel or edit.workspace.picker or edit.workspace.front ~= edit then
    return edit:pending(reason)
  end
  edit:display(reason)
end

function Run:adapter(readonly)
  local options = vim.tbl_extend('force', self.edit.config, {
    root = self.edit.plan.root,
    readonly = readonly,
    wrap = function(argv) return self.ws:wrap(vim.list_extend({ self.executable }, argv, 2), readonly) end,
  })
  return require('llmfe.providers.native_' .. self.provider).new(options)
end

function Run:event(event, reviewer)
  if self.cancelled then return false end
  local actor = reviewer and 'reviewer' or event.actor or self.provider
  if event.kind == 'model' then
    local selected = vim.tbl_extend('force', { provider = self.provider }, event)
    if not reviewer then
      self.edit.effective = selected
      self.report.model = model.label(selected, true)
    end
    local actual = model.label(selected, true)
    if actual ~= model.label(self.edit.config, true) then self:log('› ' .. actor .. '  ', actual) end
  elseif event.kind == 'checkpoint' then
    if not reviewer then self:scan() end
  elseif event.kind == 'warning' then
    self:log('! ' .. actor .. '  ', event.detail)
  elseif event.kind == 'permission' or event.kind == 'question' then
    self:show(actor, event.kind, event.title)
    questions.ask(self, actor, event)
  elseif event.kind == 'message' or event.kind == 'activity' then
    self.activity:native(actor, event)
    local name = event.path
    if name and not scope.excluded(name, self.edit.plan.exclude) and not self.paths[name] then
      self.paths[name] = true
      self.refs[#self.refs + 1] = { path = name, line = 1, last = 1, relation = event.action }
      self.edit:report(self.edit.plan.root, self.refs)
    end
  end
  return true
end

function Run:turn(prompt, reviewer, done)
  if self.cancelled then return end
  local started, metrics = report.now(), self.report.metrics
  local request = { prompt = self.prefix .. prompt }
  if metrics.rounds == 0 then metrics.prompt_bytes = #request.prompt end
  local adapter = reviewer and self.reviewer or self.agent
  if not reviewer then request.session_id = self.session_id end
  metrics.rounds = metrics.rounds + 1
  local turn = {}
  self.turn = turn
  local function notify(event)
    if self.turn ~= turn then return false end
    return self:event(event, reviewer)
  end
  local function complete(err, result)
    if self.cancelled or self.turn ~= turn then return end
    self.turn, self.stop_turn = nil, nil
    questions.cancel(self)
    metrics.model_ms = metrics.model_ms + report.now() - started
    result = result or {}
    local text = result.text or ''
    local log = self.activity.log
    local deltas = log.deltas and table.concat(log.deltas) or ''
    if text ~= '' and not vim.endswith(deltas, text) then
      log:event('  ', text)
    else
      log:event()
    end
    if not reviewer and not err and result.session_id then
      self.session_id = result.session_id
      self.edit.plan.native.session_id = result.session_id
      if self.primary and not self.record:set_id(result.session_id, self.policy) then
        self.edit.session.warning = 'state'
      end
    end
    done(err, text)
  end
  local ok, cancel = pcall(adapter.run, adapter, request, notify, vim.schedule_wrap(complete))
  if not ok then return complete(tostring(cancel)) end
  self.stop_turn = cancel
end

function Run:review(changes)
  local r = self.report
  if self.edit_error and #changes == 0 then
    r.reviews.independent = 'skipped'
    return self:finish()
  end
  self.fingerprint = checks.fingerprint(changes)
  if self.revisions[self.fingerprint] then
    if self.edit_error then return self:finish() end
    return self:finish('cycle')
  end
  self.revisions[self.fingerprint] = true
  r.stage, r.reviews.independent, r.verification = 'reviewing', 'running', { status = 'skipped', checks = {} }
  r.findings, r.coverage.gaps = {}, {}
  local local_defects, review_defects, review_error
  local function reconcile()
    if self.cancelled or not local_defects or not review_defects then return end
    local defects = vim.list_extend(local_defects, review_defects)
    if #defects == 0 or self.edit_error or review_error then
      return checks.confirmed(self, function() self:finish(review_error) end)
    end
    r.metrics.corrections = r.metrics.corrections + 1
    r.stage = 'correcting'
    self:edit_turn(prompts.correction(defects))
  end
  local function reviewed(err, text)
    if self.cancelled then return end
    if self.reviewer then self.reviewer:close() end
    self.reviewer = nil
    local ok, defects, complete = pcall(evidence.read, self, text)
    review_defects = ok and complete and defects or {}
    if err or not ok or not complete then
      review_error = err
      r.reviews.independent = 'incomplete'
      report.gap(r, 'independent review')
      if not err then self:log('! ', 'incomplete review') end
    else
      r.reviews.independent = 'reviewed'
    end
    if not local_defects then self:show('llmfe', 'checking', 'local') end
    reconcile()
  end
  self:show('llmfe', 'building', 'review diff')
  self.stop_patch = self.ws:review_patch(function(err, path)
    if self.cancelled then return end
    self.stop_patch = nil
    if err then return reviewed(err) end
    self.reviewer = self:adapter(true)
    self:show('reviewer', 'checking', self.location.path)
    self:turn(prompts.review(self.task, path), true, reviewed)
  end)
  checks.start(self, changes, function(defects)
    local_defects = defects
    reconcile()
  end)
end

function Run:mirrored(changes)
  local edit = self.edit
  -- Buffer edits can themselves move the cursor. Decide whether the
  -- user stayed on the request before applying the agent's revision.
  local foreground = edit.phase == 'generating'
    and edit.workspace.front == edit
    and not edit.workspace.panel
    and not edit.workspace.picker
    and not edit:background()
  local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  local operations, errors = buffers.sync(edit, self, changes)
  if self.cancelled then return end
  -- A whole-line replacement moves an end-of-line point mark below the
  -- new text. Re-anchor both the activity and its g mapping immediately.
  self.activity:draw()
  self.problems = errors
  for _, reason in ipairs(errors) do
    self:log('! ', reason)
  end
  disk.update(self, operations)
  if edit.hunks then
    if not self.report.metrics.first_edit_ms then
      self.report.metrics.first_edit_ms = report.now() - self.started
    end
    require('llmfe.native.review').track(edit)
    if
      foreground
      and edit.phase == 'generating'
      and edit.workspace.front == edit
      and not edit.workspace.panel
      and win == api.nvim_get_current_win()
      and buf == api.nvim_get_current_buf()
    then
      edit:display()
    elseif edit.phase == 'review' and edit.workspace.front == edit then
      local h = edit.hunks[edit.index]
      local opts = edit.view.opts
      if
        not edit.view:current()
        or opts.total ~= #edit.hunks
        or opts.index ~= edit.index
        or opts.new ~= h.variants[h.variant]
      then
        edit:display()
      end
    end
  elseif edit.phase == 'review' or edit.phase == 'paused' then
    edit.view:clear()
    edit.phase = 'generating'
  end
  edit.workspace:refresh()
end

-- Coalesce overlapping tool notifications. A scan that started before
-- turn completion can never substitute for the final reconciliation.
function Run:scan(final)
  if self.cancelled then return end
  if self.scanning then
    self.rescan, self.final = true, final or self.final
    return
  end
  self.scanning = true
  self.stop_scan = self.ws:scan(function(err, changes)
    if self.cancelled then return end
    self.scanning, self.stop_scan = nil, nil
    if not err then
      local ok, reason = pcall(self.mirrored, self, changes)
      if not ok then err = tostring(reason) end
    end
    if self.cancelled then return end
    if self.rescan then
      local last = self.final
      self.rescan, self.final = nil, nil
      return self:scan(last)
    end
    if err then
      if final then return self:finish(err) end
      return self:log('! ', err)
    end
    if final then self:review(changes) end
  end)
end

function Run:edit_turn(prompt)
  self.stop_watch = self.ws:watch(function() self:scan() end)
  self:show(self.provider, 'request', self.location.path)
  self:turn(prompt, false, function(err)
    stop(self, 'stop_watch')
    self.edit_error = err
    if err then self:log('! ' .. self.provider .. '  ', model.explain(self.provider, tostring(err))) end
    self:scan(true)
  end)
end

function Run:open(names)
  local plan = self.edit.plan
  self.report.stage = 'starting'
  -- Check before copying the project, then keep the same installation
  -- for the whole request even if a package manager updates its symlink.
  local files, problem = isolate.runtime(self.provider, self.provider)
  if not files then return self:finish(problem) end
  self.executable = files[1]
  self.activity:native('llmfe', { action = 'starting', detail = 'workspace', progress = 'copy' })
  self.stop_open = require('llmfe.native_workspace').open({
    root = plan.root,
    exclude = plan.exclude,
    readonly_paths = self.references,
    provider = self.provider,
    targets = names,
    unnamed = self.unnamed,
    progress = function(action, detail)
      if self.cancelled or self.ws then return end
      self.report.stage = action
      local progress = action == 'indexing' or action == 'checking'
      self.activity:native('llmfe', { action = action, detail = detail, progress = progress and 'setup' or 'copy' })
    end,
  }, function(err, ws)
    if self.cancelled then return end
    self.stop_open = nil
    if err then return self:finish(err) end
    self.ws = ws
    for _, name in ipairs(names) do
      if name ~= self.create and not ws.stamps[name] then return self:finish('excluded') end
    end
    self.agent = self:adapter(false)
    self.report.metrics.preparation_ms = report.now() - self.started
    self.report.stage = 'editing'
    self:edit_turn(prompts.edit(self.task))
  end)
end

function M.start(edit, plan, origin, focus)
  local workspace = edit.workspace
  workspace.sequence = workspace.sequence + 1
  local id = workspace.sequence
  local run = setmetatable({
    edit = edit,
    provider = edit.config.provider,
    activity = edit.activity,
    started = report.now(),
    report = report.new(id),
    instruction = plan.instruction,
    revisions = {},
    refs = {},
    paths = {},
    focus = focus,
  }, Run)
  local names, err = prompts.focus(run, origin, plan, focus)
  if not names then return edit:error(err) end
  if focus then
    run.refinement = plan.refinement
    run.instruction = edit.plan.instruction .. '\nRefine this change. ' .. plan.instruction
    run.refined = focus.evidence[focus.variant]
    run.refined.retry = nil
  else
    plan.native = { files = {}, operations = {} }
    plan.targets = {}
    edit.plan = plan
  end
  local state = edit.plan.native
  if focus then checks.invalidate(edit) end
  run.prefix = prompts.prefix(edit.config.memory)
  run.task = prompts.task(run)
  -- This namespace also prevents resuming an isolated JSON conversation.
  run.policy = 'native-v1:' .. vim.fn.sha256(vim.json.encode(plan.exclude))
  run.record = edit.session:project(plan.root)
  workspace.native_sessions = workspace.native_sessions or {}
  run.sessions = workspace.native_sessions
  run.key = plan.root .. '\0' .. run.record:key(run.policy)
  run.report.model = model.label(edit.config, true)
  local primary = run.record:id(run.policy)
  run.session_id = state.session_id or primary
  run.primary = run.session_id == primary
  -- A refinement can belong to a parallel conversation. Resume that
  -- conversation without handing it ownership of the project session.
  for other in pairs(run.sessions) do
    if
      other.key == run.key
      and (run.primary and other.primary or run.session_id and run.session_id == other.session_id)
    then
      run.session_id, run.primary = nil, false
      break
    end
  end
  run.sessions[run] = true
  run.progress, edit.view = edit.view, require('llmfe.view').new()
  run.activity.anchor = origin.span
  edit.run, edit.inspection, edit.request_id, edit.plan.request_id = run, run.report, id, id
  edit.cancel_io = function() run:detach(true) end
  edit.reopened, edit.issue, edit.stale = nil, nil, nil
  buffers.begin(edit, run)
  run:open(names)
end

return M
