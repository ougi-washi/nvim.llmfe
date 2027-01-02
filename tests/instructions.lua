local api, fn, llmfe = vim.api, vim.fn, require('llmfe')
local root = fn.tempname()
vim.env.XDG_STATE_HOME = root .. '/.state'
vim.g.mapleader = ','
fn.mkdir(root, 'p')
fn.writefile({ 'original' }, root .. '/source.txt')
fn.writefile({ 'reference' }, root .. '/help.txt')
vim.cmd.edit(root .. '/source.txt')

local rules = [[<rules>
Do not add comments unless asked.
Test only in /tmp/.
</rules>]]
local list = { 'Count nanoseconds.', 'Track every byte.' }
local calls, task, expected, previous = {}
local function adapter()
  return {
    capabilities = function() return { history = true, incremental = true, review = true } end,
    fork = adapter,
    request = function(req, done) calls[#calls + 1] = { req = req, done = done } end,
  }
end
local function turn(stage, answer)
  assert(vim.wait(3000, function() return #calls > 0 or llmfe.status().phase == 'error' end, 2))
  local call = assert(table.remove(calls, 1), vim.inspect(llmfe.status()))
  local req = call.req
  assert(req.stage == stage, req.stage)
  assert(req.instruction == task and vim.json.decode(req.prompt).instruction == task)
  local _, last = req.system:find(expected, 1, true)
  assert(last and not req.system:find(expected, last + 1, true))
  assert(not previous or not req.system:find(previous, 1, true))
  assert(not req.prompt:find('<rules>', 1, true) and not req.prompt:find(list[1], 1, true))
  call.done(nil, answer)
end
for i, instructions in ipairs({ rules, list }) do
  task = 'revise value ' .. i
  previous, expected = expected, type(instructions) == 'string' and instructions or table.concat(instructions, '\n')
  dofile('tests/fixtures/adapter.lua')(adapter())
  llmfe.setup({ root = root, memory = { instructions = instructions },
    review = { independent = 'required' } })
  api.nvim_feedkeys(vim.keycode(',a' .. task .. '<CR>'), 'mx', false)
  turn('generate', { edits = {}, queries = { { op = 'read', path = 'help.txt' } } })
  turn('generate', { edits = { { target = 'file_1', before = 'missing', after = 'wrong' } } })
  turn('correct', { edits = { { target = 'file_1', before = 'original', after = 'revised' } } })
  turn('self_review', { edits = {} })
  turn('independent_review', { edits = {} })
  assert(vim.wait(3000, function() return llmfe.status().phase == 'review' end, 2), vim.inspect(llmfe.status()))
  api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
  assert(fn.getline(1) == 'revised' and llmfe.rollback())
  for _, kind in ipairs({ 'prompts', 'activity', 'json' }) do
    local path = require('llmfe.journal').open(root, kind).path
    local saved = table.concat(fn.readfile(path), '\n')
    assert(saved:find(task, 1, true) and not saved:find('<rules>', 1, true)
      and not saved:find(list[1], 1, true), kind)
  end
end
fn.delete(root, 'rf')
print('ok - isolated instructions persist across lookups, corrections and review without entering prompt history')
