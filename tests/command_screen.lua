local fn = vim.fn
local ch = fn.jobstart({
  vim.v.progpath, '--embed', '--headless', '-n', '-i', 'NONE', '-u', 'NONE',
  '--cmd', 'set rtp^=' .. fn.fnameescape(fn.getcwd()),
}, { rpc = true, env = { XDG_STATE_HOME = fn.tempname() } })
local function exec(code) return vim.rpcrequest(ch, 'nvim_exec_lua', code, {}) end
local function keys(text) assert(vim.rpcrequest(ch, 'nvim_input', text) == #text) end
local function expect(mode, line, title)
  local seen
  local ok = vim.wait(1500, function()
    seen = exec([[
      local title = vim.api.nvim_win_get_config(0).title
      return { vim.fn.mode(), vim.fn.getcmdline(), title and vim.trim(title[1][1]) or '', vim.v.errmsg }
    ]])
    return vim.deep_equal(seen, { mode, line or '', title or '', '' })
  end, 5)
  assert(ok, vim.inspect(seen))
end

exec([[
  vim.api.nvim_set_current_line('llfme history')
  vim.cmd('runtime plugin/llmfe.lua')
  require('llmfe').setup({ key = false })
]])
keys(':llfme m<Tab>')
expect('c', 'Llfme model')
keys('<CR>')
expect('i', '', 'Provider')
keys('<Esc>:llfme! a<Tab>')
expect('c', 'Llfme! all')
keys('<CR>:')
expect('c')
assert(vim.rpcrequest(ch, 'nvim_paste', 'silent llfme model', false, -1))
expect('c', 'silent Llfme model')
keys('<CR>')
expect('i', '', 'Provider')
keys('<Esc>')
expect('n')
for _, line in ipairs({
  'echo "llfme model"', 'llfmeOther', 'Llfme explain llfme model', '%s/llfme history/change/g',
}) do
  keys(':' .. line)
  expect('c', line)
  keys('<C-C>')
  expect('n')
end
keys('/llfme model')
expect('c', 'llfme model')
keys('<C-C>')
expect('n')
fn.jobstop(ch)
print('ok - typed and pasted commands, Tab completion and unrelated command lines')
