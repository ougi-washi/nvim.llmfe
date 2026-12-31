-- Concurrent edits share project memory and transports. Only the foreground
-- edit owns Normal-mode keys. Every other edit keeps its own moving marker.
local api = vim.api
local Editor = require('llmfe.editor')
local Workspace = {}
Workspace.__index = Workspace

function Workspace:available()
  local failed
  for _, edit in ipairs(self.edits) do
    if edit.phase == 'idle' and not edit.session.compacting then return edit end
    if edit.phase == 'error' then failed = edit end
  end
  if failed then return failed end
  local edit = Editor.new(self)
  self.edits[#self.edits + 1] = edit
  return edit
end

function Workspace.new(config)
  local self = setmetatable({
    config = config,
    sequence = 0,
    edits = {},
    reports = {},
    group = {},
  }, Workspace)
  self.front = self:available()
  local group = api.nvim_create_augroup('Llmfe', { clear = true })
  local function on(events, fn)
    api.nvim_create_autocmd(events, { group = group, callback = function() fn(self.front) end })
  end
  on({ 'BufLeave', 'WinLeave', 'InsertEnter', 'FocusLost' }, Editor.pause)
  on({ 'CursorMoved', 'CursorMovedI', 'TextChanged' }, Editor.focus_changed)
  on({ 'WinResized', 'VimResized' }, function(edit)
    if edit.phase == 'review' then edit.view:resize() end
  end)
  on('VimLeavePre', function() self:close() end)
  return self
end

local function pointed(edit, buf, row, col)
  local target, start, last, span = edit:location()
  if target ~= buf or row < start or row > last then return false end
  if not span or span.linewise or edit.stale then return true end
  local insertion = span.row == span.end_row and span.col == span.end_col
  return (row > start or col >= span.col) and (row < last or col < span.end_col or insertion)
end

function Workspace:at_cursor(phase)
  local buf, pos = api.nvim_get_current_buf(), api.nvim_win_get_cursor(0)
  local best
  for _, edit in ipairs(self.edits) do
    if edit.phase ~= 'idle' and (not phase or edit.phase == phase) and pointed(edit, buf, pos[1] - 1, pos[2]) then
      if edit == self.front then return edit end
      if not best or (edit.request_id or 0) > (best.request_id or 0) then best = edit end
    end
  end
  return best
end

function Workspace:current()
  if self.front.phase == 'review' then return self.front end
  local near = self:at_cursor()
  if near then return near end
  if self.front.phase ~= 'idle' then return self.front end
  for _, edit in ipairs(self.edits) do
    if edit.phase ~= 'idle' then return edit end
  end
  return self.front
end

function Workspace:invoke(instruction, explicit, command)
  local front = self.front
  if front.phase == 'switching' then return end
  front:focus_changed()
  local plain = not explicit and vim.fn.mode() == 'n'
  if plain and front.phase == 'review' then return front:invoke(instruction) end
  local edit
  if plain and not instruction then
    edit = self:at_cursor('paused')
    if not edit and command then
      for _, item in ipairs(self.edits) do
        if item.phase == 'paused' and (not edit or item == front) then edit = item end
      end
    end
    -- A manual edit can move a selected hunk while its preview is active.
    if not edit and front.phase == 'paused' and front.origin.selected and front.focus then
      local pos = api.nvim_win_get_cursor(0)
      if front.focus[2] == api.nvim_get_current_buf() and front.focus[3] == pos[1] - 1 then edit = front end
    end
    -- A fresh empty window can resume the last background result.
    if
      not edit
      and front.phase == 'paused'
      and api.nvim_buf_get_name(0) == ''
      and not vim.bo.modified
      and api.nvim_buf_line_count(0) == 1
      and vim.fn.getline(1) == ''
    then
      edit = front
    end
    edit = edit or self:at_cursor('error')
  end
  if not edit then
    if front.phase == 'error' then
      edit = front
    else
      edit = self:available()
    end
  end
  if edit ~= front then front:pause() end
  self.front = edit
  edit:invoke(instruction, explicit)
end

function Workspace:reset(all)
  if all then
    self.group.suspended = true
    for _, edit in ipairs(self.edits) do edit:reset() end
    self.group.suspended = false
    for _, edit in ipairs(self.edits) do edit.session:drain() end
  else
    self.front:focus_changed()
    self:current():reset()
  end
end

function Workspace:forget()
  local root = require('llmfe.scope').root(api.nvim_get_current_buf(), self.config)
  if not root then return end
  local group = self.group
  group.suspended = true
  for _, edit in ipairs(self.edits) do
    local origin = edit.origin or (edit.retry and edit.retry.origin)
    if origin and origin.root == root then edit:reset(true) end
  end
  for _, edit in ipairs(self.edits) do edit.session:detach(root) end
  self.reports[root] = nil
  require('llmfe.project').forget(root)
  local ok = group.primary:forget(root)
  group.suspended = false
  for _, edit in ipairs(self.edits) do edit.session:drain() end
  if not ok then group.primary.warning = 'state' end
  if self.front.phase == 'idle' then self.front:flash(ok and '✓' or '! state') end
end

function Workspace:close()
  self.group.suspended = true
  for _, edit in ipairs(self.edits) do edit:reset() end
  for _, edit in ipairs(self.edits) do edit.session:stop() end
  require('llmfe.project').forget()
end

return Workspace
