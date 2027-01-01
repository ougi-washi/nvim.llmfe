local api = vim.api
local range = require('llmfe.range')
local validation = require('llmfe.validation')
local targets = require('llmfe.targets')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local path = root .. '/arbitrary.part'
vim.fn.writefile({ 'disk' }, path)
vim.cmd.edit(path)
local buf = api.nvim_get_current_buf()
local config = {}
local function put(text)
  api.nvim_buf_set_lines(buf, 0, -1, true, vim.split(text, '\n', { plain = true }))
end

local function whole(text, instruction)
  put(text)
  local t = { kind = 'file', relative = 'arbitrary.part', path = path }
  local plan = { root = root, targets = { t }, instruction = instruction or 'change' }
  assert(targets.snapshot({ buf = buf }, plan))
  return plan
end

local function proposal(before, after, id)
  return { edits = { { target = id or 'file_1', before = before, after = after } } }
end

local function failure(plan, value, reason)
  local report, err, diagnostics = validation.check(plan, value, config)
  assert(not report and err == reason, vim.inspect({ report, err, reason }))
  assert(#diagnostics > 0 and diagnostics[1].severity == 'error', vim.inspect(diagnostics))
  return diagnostics[1]
end

local initial = 'left\nαβγ\nuntouched\nlast'
put(initial)
local function selected(id, first, col, last, stop, linewise)
  local span = range.track({ buf = buf, row = first, col = col, end_row = last, end_col = stop, linewise = linewise })
  return {
    id = id, kind = 'selection', text = table.concat(range.read(span), '\n'),
    path = path, relative = 'arbitrary.part', buf = buf, linewise = linewise, span = span,
  }
end
local a, b = selected('X', 1, 2, 1, 4, false), selected('Y', 3, 0, 4, 0, true)
local plan = { root = root, instruction = 'replace', targets = { a, b } }
local change = { edits = {
  { target = 'X', before = 'β', after = '東京' }, { target = 'Y', before = 'last', after = 'updated' },
} }
local tick = vim.b.changedtick
local report = assert(validation.check(plan, change, config))
local file = report.files[1]
assert(#report.files == 1 and #file.ids == 2 and #report.hunks == 2)
assert(file.before == initial and file.after == 'left\nα東京γ\nuntouched\nupdated')
assert(file.fingerprint == vim.fn.sha256(initial) and file.after_fingerprint == vim.fn.sha256(file.after))
assert(file.revision and vim.b.changedtick == tick and vim.fn.readfile(path)[1] == 'disk')
failure(plan, proposal('untouched', 'no', 'X'), 'match')
failure(plan, proposal('β', 'no', 'outside'), 'scope')
plan.targets[2] = selected('Y', 1, 0, 2, 0, true)
change.edits[2].before = 'αβγ'
failure(plan, change, 'overlap')
plan.targets[2], change.edits[2].before = b, 'last'
api.nvim_buf_set_lines(buf, 0, 0, true, { 'shifted' })
local moved = assert(validation.check(plan, change, config))
assert(not moved.stale and moved.files[1].after == 'shifted\n' .. file.after)
api.nvim_buf_set_lines(buf, 4, 5, true, { 'manual' })
assert(assert(validation.check(plan, change, config)).stale)
range.clear()
print('ok - full file overlays · same-file permissions · exact UTF-8 · live revisions')

local text = 'keep  \ncenter\nold'
plan = whole(text)
local proposal1 = proposal(text, 'keep\ncenter\nnew')
failure(plan, proposal1, 'format')
failure(plan, proposal(text, ''), 'deletion')
plan.instruction = 'remove redundant computation'
failure(plan, proposal(text, ''), 'deletion')
plan.instruction = 'do not delete the full file'
failure(plan, proposal(text, ''), 'deletion')
plan.instruction = 'format and change'
assert(validation.check(plan, proposal1, config))
plan.instruction = 'clear this file'
assert(assert(validation.check(plan, proposal(text, ''), config)).files[1].after == '')
for i = 1, 1100 do
  api.nvim_buf_set_lines(buf, 1, 2, true, { tostring(i) })
end
api.nvim_buf_set_lines(buf, 1, 2, true, { 'center' })
api.nvim_buf_set_lines(buf, 0, 0, true, { 'ahead' })
report = assert(validation.check(plan, proposal('old', 'new'), config))
assert(not report.stale and report.files[1].after == 'ahead\nkeep  \ncenter\nnew')
api.nvim_buf_set_lines(buf, 3, 4, true, { 'concurrent' })
assert(assert(validation.check(plan, proposal('old', 'new'), config)).stale)
targets.release(plan)
print('ok - deletion and layout guards · nonoverlapping rebase · conflict')

plan = whole('one\ntwo')
local rename = proposal('two', 'renamed')
api.nvim_buf_set_lines(buf, 1, 2, true, { 'manual' })
local unverified = assert(validation.check(plan, rename, config))
assert(unverified.stale)
api.nvim_buf_set_lines(buf, 1, 2, true, { 'two' })
local h = unverified.hunks[1]
assert(targets.bind(plan, unverified.hunks, h))
local _, stale = targets.current(plan, h)
assert(stale, 'restoring the old bytes revived an unverified preview')
targets.release(plan)
range.clear()
plan = whole('one\ntwo')
config.semantic = function(_, phase)
  if phase == 'proposal' then api.nvim_buf_set_lines(buf, 0, 1, true, { 'during check' }) end
  return {}
end
local changed = assert(validation.check(plan, rename, config))
assert(changed.stale and changed.hunks[1].stale and changed.semantic == 'skipped')
config.semantic = nil
targets.release(plan)
print('ok - stale verdict latched · changes inside an adapter invalidate its verdict')

plan = whole('one\ntwo')
local message = ('long diagnostic '):rep(128)
config.semantic = function(_, phase)
  local warnings = {}
  if phase ~= 'baseline' then
    for i = 1, 100 do
      warnings[i] = { path = plan.targets[1].relative, message = message .. i, severity = 'warning' }
    end
  end
  return warnings
end
local warnings = assert(validation.check(plan, rename, config)).diagnostics
assert(#warnings == 100 and warnings[100].message == message .. '100')
config.semantic = nil
targets.release(plan)
print('ok - complete semantic diagnostic list and messages')

put('target\npassword = "' .. vim.fn.sha256(root) .. '"')
plan = { root = root, instruction = 'replace', targets = { selected('x', 0, 0, 1, 0, true) } }
failure(plan, proposal('target', 'new', 'x'), 'excluded')
print('ok - a private line outside the selection cannot reach a reviewer')

if pcall(vim.treesitter.language.add, 'lua') then
  vim.bo[buf].filetype = 'lua'
  put('local n = (1)\nreturn n')
  plan = { root = root, instruction = 'replace', targets = { selected('x', 0, 11, 0, 12, false) } }
  local good = assert(validation.check(plan, proposal('1', '2', 'x'), config))
  assert(good.syntax == 'passed' and good.files[1].after == 'local n = (2)\nreturn n')
  local parse, count = vim.treesitter.get_string_parser, 0
  vim.treesitter.get_string_parser = function(...)
    count = count + 1
    return parse(...)
  end
  assert(validation.check(plan, proposal('1', '2', 'x'), config))
  assert(count == 0)
  require('llmfe.diagnostics').forget()
  assert(validation.check(plan, proposal('1', '2', 'x'), config))
  assert(count == 2)
  vim.treesitter.get_string_parser = parse
  local d = failure(plan, proposal('1', '(2', 'x'), 'syntax')
  assert(d.path == 'arbitrary.part' and d.line >= 1 and d.source == 'syntax')
  plan = whole('local n = (1\nreturn n')
  assert(assert(validation.check(plan, proposal('(1', '(2'), config)).syntax == 'passed')
  targets.release(plan)
  vim.bo[buf].filetype = ''
  print('ok - Tree-sitter · missing token delta · previous syntax errors preserved')
end

local two = root .. '/second.other'
vim.fn.writefile({ 'caller olderSymbol' }, two)
put('declaration olderSymbol')
plan = {
  root = root, instruction = 'rename', evidence = { contracts = { { symbol = 'olderSymbol' } } },
  targets = {
    { kind = 'file', path = path, relative = 'arbitrary.part' },
    { kind = 'file', path = two, relative = 'second.other' },
  },
}
assert(targets.snapshot({ buf = buf }, plan))
change = { edits = {
  { target = 'file_1', before = 'olderSymbol', after = 'newSymbol' },
  { target = 'file_2', before = 'olderSymbol', after = 'newSymbol' },
} }
local phases = {}
config.semantic = function(files, phase, evidence)
  phases[#phases + 1] = phase
  assert(evidence.contracts[1].symbol == 'olderSymbol')
  local diagnostics = { { path = 'second.other', line = 1, severity = 1, message = 'baseline issue' } }
  if files[1].text:find('newSymbol') and not (files[2] and files[2].text:find('newSymbol')) then
    diagnostics[#diagnostics + 1] = {
      path = 'second.other', line = 1, severity = 'error', message = 'unresolved consumer',
    }
  end
  files[1].after = 'mutated'
  return diagnostics
end
report = assert(validation.check(plan, change, config))
assert(report.semantic == 'passed' and #report.diagnostics == 0)
assert(report.files[1].after == 'declaration newSymbol' and #report.hunks[1].links[1] == 2)
assert(vim.deep_equal(phases, { 'baseline', 'proposal' }))
local d = failure(plan, { edits = { change.edits[1] } }, 'semantic')
assert(d.message == 'unresolved consumer' and d.path == 'second.other')
config.semantic = function() error('internal details') end
assert(not failure(plan, change, 'semantic_unavailable').message:find('internal'))
config.semantic = nil
local function fact(t, relation)
  return {
    symbol = 'olderSymbol', matched = true, method = 'lsp', relation = relation,
    path = t.relative, line = 1, last = 1, fingerprint = vim.fn.sha256(t.text), revision = t.source_revision,
  }
end
local caller = fact(plan.targets[2], 'reference')
plan.evidence = {
  resolved_symbols = { fact(plan.targets[1], 'definition') },
  inspected_callers = { caller },
}
local partial = { edits = { change.edits[1] } }
local warning = assert(validation.check(plan, partial, config)).diagnostics[1]
assert(warning.source == 'references' and warning.path == caller.path and warning.severity == 'warning')
assert(#assert(validation.check(plan, change, config)).diagnostics == 0)
caller.revision = 'different'
assert(#assert(validation.check(plan, partial, config)).diagnostics == 0)
caller.revision = plan.targets[2].source_revision
plan.evidence.resolved_symbols[1].fingerprint = 'different'
assert(#assert(validation.check(plan, partial, config)).diagnostics == 0)
print('ok - LSP consumer evidence must match both source revisions')
targets.release(plan)
if pcall(vim.treesitter.language.add, 'lua') then
  vim.bo[buf].filetype = 'lua'
  put('local function olderSymbol(n)\n  return n\nend')
  vim.fn.writefile({ 'return olderSymbol(1)' }, two)
  plan = {
    root = root, instruction = 'change arguments', targets = {
      { kind = 'file', path = path, relative = 'arbitrary.part' },
      { kind = 'file', path = two, relative = 'second.other' },
    },
  }
  assert(targets.snapshot({ buf = buf }, plan))
  local definition = fact(plan.targets[1], 'definition')
  definition.fingerprint = vim.fn.sha256('local function olderSymbol(n)')
  plan.evidence = {
    resolved_symbols = { definition },
    inspected_callers = { fact(plan.targets[2], 'reference') },
  }
  local arity = proposal('olderSymbol(n)', 'olderSymbol(n, x)')
  local warning2 = assert(validation.check(plan, arity, config)).diagnostics[1]
  assert(warning2.message:match('changed signature') and warning2.path == 'second.other')
  local shift = proposal('local function olderSymbol(n)', '-- note\nlocal function olderSymbol(n)')
  assert(#assert(validation.check(plan, shift, config)).diagnostics == 0, 'a moved signature was not changed')
  arity.edits[2] = { target = 'file_2', before = '(1)', after = '(1, 2)' }
  local both = assert(validation.check(plan, arity, config))
  assert(#both.diagnostics == 0 and #both.hunks[1].links[1] == 2)
  assert(#assert(validation.check(plan, proposal('return n', 'return n + 1'), config)).diagnostics == 0)
  targets.release(plan)
  print('ok - Tree-sitter signature delta · LSP link to affected caller')
end
-- A shared name is not sufficient to conclude that all overloads survived.
local changed = require('llmfe.impact').changes({
  before = 'function adjust(x)\nfunction adjust(x, y)\nfunction preserve(x)',
  after = 'function preserve(x)\nfunction adjust(x, y)',
})
assert(not changed.preserve and #changed.adjust == 1 and changed.adjust[1].row == 0)
vim.fn.delete(root, 'rf')
print('ok - joint semantic diagnostics · trusted adapter isolation · linked renames')
