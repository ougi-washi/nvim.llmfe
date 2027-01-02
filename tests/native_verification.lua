local T = dofile('tests/fixtures/native_editor.lua')
local llmfe, api = T.llmfe, T.api
local fingerprint = require('llmfe.native.checks').fingerprint
local change = { kind = 'mode', path = 'script', mode = 493, id = 1 }
local first = fingerprint({ change })
change.id = 2
assert(first == fingerprint({ change }), 'scan-local serial is not a revision')
change.mode = 420
assert(first ~= fingerprint({ change }))
local initial = { 'local a = 1', '-- context', 'return a' }
local proposed = { 'local a = 2', '-- context', 'return a + 1' }
local review = 'WHY main.lua:1 | changed input | dependency.lua:1\n'
  .. 'WHY main.lua:3 | changed output | dependency.lua:1\nPASS'
local function marked()
  local marks = api.nvim_buf_get_extmarks(T.buffer('main.lua'), -1, 0, -1, { details = true })
  return vim.inspect(marks):find('✓ verified', 1, true) ~= nil
end

local function begin(opts, before, after, prepare)
  T.setup(opts)
  T.write('dependency.lua', { 'return true' })
  local buf = T.buffer('main.lua')
  if buf then api.nvim_buf_delete(buf, { force = true }) end
  T.open('main.lua', before or initial)
  llmfe.edit('update')
  local agent = T.take()
  if prepare then prepare(agent) end
  agent:write('main.lua', after or proposed)
  agent:finish()
  return T.take(true)
end

local function ready(reviewer, answer)
  reviewer:finish(answer or review)
  T.idle()
  if llmfe.status().phase == 'paused' then vim.cmd('Llfme') end
  assert(llmfe.status().phase == 'review', vim.inspect(llmfe.status()))
  return llmfe.report()
end

local function final()
  T.wait(function() return llmfe.status().checking == 0 end, 'final verification')
  local r = llmfe.report()
  assert(r.final and r.stage == 'finished', vim.inspect(r))
  return r
end

local checked = ready(begin({}, { 'return 1', '-- context', ' + 2' }, { 'return (1', '-- context', ' + 2)' }))
assert(checked.validation.syntax == 'passed')
T.feed('<CR><BS>')
local r = final()
assert(r.final.syntax == 'failed' and r.status == 'invalid' and r.error == 'syntax', vim.inspect(r))
assert(llmfe.status().warning == 'syntax')
vim.cmd('Llfme changes')
T.feed('G<CR><CR>')
assert(final().final.syntax == 'passed' and not llmfe.status().warning)

local phases = {}
ready(begin({
  semantic = function(files, phase)
    phases[phase] = files[1].text
    if phase == 'final' then return { { path = 'main.lua', line = 1, message = 'wrong combination' } } end
    return {}
  end,
}))
T.feed('<BS><CR>')
r = final()
assert(phases.baseline == table.concat(initial, '\n') and phases.proposal == table.concat(proposed, '\n'))
assert(phases.final == 'local a = 1\n-- context\nreturn a + 1')
assert(r.final.semantic == 'failed' and r.error == 'semantic' and r.status == 'invalid')
assert(llmfe.status().warning == 'semantic' and llmfe.rollback())
assert(not llmfe.status().warning and llmfe.report().stage == 'rolled_back')
assert(T.contents() == table.concat(initial, '\n'))
print('ok - accepted subset gets its own syntax, baseline and final semantic checks')

local cases = {}
local options = {
  verification = {
    checks = {
      {
        name = 'paired',
        command = {
          'python3',
          '-I',
          '-S',
          '-c',
          [[
from pathlib import Path
lines = Path('main.lua').read_text().splitlines()
assert (lines[0] == 'local a = 2') == (lines[-1] == 'return a + 1')
]],
        },
        cases = function(files, criteria)
          cases[#cases + 1] = { file = files[1], criteria = criteria }
          return {}, { 1 }
        end,
      },
    },
  },
}
r = ready(begin(options))
if r.verification.status == 'unavailable' and r.verification.checks[1].reason == 'sandbox' then
  assert(arg[1] ~= 'required' and not marked())
  T.clean()
  print('ok - unavailable sandbox cannot verify native changes')
  return
end
assert(r.verification.status == 'passed' and marked(), vim.inspect(r))
assert(#r.requirements == 2 and r.requirements[1].checks[1] == 'paired' and #r.requirements[2].checks == 0)
T.feed('<CR>')
assert(not marked(), 'sibling inherited coverage')
T.feed('<BS>')
r = final()
assert(#cases == 2 and #cases[1].criteria == 2 and #cases[2].criteria == 1)
assert(cases[2].file.before == table.concat(initial, '\n'))
assert(cases[2].file.after == 'local a = 2\n-- context\nreturn a')
assert(r.status == 'blocked' and r.verification.status == 'failed' and r.verification.required_failed)
assert(#r.requirements == 1 and #r.requirements[1].checks == 0)
vim.cmd('Llfme changes')
T.feed('G<CR><CR>')
vim.cmd('Llfme changes')
T.feed('gg<CR>')
assert(final().verification.status == 'passed' and not llmfe.status().warning)
T.wait(marked, 'reopened before rechecking')
assert(llmfe.rollback())
print('ok - targeted coverage and required regression on the actual partial decision')

r = ready(begin(options), 'WHY main.lua:1 | unsupported assertion | missing.lua:1\nPASS')
assert(r.verification.status == 'passed' and not marked(), 'missing proof was treated as verified')
assert(llmfe.rollback())

local changed = begin(options, nil, nil, function() T.write('dependency.lua', { 'return false' }) end)
r = ready(changed)
assert(r.verification.status == 'stale' and not marked(), 'private proof differed before check capture')
T.feed('<BS><BS>')
final()

local pending = begin(options)
T.wait(function() return llmfe.report().verification.status == 'passed' end, 'test before review')
T.write('dependency.lua', { 'return false' })
r = ready(pending)
assert(not marked() and r.verification.status == 'stale' and #r.requirements[1].checks == 0, vim.inspect(r))
T.feed('<BS><BS>')
assert(final().verification.status == 'skipped')

pending = begin(options)
T.wait(function() return llmfe.report().verification.status == 'passed' end, 'late reviewer')
T.feed('<BS>')
r = ready(pending)
assert(r.verification.status == 'stale' and not marked())
T.feed('<BS>')
final()

ready(begin(options))
assert(marked())
T.feed('<CR><CR>')
r = final()
assert(r.verification.status == 'passed' and r.final.syntax == 'passed')
vim.cmd('Llfme changes')
T.feed('gg<CR>')
assert(marked(), 'no evidence after reopening an unchanged result')
T.write('dependency.lua', { 'return false' })
T.wait(function() return llmfe.report().verification.status == 'stale' and not marked() end, 'disk proof')
assert(llmfe.rollback())
assert(T.contents() == table.concat(initial, '\n'))
print('ok - evidence expires while waiting for review and after reopening a checked result')

local older = { 'local a = 3', '-- context', 'return a' }
local latest = { 'local a = 4', '-- context', 'return a' }
ready(begin(options, nil, latest, function(agent)
  agent:write('main.lua', older)
  agent:checkpoint()
  T.wait(function() return T.contents() == table.concat(older, '\n') end)
end))
assert(llmfe.status().variants == 2 and marked())
T.feed('<Tab>')
assert(not marked(), 'an older version inherited the checked revision')
assert(llmfe.report().verification.status == 'stale' and #llmfe.report().requirements[1].checks == 0)
T.feed('<Tab>')
assert(marked() and llmfe.report().verification.status == 'passed')
T.feed('<Tab>')
T.feed('<CR>')
r = final()
assert(cases[#cases].file.after == table.concat(older, '\n'))
assert(cases[#cases].file.before == table.concat(initial, '\n'))
assert(r.status == 'partial' and r.verification.status == 'passed')
vim.cmd('Llfme changes')
T.feed('<CR>')
assert(not marked(), 'an older version inherited the latest reviewer citation')
assert(llmfe.rollback())
print('ok - choosing a prior version rechecks exactly that text')

local bytes = {
  verification = {
    checks = {
      {
        name = 'format',
        mode = 'regression',
        command = {
          'python3',
          '-I',
          '-S',
          '-c',
          [[
from pathlib import Path
raw = Path('main.lua').read_bytes()
if raw == b'local a = 1\nreturn a\n':
    raise SystemExit(1)
if raw != b'\xef\xbb\xbflocal a = 2\r\nreturn a':
    raise SystemExit(126)
]],
        },
        cases = function() return {}, { 1 } end,
      },
    },
  },
}
T.setup(bytes)
local function listeners() return #api.nvim_get_autocmds({ event = 'TextChanged' }) end
local previous = listeners()
api.nvim_buf_delete(T.buffer('main.lua'), { force = true })
T.open('main.lua', { 'local a = 1', 'return a' })
llmfe.edit('change format')
local agent = T.take()
T.fn.writefile({ '\239\187\191local a = 2\r', 'return a' }, agent.path .. '/main.lua', 'b')
agent:finish()
r = ready(T.take(true))
assert(r.verification.status == 'passed' and marked(), vim.inspect(r))
T.feed('<CR>')
r = final()
assert(r.verification.status == 'passed' and r.status == 'complete', vim.inspect(r))
assert(listeners() == previous + 1)
vim.cmd('Llfme forget')
assert(listeners() == previous, 'retained verification listeners after archive removal')
print('ok - baseline preserves BOM, CRLF and end-of-file state, forgetting releases guards')

local dependency = T.open('dependency.lua')
ready(begin(options))
assert(marked())
api.nvim_buf_set_lines(dependency, 0, -1, true, { 'return false' })
T.feed('<Down><Up>')
assert(not marked() and llmfe.report().verification.status == 'stale', vim.inspect(llmfe.report()))
T.feed('<CR><CR>')
vim.cmd('Llfme! all')
vim.wait(100)
assert(llmfe.status().checking == 0 and llmfe.report().stage == 'cancelled')
assert(llmfe.report().verification.status ~= 'passed')
print('ok - hidden buffer changes and final check cancellation invalidate coverage')
T.clean()
