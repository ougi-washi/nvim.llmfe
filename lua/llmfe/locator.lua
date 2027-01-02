-- Status text and both navigation points are derived from the same live marks.
local api = vim.api
local range = require('llmfe.range')
local M = {}

local function point(span, path, row)
  local pos = span and range.position(span)
  local buf = pos and pos.buf
  if buf then row = math.min(pos.row, api.nvim_buf_line_count(buf) - 1) end
  local name = path and vim.fs.basename(path) or ''
  return { buf = buf, row = row, path = name ~= '' and name or '[No Name]' }
end

local function address(p) return p.path .. ':' .. (p.row + 1) end

local function ready(edit)
  local from = edit.origin
  local origin = point(from.span, from.path, from.row)
  local h = edit.hunks and edit.hunks[edit.index]
  -- Unopened targets have a snapshot offset. Wait for deliberate navigation
  -- before loading a file or creating a proposed new buffer.
  local target = h and point(h.span, h.target.path, h.offset)
  local count = h and math.max(1, #edit.hunks - #edit.decisions) or 1
  if edit.approval then
    local a = edit.approval
    local source = a.snapshots[a.index]
    target = {
      buf = require('llmfe.scope').loaded(vim.fs.joinpath(edit.plan.root, source.path)),
      row = source.line - 1, path = vim.fs.basename(source.path),
    }
    count = #a.items - a.index + 1
  end
  local progress = edit.run and edit.run.progress
  local busy = progress and { buf = progress.buf, row = progress:progress_row() }
  local next_mark = { origin = origin, target = target, count = count, issue = edit.issue, busy = busy }
  if not vim.deep_equal(next_mark, edit.locator) then
    edit.locator = next_mark
    edit.view:ready(origin, target, count, edit.config.key_hint, edit.issue, busy)
  end
  return count, address(target or origin)
end

function M.refresh(workspace)
  local running, count, failed, empty = 0, 0, 0, 0
  local oldest, location, error_text
  for _, edit in ipairs(workspace.edits) do
    if edit.run or edit.phase == 'generating' then running = running + 1 end
    if edit.phase == 'paused' then
      local remaining, path = ready(edit)
      count = count + remaining
      if not oldest or edit.order < oldest.order then oldest, location = edit, path end
    elseif edit.phase == 'error' or edit.retry then
      failed = failed + 1
      local result = edit.outcome
      local pos = point(result.span, result.path, result.row)
      if result.key and pos.buf and pos.row ~= result.row then
        result.row = pos.row
        edit.view:failure(pos.buf, pos.row, result.label, result.key)
      end
      local action = result.key and ' ' .. result.key .. ' output' or ' ↻'
      error_text = '! ' .. result.label .. '  ' .. address(pos) .. action
    elseif edit.outcome then
      empty = empty + 1
    end
  end
  local parts = {}
  if workspace.failure then parts[#parts + 1] = '! ' .. workspace.failure.reason .. '  :llfme report' end
  if running > 0 then parts[#parts + 1] = '⠹ ' .. running .. ' active' end
  if empty > 0 then parts[#parts + 1] = '∅ 0' end
  if failed > 0 then parts[#parts + 1] = failed == 1 and error_text or '! ' .. failed end
  if oldest then parts[#parts + 1] = '◆ ' .. count .. '  ' .. location .. ' ↗' end
  workspace.next_review, workspace.has_markers = oldest, oldest ~= nil or failed > 0
  workspace.bar:update(table.concat(parts, '   '), oldest ~= nil)
end

return M
