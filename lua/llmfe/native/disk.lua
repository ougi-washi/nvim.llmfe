-- Disk operations are intentionally outside text review and group rollback.
-- Only a confirmed, finalized snapshot can be sent to the worker for apply.
local questions = require('llmfe.native.questions')
local M = {}

local function unlink(entry)
  if entry.prompts then
    entry.prompts[entry], entry.prompts = nil, nil
    questions.cancel(entry)
  end
end

function M.cancel(workspace, all)
  local panel = workspace.panel
  for entry, group in pairs(workspace.disk_prompts or {}) do
    if all or group == workspace.front or panel and group.plan.root == panel.root then
      unlink(entry)
      entry.waiting = nil
    end
  end
end

function M.label(op)
  local label = op.kind .. '  ' .. op.path
  if op.to then label = label .. ' → ' .. op.to end
  if op.kind == 'mode' then label = label .. ('  %03o → %03o'):format(op.old_mode or 0, op.mode) end
  if op.kind == 'binary' then label = label .. '  ' .. (op.size or 0) .. ' B' end
  return label
end

function M.release(state)
  if not state then return end
  for _, entry in ipairs(state.operations) do
    entry.cancelled = true
    unlink(entry)
    if entry.ws then entry.ws:close() end
    entry.ws = nil
  end
end

local function close_unused(state, ws)
  for _, entry in ipairs(state.operations) do
    if entry.ws == ws and not entry.decision then return end
  end
  ws:close()
end

function M.update(run, operations)
  local state = run.edit.plan.native
  local list = {}
  for _, entry in ipairs(state.operations) do
    if entry.ws ~= run.ws then list[#list + 1] = entry end
  end
  for _, op in ipairs(operations) do
    list[#list + 1] = { op = op, ws = run.ws, running = true }
  end
  state.operations = list
end

function M.finish(run)
  local state = run.edit.plan.native
  for _, entry in ipairs(state.operations) do
    if entry.ws == run.ws then entry.running = false end
  end
  close_unused(state, run.ws)
end

function M.choose(workspace, row, approve)
  local entry, state = row.operation, row.group.plan.native
  if entry.running or entry.decision or entry.waiting or entry.cancelled then return end
  local ws = entry.ws
  local function finish(choice, reason)
    if entry.cancelled then return end
    entry.waiting, entry.decision, entry.error = nil, choice, reason
    if choice then
      entry.ws = nil
      close_unused(state, ws)
    elseif reason then
      vim.api.nvim_echo({ { '! ' .. vim.fn.strtrans(reason), 'DiagnosticWarn' } }, false, {})
    end
    workspace:refresh()
  end
  if not approve then return finish('rejected') end
  entry.waiting = true
  workspace.disk_prompts = workspace.disk_prompts or {}
  workspace.disk_prompts[entry], entry.prompts = row.group, workspace.disk_prompts
  questions.ask(entry, 'LLMFE', {
    kind = 'permission',
    title = 'Apply to disk?',
    detail = M.label(entry.op),
    choices = { 'Cancel', 'Apply to disk' },
    reply = function(choice)
      unlink(entry)
      if choice ~= 2 then return finish() end
      if entry.cancelled or workspace.closed then return end
      ws:apply(entry.op, function(err)
        if err then return finish(nil, err) end
        finish('accepted')
      end)
    end,
  })
end

return M
