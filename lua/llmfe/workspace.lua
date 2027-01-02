-- Concurrent edits share project memory and transports. Only the foreground
-- edit owns Normal-mode keys. Every other edit keeps its own moving marker.
local api = vim.api
local Editor = require('llmfe.editor')
local inspector = require('llmfe.inspector')
local locator = require('llmfe.locator')
local range = require('llmfe.range')
local model = require('llmfe.model')
local Workspace = {}
Workspace.__index = Workspace

function Workspace:available()
  for _, edit in ipairs(self.edits) do
    if edit.phase == 'idle' and not edit.session.compacting then
      edit:bind(self.config)
      return edit
    end
  end
  local edit = Editor.new(self)
  self.edits[#self.edits + 1] = edit
  return edit
end

function Workspace:unused(session)
  if self.config == session.config then return false end
  for _, edit in ipairs(self.edits) do
    if edit.session == session and edit.phase ~= 'error' and edit.phase ~= 'idle' then return false end
  end
  return true
end

function Workspace:select(choice)
  local key = choice and vim.json.encode({
    choice.provider, choice.model or '', choice.effort or '', tostring(choice.fast),
    choice.source or '', choice.url or '',
  }) or ''
  local config = self.profiles[key]
  if not config then
    config = model.config(self.options, choice)
    self.profiles[key] = config
    self.groups[config] = { data = self.data, unused = function(session) return self:unused(session) end }
  end
  self.config, self.group = config, self.groups[config]
  for _, edit in ipairs(self.drafts) do
    if not edit.hunks then
      edit:bind(config)
      edit.draft.update()
    end
  end
  if not self.group.primary then self:available() end
  for session in pairs(self.sessions) do session:release_idle() end
end

-- A switch out of an Insert-mode prompt otherwise moves the destination
-- cursor back one character when Neovim returns to Normal mode.
local function leave_insert()
  if vim.fn.mode():match('^[iR]') then
    local win, cursor = api.nvim_get_current_win(), api.nvim_win_get_cursor(0)
    api.nvim_create_autocmd('InsertLeave', {
      buffer = api.nvim_get_current_buf(),
      once = true,
      callback = function()
        if api.nvim_get_current_win() == win then api.nvim_win_set_cursor(win, cursor) end
      end,
    })
  end
  vim.cmd('stopinsert')
end

function Workspace:choose_model()
  if self.picker then return end
  local edit = self.front
  local draft, page, serial = edit.draft, edit.view.page, edit.serial
  local root, source = self:root(), api.nvim_get_current_buf()
  local reviewing = edit.phase == 'review'
  if reviewing then edit:pending(edit.issue) end
  require('llmfe.model_picker').open(self, root, function()
    if api.nvim_get_current_buf() ~= source then return end
    if draft and edit.draft == draft and source == draft.buf then return draft.resume() end
    leave_insert()
    if reviewing and edit.serial == serial and edit.phase == 'paused' and self.front == edit then
      self:jump(edit)
      if edit.phase == 'review' then edit.view:restore_page(page) end
    end
  end)
end

function Workspace:suspend(active)
  for _, group in pairs(self.groups) do group.suspended = active end
end

function Workspace:inspect(kind)
  inspector.open(self, kind)
end

-- Scratch windows have no project path of their own. Resolve operations
-- against their source, even if the working directory is another project.
function Workspace:root()
  local buf = api.nvim_get_current_buf()
  if self.picker and self.picker.buf == buf then return self.picker.root end
  if self.panel and self.panel.buf == buf then return self.panel.root end
  local front = self.front
  if front.draft and front.draft.buf == buf then return front.origin.root end
  return require('llmfe.scope').root(buf, self.config)
end

function Workspace:refresh()
  if self.panel then inspector.refresh(self) end
  if not self.group.suspended then locator.refresh(self) end
end

-- A review started in another file may temporarily put a refinement over
-- this buffer's unfinished request. Resume the newest remaining draft.
function Workspace:remove_draft(edit)
  for i = #self.drafts, 1, -1 do
    if self.drafts[i] == edit then return table.remove(self.drafts, i) end
  end
end

function Workspace:draft_for(buf)
  for i = #self.drafts, 1, -1 do
    local edit = self.drafts[i]
    if edit.draft.source == buf then return edit end
  end
end

-- A hidden prompt keeps its original selection, review and scratch buffer.
-- Reconcile after Neovim has finished changing windows and buffers.
function Workspace:sync_prompt()
  if self.group.suspended then return end
  for i = #self.drafts, 1, -1 do
    local edit = self.drafts[i]
    if not api.nvim_buf_is_loaded(edit.draft.source) then
      edit:reset()
    elseif not api.nvim_buf_is_loaded(edit.draft.buf) then
      edit.draft.cancel()
    end
  end
  local front = self.front
  if front.phase == 'prompt' then
    if front.draft.sync() then return end
    if front.draft then
      front.phase = 'draft'
      if front.hunks then front.view:clear() end
      self.front = self:available()
    end
  end
  local edit = self:draft_for(api.nvim_get_current_buf())
  if not edit or edit.phase ~= 'draft' then
    if front.phase == 'draft' then leave_insert() end
    return
  end
  if self.front.phase == 'switching' or self.front.phase == 'review' then return end
  self.front:pause()
  self.front = edit
  if edit.hunks then edit:display(edit.issue) end
  edit.phase = 'prompt'
  edit.draft.resume()
end

function Workspace:started(edit)
  if self.failure and edit.origin and self.failure.root == edit.origin.root then self.failure = nil end
  if not edit.order then
    self.submitted = self.submitted + 1
    edit.order = self.submitted
  end
  for _, item in ipairs(self.edits) do
    if item.outcome and item.phase == 'idle' then
      item.view:clear()
      range.clear(item.ns)
      item.outcome = nil
    end
  end
  self:refresh()
end

function Workspace:jump(target)
  if self.picker then return end
  local next_edit = target or self.next_review
  if not next_edit or next_edit.phase ~= 'paused' then return end
  if self.front.phase == 'switching' or self.front.phase == 'prompt' then return end
  local mode = vim.fn.mode()
  if mode:match('^[iR]') then
    vim.cmd('stopinsert')
  elseif mode:match('^[vV\22sS\19]') then
    vim.cmd('normal! ' .. vim.keycode('<Esc>'))
  elseif mode ~= 'n' then
    return
  end
  if self.front ~= next_edit then self.front:pause() end
  self.front = next_edit
  next_edit:invoke()
end

function Workspace.new(config)
  local self = setmetatable({
    options = config,
    profiles = {},
    groups = {},
    data = {},
    sessions = {},
    sequence = 0,
    submitted = 0,
    edits = {},
    reviews = {},
    prompts = {},
    drafts = {},
    reports = {},
    inspections = {},
    rollbacks = {},
    rollback_orders = {},
    checks = {},
  }, Workspace)
  local choice, warning = model.load()
  self.model_warning = warning
  self:select(choice)
  self.bar = require('llmfe.statusline').new(function() self:jump() end)
  self.front = self:available()
  local group = api.nvim_create_augroup('Llmfe', { clear = true })
  local function on(events, fn)
    api.nvim_create_autocmd(events, { group = group, callback = function() fn(self.front) end })
  end
  on({ 'BufLeave', 'WinLeave', 'InsertEnter', 'FocusLost' }, Editor.pause)
  on('BufLeave', function(edit)
    if edit.phase == 'prompt' and edit.view.buf == api.nvim_get_current_buf() then
      edit.view:restore_options()
    end
  end)
  local scheduled = false
  on({ 'BufEnter', 'WinEnter', 'BufWinEnter', 'WinClosed', 'BufUnload' }, function()
    if scheduled or not next(self.drafts) then return end
    scheduled = true
    vim.schedule(function()
      scheduled = false
      self:sync_prompt()
    end)
  end)
  on({ 'CursorMoved', 'CursorMovedI', 'TextChanged' }, Editor.focus_changed)
  api.nvim_create_autocmd('BufWritePost', {
    group = group,
    callback = function(event) require('llmfe.changes').written(self, event.buf, event.match) end,
  })
  on('BufEnter', function()
    if not self.next_review then return end
    local path = api.nvim_buf_get_name(0)
    for _, item in ipairs(self.edits) do
      local h = item.phase == 'paused' and item.hunks and item.hunks[item.index]
      if h and h.target.path == path then item:anchor_pending() end
    end
    self:refresh()
  end)
  on({ 'TextChanged', 'TextChangedI', 'TextChangedP' }, function()
    if self.panel and self.panel.buf == api.nvim_get_current_buf() then return end
    if self.has_markers then self:refresh() end
  end)
  on({ 'WinResized', 'VimResized' }, function(edit)
    if self.panel then inspector.refresh(self) end
    if edit.phase == 'review' then edit.view:resize() end
  end)
  on('VimLeavePre', function() self:close() end)
  return self
end

local function pointed(edit, buf, row, col, phase)
  -- The visible progress mark can move to a newly approved range, and
  -- always refers to a single line. Cancellation can still use the full range.
  if phase == 'generating' then
    local view = edit.run and edit.run.progress or edit.view
    return view.buf == buf and view:progress_row() == row
  end
  local retry = edit.retry
  if
    retry
    and retry.origin.selected
    and vim.deep_equal(retry.focus, { api.nvim_get_current_win(), buf, row, col })
  then
    return true
  end
  if edit.locator then
    local from, to = edit.locator.origin, edit.locator.target
    if (from.buf == buf and from.row == row) or (to and to.buf == buf and to.row == row) then return true end
  end
  local target, start, last, span = edit:location()
  if target ~= buf or row < start or row > last then return false end
  if not span or span.linewise or edit.stale then return true end
  local insertion = span.row == span.end_row and span.col == span.end_col
  return (row > start or col >= span.col) and (row < last or col < span.end_col or insertion)
end

function Workspace:at_cursor(phase, unique)
  local buf, pos = api.nvim_get_current_buf(), api.nvim_win_get_cursor(0)
  local best
  for _, edit in ipairs(self.edits) do
    if
      edit.phase ~= 'draft'
      and (edit.phase ~= 'idle' or edit.outcome)
      and (not phase or edit.phase == phase or phase == 'generating' and edit.run)
      and pointed(edit, buf, pos[1] - 1, pos[2], phase)
    then
      if unique and best then return nil, true end
      if not unique and edit == self.front then return edit end
      if not best or (edit.request_id or 0) > (best.request_id or 0) then best = edit end
    end
  end
  return best
end

function Workspace:running_at_cursor()
  return self:at_cursor('generating')
end

function Workspace:output_at_cursor(command, unique)
  local edit, multiple
  if not command then edit, multiple = self:at_cursor('generating', unique) end
  if not edit and not multiple then edit, multiple = self:at_cursor('error', unique) end
  if multiple then return self:project_requests(true) end
  if not edit or not edit:output() then return end
  inspector.open(self, 'history', edit)
  return self.panel and self.panel.owner == edit
end

function Workspace:open_request(edit)
  if edit.phase == 'paused' and not edit.run then
    self:jump(edit)
    if edit.phase ~= 'paused' then return end
  elseif edit:output() then
    return inspector.open(self, 'history', edit)
  elseif edit.retry then
    edit:retry_prompt()
    if edit.phase ~= 'error' then return end
  end
  self:project_requests(true)
end

function Workspace:project_requests(pick)
  if vim.bo.buftype ~= '' then return end
  local root = self:root()
  if not root then return end
  local requests = {}
  for _, edit in ipairs(self.edits) do
    local origin = edit.origin or edit.outcome
    if origin and origin.root == root and (edit.phase == 'paused' or edit.phase == 'generating'
        or edit.phase == 'error' and edit.retry) then
      requests[#requests + 1] = edit
    end
  end
  if #requests == 0 then return end
  if #requests == 1 and not pick then
    self:open_request(requests[1])
  else
    table.sort(requests, function(a, b) return a.order < b.order end)
    inspector.open(self, 'requests', nil, { requests = requests })
  end
  return true
end

function Workspace:new_prompt()
  if self.front.phase == 'switching' or self.front.phase == 'prompt' then return end
  self.front:pause()
  self.front = self:available()
  self.front:invoke()
end

function Workspace:current()
  local panel = self.panel
  local selected = inspector.selected_request(panel)
  if selected then return selected end
  if panel and panel.owner and panel.buf == api.nvim_get_current_buf() and panel.owner.serial == panel.serial then
    return panel.owner
  end
  if self.front.phase == 'review' or self.front.phase == 'prompt' then return self.front end
  local near = self:running_at_cursor() or self:at_cursor()
  if near then return near end
  if #self.edits == 1 then return self.front end
  local fallback, root = nil, self:root()
  for _, edit in ipairs(self.edits) do
    if edit.phase ~= 'idle' and edit.phase ~= 'draft' then
      local origin = edit.origin or edit.outcome
      if origin and origin.root == root and (edit == self.front or not fallback) then fallback = edit end
    end
  end
  return fallback or self.front
end

function Workspace:invoke(instruction, explicit, source)
  if self.picker then return end
  local command = source == 'command'
  if self.panel then
    if not instruction and not explicit and not command and self.panel.buf == api.nvim_get_current_buf()
        and vim.fn.mode() == 'n' then inspector.close(self, true) end
    return
  end
  if next(self.drafts) then self:sync_prompt() end
  local front = self.front
  if front.phase == 'switching' then return end
  if front.phase == 'prompt' then
    if front.draft.source == api.nvim_get_current_buf() then front.draft.resume() end
    return
  end
  front:focus_changed()
  if self.has_markers then self:refresh() end
  local plain = not explicit and vim.fn.mode() == 'n'
  if plain and command and not instruction and self.next_review then return self:jump() end
  if plain and front.phase == 'review' then return front:invoke(instruction) end
  local edit
  if plain and not instruction then
    -- A waiting diff can overlap the progress hint. :llmfe still jumps
    -- to that diff, while the hinted shortcut follows the running job.
    local shortcut = source == 'key'
    if self:output_at_cursor(command, shortcut) then return end
    local multiple
    edit, multiple = self:at_cursor('paused', shortcut)
    if multiple then return self:project_requests(true) end
    -- A manual edit can move a selected hunk while its preview is active.
    if not edit and not shortcut and front.phase == 'paused' and front.origin.selected and front.focus then
      local pos = api.nvim_win_get_cursor(0)
      if front.focus[2] == api.nvim_get_current_buf() and front.focus[3] == pos[1] - 1 then edit = front end
    end
    edit = edit or self:at_cursor('error', shortcut)
    if not edit and shortcut and self:project_requests() then return end
  end
  edit = edit or instruction and self:at_cursor('error') or self:available()
  if edit ~= front then front:pause() end
  self.front = edit
  edit:invoke(instruction, explicit)
end

function Workspace:reset(all)
  if self.picker then
    self.picker:close()
    if not all then return end
  end
  local panel = self.panel
  if self.disk_prompts then require('llmfe.native.disk').cancel(self, all) end
  local picker = panel and panel.kind == 'requests' and panel.buf == api.nvim_get_current_buf()
  local focused = inspector.selected_request(panel) or panel and panel.buf == api.nvim_get_current_buf() and panel.owner
  local serial = picker and focused and focused.serial or panel and panel.serial
  inspector.close(self)
  if all then
    self:stop_checks()
    self:suspend(true)
    for _, edit in ipairs(self.edits) do edit:reset() end
    for session in pairs(self.sessions) do session:cancel() end
    self:suspend(false)
    self:refresh()
  else
    self.front:focus_changed()
    -- Closing the panel returns to a source that another job may share.
    -- Never redirect a targeted cancellation to a sibling or reused editor.
    if not focused and (picker or panel and panel.focus) then return end
    if focused and focused.serial ~= serial then return end
    local current = focused or self:current()
    local origin = current.origin or current.outcome
    if not focused and origin and origin.root and origin.buf ~= api.nvim_get_current_buf()
        and origin.root ~= self:root() then return end
    if current.phase == 'idle' then
      local root = require('llmfe.scope').root(api.nvim_get_current_buf(), self.config)
      local report = root and self.inspections[root]
      if report then self:stop_checks(root, report.id) end
      if current.session.compacting and current.session.root == root then
        current.session:disconnect()
        current.session:drain()
      end
    end
    current:reset()
  end
end

function Workspace:stop_checks(root, request)
  if not root or (self.failure and self.failure.root == root and (not request or self.failure.id == request)) then
    self.failure = nil
  end
  for id, check in pairs(self.checks) do
    if (not root or root == check.root) and (not request or request == id) then
      check.cancel()
      self.checks[id] = nil
    end
  end
end

function Workspace:forget()
  local root = self:root()
  if not root then return end
  if self.picker then self.picker:close() end
  inspector.close(self)
  local group = self.group
  self:suspend(true)
  for _, edit in ipairs(self.edits) do
    local origin = edit.origin or edit.outcome
    if origin and origin.root == root then edit:reset(true) end
  end
  for session in pairs(self.sessions) do session:detach(root) end
  require('llmfe.changes').clear(self, root)
  local log_ok = require('llmfe.transcript').forget(self, root)
  local prompts_ok = require('llmfe.prompt_history').forget(root, self.prompts[root])
  self.prompts[root] = nil
  self.reports[root] = nil
  self.inspections[root], self.rollbacks[root], self.rollback_orders[root] = nil, nil, nil
  self:stop_checks(root)
  require('llmfe.verify').forget(root)
  require('llmfe.project').forget(root)
  require('llmfe.diagnostics').forget()
  local ok = group.primary:forget(root)
  self.data[root] = nil
  for _, other in pairs(self.groups) do other.projects[root] = nil end
  ok = ok and prompts_ok and log_ok
  self:suspend(false)
  for session in pairs(self.sessions) do session:drain() end
  if not ok then group.primary.warning = 'state' end
  if self.front.phase == 'idle' then self.front:flash(ok and '✓' or '! state') end
  self:refresh()
end

function Workspace:close()
  if self.picker then self.picker:close() end
  inspector.close(self)
  self.closed = true
  self:suspend(true)
  self:stop_checks()
  self.bar:close()
  require('llmfe.changes').clear(self)
  -- The active draft must be the first recalled on the next start.
  local front = self.front
  for _, edit in ipairs(self.edits) do
    if edit ~= front then edit:reset() end
  end
  front:reset()
  for session in pairs(self.sessions) do session:stop() end
  require('llmfe.project').forget()
  require('llmfe.verify').forget()
  require('llmfe.diagnostics').forget()
end

return Workspace
