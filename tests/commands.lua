local fn, llmfe = vim.fn, require('llmfe')
local root, calls, cancelled = fn.tempname(), {}, {}
fn.mkdir(root, 'p')
fn.writefile({ 'first', 'second', 'third' }, root .. '/example')
vim.cmd.edit(root .. '/example')
dofile('tests/fixtures/adapter.lua')({
  request = function(req) calls[req.instruction] = req end,
  cancel = function(id) cancelled[id] = true end,
})
llmfe.setup({ key = false, root = root, discovery = false, memory = { persist = false } })

local function complete(line, expected)
  local found = fn.getcompletion(line, 'cmdline')
  table.sort(found)
  assert(vim.deep_equal(found, expected), line .. ' ' .. vim.inspect(found))
end
local actions = { 'changes', 'context', 'forget', 'history', 'model', 'report', 'rollback' }
complete('Llfme ', actions)
complete('Llfme c', { 'changes', 'context' })
complete('silent Llfme re', { 'report' })
complete('1,2Llfme ', {})
complete('Llfme! ', { 'all' })
complete('Llfme! a', { 'all' })
complete('Llfme! m', {})
complete('Llfme model ', {})
complete('Llfme other text ', {})
complete('Llfme -- ', {})

local function request(command, instruction, text)
  vim.cmd(command)
  assert(vim.wait(1500, function() return calls[instruction] end, 2), vim.inspect(llmfe.status()))
  local call = calls[instruction]
  assert(call.targets[1].text == text, vim.inspect(call.targets))
  return call.id
end
local one = request('1,2Llfme -- model', 'model', 'first\nsecond')
local two = request('Llfme model the  "a|b" data', 'model the  "a|b" data', 'first\nsecond\nthird')
local three = request('3Llfme forget nothing', 'forget nothing', 'third')
for _, action in ipairs(actions) do
  assert(not pcall(vim.cmd, '1Llfme ' .. action), action)
end
for _, command in ipairs({ 'Llfme! al', 'Llfme! all later', 'Llfme! model', '1Llfme! all' }) do
  assert(not pcall(vim.cmd, command), command)
end
assert(not next(cancelled) and llmfe.status().running == 3)
vim.cmd('Llfme! all')
assert(cancelled[one] and cancelled[two] and cancelled[three] and llmfe.status().running == 0)
assert(vim.trim(fn.execute('Llfme context   ')) == '∅')
assert(vim.tbl_count(calls) == 3 and not vim.bo.modified)
fn.delete(root, 'rf')
print('ok - grouped command completion, literal prompts, ranges and safe cancellation')
