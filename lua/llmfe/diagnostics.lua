local M = {}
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
  if need_tree then trees[key] = root end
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

local function syntax(file, out, roots)
  if not file.ft or file.ft == '' then return 'unavailable' end
  local lang = vim.treesitter.language.get_lang(file.ft)
  if not lang then return 'unavailable' end
  local ok, baseline, before = pcall(parse, lang, file.before, file.fingerprint, roots)
  if not ok then return 'unavailable' end
  local parsed, errors, after = pcall(parse, lang, file.after, file.after_fingerprint, roots)
  if not parsed then return 'unavailable' end
  if roots then roots[file.path] = { before = before, after = after } end
  local status = 'passed'
  added(baseline, errors, function(item)
    status = 'failed'
    if #out < 64 then
      out[#out + 1] = {
        severity = 'error', source = 'syntax', path = file.path, line = item.line,
        last = item.last, column = item.column, message = item.message,
      }
    end
  end)
  return status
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
      message = vim.fn.strcharpart(d.message, 0, 512),
      key = table.concat({ d.path, severity, tostring(d.code or ''), d.message }, '\0'),
    }
  end
  return diagnostics
end

-- Compare only declaration fields exposed by the grammar. Do not infer a
-- signature from punctuation, or from another symbol on a nearby line.
local function signature(root, source, lines, fact)
  for line = fact.line, math.min(fact.last, #lines) do
    for start, word in lines[line]:gmatch('()([%w_\128-\255]+)') do
      if word == fact.symbol then
        local row, col = line - 1, start - 1
        local node = root:named_descendant_for_range(row, col, row, col + #word)
        local parts = {}
        while node and node:parent() do
          local body = node:field('body')[1]
          if body and vim.treesitter.is_in_node_range(body, row, col) then break end
          for _, key in ipairs({ 'parameters', 'type_parameters', 'type', 'return_type' }) do
            local field = node:field(key)[1]
            if field then parts[#parts + 1] = vim.treesitter.get_node_text(field, source):gsub('%s+', '') end
          end
          if body then break end
          node = node:parent()
        end
        if #parts > 0 then return table.concat(parts, '\0') end
      end
    end
  end
end

-- LSP references are evidence about the original document. A removed
-- definition and an unchanged use warrant review, not a claim that type
-- checking succeeded or failed. Ignore renamed, stale and unobserved uses.
local function references(report, plan, roots)
  local evidence = plan.evidence
  if not evidence or not next(evidence.inspected_callers or {}) then return end
  local files, original, remaining, updated, affected = {}, {}, {}, {}, {}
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
      if not remaining[file] then
        local words = {}
        for word in file.after:gmatch('[%w_\128-\255]+') do words[word] = true end
        remaining[file] = words
      end
      local reason
      if not remaining[file][item.symbol] then
        reason = 'removed symbol'
      elseif roots[file.path] then
        updated[file] = updated[file] or vim.split(file.after, '\n', { plain = true })
        local old = signature(roots[file.path].before, file.before, original[file], item)
        local new = signature(roots[file.path].after, file.after, updated[file], item)
        if old and new and old ~= new then reason = 'changed signature' end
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
      if unchanged and #report.diagnostics < 64 then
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
  local facts = plan.evidence or {}
  local roots = next(facts.resolved_symbols or {}) and next(facts.inspected_callers or {}) and {} or nil
  local checked, problem = 0, nil
  for _, file in ipairs(report.files) do
    file.syntax = syntax(file, out, roots)
    if file.syntax == 'failed' then problem = 'syntax' end
    if file.syntax ~= 'unavailable' then checked = checked + 1 end
  end
  report.syntax = problem and 'failed' or checked == 0 and 'unavailable'
    or checked == #report.files and 'passed' or 'partial'
  if problem then return problem end
  if roots then references(report, plan, roots) end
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
    if #out < 64 then out[#out + 1] = d end
  end)
  return problem
end

return M
