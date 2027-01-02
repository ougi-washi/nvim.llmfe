local llmfe, api, fn = require('llmfe'), vim.api, vim.fn
local root = fn.tempname()
fn.mkdir(root, 'p')
fn.writefile({ 'first', 'middle', 'last' }, root .. '/one')
fn.writefile({ 'other', 'target' }, root .. '/two')
vim.cmd('set laststatus=2 mouse=a hidden signcolumn=yes')
vim.cmd.edit(root .. '/one')
local callbacks = {}
dofile('tests/fixtures/adapter.lua')({ request = function(req, reply) callbacks[req.instruction] = reply end })
local config = {
  root = root,
  key = ',a',
  discovery = false,
  memory = { persist = false },
}
local function at(row) api.nvim_win_set_cursor(0, { row, 0 }) end
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait(check) assert(vim.wait(2000, check, 5), vim.inspect(llmfe.status())) end
local function phase(name) wait(function() return llmfe.status().phase == name end) end
local function start(name, scope)
  llmfe.edit((scope or '') .. name)
  wait(function() return callbacks[name] end)
  return callbacks[name]
end
local function screen(line)
  vim.cmd('redraw!')
  local cells = {}
  local y = line and fn.screenpos(0, line, 1).row or api.nvim_win_get_height(0) + 1
  for x = 1, vim.o.columns do cells[x] = fn.screenstring(y, x) end
  return table.concat(cells)
end
local function has(text, line)
  local row = screen(line)
  assert(row:find(text, 1, true), row)
end
local bar = vim.o.statusline
llmfe.setup(config)

-- Exercise every scheduled expiry, including while a request is pending.
local later, defer = {}, vim.defer_fn
vim.defer_fn = function(callback, ms)
  later[#later + 1] = { callback, ms }
end
local function expire()
  for _, item in ipairs(later) do item[1]() end
  later = {}
end
local done = start('unchanged')
expire()
assert(llmfe.status().running == 1)
at(3)
done(nil, { edits = {} })
phase('idle')
expire()
has('∅ 0', 1)
has('∅ 0')
done = start('failure')
assert(not screen(1):find('∅', 1, true))
has('⠹ 1')
at(2)
done('offline')
phase('error')
expire()
has('! offline', 3)
has('! offline')
at(3)
feed(',a<C-U>again<CR>')
wait(function() return callbacks.again end)
callbacks.again(nil, { edits = { { target = 'file_1', before = 'last', after = 'done' } } })
phase('review')
feed('<BS>')
phase('idle')
has('✓ 0   ✗ 1', 3)
assert(#later == 1 and later[1][2] == 3000)
expire()
assert(not screen(3):find('✓', 1, true) and vim.o.statusline == bar)
vim.defer_fn = defer
print('ok - empty and failed requests stay visible · retry · three-second completion')

-- A proposal can refer to a file that has never been opened.
at(1)
done = start('edit', '@two ')
at(2)
done(nil, { edits = { { target = 'file_1', before = 'target', after = 'updated' } } })
phase('paused')
has('two:2')
has('→ two:2', 1)
assert(fn.bufloaded(root .. '/two') == 0 and fn.line('.') == 2)
vim.cmd('hide edit ' .. root .. '/two')
has('◆ 1', 2)
vim.cmd('hide edit ' .. root .. '/one')
at(1)
feed(',a')
phase('review')
assert(fn.expand('%:t') == 'two' and fn.line('.') == 2)
feed('<Esc>')
vim.cmd('hide edit ' .. root .. '/one')
has('→ two:2', 1)
vim.cmd('Llfme! all')
assert(vim.o.statusline == bar and not screen(1):find('◆', 1, true))
assert(fn.readfile(root .. '/two')[2] == 'target')
print('ok - unopened file · cross-file origin · discard clears both')

done = start('second')
done('offline')
phase('error')
has('! offline')
api.nvim_buf_set_lines(0, 0, 0, false, { 'shift' })
vim.cmd('doautocmd TextChanged')
has('one:2')
has('! offline', 2)
at(2)
vim.cmd('Llfme!')
assert(vim.o.statusline == bar and not screen(2):find('! offline', 1, true))
fn.delete(root, 'rf')
print('ok - explicit dismissal removes failure')
