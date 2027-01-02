local llmfe = require('llmfe')
local api = vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/a/.git', 'p')
vim.fn.mkdir(root .. '/b/.git', 'p')
vim.env.XDG_STATE_HOME = root .. '/state'
vim.g.mapleader = ','
local function keys(s) api.nvim_feedkeys(vim.keycode(s), 'mx', false) end
local function phase(value)
  assert(vim.wait(2000, function() return llmfe.status().phase == value end, 5), vim.inspect(llmfe.status()))
end
local function file(path, lines)
  vim.fn.writefile(lines, root .. '/' .. path)
  vim.cmd.edit(root .. '/' .. path)
  return api.nvim_get_current_buf()
end
local b = file('b/x.lua', { 'b' })
local a = file('a/x.lua', { 'before', 'FOO', 'after' })
local received, cb, count = nil, nil, 0
local fake = {}
function fake.request(req, reply)
  count = count + 1
  received = vim.json.decode(req.prompt)
  cb = reply
end
dofile('tests/fixtures/adapter.lua')(fake)
llmfe.setup({})
local function prompt(instruction)
  cb = nil
  llmfe.edit(instruction)
  assert(vim.wait(1000, function() return cb ~= nil end, 5), vim.inspect(llmfe.status()))
end
local function propose(s)
  local t = received.targets[1]
  cb(nil, { edits = { { target = t.id, before = t.text, after = s } } }, 'sid')
  phase('review')
end
local function go(buf) vim.cmd('hide buffer ' .. buf) end

prompt('private-a')
go(b)
cb('offline')
phase('error')
local old = count
keys(',a<CR>')
vim.wait(120)
assert(count == old, 'retry leaked from A into B')
print('ok - retry isolation')

prompt('change b')
propose('updated b')
keys('<BS>')
go(a)
prompt('change a')
propose('updated a')
keys('<Esc>')
go(b)
vim.cmd('Llmfe forget')
phase('paused')
local records = vim.fn.glob(vim.fn.stdpath('state') .. '/llmfe/*.json', false, true)
assert(#records == 1 and vim.endswith(records[1], vim.fn.sha256(root .. '/a') .. '.json'))
go(a)
keys(',a<BS>')
phase('idle')
print('ok - forget one project, preserve other review')

api.nvim_win_set_cursor(0, { 2, 0 })
vim.cmd('normal! V')
prompt('edit')
propose('BAR')
api.nvim_buf_set_lines(a, 0, 0, false, { 'inserted', 'more' })
api.nvim_win_set_cursor(0, { 2, 0 })
keys('<CR>')
phase('paused')
assert(vim.fn.getline(4) == 'FOO')
keys(',a')
phase('review')
assert(vim.fn.line('.') == 4)
keys('<Esc>')
api.nvim_buf_set_text(a, 3, 0, 3, 0, { 'new ' })
api.nvim_buf_set_lines(a, 4, 5, false, { 'context changed' })
keys(',a')
phase('review')
assert(llmfe.status().stale)
prompt('refine')
assert(received.targets[1].text == 'new FOO')
assert(vim.json.encode(received.context):find('context changed', 1, true), vim.inspect(received))
propose('new BAR')
assert(not llmfe.status().stale)
keys('<CR>')
phase('idle')
assert(vim.fn.getline(4) == 'new BAR')
print('ok - moved hunk, column-zero insertion, fresh context and rebase')
vim.fn.delete(root, 'rf')
