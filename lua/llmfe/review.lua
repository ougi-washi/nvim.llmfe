local api = vim.api
local range = require('llmfe.range')
local targets = require('llmfe.targets')
local transaction = require('llmfe.transaction')
local memory = require('llmfe.memory')
local scope = require('llmfe.scope')
local M = {}

local function public_instruction(instruction)
  if instruction and require('llmfe.project').sensitive(instruction) then return '[redacted]' end
  return instruction
end

local function here()
  local pos = api.nvim_win_get_cursor(0)
  return api.nvim_get_current_win(), api.nvim_get_current_buf(), pos[1] - 1, pos[2]
end

local function switch(buf)
  local current = api.nvim_get_current_buf()
  if current == buf then return true end
  if
    vim.bo[current].modified and vim.tbl_contains({ 'wipe', 'delete', 'unload' }, vim.bo[current].bufhidden)
  then
    return false
  end
  local ok = pcall(vim.cmd, 'silent keepalt keepjumps hide buffer ' .. buf)
  if ok and api.nvim_get_current_buf() == buf then
    vim.bo[buf].buflisted = true
    return true
  end
  return false
end

function M:focus_origin(origin)
  local serial, buf = self.serial, origin.buf
  if not api.nvim_buf_is_loaded(buf) or api.nvim_buf_get_name(buf) ~= origin.path
      or scope.root(buf, self.config) ~= origin.root or not switch(buf) or self.serial ~= serial then return end
  local span = range.position(origin.span)
  if not span then return end
  api.nvim_win_set_cursor(0, { math.min(span.row + 1, api.nvim_buf_line_count(buf)), span.col })
  return true
end

function M:pause()
  if self.phase == 'generating' then
    self.away = true
    return
  end
  if self.phase ~= 'review' then return end
  if self.reopened then return self:reset() end
  self:pending(self.issue)
end

function M:focus_changed()
  if self.phase ~= 'generating' and self.phase ~= 'review' then return end
  if self.phase == 'review' then
    if not self.view:contains(here()) then self:pause() end
  elseif not vim.deep_equal(self.focus, { here() }) then
    self.away = true
  end
end

function M:background()
  self:focus_changed()
  return self.away or vim.fn.mode() ~= 'n'
end

function M:wait_at_cursor()
  self.phase, self.away, self.focus = 'generating', false, { here() }
  self.activity:draw()
  self.workspace:started(self)
end

-- A failed refinement belongs to the version it tried to replace. Tab
-- and the public report must agree about which request is on screen.
function M:report_for(h)
  if not h then return self.inspection end
  local evidence = h.evidence[h.variant]
  return evidence.retry and evidence.retry.report or evidence.report or self.inspection
end

function M:display(issue)
  local serial = self.serial
  self.phase, self.locator = 'switching', nil
  self.view:clear(true)
  local h = self.hunks[self.index]
  self:report(self.plan.root, h.evidence[h.variant].refs)
  local native = self.plan.native and require('llmfe.native.buffers')
  local buf, reason
  if native then
    -- Navigation and reopened changes still belong to the failed request.
    local report = self:report_for(h)
    if report then issue = issue or report.error or report.review_error end
    local at, why = native.current(self.plan, h)
    if not at then return self:pending(why) end
    buf = at.buf
  else
    buf, reason = targets.bind(self.plan, self.hunks, h)
  end
  if self.serial ~= serial then return end
  if not buf then return self:pending(reason) end
  local switched = switch(buf)
  -- BufRead and BufEnter hooks can cancel a review or start another one.
  if self.serial ~= serial then return end
  if not switched then return self:pending('buffer') end
  local span, stale, live = (native or targets).current(self.plan, h)
  if not span then return self:pending(stale) end
  if not stale and not native then
    local _, problem = transaction.check(self)
    issue = issue or problem
  end
  self.phase, self.stale, self.issue = 'review', stale, issue
  local hint = issue or not native and transaction.hint(self)
  local applied = h.decision == 'accepted' and h.committed == h.variant
  if native then applied = not stale and h.visible == h.variant end
  -- Both entry points share a panel. Opening Changes first must keep
  -- the same request and version available when switching to Output.
  local function inspect(kind)
    require('llmfe.inspector').open(self.workspace, kind, self:output() and self or nil,
      native and { hunk = h } or nil)
  end
  self.view:show({
    win = api.nvim_get_current_win(),
    buf = buf,
    row = span.row,
    end_row = span.end_row,
    col = span.col,
    end_col = span.end_col,
    linewise = span.linewise,
    old = applied and h.old or native and live or targets.expected(h),
    explanation = native and require('llmfe.native.evidence').hint(self, h, stale),
    extra = h.extra,
    conflict = h.conflict or native and stale,
    running = self.run ~= nil,
    applied = applied,
    decision = h.decision,
    new = h.variants[h.variant],
    index = self.index,
    total = #self.hunks,
    variant = h.variant,
    variants = #h.variants,
    pending = function(i)
      local other = self.hunks[i]
      if other.target.path ~= h.target.path then return end
      local next_span = range.position(other.span)
      local row = next_span and next_span.row or other.offset + (other.target.span and other.target.span.row or 0)
      return row, other.decision
    end,
    stale = not native and stale,
    readonly = targets.locked(buf),
    key = self.config.key_hint,
    issue = hint and '! ' .. hint or nil,
    actions = {
      move = function(delta) self:move(delta) end,
      changes = function() inspect('changes') end,
      history = function() inspect('history') end,
      accept = function() self:decide(true) end,
      reject = function() self:decide(false) end,
      cycle = function()
        h.variant = h.variant % #h.variants + 1
        self:display()
      end,
      pause = function() self:pause() end,
    },
  })
  self.workspace:refresh()
end

function M:move(delta)
  if self.phase ~= 'review' or not self.view:contains(here()) then return self:pause() end
  self.index = (self.index - 1 + delta) % #self.hunks + 1
  self:display()
end

function M:pending_index()
  if not self.hunks then return end
  local current = self.hunks[self.index]
  local refined = not self.plan.native and current.variant ~= current.committed
  if not current.decision or refined then return self.index end
  if #self.decisions == #self.hunks then return end
  for step = 1, #self.hunks - 1 do
    local index = (self.index - 1 + step) % #self.hunks + 1
    if not self.hunks[index].decision then return index end
  end
end

function M:advance()
  local index = self:pending_index()
  if index then
    self.index = index
    return self:display()
  end
  if self.run then
    self.view:clear()
    self.phase, self.away = 'generating', true
    return self.workspace:refresh()
  end
  self:finish()
end

function M:decide(accept)
  if self.phase ~= 'review' then return end
  if not self.view:contains(here()) then return self:pause() end
  local h = self.hunks[self.index]
  if self.plan.native then return require('llmfe.native.review').decide(self, accept) end
  local previous = h.slot and self.decisions[h.slot]
  if previous and previous.accepted == accept and h.committed == h.variant then return self:advance() end
  local ok, err = transaction.decide(self, accept)
  if not ok then return self:display(err ~= 'readonly' and err or nil) end
  if self.reopened then
    self.workspace:stop_checks(self.plan.root, self.final_id)
    -- Evidence belongs to the checked group. Even untouched siblings now
    -- belong to a different result, including in local decision memory.
    for _, record in ipairs(self.decisions) do
      if record.context then record.context.verified = {} end
    end
    self.reopened = nil
  end
  local before = table.concat(h.old, '\n')
  local proposed = table.concat(h.variants[h.variant], '\n')
  local original, current = transaction.fingerprints(self, h)
  local evidence = h.evidence[h.variant]
  if #evidence.refs > 0 and not evidence.locations then
    evidence.locations = memory.references(evidence.refs)
  end
  self.plan.instruction_hash = self.plan.instruction_hash or vim.fn.sha256(self.plan.instruction)
  local choice = {
    path = h.target.relative,
    instruction = public_instruction(self.plan.instruction),
    instruction_hash = self.plan.instruction_hash,
    selection = not self.config.discovery and memory.selection(h.target) or nil,
    new_file = h.target.kind == 'new' or nil,
    source = original,
    identity = memory.identity(before, proposed),
    context = memory.summary(evidence.report, h.target.relative),
    accepted = accept,
    fingerprint = current or original,
    before = before,
    after = proposed,
    refinement = public_instruction(evidence.refinement),
    references = evidence.locations,
  }
  h.slot = h.slot or #self.decisions + 1
  self.decisions[h.slot] = choice
  self.session:record(self.origin.root, choice, previous)
  if previous and previous.accepted then self.applied = self.applied - 1 end
  if accept then self.applied = self.applied + 1 end
  self:advance()
end

function M:settle()
  if not self.decisions or #self.decisions == 0 then return end
  local result, rollback = transaction.finish(self)
  local rules = {}
  for _, h in ipairs(self.hunks) do
    local record = h.slot and self.decisions[h.slot]
    local t = h.target
    if record and t.buf and api.nvim_buf_is_loaded(t.buf) and api.nvim_buf_get_name(t.buf) == t.path then
      local position = record.accepted and range.position(h.span)
      if position and (t.path == '' or scope.allowed(self.plan.root, t.path, self.plan.exclude,
          t.kind == 'new' or t.bind_absent) and not scope.ignored(self.plan.root, t.relative, rules, false, true)) then
        local ok, current = pcall(range.read, position)
        if ok and not vim.deep_equal(current, targets.expected(h)) then
          local live = table.concat(current, '\n')
          if scope.is_text(live) and not require('llmfe.project').sensitive(live) then
            record.live = live
          end
        end
      end
      if not result.stale then
        local _, current = transaction.fingerprints(self, h)
        record.fingerprint = current or record.fingerprint
      end
    end
  end
  self.rollback = rollback
  if self.finalize_review and self:finalize_review(result) then return end
  self.session:finish(self.origin.root, self.decisions, self.plan.policy, self.plan.exclude)
end

-- An untouched proposed file leaves no blank buffer behind after rejection.
function M:cleanup_new()
  if not self.plan then return end
  for _, t in ipairs(self.plan.targets) do
    if
      t.created
      and t.buf
      and api.nvim_buf_is_loaded(t.buf)
      and not vim.bo[t.buf].modified
      and api.nvim_buf_get_name(t.buf) == t.path
      and not vim.uv.fs_stat(t.path)
      and api.nvim_buf_line_count(t.buf) == 1
      and api.nvim_buf_get_lines(t.buf, 0, 1, false)[1] == ''
    then
      if api.nvim_get_current_buf() == t.buf and api.nvim_buf_is_loaded(self.origin.buf) then
        switch(self.origin.buf)
      end
      if #vim.fn.win_findbuf(t.buf) == 0 then pcall(api.nvim_buf_delete, t.buf, {}) end
    end
  end
end

return M
