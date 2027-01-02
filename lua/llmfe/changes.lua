-- A completed review keeps its own extmarks. Browsing it must not claim
-- an active editor, restart a model turn or reapply a choice.
local api = vim.api
local range = require('llmfe.range')
local M = {}

local fields = { 'origin', 'plan', 'hunks', 'decisions', 'applied', 'ns', 'order', 'inspection', 'final_id', 'effective' }

local function retain(edit)
  local saved = { config = edit.config }
  for _, field in ipairs(fields) do saved[field] = edit[field] end
  saved.hunks = saved.hunks or {}
  saved.origin.text = nil
  edit.workspace.reviews[edit.order] = saved
  edit.ns = api.nvim_create_namespace('')
  return saved
end

function M.archive(edit)
  if edit.workspace.closed then return end
  if edit.plan and edit.plan.native then
    if not edit.hunks and #edit.plan.native.operations == 0 then return end
    return retain(edit)
  end
  if not edit.hunks or #edit.decisions == 0 then return end
  local saved = retain(edit)
  if #saved.decisions ~= #saved.hunks then
    -- Cancellation drops only undecided proposals. Existing decisions
    -- remain reachable without bringing back any discarded edit.
    saved.hunks = vim.tbl_filter(function(h) return h.decision ~= nil end, saved.hunks)
    require('llmfe.validation').relate(saved.hunks, saved.plan.evidence)
    if #saved.hunks == 1 then saved.hunks[1].links = nil end
    saved.plan.transaction.dirty = true
  end
  for _, h in ipairs(saved.hunks) do h.variant = h.committed or h.variant end
  -- Release reconstruction, unused source snapshots and lookup state.
  saved.plan.validation = nil
  for _, t in ipairs(saved.plan.targets) do
    if t.kind ~= 'new' then t.text = nil end
    if t.created and t.buf and not api.nvim_buf_is_loaded(t.buf) then
      t.buf = nil
      for _, h in ipairs(saved.hunks) do
        if h.target == t then h.span = nil end
      end
    end
  end
end

function M.clear(workspace, root)
  for order, review in pairs(workspace.reviews) do
    if not root or review.plan.root == root then
      require('llmfe.native').release(review.plan.native)
      range.clear(review.ns)
      workspace.reviews[order] = nil
    end
  end
end

-- Only a successful write of the reviewed buffer can turn an authorized
-- creation into an existing file. A file appearing on disk is insufficient.
function M.written(workspace, buf, path)
  if api.nvim_buf_get_name(buf) ~= path then return end
  local function saved(group)
    local native = group.plan and group.plan.native
    if native then
      local name = require('llmfe.scope').relative(group.plan.root, path)
      local target = native.files[name]
      if target and target.buf == buf then
        target.written = true
        for _, entry in ipairs(native.operations) do
          if entry.ws and entry.op.path == name then entry.ws:written(name, buf) end
        end
      end
      return
    end
    local tx = group.plan and group.plan.transaction
    local file = tx and tx.files[path]
    if not file or file.target.buf ~= buf then return end
    file.written = true
    if not require('llmfe.scope').allowed(group.plan.root, path, group.plan.exclude) then return end
    for _, t in ipairs(group.plan.targets) do
      if t.buf == buf and t.path == path then
        t.bind_absent = nil
        if t.kind == 'new' and file.original then t.kind, t.created = 'file', nil end
      end
    end
  end
  for _, group in pairs(workspace.reviews) do saved(group) end
  for _, group in ipairs(workspace.edits) do saved(group) end
end

function M.remove(workspace, order)
  local saved = workspace.reviews[order]
  if saved then
    require('llmfe.native').release(saved.plan.native)
    range.clear(saved.ns)
    workspace.reviews[order] = nil
  end
  for _, edit in ipairs(workspace.edits) do
    if edit.order == order and (edit.reopened or edit.plan and edit.plan.native) then edit:reset(true) end
  end
end

local function line_number(h)
  local pos = range.position(h.span)
  if pos then return math.min(pos.row + 1, api.nvim_buf_line_count(pos.buf)) end
  local base = h.target.span and range.position(h.target.span)
  return (base and base.row or 0) + h.offset + 1
end

function M.row(group, index)
  local h = group.hunks[index]
  local path = h.target.relative
  return {
    group = group, hunk = h, index = index,
    path = path and path ~= '' and path or '[No Name]', line = line_number(h),
  }
end

function M.list(workspace, root)
  local groups, rows = {}, {}
  for _, edit in ipairs(workspace.edits) do
    if edit.plan and edit.plan.root == root and (edit.hunks or edit.plan.native) then
      groups[#groups + 1] = edit
    end
  end
  for _, saved in pairs(workspace.reviews) do
    if saved.plan.root == root then groups[#groups + 1] = saved end
  end
  table.sort(groups, function(a, b)
    if (a.phase == nil) ~= (b.phase == nil) then return a.phase ~= nil end
    return a.order > b.order
  end)
  for _, group in ipairs(groups) do
    for index in ipairs(group.hunks or {}) do rows[#rows + 1] = M.row(group, index) end
  end
  for _, group in ipairs(groups) do
    local native = group.plan.native
    if native then
      for _, item in ipairs(native.operations) do
        rows[#rows + 1] = { group = group, operation = item }
      end
    end
  end
  return rows
end

function M.select(workspace, row)
  local group = row.group
  if row.operation then
    require('llmfe.native.disk').choose(workspace, row, true)
    return true
  end
  if not group.hunks or group.hunks[row.index] ~= row.hunk then return nil, 'stale' end
  local edit = group
  if not group.phase then
    if workspace.reviews[group.order] ~= group then return nil, 'stale' end
    edit = workspace:available()
    edit:reset()
    edit:bind(group.config)
    workspace.reviews[group.order] = nil
    for _, field in ipairs(fields) do edit[field] = group[field] end
    edit.reopened = true
    edit.instruction = edit.plan.instruction
    edit.request_id = edit.plan.request_id
  elseif group.phase ~= 'review' and group.phase ~= 'paused' and not group.run then
    return nil, 'busy'
  end
  if workspace.front ~= edit then workspace.front:pause() end
  workspace.front, edit.index = edit, row.index
  edit:display()
  return true
end

return M
