-- A preview, a user's accepted subset, and a later review can be different
-- transactions. Exercise their public commands and provider boundaries.
local api, llmfe = vim.api, require('llmfe')
local dir = vim.fn.tempname()
local root = dir .. '/project'
vim.env.XDG_STATE_HOME = dir .. '/state'
assert(vim.fn.mkdir(root, 'p') == 1)
local function lines(text) return vim.split(text, '\n', { plain = true }) end
local function open(name, text)
  local path = root .. '/' .. name
  assert(vim.fn.writefile(lines(text), path) == 0)
  vim.cmd('hide edit ' .. vim.fn.fnameescape(path))
  return api.nvim_get_current_buf()
end
local function read(buf) return table.concat(api.nvim_buf_get_lines(buf, 0, -1, true), '\n') end
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait(fn)
  assert(vim.wait(5000, fn, 2), vim.inspect({ llmfe.status(), llmfe.report() }))
end
local function finished()
  wait(function() return llmfe.status().phase ~= 'generating' end)
  return llmfe.status().phase
end

local pending = {}
local function setup(options, adapter)
  assert(#pending == 0)
  adapter = adapter or {}
  function adapter.request(req, done)
    pending[#pending + 1] = { body = vim.json.decode(req.prompt), done = done }
  end
  llmfe.setup(vim.tbl_extend('force', {
    root = root, provider = adapter, context_bytes = 0, memory = { persist = false },
  }, options or {}))
end
local function turn(stage)
  wait(function() return #pending > 0 or llmfe.status().phase == 'error' end)
  local next_turn = assert(table.remove(pending, 1), vim.inspect(llmfe.status()))
  assert(next_turn.body.stage == stage, next_turn.body.stage)
  return next_turn
end
local function propose(before, after, criteria)
  turn('generate').done(nil, {
    edits = { { target = 'file_1', before = before, after = after } },
    verification = criteria,
  })
end

local original = 'left old\nuntouched\nright old'
local updated = 'left new\nuntouched\nright new'
local partial = 'left new\nuntouched\nright old'
local stale = open('stale', original)
setup({ review = { independent = 'required' } })
llmfe.edit('update both')
wait(function() return #pending > 0 end)
api.nvim_buf_set_lines(stale, 0, 1, true, { 'manual' })
propose(original, updated)
assert(finished() == 'error' and llmfe.status().error == 'stale', vim.inspect(llmfe.status()))
assert(read(stale) == 'manual\nuntouched\nright old' and llmfe.status().ready == 0)
print('ok - a stale sibling cannot bypass mandatory review')

local first = open('first', 'old')
setup()
llmfe.edit('change first')
propose('old', 'new')
assert(finished() == 'review')
feed('<CR>')
assert(read(first) == 'new')
local second = open('second', original)
llmfe.edit('change second')
propose(original, updated)
assert(finished() == 'review')
feed('<CR>')
assert(read(second) == partial)
api.nvim_buf_set_lines(second, 0, 1, true, { 'manual' })
vim.cmd('LLMFE!')
assert(llmfe.report().decisions.accepted == 1)
assert(not llmfe.rollback(), 'unsafe rollback fell through to the preceding review')
assert(read(first) == 'new' and read(second) == 'manual\nuntouched\nright old')
print('ok - a superseded rollback cannot touch a different file')

local large = open('large', 'old\n' .. string.rep('unselected', 200))
setup({ max_bytes = 1024, review = { independent = 'always' } }, {
  capabilities = function() return { review = true } end,
})
vim.cmd('1LLMFE change value')
propose('old', 'new')
for _, stage in ipairs({ 'self_review', 'independent_review' }) do
  local review = turn(stage)
  local file = review.body.files[1]
  assert(file.scoped and file.before == 'old' and file.after == 'new', vim.inspect(file))
  assert(not vim.json.encode(review.body):find('unselected', 1, true))
  review.done(nil, { edits = {} })
end
assert(finished() == 'review')
feed('<CR>')
assert(read(large) == 'new\n' .. string.rep('unselected', 200))
print('ok - a small selection fits review even when the file exceeds the budget')

vim.cmd('1LLMFE change again')
wait(function() return #pending > 0 end)
assert(vim.fn.writefile({ 'large' }, root .. '/.ignore') == 0)
propose('new', 'changed')
assert(finished() == 'error' and llmfe.status().error == 'excluded', vim.inspect(llmfe.status()))
assert(#pending == 0 and vim.fn.getline(1) == 'new')
print('ok - disabled discovery still checks new ignore rules before sending a review')

local pair = open('pair', original)
local rule = root .. '/rule'
assert(vim.fn.writefile({ 'same' }, rule) == 0)
local criteria = { {
  requirement = 'update endpoints', condition = 'endpoint values agree', target = 'file_1',
  kind = 'state', example = 'old', expected = 'new',
} }
local check = {
  name = 'agreement',
  cases = function(_, requested)
    if requested[1] and requested[1].condition == criteria[1].condition then return {}, { 1 } end
    return {}
  end,
  command = { 'python3', '-I', '-S', '-c', [[
from pathlib import Path
lines = Path("pair").read_text().splitlines()
same = lines[0].split()[-1] == lines[-1].split()[-1]
if same != (Path("rule").read_text().strip() == "same"):
    print("pair:3:1: error: endpoints violate rule")
    raise SystemExit(1)
]] },
}
local options = { verification = { checks = { check } }, memory = { persist = true } }
local compacted, compact_status
setup(options, {
  compact = function(records, done)
    compacted, compact_status = vim.json.decode(records), llmfe.report().verification.status
    done()
  end,
})
llmfe.edit('update endpoints')
propose(original, updated, criteria)
local phase = finished()
local verification = llmfe.report().verification
local unavailable = verification.status == 'unavailable' and verification.checks[1].reason == 'sandbox'
if unavailable then
  assert(arg[1] ~= 'required', 'expected Bubblewrap to work')
  assert(phase == 'error' and verification.required_failed and read(pair) == original)
  assert(not compacted)
  print('ok - mandatory verification fails closed when isolation is unavailable')
else
  assert(phase == 'review' and verification.status == 'passed', vim.inspect(verification))
  assert(llmfe.report().requirements[1].checks[1] == check.name)
  feed('<CR><BS>')
  wait(function() return compacted and not llmfe.status().compacting end)
  assert(read(pair) == partial and llmfe.report().verification.status == 'failed')
  assert(compact_status == 'failed', 'compacted before final verification')
  local function no_preview_pass(records)
    assert(#records == 2, vim.inspect(records))
    for _, record in ipairs(records) do
      assert(record.context.requirements[1].condition == criteria[1].condition)
      local verified = record.context.verified or {}
      assert(not vim.tbl_contains(verified, check.name), 'preview pass attributed to failed subset')
    end
  end
  no_preview_pass(compacted)
  setup(options)
  llmfe.edit('update endpoints')
  no_preview_pass(turn('generate').body.decisions)
  vim.cmd('LLMFE!')
  api.nvim_buf_set_lines(pair, 0, -1, true, lines(original))
  print('ok - final verification precedes compaction and replaces preview evidence on restart')

  setup({ verification = options.verification, review = { independent = false } }, {
    capabilities = function() return { review = true } end,
  })
  llmfe.edit('update endpoints')
  propose(original, updated, criteria)
  local review = turn('self_review')
  assert(llmfe.report().verification.status == 'passed')
  assert(vim.fn.writefile({ 'different' }, rule) == 0)
  review.done(nil, { edits = {} })
  assert(finished() == 'error' and llmfe.status().error == 'stale', vim.inspect(llmfe.status()))
  assert(llmfe.report().verification.status == 'stale' and #llmfe.report().requirements[1].checks == 0)
  assert(read(pair) == original and llmfe.status().ready == 0)
  assert(vim.fn.writefile({ 'same' }, rule) == 0)
  print('ok - changing a non-target verification input during model review invalidates the pass')
end

local optional = vim.tbl_extend('force', check, { required = false })
setup({ verification = { checks = { optional } } })
llmfe.edit('update one endpoint')
propose(original, partial)
assert(finished() == 'review', vim.inspect(llmfe.status()))
verification = llmfe.report().verification
assert(not verification.required_failed)
assert(verification.status == (unavailable and 'unavailable' or 'failed'))
assert(llmfe.report().status ~= 'complete' and read(pair) == original)
feed('<BS>')
assert(read(pair) == original and vim.deep_equal(vim.fn.readfile(root .. '/pair'), lines(original)))
print('ok - unsuccessful optional verification stays visible without blocking review')

-- Two reference queries can identify different symbols in the same excerpt.
-- Both must affect check selection even if the visible range is deduplicated.
local target = open('target', 'original')
local symbols = { 'FirstRelatedSymbol', 'SecondRelatedSymbol' }
assert(vim.fn.writefile({ table.concat(symbols, ' ') }, root .. '/related') == 0)
setup({
  context_bytes = 4096,
  verification = { checks = {
    { name = 'first', symbols = { symbols[1] }, command = { 'true' } },
    { name = 'second', symbols = { symbols[2] }, command = { 'false' } },
  } },
})
llmfe.edit('update value')
turn('generate').done(nil, { queries = {
  { op = 'references', query = symbols[1] },
  { op = 'references', query = symbols[2] },
} })
local followup = turn('generate')
for i, symbol in ipairs(symbols) do
  local item = followup.body.results[i].items[1]
  assert(item.path == 'related' and item.line == 1 and item.symbol == symbol)
end
followup.done(nil, { edits = { { target = 'file_1', before = 'original', after = 'replacement' } } })
assert(finished() == 'error', vim.inspect(llmfe.status()))
verification = llmfe.report().verification
assert(verification.required_failed and read(target) == 'original')
assert(verification.checks[1].status == (unavailable and 'unavailable' or 'passed'))
assert(verification.checks[2].status == (unavailable and 'unavailable' or 'failed'))
print('ok - distinct referenced symbols on the same line each trigger their checks')

setup({
  context_bytes = 4096,
  review = { independent = false },
  verification = { checks = { { name = 'late', paths = { 'related' }, command = { 'false' } } } },
}, { capabilities = function() return { review = true } end })
llmfe.edit('update value')
propose('original', 'replacement')
local review = turn('self_review')
assert(llmfe.report().verification.checks[1].reason == 'unaffected')
review.done(nil, { queries = { { op = 'read', path = 'related' } } })
turn('self_review').done(nil, { edits = {} })
assert(finished() == 'error', vim.inspect(llmfe.status()))
verification = llmfe.report().verification
assert(verification.required_failed and read(target) == 'original')
assert(verification.checks[1].status == (unavailable and 'unavailable' or 'failed'))
print('ok - a late review query activates a mandatory check before preview')
vim.cmd('LLMFEForget')
vim.fn.delete(dir, 'rf')
