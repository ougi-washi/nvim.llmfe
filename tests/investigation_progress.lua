local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local lines = {}
for i = 1, 300 do lines[i] = ('token_%d '):format(i) .. ('λ'):rep(128) end
local function write(name, text) assert(vim.fn.writefile(text, root .. '/' .. name) == 0) end
write('source', { 'before' })
write('reference', lines)
write('extra', { 'first', 'second', 'third', 'fourth' })
vim.cmd.edit(root .. '/source')

local pending, calls
local function wait(fn)
  assert(vim.wait(5000, function() return fn() or llmfe.status().phase == 'error' end, 2) and fn(),
    vim.inspect(llmfe.status()))
end
local function request()
  wait(function() return pending end)
  local next = pending
  pending = nil
  return next
end
local function start(instruction, review, discovery, semantic)
  calls = 0
  dofile('tests/fixtures/adapter.lua')({
    capabilities = function() return { review = review } end,
    request = function(req, done)
      calls = calls + 1
      pending = { body = vim.json.decode(req.prompt), done = done }
    end,
  })
  llmfe.setup({
    root = root, memory = { persist = false }, discovery = discovery, semantic = semantic,
    review = { independent = false },
  })
  llmfe.edit(instruction)
  return request()
end
local function key(s) api.nvim_feedkeys(vim.keycode(s), 'mx', false) end
local function change(after)
  return { edits = { { target = 'file_1', before = 'before', after = after } } }
end
local function review()
  wait(function() return llmfe.status().phase == 'review' end)
  assert(vim.fn.getline(1) == 'before' and not vim.bo.modified)
  key('<BS>')
end
local turn = start('#reference improve')
for i = 1, 4 do
  assert(turn.body.context[1].text == table.concat(lines, '\n'))
  lines[300] = 'updated ' .. i
  write('reference', lines)
  turn.done(nil, change('outdated'))
  turn = request()
end
assert(turn.body.context[1].text == table.concat(lines, '\n'))
assert(llmfe.report().metrics.refreshes == 4)
turn.done(nil, { queries = { { op = 'find', query = 'reference' } } })
turn = request()
lines[300] = 'changed outside the follow-up read'
write('reference', lines)
turn.done(nil, { queries = {
  { op = 'read', path = 'reference', line = 1, count = 1 },
  { op = 'read', path = 'extra', line = 2, count = 1 },
} })
turn = request()
assert(llmfe.report().metrics.refreshes == 5)
assert(turn.body.results[1].items[1].text == lines[1])
assert(turn.body.results[2].items[1].text == 'second')
assert(turn.body.results[3].op == 'find')
assert(turn.body.context[1].text == table.concat(lines, '\n'), 'a narrow read hid a stale reference')
turn.done(nil, change('fresh'))
review()
print('ok - full explicit dependency refreshed on every source change')

turn = start('improve')
for i = 1, 24 do
  turn.done(nil, { queries = { { op = 'find', query = 'missing_name_' .. i } } })
  turn = request()
  assert(#turn.body.results[1].items == 0)
end
local batch = {}
for i = 1, #lines do batch[i] = { op = 'read', path = 'reference', line = i, count = 1 } end
turn.done(nil, { queries = batch })
turn = request()
assert(#turn.body.results == #batch)
for i, result in ipairs(turn.body.results) do
  assert(result.index == i and result.items[1].text == lines[i])
end
assert(#llmfe.context() >= #batch)
local proposal = change('after')
proposal.assumptions, proposal.verification, proposal.findings = {}, {}, {}
for i = 1, 50 do
  local detail = ('long %d '):format(i) .. ('x'):rep(5000)
  proposal.assumptions[i] = detail
  proposal.verification[i] = {
    requirement = detail, target = 'file_1', kind = 'behavior',
    condition = detail, example = 'before', expected = 'after',
  }
  proposal.findings[i] = {
    path = 'source', line = 1, last = 1, severity = 'info', evidence = 'after',
    cause = detail, correction = detail, consequence = detail,
  }
end
proposal.findings[1].path = 'reference'
proposal.findings[1].last = #lines
proposal.findings[1].evidence = table.concat(lines, '\n')
turn.done(nil, vim.json.encode(proposal))
review()
local report = llmfe.report()
assert(report.metrics.misses == 24 and report.metrics.rounds == 26)
assert(vim.deep_equal(report.assumptions, proposal.assumptions))
assert(#report.requirements == #proposal.verification and #report.findings == #proposal.findings)
assert(report.findings[1].evidence == proposal.findings[1].evidence)
assert(report.findings[50].consequence == proposal.findings[50].consequence)
assert(report.requirements[50].condition == proposal.verification[50].condition)
print('ok - distinct misses, long investigation, ordered batch, full references and metadata')

turn = start('improve')
for i, evidence in ipairs({ 'first', 'second', 'third', 'fourth' }) do
  turn.done(nil, { required_targets = { {
    path = 'extra', line = i, last = i, evidence = evidence, dependency = 'reader', correction = 'align',
  } } })
  wait(function() return llmfe.status().approval end)
  assert(calls == i)
  key('<CR>')
  turn = request()
  assert(#turn.body.targets == i + 1 and turn.body.targets[i + 1].text == evidence)
end
turn.done(nil, change('after'))
review()
print('ok - each scope expansion waits for approval')

turn = start('improve', true)
for i = 1, 5 do
  local value = 'new ' .. i
  turn.done(nil, change(value))
  turn = request()
  assert(turn.body.stage == 'self_review')
  turn.done(nil, { queries = { { op = 'read', path = 'extra', line = 2, count = 1 } } })
  turn = request()
  assert(turn.body.stage == 'self_review' and turn.body.results[1].items[1].text == 'second')
  if i < 5 then
    turn.done(nil, { findings = { {
      path = 'source', line = 1, last = 1, severity = 'error', cause = 'wrong value',
      consequence = 'bad output', evidence = value, correction = 'adjust the value',
    } } })
    turn = request()
    assert(turn.body.stage == 'correct')
  end
end
turn.done(nil, { edits = {} })
review()
assert(llmfe.report().metrics.corrections == 4)
print('ok - changed proposals keep correcting despite repeated diagnostic text')

local checks = 0
turn = start('improve', true, false, function(_, phase)
  if phase == 'baseline' then return {} end
  checks = checks + 1
  return { { path = 'source', message = 'wrong value on run ' .. checks } }
end)
turn.done(nil, change('wrong'))
turn = request()
assert(turn.body.stage == 'correct')
turn.done(nil, change('wrong'))
wait(function() return llmfe.status().phase == 'error' end)
assert(llmfe.status().error == 'cycle' and checks == 2 and calls == 2 and not pending)
print('ok - changing diagnostic prose does not revive the same failed proposal')

turn = start('improve')
for _, question in ipairs({ 'first?', 'second?', 'third?' }) do
  turn.done(nil, { questions = { question } })
  turn = request()
  assert(turn.body.questions[1] == question)
end
turn.done(nil, { questions = { 'first?' } })
assert(vim.wait(3000, function() return llmfe.status().phase == 'error' end, 2))
assert(llmfe.status().error == 'cycle' and not pending)
print('ok - distinct questions allowed, unchanged question cycle stops')

-- Without a grammar, removed prose must not turn into a project search.
turn = start('improve', true)
turn.done(nil, { risk = 'high', edits = change('different words').edits })
turn = request()
assert(turn.body.stage == 'self_review' and llmfe.report().metrics.queries == 0)
turn.done(nil, { edits = {} })
review()

local names, declarations = {}, {}
for i = 1, 48 do
  names[i] = 'symbol_' .. i
  declarations[i] = 'function ' .. names[i] .. '()'
end
local old, use = table.concat(declarations, '\n'), 'use ' .. table.concat(names, ' ')
write('impact', declarations)
write('consumer', { use })
vim.cmd.edit(root .. '/impact')
turn = start('replace', true)
turn.done(nil, { risk = 'high', edits = { { target = 'file_1', before = old, after = 'replacement' } } })
turn = request()
assert(turn.body.stage == 'self_review' and turn.body.files[1].before == old)
assert(llmfe.report().metrics.queries == #names)
assert(not turn.body.results and #turn.body.context == 1, 'impact repeated an excerpt for every symbol')
local consumer = turn.body.context[1]
assert(consumer.path == 'consumer' and consumer.text == use and #consumer.symbols == #names)
turn.done(nil, { edits = {} })
wait(function() return llmfe.status().phase == 'review' end)
key('<BS>')
vim.fn.delete(root, 'rf')
print('ok - automatic impact merges shared evidence and preserves all symbols')
