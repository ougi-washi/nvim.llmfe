local api = vim.api
local range = require('llmfe.range')
local targets = require('llmfe.targets')
local transaction = require('llmfe.transaction')
local memory = require('llmfe.memory')
local scope = require('llmfe.scope')
local M = {}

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

function M:pause()
  if self.phase == 'generating' then
    self.away = true
    return
  end
  if self.phase ~= 'review' then return end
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
  local buf, row = self:location()
  self.view:progress(buf, row, 'generating')
  self.workspace:started(self)
end

function M:display(issue)
  self.phase, self.locator = 'switching', nil
  self.view:clear(true)
  local h = self.hunks[self.index]
  self:report(self.plan.root, h.evidence[h.variant].refs)
  local buf, reason = targets.bind(self.plan, self.hunks, h)
  if not buf then return self:pending(reason) end
  if not switch(buf) then return self:pending('buffer') end
  local span, stale = targets.current(self.plan, h)
  if not span then return self:pending(stale) end
  if not stale then
    local _, problem = transaction.check(self)
    issue = issue or problem
  end
  self.phase, self.stale, self.issue = 'review', stale, issue
  local hint = issue or transaction.hint(self)
  self.view:show({
    win = api.nvim_get_current_win(),
    buf = buf,
    row = span.row,
    end_row = span.end_row,
    col = span.col,
    end_col = span.end_col,
    linewise = span.linewise,
    old = h.old,
    new = h.variants[h.variant],
    index = self.index,
    total = #self.hunks,
    variant = h.variant,
    variants = #h.variants,
    pending = function(i)
      local other = self.hunks[i]
      if other.target ~= h.target then return end
      local next_span = range.position(other.span)
      return next_span and next_span.row
    end,
    stale = stale,
    readonly = targets.locked(buf),
    key = self.config.key_hint,
    issue = hint and '! ' .. hint or nil,
    actions = {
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

function M:decide(accept)
  if self.phase ~= 'review' then return end
  if not self.view:contains(here()) then return self:pause() end
  local h = self.hunks[self.index]
  local ok, err = transaction.decide(self, accept)
  if not ok then return self:display(err ~= 'readonly' and err or nil) end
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
    instruction = self.plan.instruction,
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
    refinement = evidence.refinement,
    references = evidence.locations,
  }
  self.decisions[#self.decisions + 1] = choice
  self.session:record(self.origin.root, choice)
  if accept then self.applied = self.applied + 1 end
  self.index = self.index + 1
  if self.index <= #self.hunks then return self:display() end
  self:finish()
end

function M:settle()
  if not self.decisions or #self.decisions == 0 then return end
  local result, rollback = transaction.finish(self)
  local rules = {}
  for i, record in ipairs(self.decisions) do
    local h = self.hunks[i]
    local t = h.target
    if t.buf and api.nvim_buf_is_loaded(t.buf) and api.nvim_buf_get_name(t.buf) == t.path then
      local position = h.applied and range.position(h.applied)
      if position and (t.path == '' or scope.allowed(self.plan.root, t.path, self.plan.exclude,
          t.kind == 'new' or t.bind_absent) and not scope.ignored(self.plan.root, t.relative, rules, false, true)) then
        local ok, current = pcall(range.read, position)
        if ok and not vim.deep_equal(current, h.variants[h.variant]) then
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
