local transcript = require('llmfe.transcript')
local protocol = require('llmfe.protocol')
local Journal = require('llmfe.journal')
local base = vim.fn.tempname()
vim.env.XDG_STATE_HOME = base .. '/state'
local root = base .. '/repo'
local other = base .. '/another'
local file = Journal.open(root, 'activity')

local function workspace(persist)
  return { config = { memory = { persist = persist } }, group = { primary = {} } }
end
local ws = workspace(true)
local function text(w, project)
  local lines = transcript.lines(w, project or root)
  for _, line in ipairs(lines) do assert(not line:find('[\r\n%z]')) end
  return table.concat(lines, '\n')
end
local targets = { file_1 = 'src/main.c' }
local function answer(log, value)
  local decoded, err = protocol.decode(value)
  assert(decoded, err)
  log:answer(decoded, value)
end
local function present(s, value) return s:find(value, 1, true) end

local first = transcript.new(ws, root, 'src/main.c', 'handle input\nand output')
first:start('generate', targets)
first:append('Checking ', 'commentary')
first:append('callers.', 'commentary')
first:append('hidden data', 'reasoning')
first:append('tool inputs', 'tool')
first:append('{"queries":[{"op":')
local active = text(ws)
assert(present(active, 'running') and present(active, '❯ handle input\n❯ and output'))
assert(present(active, 'Checking callers.') and present(active, '{"queries"'))
assert(not present(active, 'hidden data') and not present(active, 'tool inputs'))
assert(not vim.uv.fs_lstat(file.path))

local second = transcript.new(ws, root, 'lib/util.c', 'another task')
second:start('generate', targets)
second:answer(nil, 'Plain text reply\r\nwithout JSON.')
second:finish('json')
answer(first, { queries = {
  { op = 'read', path = 'lib/util.c', line = 12, count = 6, offset = 3 },
  { op = 'references', query = 'start_io' },
} })
first:start('generate', targets)
answer(first, { required_targets = { {
  path = 'lib/util.c', line = 12, last = 13, evidence = 'raw();', correction = 'check return',
  dependency = 'caller handles error',
} } })
first:start('correct', targets)
local huge = ('1234567890'):rep(50000)
answer(first, {
  edits = { { target = 'file_1', before = 'old();', after = 'new();\n' .. huge } },
  status = 'complete', risk = 'high', assumptions = { 'no arguments' }, questions = { 'reset?' },
  verification = { {
    requirement = 'handle failures', target = 'file_1', kind = 'behavior', condition = 'returns zero',
    example = 'nil', expected = 'zero',
  } },
})
first:start('self_review', targets)
answer(first, { findings = { {
  path = 'src/main.c', line = 2, last = 2, severity = 'warning', cause = 'missing guard',
  consequence = 'failure', evidence = 'new();', correction = 'add guard',
} } })
first:start('independent_review', targets)
answer(first, { edits = {} })
first:finish('preview')
first:finish('cancelled')
first:append('late reply')
local finished = text(ws)
local original, offset, snapshot = transcript.lines(ws, root)
assert(offset == 0)
local delta, start = transcript.lines(ws, root, snapshot)
assert(start == #original and #delta == 0)
for _, term in ipairs({
  'Checking callers.', 'read  lib/util.c:12  count 6  offset 3', 'references  start_io',
  'scope  lib/util.c:12–13',
  'caller handles error', 'raw();', 'check return', 'Correction  ·  proposal  ·  high risk',
  'edit  src/main.c', '- old();\n+ new();\n+ ' .. huge, 'no arguments', 'reset?', 'behavior  src/main.c',
  'handle failures', 'returns zero', 'example  nil', 'expected  zero', 'Self review', 'warning  src/main.c:2',
  'missing guard', 'failure', 'add guard', 'Independent review', 'preview',
  'Plain text reply\n  without JSON.',
}) do assert(present(finished, term), term) end
assert(present(finished, 'handle input') < present(finished, 'another task'))
for _, term in ipairs({ 'hidden data', 'tool inputs', '{"queries"', 'late reply' }) do
  assert(not present(finished, term))
end
assert(text(ws, other) == '' and not ws.group.primary.warning)
assert(text(workspace(true)) == finished)
assert(file:append({ stamp = '0000000000.000000', lines = { 'bad\nline' } }))
assert(file:append({ stamp = '0000000000.000000', lines = { 1 } }))
assert(text(workspace(true)) == finished)
print('ok - chronological public replies, streamed deltas, details, large diffs, isolated durable history')

-- A complete provider response may still fail scope or local validation.
-- The focused log should tell the truth without loading unrelated history.
local focused, project = workspace(true), base .. '/focused'
transcript.new(workspace(true), project, 'z', 'another task'):finish('cancelled')
local rejected = transcript.new(focused, project, 'a', 'fix it')
rejected:start('generate', { file_1 = 'a' })
local value = protocol.decode({
  status = 'complete', edits = { { target = 'file_2', before = 'old', after = 'new' } },
  verification = { false, {
    requirement = 'test caller', target = 'b', kind = 'behavior', condition = 'same result',
    example = 'a', expected = 'a',
  } },
}, { { id = 'file_1', relative = 'a' } })
assert(value and value.status == 'complete')
rejected:answer(value)
local lines = transcript.lines(focused, project, nil, rejected)
local pending = table.concat(lines, '\n')
assert(not rejected.state.loaded and not present(pending, 'another task') and not present(pending, 'complete'))
assert(present(pending, 'Generate  ·  proposal') and present(pending, 'invalid verification entry ignored'))
assert(present(pending, 'unmapped verification target  b'))
assert(#transcript.lines(focused, other, nil, rejected) == 0)
rejected:finish('! scope')
lines = transcript.lines(focused, project, nil, rejected)
assert(present(lines[1], '! scope') and lines[#lines] == '! scope  ·  no edit applied')
assert(not rejected.state.loaded and present(text(focused, project), 'another task'))
print('ok - focused output distinguishes provider proposals from scope failures')

local secret = 'sk-' .. ('z'):rep(24)
local private = transcript.new(ws, root, '', secret)
private:start('generate', targets)
delta, start = transcript.lines(ws, root, snapshot)
assert(start == #original and delta[1] == '' and delta[2]:find('running'))
private:append(secret:sub(1, 2), 'commentary')
private:append(secret:sub(3), 'commentary')
private:answer(nil, '{"reasoning":"not for display"}')
private:start('correct', targets)
answer(private, { edits = { 1, vim.NIL, { target = 'file_1', before = secret, after = 'fine' } } })
private:finish('schema')
local raw = table.concat(vim.fn.readfile(file.path), '\n')
assert(present(raw, '[redacted]') and present(raw, 'invalid edit'))
assert(not present(raw, secret) and not present(raw, 'not for display'))
assert(text(ws) == text(workspace(true)))
local volatile = workspace(false)
assert(text(volatile) == '')
local draft = transcript.new(volatile, root, '', 'in memory')
draft:start('generate', targets)
draft:append('partial response', 'commentary')
draft:finish('cancelled')
assert(present(text(volatile), 'partial response') and present(text(volatile), 'cancelled'))
assert(table.concat(vim.fn.readfile(file.path), '\n') == raw)
local late = transcript.new(ws, root, '', 'forgotten')
late:start('generate', targets)
assert(transcript.forget(ws, root))
late:append('after forget')
late:finish('preview')
assert(text(ws) == '' and not vim.uv.fs_lstat(file.path))
local after = transcript.new(workspace(true), root, '', 'new request')
after:finish('cancelled')
assert(present(text(workspace(true)), 'new request'))
vim.fn.delete(base, 'rf')
print('ok - redaction, malformed responses, disabled persistence, stale callbacks and forget')
