local api = vim.api
local range = require('llmfe.range')
local scope = require('llmfe.scope')
local targets = require('llmfe.targets')
local M = {}

local function excerpt(cache, text, item)
  local lines = cache[text]
  if not lines then
    lines = vim.split(text, '\n', { plain = true })
    cache[text] = lines
  end
  if not lines[item.last] then return end
  return table.concat(lines, '\n', item.line, item.last)
end

-- Text in a finding is a claim. Require an exact slice of a permitted
-- source or candidate before a claim can influence a correction.
function M.findings(project, files, findings)
  local checked, by_path, cache = {}, {}, {}
  for _, file in ipairs(files) do by_path[file.path] = file end
  for _, item in ipairs(findings or {}) do
    project:checkpoint()
    local function matches(text) return text and text:find(item.evidence, 1, true) end
    local source
    local file = by_path[item.path]
    if file then
      if matches(excerpt(cache, file.after, item)) then source = 'proposal'
      elseif matches(excerpt(cache, file.before, item)) then source = 'baseline' end
    end
    if not source then
      local part = project:read(item.path, item.line, item.last - item.line + 1)
      if part and part.last == item.last and matches(part.text) then source = 'context' end
    end
    if not source then return nil, 'evidence' end
    checked[#checked + 1] = vim.tbl_extend('force', item, { source = source, origin = 'model' })
  end
  return checked
end

local function collision(plan, item)
  for _, t in ipairs(plan.targets) do
    if item.path == t.relative then
      if not t.span then return true end
      local s = range.position(t.span)
      if not s then return true end
      local last = s.linewise and s.end_row or s.end_row + 1
      if item.line <= last and item.last > s.row then return true end
    end
  end
end

-- No arbitrary globs, new files or widened whole-file access via a model
-- request. Check each requested literal range both before and after consent.
function M.prepare(project, plan, items)
  local pending = {}
  for _, item in ipairs(items) do
    if scope.excluded(item.path, plan.exclude) or not project.names[item.path] then return nil, 'scope' end
    if collision(plan, item) then return nil, 'overlap' end
    for _, entry in ipairs(pending) do
      if entry.path == item.path and item.line <= entry.last and entry.line <= item.last then
        return nil, 'overlap'
      end
    end
    local part = project:read(item.path, item.line, item.last - item.line + 1)
    if not part or part.last ~= item.last or not part.text:find(item.evidence, 1, true) then
      return nil, 'evidence'
    end
    pending[#pending + 1] = part
  end
  return pending
end

function M.approve(project, plan, pending)
  local staged, sources = {}, {}
  local ns = plan.targets[1].ns
  for i, item in ipairs(pending) do
    if collision(plan, item) then return nil, 'overlap' end
    local src = project:locate(item.path)
    if not src then return nil, 'scope' end
    local current = project:read(item.path, item.line, item.last - item.line + 1)
    if not current or current.revision ~= item.revision or current.text ~= item.text then return nil, 'stale' end
    sources[i] = src
  end
  -- Loading a file changes its revision from a disk stamp to a buffer
  -- changedtick. Validate every range before causing that transition.
  for i, item in ipairs(pending) do
    local src = sources[i]
    local buf = src.buf or vim.fn.bufadd(src.path)
    if buf < 1 or not pcall(vim.fn.bufload, buf) or not api.nvim_buf_is_loaded(buf) then return nil, 'buffer' end
    if api.nvim_buf_get_name(buf) ~= src.path or api.nvim_buf_line_count(buf) < item.last then return nil, 'stale' end
    local s = { buf = buf, row = item.line - 1, end_row = item.last, col = 0, end_col = 0, linewise = true }
    if table.concat(range.read(s), '\n') ~= item.text then return nil, 'stale' end
    local t = { path = src.path, relative = item.path, kind = 'selection', bind_absent = src.absent }
    local origin = { buf = buf, span = range.track(s, ns), text = item.text }
    local ok, err = targets.snapshot(origin, { targets = { t }, root = plan.root, exclude = plan.exclude })
    if not ok then return nil, err end
    t.id = 'file_' .. (#plan.targets + i)
    staged[#staged + 1] = t
  end
  local ok, err = project:authorize(staged, true)
  if not ok then return nil, err end
  vim.list_extend(plan.targets, staged)
  return true
end

return M
