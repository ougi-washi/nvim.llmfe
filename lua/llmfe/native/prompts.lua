local scope = require('llmfe.scope')
local M = {}

local function append(t, value)
  if type(value) == 'table' then
    vim.list_extend(t, value)
  elseif value and value ~= '' then
    t[#t + 1] = value
  end
end

function M.prefix(memory)
  local parts = {}
  append(parts, memory.instructions)
  append(parts, memory.conventions)
  return #parts > 0 and table.concat(parts, '\n') .. '\n\n' or ''
end

function M.task(run)
  local focus = run.location
  local location = focus.path .. ':' .. (focus.row + 1)
  if run.selected then
    if focus.linewise and focus.stop == focus.row then
      location = location .. ' (insertion point)'
    elseif focus.linewise then
      location = location .. '-' .. focus.stop
    else
      location = location .. ':' .. (focus.col + 1) .. '-' .. focus.stop .. ':' .. focus.end_col
    end
  end
  local parts = { run.instruction, 'Focus ' .. location }
  if run.create then append(parts, 'Create ' .. run.create) end
  if #run.include > 0 then append(parts, 'Targets ' .. table.concat(run.include, ', ')) end
  if #run.references > 0 then append(parts, 'Read only ' .. table.concat(run.references, ', ')) end
  return table.concat(parts, '\n')
end

function M.edit(task, patch)
  return task
    .. '\nUse the current files. Fix the root cause across files as needed. '
    .. 'Delegate independent investigation or tests when useful and coordinate writes. '
    .. 'Check the change. Briefly cite evidence. No Git metadata. Live diff at '
    .. patch
end

-- Notes are optional public text. A missing note cannot invalidate a patch.
-- The reviewer sees only the user task and the actual private filesystem.
function M.review(task, path)
  return task
    .. '\nReview only. Read the actual diff at '
    .. path
    .. ' and inspect the current files. '
    .. 'Check root cause, evidence, workarounds, regressions and missing dependencies. '
    .. 'For each changed hunk give a short line using new line numbers\n'
    .. 'WHY path:line | cause → change | evidence_path:line\n'
    .. 'Use ? for missing evidence. For each confirmed defect give\n'
    .. 'FIX path:line | defect and concrete evidence\n'
    .. 'End with PASS if sound, or BLOCKED if uncertain.'
end

function M.correction(defects)
  return 'Check these findings against the current files. Correct confirmed defects, test, and briefly explain.\n'
    .. table.concat(defects, '\n')
end

function M.focus(run, origin, plan, focus)
  local name = scope.relative(origin.root, origin.path)
  if origin.path == '' then
    local ft = vim.bo[origin.buf].filetype
    local ext = ft:match('^[%w_]+$') or 'txt'
    name = 'llmfe-buffer-' .. origin.buf .. '.' .. ext
    run.unnamed = { buf = origin.buf, path = name }
  end
  if not name or scope.excluded(name, plan.exclude) then return nil, 'excluded' end
  local pos = require('llmfe.range').position(origin.span)
  if not pos then return nil, 'stale' end
  run.location = {
    path = name,
    row = pos.row,
    col = pos.col,
    linewise = pos.linewise,
    stop = pos.linewise and pos.end_row or pos.end_row + 1,
    end_col = pos.end_col,
  }
  run.selected, run.targets, run.include, run.references =
    origin.selected, {}, plan.include or {}, plan.references
  local names = {}
  for _, target in ipairs(plan.targets) do
    local rel = target.relative ~= '' and target.relative or name
    if target.kind == 'new' then run.create = rel end
    run.targets[rel] = true
    names[#names + 1] = rel
  end
  if #names == 0 then
    names[1], run.targets[name] = name, true
  end
  for _, ref in ipairs(plan.references) do
    local path = vim.fs.joinpath(plan.root, ref)
    local ok, why = require('llmfe.native_files').permitted(
      plan.root,
      path,
      plan.exclude,
      not vim.uv.fs_lstat(path) and scope.loaded(path)
    )
    if not ok then return nil, why end
  end
  if focus then run.selected = true end
  return names
end

return M
