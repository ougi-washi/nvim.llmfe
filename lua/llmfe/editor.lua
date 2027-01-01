local api = vim.api
local scope = require('llmfe.scope')
local range = require('llmfe.range')
local targets = require('llmfe.targets')
local patch = require('llmfe.patch')
local investigation = require('llmfe.investigation')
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
  return setmetatable({
    config = workspace.config,
    workspace = workspace,
    phase = 'idle',
    serial = 0,
    ns = api.nvim_create_namespace(''),
    view = require('llmfe.view').new(),
    session = require('llmfe.session').new(workspace.config, workspace.group),
    reports = workspace.reports,
  }, Editor)
end

function Editor:reset(discard)
  self.phase = 'idle'
  self.serial = self.serial + 1
  if self.cancel_io then
    self.cancel_io()
    self.cancel_io = nil
  end
  self.view:clear()
  if not discard then self:settle() end
  self:cleanup_new()
  targets.release(self.plan)
  range.clear(self.ns)
  self.origin, self.plan, self.hunks, self.index, self.decisions = nil, nil, nil, nil, nil
  self.applied, self.confirm, self.issue, self.stale = 0, nil, nil, nil
  self.retry, self.instruction, self.refs = nil, nil, nil
  self.inspection, self.approval, self.rollback = nil, nil, nil
  self.locator, self.outcome, self.order = nil, nil, nil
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
  local summary = ('✓ %d   ✗ %d'):format(self.applied, #self.decisions - self.applied)
  local root = self.plan.root
  self:reset()
  local issue = self.workspace.failure
  if issue and issue.root == root then
    return self:flash('! ' .. issue.reason .. '  :LLMFEReport', 'DiagnosticWarn', 3000)
  end
  self:flash(summary, 'DiagnosticOk', 3000)
end

-- Empty responses and failures can arrive off-screen. Retain just a moving
-- result marker after releasing the investigation and its target snapshots.
function Editor:result(err)
  local origin, instruction = self.origin, self.instruction
  local live = origin and range.position(origin.span)
  local buf = origin and origin.buf or api.nvim_get_current_buf()
  local row = live and live.row or origin and origin.row or api.nvim_win_get_cursor(0)[1] - 1
  self:reset()
  if err then self.phase, self.issue = 'error', err end
  if err and origin and instruction then
    self.retry = { origin = origin, instruction = instruction, focus = self.focus }
  end
  self.outcome = { buf = buf, row = row, root = origin and origin.root, path = origin and origin.path }
  if api.nvim_buf_is_loaded(buf) then
    row = math.min(row, api.nvim_buf_line_count(buf) - 1)
    self.outcome.span = range.track({ buf = buf, row = row, col = 0, end_row = row, end_col = 0 }, self.ns)
    local message = err and ('! ' .. err .. '   ' .. self.config.key_hint .. ' ↻') or '∅ 0'
    self.view:status(buf, row, message, err and 'DiagnosticWarn' or 'DiagnosticInfo')
  end
  self.workspace:refresh()
end

function Editor:error(err)
  err = compact_error(err)
  if not self.hunks then return self:result(err) end
  if self:background() then return self:pending(err) end
  return self:display(err)
end

function Editor:pending(issue)
  self.phase, self.issue, self.locator = 'paused', issue, nil
  self:anchor_pending()
  self.workspace:refresh()
end

-- The user can visit a previously unopened target while a review is waiting.
function Editor:anchor_pending()
  local h = self.hunks and self.hunks[self.index]
  if h and not h.span and not self.issue then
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
  plan.hints = plan.hints or self.session:references(plan.root, plan.exclude, plan.targets)
  local function progress(stage, refs, inspection)
    if self.serial ~= serial then return end
    self.inspection = inspection
    self:report(plan.root, refs)
    local msg = stage
    if stage == 'generating' and #refs > 0 then
      local files = {}
      for _, ref in ipairs(refs) do
        files[ref.path] = true
      end
      msg = msg .. ' · ' .. vim.tbl_count(files)
    end
    local buf, row = self:location()
    self.view:progress(buf, row, msg)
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
      self:receive(plan, revision, response, refs, checked, inspection)
    end,
    function(items, resume)
      if self.serial ~= serial then return end
      self.approval = { items = items, index = 1, resume = resume }
      if self:background() then return self:pending('scope') end
      self:show_approval()
    end
  )
end

-- Scope requests use the same temporary keys as a diff. No file is
-- loaded for editing until every additional range has been approved.
function Editor:show_approval()
  local pending = self.approval
  local item = pending.items[pending.index]
  local buf, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
  local row = api.nvim_win_get_cursor(win)[1] - 1
  self.phase, self.locator, self.issue = 'review', nil, nil
  local function decide(yes)
    if self.phase ~= 'review' or pending ~= self.approval then return end
    if not self.view:current() then return self:pause() end
    if yes and pending.index < #pending.items then
      pending.index = pending.index + 1
      return self:show_approval()
    end
    self.approval = nil
    self:wait_at_cursor()
    pending.resume(yes)
  end
  self.view:show({
    win = win, buf = buf, row = row, end_row = row, col = 0, end_col = 0,
    linewise = true, old = {}, new = {}, variants = 1,
    approval = ('%s:%d–%d'):format(vim.fn.strtrans(item.path), item.line, item.last),
    index = pending.index, total = #pending.items, key = self.config.key_hint,
    actions = {
      accept = function() decide(true) end, reject = function() decide(false) end,
      pause = function() self:pause() end,
    },
  })
  self.workspace:refresh()
end

function Editor:finalize_review(result)
  return require('llmfe.outcome').finish(self, result)
end

function Editor:prepare(plan)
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
    if plan.confirm then
      if self:background() then
        self.confirm = plan
        return self:pending()
      end
      return self:confirm_scope(plan)
    end
    self:prepare(plan)
  end)
end

function Editor:instruct(instruction, submit, default)
  local input = require('llmfe.input')
  local prompts, root = self.workspace.prompts, self.origin.root
  prompts[root] = prompts[root] or {}
  if instruction then
    input.remember(prompts[root], instruction)
    return submit(self, instruction)
  end
  -- Hold this request in its own phase so the source review survives
  -- WinLeave and InsertEnter when the prompt opens.
  local serial, buf = self.serial, api.nvim_get_current_buf()
  self.phase = 'prompt'
  local opts = { default = default, history = prompts[root], provider = self.config.provider }
  local function detach()
    self.workspace:remove_draft(self)
    self.draft, self.cancel_io = nil, nil
  end
  local draft = input.open(opts, function(answer)
    if self.serial ~= serial then return end
    detach()
    local here = self.phase == 'prompt' and api.nvim_get_current_buf() == buf
    if here and answer and answer:find('%S') then return submit(self, answer) end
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
end

function Editor:revise(instruction)
  local h = self.hunks[self.index]
  local span, stale, lines = targets.current(self.plan, h)
  if not span then return self:pending(stale) end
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
  self:wait_at_cursor()
  local origin = {
    buf = span.buf,
    path = h.target.path,
    text = target.text,
    span = span,
    col = span.col,
    row = math.min(span.row, api.nvim_buf_line_count(span.buf) - 1),
    root = self.plan.root,
  }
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
  if self.phase == 'review' then return self:instruct(instruction, Editor.revise) end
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
