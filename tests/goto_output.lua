-- Input over RPC exercises Neovim's actual mapping timeout. feedkeys with
-- 'x' drains typeahead immediately and cannot prove a single g ever runs.
local fn = vim.fn
local child = fn.jobstart({ vim.v.progpath, '--embed', '--headless', '-n', '-i', 'NONE', '-u', 'NONE',
  '--cmd', 'set rtp^=.' }, { rpc = true })
assert(child > 0)
local function exec(code) return vim.rpcrequest(child, 'nvim_exec_lua', code, {}) end
local function input(keys) vim.rpcrequest(child, 'nvim_input', keys) end
local function expect(expr)
  -- A broken prefix can wait forever for more input, blocking exec_lua.
  assert(vim.wait(2000, function()
    if not vim.rpcrequest(child, 'nvim_get_mode').blocking then return exec('return ' .. expr) end
  end, 10), expr)
end
exec([[
  api, fn, llmfe = vim.api, vim.fn, require('llmfe')
  vim.o.timeoutlen = 80
  root = fn.tempname()
  fn.mkdir(root, 'p')
  fn.writefile({ 'alpha', 'beta word', 'gamma' }, root .. '/main.txt')
  vim.cmd.edit(root .. '/main.txt')
  source, calls = api.nvim_get_current_buf(), {}
  function here() return api.nvim_get_current_buf() == source end
  function mapped() return fn.maparg('g', 'n', false, true).callback end
  function setup(key)
    dofile('tests/fixtures/adapter.lua')({ request = function(req) calls[req.instruction] = req end })
    llmfe.setup({ root = root, discovery = false, memory = { persist = false }, key = key })
  end
  setup(',a')
  vim.keymap.set('n', 'gd', function() jumped = true end)
  api.nvim_win_set_cursor(0, { 2, 0 })
  llmfe.edit('first')
]])
expect('calls.first and mapped() ~= nil')
input('gd')
expect('jumped and here()')
input('g_')
expect("here() and fn.col('.') == 9")
input('g')
input('g')
expect("here() and fn.line('.') == 1")
input('G')
expect("here() and fn.line('.') == 3")
input('2gg')
expect("here() and fn.line('.') == 2")
input('g')
expect("not here() and fn.getline(2) == '❯ first'")
input('gg')
expect("fn.line('.') == 1")
exec([[calls.first.on_output('one\ntwo\nthree', 'commentary')]])
expect([[fn.line('.') == 1 and fn.getline('$'):find('three') ~= nil]])
input('g')
expect("fn.line('.') == fn.line('$')")
exec([[calls.first.on_output('\nfour', 'commentary')]])
expect([[fn.getline('.'):find('four') ~= nil]])
input('<Esc>')
expect("here() and fn.line('.') == 2")
print('ok - real standalone g opens output and resumes follow, gg, G, counted motions and mapped gd intact')

exec([[
  api.nvim_win_set_cursor(0, { 3, 0 })
  llmfe.edit('second')
]])
expect('calls.second ~= nil')
input(':llmfe!<CR>')
expect('llmfe.status().running == 1 and mapped() ~= nil')
input('2gg')
expect("fn.line('.') == 2")
input('g')
expect("not here() and fn.getline(2) == '❯ first'")
input(':llmfe!<CR>')
expect("here() and llmfe.status().running == 0 and fn.maparg('g', 'n') == ''")
exec([[
  -- Without any longer mappings, g still needs to wait for a second key.
  vim.cmd('mapclear')
  vim.cmd('mapclear <buffer>')
  setup(',a')
  llmfe.edit('minimal')
]])
expect('calls.minimal and mapped() ~= nil')
input('gg')
expect("here() and fn.line('.') == 1")
input('2gg')
expect("here() and fn.line('.') == 2")
input('g')
expect("not here() and fn.getline(2) == '❯ minimal'")
input(',a')
expect('here()')
exec([[
  function custom() end
  vim.keymap.set('n', 'g', custom, { buffer = source })
  vim.cmd('Llmfe! all')
  assert(mapped() == custom and fn.maparg('gg', 'n') == '')
  llmfe.edit('localmap')
]])
expect('calls.localmap and mapped() == custom')
exec([[
  vim.cmd('Llmfe! all')
  vim.keymap.del('n', 'g', { buffer = source })
  vim.keymap.set('n', 'g', custom)
  llmfe.edit('globalmap')
]])
expect('calls.globalmap and mapped() == custom')
input(',a')
expect("not here() and mapped() == custom and fn.getline(2) == '❯ globalmap'")
exec([[
  vim.cmd('Llmfe! all')
  vim.keymap.del('n', 'g')
  setup(false)
  llmfe.edit('disabled')
]])
expect("calls.disabled and fn.maparg('g', 'n') == ''")
exec([[
  vim.cmd('Llmfe history')
  assert(fn.maparg('g', 'n') == '' and vim.v.errmsg == '', vim.v.errmsg)
  vim.cmd('Llmfe! all')
  fn.delete(root, 'rf')
]])
vim.rpcnotify(child, 'nvim_command', 'qa!')
assert(fn.jobwait({ child }, 3000)[1] == 0)
print('ok - parallel release, bare mappings, existing and replacement user mappings, command-only mode')
