local M = {}
local impact = require('llmfe.impact')
local scope = require('llmfe.scope')
local targets = require('llmfe.targets')

-- Parse strings only. Registering the candidate with an attached language
-- server as the live document would change the user's view of that document.
local cache, slots, next_slot = {}, {}, 1
local trees = setmetatable({}, { __mode = 'v' })
function M.forget()
  cache, slots, next_slot = {}, {}, 1
  trees = setmetatable({}, { __mode = 'v' })
end

local function parse(lang, text, fingerprint, need_tree)
  local key = lang .. ':' .. fingerprint
  if cache[key] and (not need_tree or trees[key]) then return cache[key], trees[key] end
  local parser = vim.treesitter.get_string_parser(text, lang, { injections = { [lang] = '' } })
  local root = parser:parse()[1]:root()
  local stack, errors = { root }, {}
  while #stack > 0 do
    local node = table.remove(stack)
    if node:missing() or node:type() == 'ERROR' then
      local row, col, last, stop = node:range()
      local parent = node:parent()
      local kind = node:missing() and 'missing ' .. node:type() or 'unexpected syntax'
      local fragment = vim.treesitter.get_node_text(node, text)
      errors[#errors + 1] = {
        line = row + 1, column = col + 1, last = math.max(row + 1, last + (stop > 0 and 1 or 0)),
        message = kind, key = kind .. ':' .. (parent and parent:type() or '') .. ':' .. vim.fn.sha256(fragment),
      }
    end
    if node:has_error() then
      for child in node:iter_children() do
        if child:has_error() or child:missing() then stack[#stack + 1] = child end
      end
    end
  end
  -- Keep just the error signatures. Parsed trees can hold the entire source.
  if #errors <= 128 and not cache[key] then
    if slots[next_slot] then cache[slots[next_slot]], trees[slots[next_slot]] = nil, nil end
    slots[next_slot], cache[key] = key, errors
    next_slot = next_slot % 64 + 1
  end
  trees[key] = root
  return errors, root
end

-- Count matching errors, so a pre-existing failure doesn't mask a second
-- instance. Line numbers are deliberately omitted to allow shifted ranges.
local function added(before, after, visit)
  local known = {}
  for _, item in ipairs(before) do known[item.key] = (known[item.key] or 0) + 1 end
  for _, item in ipairs(after) do
    if (known[item.key] or 0) == 0 then visit(item)
    else known[item.key] = known[item.key] - 1 end
  end
end

local function syntax(file, out)
  if not file.ft or file.ft == '' then return 'unavailable' end
  local lang = vim.treesitter.language.get_lang(file.ft)
  if not lang then return 'unavailable' end
  local ok, baseline = pcall(parse, lang, file.before, file.fingerprint)
  if not ok then return 'unavailable' end
  local parsed, errors = pcall(parse, lang, file.after, file.after_fingerprint)
  if not parsed then return 'unavailable' end
  local status = 'passed'
  added(baseline, errors, function(item)
    status = 'failed'
    out[#out + 1] = {
      severity = 'error', source = 'syntax', path = file.path, line = item.line,
      last = item.last, column = item.column, message = item.message,
    }
  end)
  return status
end

-- Input to direct consumer queries and to the compatibility diagnostic must
-- agree even when a moved declaration is no longer on its original line.
local function changes(report, file, project)
  report.declarations = report.declarations or {}
  report.regions = report.regions or impact.regions(report.hunks)
  local known = report.declarations[file.path]
  if known then return known end
  local roots
  if file.syntax == 'passed' then
    local lang = vim.treesitter.language.get_lang(file.ft)
    local _, before = parse(lang, file.before, file.fingerprint, true)
    local _, after = parse(lang, file.after, file.after_fingerprint, true)
    roots = { before = before, after = after }
  end
  known = impact.changes(file, roots, project, report.regions[file.path])
  report.declarations[file.path] = known
  return known
end

function M.consumers(report, project)
  local queries, positions = {}, {}
  for _, file in ipairs(report.files) do
    if not file.new then
      local buf = project.live[file.path]
      for word, entries in pairs(changes(report, file, project)) do
        local points = positions[word]
        if not points then
          points = {}
          positions[word] = points
          queries[#queries + 1] = { op = 'consumers', query = word }
        end
        for _, entry in ipairs(entries) do
          points[#points + 1] = { path = file.path, buf = buf, row = entry.row, col = entry.col }
        end
        project:checkpoint()
      end
    end
  end
  table.sort(queries, function(a, b) return a.query < b.query end)
  return queries, positions
end

local levels = { 'error', 'warning', 'info', 'hint' }
local function inspect(adapter, report, plan, phase)
  local files = vim.deepcopy(report.files)
  for _, file in ipairs(files) do file.text = phase == 'baseline' and file.before or file.after end
  local result = adapter(files, phase, vim.deepcopy(plan.evidence or {}))
  if not vim.islist(result) then return end
  local diagnostics = {}
  for _, d in ipairs(result) do
    if type(d) ~= 'table' or type(d.message) ~= 'string' or type(d.path) ~= 'string' then return end
    if not scope.is_text(d.message) or require('llmfe.project').sensitive(d.message) then return end
    if d.path ~= '' and scope.excluded(d.path, plan.exclude) then return end
    local severity = levels[d.severity] or d.severity or 'error'
    if not vim.tbl_contains(levels, severity) then return end
    local line = d.line or 1
    local last = d.last or line
    if type(line) ~= 'number' or type(last) ~= 'number'
      or line % 1 ~= 0 or last % 1 ~= 0 or line < 1 or last < line then return end
    diagnostics[#diagnostics + 1] = {
      source = 'semantic', severity = severity, path = d.path, line = line, last = last,
      message = d.message,
      key = table.concat({ d.path, severity, tostring(d.code or ''), d.message }, '\0'),
    }
  end
  return diagnostics
end

-- LSP references are evidence about the original document. A removed
-- definition and an unchanged use warrant review, not a claim that type
-- checking succeeded or failed. Ignore renamed, stale and unobserved uses.
function M.references(report, plan)
  local evidence = plan.evidence
  if not evidence or not next(evidence.inspected_callers or {}) or not next(evidence.resolved_symbols or {}) then
    return
  end
  -- A targeted lookup can add callers after the initial syntax check.
  for i = #report.diagnostics, 1, -1 do
    if report.diagnostics[i].source == 'references' then table.remove(report.diagnostics, i) end
  end
  local files, original, remaining, affected = {}, {}, {}, {}
  for _, file in ipairs(report.files) do files[file.path] = file end
  local function excerpt(file, item)
    if item.revision ~= file.revision then return end
    local lines = original[file] or vim.split(file.before, '\n', { plain = true })
    original[file] = lines
    if not lines[item.line] or not lines[item.last] then return end
    local text = table.concat(lines, '\n', item.line, item.last)
    if vim.fn.sha256(text) ~= item.fingerprint then return end
    for word in text:gmatch('[%w_\128-\255]+') do
      if word == item.symbol then return text end
    end
  end
  for _, item in ipairs(evidence.resolved_symbols or {}) do
    local file = files[item.path]
    if file and item.method == 'lsp' and item.symbol and item.matched and excerpt(file, item) then
      local reason
      for _, change in ipairs(changes(report, file)[item.symbol] or {}) do
        if change.row >= item.line - 1 and change.row < item.last then reason = change.reason break end
      end
      -- An LSP may resolve a definition the installed grammar didn't name.
      if not reason then
        if not remaining[file] then
          local words = {}
          for word in file.after:gmatch('[%w_\128-\255]+') do words[word] = true end
          remaining[file] = words
        end
        if not remaining[file][item.symbol] then reason = 'removed symbol' end
      end
      if reason then affected[item.symbol] = { fact = item, reason = reason } end
    end
  end
  for _, item in ipairs(evidence.inspected_callers) do
    local change = affected[item.symbol]
    if change and item.matched and item.method == 'lsp' and not scope.excluded(item.path, plan.exclude) then
      local definition = change.fact
      local file = files[item.path]
      local unchanged
      if file then
        local text = excerpt(file, item)
        unchanged = text and file.after:find(text, 1, true)
      else
        local path = vim.fs.joinpath(plan.root, item.path)
        unchanged = scope.allowed(plan.root, path, plan.exclude, not vim.uv.fs_lstat(path))
          and item.revision and targets.revision(path) == item.revision
      end
      if unchanged then
        report.diagnostics[#report.diagnostics + 1] = {
          source = 'references', severity = 'warning', path = item.path, line = item.line, last = item.last,
          message = 'unchanged consumer of ' .. change.reason .. ' ' .. item.symbol,
          symbol = item.symbol, fingerprint = item.fingerprint,
          definition = { path = definition.path, line = definition.line, last = definition.last },
        }
      end
    end
  end
end

function M.check(report, plan, config, phase)
  local out = report.diagnostics
  report.syntax, report.semantic = 'skipped', 'skipped'
  if #report.files == 0 or report.stale then return end
  local checked, problem = 0, nil
  for _, file in ipairs(report.files) do
    file.syntax = file.syntax or syntax(file, out)
    if file.syntax == 'failed' then problem = 'syntax' end
    if file.syntax ~= 'unavailable' then checked = checked + 1 end
  end
  report.syntax = problem and 'failed' or checked == 0 and 'unavailable'
    or checked == #report.files and 'passed' or 'partial'
  if problem then return problem end
  M.references(report, plan)
  report.semantic = 'unavailable'
  if not config.semantic then return end
  local ok, before = pcall(inspect, config.semantic, report, plan, 'baseline')
  local valid, after = pcall(inspect, config.semantic, report, plan, phase or 'proposal')
  if not ok or not valid or not before or not after then
    out[#out + 1] = {
      severity = 'error', source = 'semantic', message = 'semantic check unavailable',
      path = report.files[1].path, line = 1, last = 1,
    }
    return 'semantic_unavailable'
  end
  report.semantic = 'passed'
  added(before, after, function(d)
    d.key = nil
    if d.severity == 'error' then problem, report.semantic = 'semantic', 'failed' end
    out[#out + 1] = d
  end)
  return problem
end

return M
