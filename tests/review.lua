local llmfe = require('llmfe')
local api = vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.g.mapleader = ','
vim.fn.writefile({ 'begin', 'return name', 'end' }, root .. '/example.lua')
vim.cmd.edit(root .. '/example.lua')
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait_for(phase)
  assert(vim.wait(1500, function() return llmfe.status().phase == phase end, 5), vim.inspect(llmfe.status()))
end

local provider = {}
function provider.request(request, cb)
  local target = request.targets[1]
  assert(target.text == 'begin\nreturn name\nend' and target.line == nil, vim.inspect(target))
  cb(nil, { edits = { { target = target.id, before = 'name', after = 'id' } } })
end
dofile('tests/fixtures/adapter.lua')(provider)
llmfe.setup({ root = root, discovery = false, memory = { persist = false } })
api.nvim_win_set_cursor(0, { 3, 0 })
local tick = vim.b.changedtick
vim.cmd('Llmfe rename')
wait_for('review')
assert(vim.b.changedtick == tick)
assert(vim.fn.winnr('$') == 1)
feed('<CR>')
assert(vim.fn.getline(2) == 'return id', vim.fn.getline(2))
assert(vim.fn.readfile(root .. '/example.lua')[2] == 'return name')
feed('u')
assert(vim.fn.getline(2) == 'return name')
assert(llmfe.status().phase == 'idle')
print('ok - inline review')

-- Page navigation is optional, even when the whole proposal is a deletion.
local lines = { 'before' }
for i = 1, api.nvim_win_get_height(0) * 3 do
  lines[#lines + 1] = 'remove ' .. i
end
lines[#lines + 1] = 'after'
api.nvim_buf_set_lines(0, 0, -1, false, lines)
function provider.request(req, cb)
  local target = req.targets[1]
  cb(nil, { edits = { { target = target.id, before = target.text, after = '' } } })
end
local function deletion()
  vim.cmd('2,' .. (#lines - 1) .. 'Llmfe delete')
  wait_for('review')
  assert(llmfe.status().total == 1)
  assert(vim.fn.maparg('<PageDown>', 'n', false, true).callback)
end
deletion()
tick = vim.b.changedtick
feed('<PageDown><BS>')
wait_for('idle')
assert(vim.b.changedtick == tick)
deletion()
feed('<CR>')
wait_for('idle')
assert(vim.deep_equal(vim.fn.getline(1, '$'), { 'before', 'after' }))
feed('u')
assert(vim.deep_equal(vim.fn.getline(1, '$'), lines))
print('ok - multi-page deletion, reject mid-page, accept from first page, undo')

vim.cmd('enew')
local calls = 0
function provider.request(req, cb)
  calls = calls + 1
  cb(nil, { edits = {} })
end
api.nvim_buf_set_lines(0, 0, -1, false, { 'bad\255char' })
vim.cmd('Llmfe refuse')
wait_for('error')
assert(llmfe.status().error == 'binary' and calls == 0)
print('ok - binary selection blocked')
vim.fn.delete(root, 'rf')
