local api = vim.api
local Activity = require('llmfe.activity')
local scope = require('llmfe.scope')
local range = require('llmfe.range')
local targets = require('llmfe.targets')
local patch = require('llmfe.patch')
local investigation = require('llmfe.investigation')
local model = require('llmfe.model')
local Editor = require('llmfe.review')
Editor.__index = Editor

local function confirm_filter(label, default)
  local ok, answer = pcall(vim.fn.input, { prompt = label, default = default or '', cancelreturn = '' })
  if ok and answer:find('%S') then return vim.trim(answer) end
end

local function compact_error(err)
  if type(err) == 'string' and err:match('^[%w_.-]+$') and #err <= 48 then return err end
  return 'provider'
end

function Editor.new(workspace)
  local edit = setmetatable({
    workspace = workspace,
    phase = 'idle',
    serial = 0,
    ns = api.nvim_create_namespace(''),
    view = require('llmfe.view').new(),
    sessions = {},
    reports = workspace.reports,
  }, Editor)
  edit:bind(workspace.config)
  return edit
end

function Editor:bind(config)
  if self.config == config then return end
  local session = self.sessions[config]
  if not session then
    session = require('llmfe.session').new(config, self.workspace.groups[config])
    self.sessions[config], self.workspace.sessions[session] = session, true
  end
  self.config, self.session, self.effective = config, session, nil
end

function Editor:reset(discard)
  self.phase = 'idle'
  self.serial = self.serial + 1
  if self.cancel_io then
    self.cancel_io()
    self.cancel_io = nil
  end
  if self.activity then self.activity:finish('cancelled') end
  self.view:clear()
  local native = self.plan and self.plan.native
  if native then
    require('llmfe.native.questions').cancel(self)
    if discard or self.workspace.closed then require('llmfe.native').release(native) end
  else
    if not discard and not self.reopened then self:settle() end
    self:cleanup_new()
  end
  targets.release(self.plan)
  if not discard then require('llmfe.changes').archive(self) end
  self.reopened, self.final_id = nil, nil
  range.clear(self.ns)
  self.origin, self.plan, self.hunks, self.index, self.decisions = nil, nil, nil, nil, nil
  self.applied, self.confirm, self.issue, self.stale = 0, nil, nil, nil
  self.retry, self.instruction, self.refs, self.effective = nil, nil, nil, nil
  self.inspection, self.approval, self.rollback = nil, nil, nil
  self.locator, self.outcome, self.order = nil, nil, nil
  self.session:release_idle()
  self.workspace:refresh()
end

function Editor:flash(message, hl, duration)
  local token = self.serial
  local pos = api.nvim_win_get_cursor(0)
  self.view:status(api.nvim_get_current_buf(), pos[1] - 1, message, hl)
  vim.defer_fn(function()
    if self.serial == token then self.view:clear() end
  end, duration or 1400)
end

function Editor:finish()
  local native = self.plan.native
  if native then require('llmfe.native.checks').final(self) end
  local disk = native and self.phase == 'review' and self.workspace.front == self
    and vim.iter(native.operations):any(function(entry) return not entry.decision and not entry.waiting end)
  local summary = {
    { '✓ ' .. self.applied, 'Added' },
    { '   ✗ ' .. (#self.decisions - self.applied), 'Removed' },
    { '   :llfme changes', 'Comment' },
  }
  local root, order = self.plan.root, self.order
  self:reset()
  if disk then
    return require('llmfe.inspector').open(self.workspace, 'changes', nil, { pending_disk = order })
  end
  local issue = self.workspace.failure
  if issue and issue.root == root then
    return self:flash('! ' .. issue.reason .. '  :llfme report', 'DiagnosticWarn', 3000)
  end
  self:flash(summary, nil, 3000)
end

function Editor:failed_request()
  if self.activity then return end
  local h = self.hunks and self.hunks[self.index]
  return self.retry or h and h.evidence[h.variant].retry
end

function Editor:output()
  local source = self.activity or self:failed_request()
  return source and source.log
end

-- Keep off-screen outcomes discoverable after releasing the job and targets.
function Editor:result(err, log)
  local origin, instruction, order = self.origin, self.instruction, self.order
  local selection = self.effective or self.config
  local report = err and log and (self.inspection or { error = err })
  -- Archiving pending disk operations releases the original selection text.
  if report and origin then origin = vim.tbl_extend('force', {}, origin) end
  local live = origin and range.position(origin.span)
  local buf = origin and origin.buf or api.nvim_get_current_buf()
  local row = live and live.row or origin and origin.row or api.nvim_win_get_cursor(0)[1] - 1
  local panel = self.workspace.panel
  local pinned = panel and panel.owner == self and panel.serial == self.serial and panel.focus == log
  self:reset()
  if err then self.phase, self.issue = 'error', err end
  if err and origin and instruction then
    self.order = order
    self.retry = { origin = origin, instruction = instruction, focus = self.focus, log = log }
    -- Release the run, but keep its exact selection and its open Output
    -- window attached to the failed request until dismissal or resubmission.
    if live then origin.span = range.track(live, self.ns) end
    if log and pinned then panel.serial = self.serial end
  end
  local key = log and vim.fn.keytrans(vim.keycode(self.config.key_hint))
  self.outcome = {
    buf = buf, row = row, root = origin and origin.root, path = origin and origin.path,
    selection = selection,
    label = err and model.problem(self.config.provider, err), key = key, report = report,
  }
  if api.nvim_buf_is_loaded(buf) then
    row = math.min(row, api.nvim_buf_line_count(buf) - 1)
    self.outcome.span = range.track({ buf = buf, row = row, col = 0, end_row = row, end_col = 0 }, self.ns)
    if err and log then
      self.view:failure(buf, row, self.outcome.label, key)
    else
      local message = err and ('! ' .. self.outcome.label .. '   ' .. self.config.key_hint .. ' ↻') or '∅ 0'
      self.view:status(buf, row, message, err and 'DiagnosticWarn' or 'DiagnosticInfo')
    end
  end
  self.workspace:refresh()
end

function Editor:error(err)
  err = compact_error(err)
  -- Native requests can fail while resolving references, before a run exists.
  local log = self.activity and require('llmfe.native').enabled(self.config) and self.activity.log
  if self.activity then
    if not log and self.config.model then self.activity.log:event('! ', model.explain(self.config.provider, err)) end
    self.activity:finish('! ' .. err)
  end
  if not self.hunks then return self:result(err, log) end
  if self:background() then return self:pending(err) end
  return self:display(err)
end

function Editor:pending(issue)
  if self.reopened and self.phase == 'switching' and issue then
    self:reset()
    return self:flash('! ' .. issue .. '   :llfme history', 'DiagnosticWarn', 3000)
  end
  self.phase, self.issue, self.locator = 'paused', issue, nil
  self:anchor_pending()
  self.workspace:refresh()
end

-- The user can visit a previously unopened target while a review is waiting.
function Editor:anchor_pending()
  local h = self.hunks and self.hunks[self.index]
  if h and not self.plan.native and not h.span and not self.issue then
    local _, reason = targets.bind(self.plan, self.hunks, h, true)
    self.issue = reason
  end
end

function Editor:receive(request_plan, revision, response, refs, checked, inspection)
  local proposals, err
  if checked then proposals = checked.hunks
  else proposals, err = patch.build(request_plan.targets, response) end
  if not proposals then return self:error(err) end
  local evidence = { refs = refs, references = request_plan.references, report = inspection }
  if revision then
    if not proposals[1] then return self:error('empty') end
    local h = self.hunks[self.index]
    local span, stale, live = targets.current(self.plan, h)
    if not span or not vim.deep_equal(live, revision.lines) then return self:error('stale') end
    if stale and h.decision == 'accepted' then return self:error('stale') end
    if stale then
      targets.refresh(h, span, live)
      h.evidence = {}
    end
    local updated = proposals[1].variants[1]
    h.variants[#h.variants + 1] = updated
    h.variant = #h.variants
    evidence.refinement = request_plan.instruction
    h.evidence[h.variant] = evidence
  elseif #proposals == 0 then
    return self:result()
  else
    self.plan.validation = checked
    self.hunks, self.index = proposals, 1
    for _, h in ipairs(proposals) do
      h.evidence = { evidence }
    end
  end
  if self:background() then return self:pending() end
  self:display()
end

function Editor:collect(origin, plan, revision)
  local serial = self.serial
  self.workspace.sequence = self.workspace.sequence + 1
  plan.request_id = self.workspace.sequence
  self.request_id = plan.request_id
  local function progress(stage, refs, inspection, query)
    if self.serial ~= serial then return end
    self.inspection = inspection
    self:report(plan.root, refs)
    self.activity:stage(stage, query)
  end
  self.cancel_io = investigation.start(
    self.config,
    self.session,
    origin,
    plan,
    revision,
    progress,
    function(err, response, refs, checked, inspection)
      if self.serial ~= serial then return end
      self.cancel_io = nil
      self:report(plan.root, refs)
      self.workspace.inspections[plan.root] = inspection
      -- One stale location can offer a disabled preview for refinement.
      -- A batch aborted before checks has no independently approved sibling.
      if err and not (not revision and err == 'stale' and checked and checked.stale and #checked.hunks == 1) then
        return self:error(err)
      end
      self.activity:finish(err or (checked and #checked.hunks == 0 and '∅' or 'preview'))
      self:receive(plan, revision, response, refs, checked, inspection)
    end,
    function(items, resume, snapshots)
      if self.serial ~= serial then return end
      self.approval = { items = items, index = 1, resume = resume, snapshots = snapshots }
      if self:background() then return self:pending('scope') end
      self:show_approval()
    end,
    self.activity
  )
end

-- Request permission one source range at a time, before generating edits.
function Editor:show_approval()
  local preview = require('llmfe.scope_preview')
  local pending = self.approval
  local source = pending.snapshots[pending.index]
  self.phase = 'switching'
  self.view:clear()
  local opts, err = preview.preview(self.plan, source)
  if pending ~= self.approval then return end
  if not opts then return pending.resume(false, err) end
  self.phase, self.locator, self.issue = 'review', nil, nil
  local function decide(yes)
    if self.phase ~= 'review' or pending ~= self.approval or self.view.opts ~= opts then return end
    local cursor = api.nvim_win_get_cursor(0)
    if not self.view:contains(api.nvim_get_current_win(), api.nvim_get_current_buf(), cursor[1] - 1, cursor[2]) then
      return self:pause()
    end
    if yes then
      local _, problem = preview.check(self.plan, source)
      if problem then return pending.resume(false, problem) end
      if pending.index < #pending.items then
        pending.index = pending.index + 1
        return self:show_approval()
      end
    end
    self.approval = nil
    self.activity.anchor = range.track({
      buf = opts.buf, row = opts.row, col = 0, end_row = opts.row, end_col = 0,
    }, self.ns)
    self.activity.message = nil
    self:wait_at_cursor()
    pending.resume(yes)
  end
  opts.index, opts.total, opts.key = pending.index, #pending.items, self.config.key_hint
  opts.actions = {
    accept = function() decide(true) end, reject = function() decide(false) end,
    pause = function() self:pause() end,
    history = function() self.workspace:inspect('history') end,
  }
  self.view:show(opts)
  self.workspace:refresh()
end

function Editor:finalize_review(result)
  return require('llmfe.outcome').finish(self, result)
end

function Editor:prepare(plan)
  local native = require('llmfe.native')
  if native.enabled(self.config) then return native.start(self, plan, self.origin) end
  self.plan = plan
  local project = require('llmfe.project').new(plan)
  self.cancel_io = function() project:stop() end
  project:run(function()
    return targets.snapshot(self.origin, plan, project)
  end, function(ok, err)
    self.cancel_io = nil
    if not ok then return self:error(err) end
    self:collect(self.origin, plan)
  end)
end

function Editor:confirm_scope(plan)
  self.confirm = nil
  local count = #plan.targets
  local label = ('%d %s  ↵  '):format(count, count == 1 and 'file' or 'files')
  local answer = confirm_filter(label, plan.confirm)
  if not answer then return self:reset() end
  self:wait_at_cursor()
  if answer ~= plan.confirm then
    if not answer:match('^[@+]') then return self:error('scope') end
    return self:resolve(answer .. ' ' .. plan.instruction)
  end
  self:prepare(plan)
end

function Editor:resolve(instruction)
  local serial = self.serial
  self.cancel_io = scope.resolve(self.config, self.origin, instruction, function(err, plan)
    if self.serial ~= serial then return end
    self.cancel_io = nil
    if err then return self:error(err) end
    if plan.confirm and not require('llmfe.native').enabled(self.config) then
      if self:background() then
        self.confirm = plan
        return self:pending()
      end
      return self:confirm_scope(plan)
    end
    self:prepare(plan)
  end)
end

local function restore_failure(edit)
  edit.origin, edit.phase = nil, 'error'
  edit.workspace:refresh()
end

function Editor:instruct(instruction, submit, default)
  local input = require('llmfe.input')
  if not self.hunks then self:bind(self.workspace.config) end
  if not self.config.provider then default, instruction = instruction or default, nil end
  local prompts, root = self.workspace.prompts, self.origin.root
  prompts[root] = prompts[root] or require('llmfe.prompt_history').open(root, self.workspace.group.primary)
  if instruction then
    input.remember(prompts[root], instruction)
    return submit(self, instruction)
  end
  -- Hold this request in its own phase so the source review survives
  -- WinLeave and InsertEnter when the prompt opens.
  local serial, buf = self.serial, api.nvim_get_current_buf()
  self.phase = 'prompt'
  local opts = {
    default = default, history = prompts[root],
    selection = function() return self.config end,
    choose = not self.hunks and function() self.workspace:choose_model() end or nil,
  }
  local function detach()
    self.workspace:remove_draft(self)
    self.draft, self.cancel_io = nil, nil
  end
  local draft = input.open(opts, function(answer)
    if self.serial ~= serial then return end
    detach()
    local here = self.phase == 'prompt' and api.nvim_get_current_buf() == buf
    if here and answer and answer:find('%S') then return submit(self, answer) end
    if self.retry then return restore_failure(self) end
    if not self.hunks then return self:reset() end
    if not here then return self:pending(self.issue) end
    self.phase = 'review'
    self:focus_changed()
  end)
  self.draft = draft
  self.workspace.drafts[#self.workspace.drafts + 1] = self
  self.cancel_io = function()
    detach()
    draft.cancel()
  end
  if not self.config.provider then self.workspace:choose_model() end
end

-- A retry is only a draft. Keep the outcome until the user sends it, and
-- never silently widen a stale Visual selection to the whole file.
local function retry_span(origin, config)
  if api.nvim_buf_get_name(0) ~= origin.path or scope.root(origin.buf, config) ~= origin.root then return end
  local span = range.position(origin.span)
  if not span then return end
  local count = api.nvim_buf_line_count(origin.buf)
  -- Deleting the last line can push an extmark past the last readable byte.
  -- A cursor can follow the new last line. Selected text has to match.
  if not origin.selected then
    span.row = math.min(span.row, count - 1)
    span.end_row, span.col, span.end_col = span.row + 1, 0, 0
  elseif span.row >= count or span.end_row > count - (span.linewise and 0 or 1) then
    return
  elseif api.nvim_buf_get_changedtick(origin.buf) ~= origin.tick
      and table.concat(range.read(span), '\n') ~= origin.text then
    return
  end
  return span
end

function Editor:retry_prompt()
  local retry = self:failed_request()
  if not retry then return end
  if self.hunks then
    self.workspace:jump(self)
    if self.phase == 'review' and self:failed_request() == retry then
      self:instruct(nil, Editor.revise, retry.instruction)
    end
    return
  end
  local origin = retry.origin
  if not self:focus_origin(origin) then
    return api.nvim_echo({ { '! source unavailable', 'DiagnosticWarn' } }, false, {})
  end
  if self.workspace.front ~= self then self.workspace.front:pause() end
  self.workspace.front, self.origin = self, origin
  self:instruct(nil, function(edit, answer)
    local span = retry_span(origin, edit.config)
    if not span then
      restore_failure(edit)
      return api.nvim_echo({ { '! stale selection', 'DiagnosticWarn' } }, false, {})
    end
    edit:reset()
    origin.span = range.track(span, edit.ns)
    origin.win, origin.tick = api.nvim_get_current_win(), api.nvim_buf_get_changedtick(origin.buf)
    origin.row, origin.col = span.row, span.col
    edit.origin = origin
    edit:submit(answer)
  end, retry.instruction)
end

function Editor:revise(instruction)
  if self.plan.native then return require('llmfe.native.review').refine(self, instruction) end
  local h = self.hunks[self.index]
  local span, stale, lines = targets.current(self.plan, h)
  if not span then return self:pending(stale) end
  if stale and h.decision == 'accepted' then return self:display('stale') end
  local target = {
    id = h.target.id,
    relative = h.target.relative,
    text = table.concat(lines, '\n'),
    span = range.track(vim.deepcopy(span), self.ns),
    linewise = span.linewise,
    revision = true,
    kind = h.target.kind,
    path = h.target.path,
    buf = span.buf,
    bind_absent = h.target.bind_absent,
  }
  if not scope.is_text(target.text) or not scope.is_text(instruction) then return self:display('binary') end
  local evidence = h.evidence[h.variant]
  self.serial = self.serial + 1
  local origin = {
    buf = span.buf,
    path = h.target.path,
    text = target.text,
    span = span,
    col = span.col,
    row = math.min(span.row, api.nvim_buf_line_count(span.buf) - 1),
    root = self.plan.root,
  }
  self.activity = Activity.new(self, origin, instruction)
  self:wait_at_cursor()
  self:collect(origin, {
    instruction = instruction,
    targets = { target },
    root = self.plan.root,
    exclude = self.plan.exclude,
    references = vim.deepcopy(evidence.references or {}),
    hints = evidence.refs,
  }, {
    lines = lines,
    previous = table.concat(h.variants[h.variant], '\n'),
    original = self.plan.instruction,
  })
end

function Editor:invoke(instruction, explicit)
  if self.phase == 'generating' or self.phase == 'switching' then return end
  if self.approval then return self:show_approval() end
  if self.phase == 'paused' then
    if self.confirm then return self:confirm_scope(self.confirm) end
    return self:display(self.issue)
  end
  if self.phase == 'review' then
    if self.run or not instruction and self:failed_request() then
      return require('llmfe.inspector').open(self.workspace, 'history', self)
    end
    if self.stale and not self.plan.native and self.hunks[self.index].decision == 'accepted' then return self:display('stale') end
    return self:instruct(instruction, Editor.revise)
  end
  local retry = self.retry
  self:reset()
  local origin, err = range.capture(explicit, self.ns)
  if not origin then return self:error(err) end
  origin.root, err = scope.root(origin.buf, self.config)
  if not origin.root then return self:error(err) end
  self.origin = origin
  local editing = vim.fn.mode()
  local previous = retry and retry.origin
  local matching = previous
    and previous.root == origin.root
    and previous.buf == origin.buf
    and previous.path == origin.path
  -- A Visual retry can start at either the failure marker or the cursor
  -- where the selection ended. Its buffer revision must still match.
  if
    matching
    and not instruction
    and not explicit
    and editing == 'n'
    and previous.tick == origin.tick
    and (previous.span.row == origin.row
      or vim.deep_equal(retry.focus, { origin.win, origin.buf, origin.row, origin.col }))
  then
    origin.span = range.track(vim.deepcopy(previous.span))
    origin.text, origin.selected = previous.text, previous.selected
  end
  local same = matching
    and previous.selected == origin.selected
    and previous.text == origin.text
    and previous.span.row == origin.span.row
    and previous.span.col == origin.span.col
  if editing == 'v' or editing == 'V' then vim.cmd('normal! ' .. vim.keycode('<Esc>')) end
  self:instruct(instruction, Editor.submit, same and retry.instruction or '')
end

function Editor:submit(instruction)
  if not instruction or not instruction:find('%S') then return self:reset() end
  if not scope.is_text(instruction) then return self:error('binary') end
  self.instruction, self.decisions = instruction, {}
  self.activity = Activity.new(self, self.origin, instruction)
  self:wait_at_cursor()
  self:resolve(instruction)
end

function Editor:report(root, refs)
  self.refs = refs
  self.reports[root] = refs
end

-- Resolve the status against the live anchor after unrelated changes.
function Editor:location()
  local h = self.hunks and self.hunks[self.index]
  local origin = self.origin or self.outcome
  local span = h and h.span or origin and origin.span
  local live = span and range.position(span)
  if live then
    local limit = api.nvim_buf_line_count(live.buf) - 1
    local row = math.min(limit, live.row)
    local last = math.min(limit, live.end_row - (live.linewise and 1 or 0))
    return live.buf, row, math.max(row, last), live
  end
  if origin then return origin.buf, origin.row, origin.row end
  if self.focus then return self.focus[2], self.focus[3], self.focus[3] end
end

return Editor
