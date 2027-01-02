local api, fn = vim.api, vim.fn
local Status = require('llmfe.statusline')
local function raw(win)
  return api.nvim_get_option_value('statusline', { scope = 'local', win = win or 0 })
end
local function grid()
  vim.cmd('redraw!')
  local cells = {}
  local row = fn.win_screenpos(0)[1] + api.nvim_win_get_height(0)
  for col = 1, vim.o.columns do cells[col] = fn.screenstring(row, col) end
  return table.concat(cells)
end
local function visible(part)
  local line = grid()
  assert(line:find(part, 1, true), line)
end

local original = vim.go.statusline
local bar = Status.new(function() error('unexpected click') end)
bar:update('⠹ 2', false)
visible('⠹ 2')
visible('[No Name]')
assert(vim.go.statusline == original)
bar:update('◆ 3  50%{1+1}.lua:80 ↗', true)
visible('◆ 3  50%{1+1}.lua:80 ↗')
bar:update('')
assert(raw() == '' and vim.go.statusline == original)
assert(not grid():find('◆'))
vim.go.statusline = 'BASE %t%=%l'
bar:update('◆ 1  file:80 ↗', true)
visible('BASE [No Name]')
vim.go.statusline = 'UPDATED %t'
visible('UPDATED [No Name]')
visible('◆ 1')
vim.wo.statusline = "%!'DYNAMIC %t ' . line('.')"
visible('DYNAMIC [No Name] 1')
visible('◆ 1')
local first = api.nvim_get_current_win()
vim.cmd('split')
visible('◆ 1')
local stl = "%!'DYNAMIC %t ' . line('.')"
assert(raw(first) == stl, raw(first))
bar:close()
assert(raw() == stl and raw(first) == stl)
assert(vim.go.statusline == 'UPDATED %t')
vim.cmd('only')
bar = Status.new(function() end)
vim.wo.statusline = 'LEFT%=%l'
vim.o.columns = 32
bar:update('⠹ 4   ◆ 1  ' .. string.rep('界', 80) .. '.lua:98 ↗', true)
visible('◆ 1')
visible(':98 ↗')
visible('LEFT')
local float = api.nvim_open_win(0, true, { width = 12, height = 2, relative = 'editor', row = 0, col = 0 })
assert(not raw(float):find('llmfe', 1, true), raw(float))
api.nvim_win_close(float, true)
visible('◆ 1')
vim.wo.statusline = 'new format'
bar:close()
assert(raw() == 'new format')
print('ok - default, dynamic and local statuslines · narrow windows · splits · literal filenames')

-- Mouse input is processed by the main loop after the Lua command returns.
local root = fn.fnamemodify(api.nvim_get_runtime_file('lua/llmfe/statusline.lua', false)[1], ':h:h:h')
local ch = fn.jobstart({
  vim.v.progpath, '--embed', '--headless', '-n', '-i', 'NONE', '-u', 'NONE',
  '--cmd', 'set rtp^=' .. fn.fnameescape(root),
}, { rpc = true })
local function exec(s) return vim.rpcrequest(ch, 'nvim_exec_lua', s, {}) end
local row = exec([[
  vim.o.mouse = 'a'
  hits, old = 0, 0
  function existing() old = old + 1 end
  vim.go.statusline = '%@v:lua.existing@Original%T'
  bar = require('llmfe.statusline').new(function() hits = hits + 1 end)
  bar:update('◆ 2  file:80 ↗', true)
  vim.cmd('redraw!')
  return vim.o.lines - 2
]])
local function click(glyph, check)
  local find = 'for x = 1, vim.o.columns do if vim.fn.screenstring(%d, x) == %q then return x end end'
  local col = exec(find:format(row + 1, glyph))
  assert(type(col) == 'number', glyph)
  for _, action in ipairs({ 'press', 'release' }) do
    vim.rpcrequest(ch, 'nvim_input_mouse', 'left', action, '', 0, row, col - 1)
  end
  assert(vim.wait(1000, function() return exec('return ' .. check) end, 5), check)
end
click('◆', 'hits == 1 and old == 0')
click('O', 'hits == 1 and old == 1')
exec("bar:close(); vim.cmd('redraw!')")
click('O', 'hits == 1 and old == 2')
print('ok - native mouse click · existing click target preserved')

exec([[
  local api = vim.api
  llmfe = require('llmfe')
  dofile('tests/fixtures/adapter.lua')({ request = function(_, cb) reply = cb end })
  llmfe.setup({
    discovery = false,
    memory = { persist = false },
  })
  local rows = {}
  for i = 1, 90 do rows[i] = 'row ' .. i end
  api.nvim_buf_set_lines(0, 0, -1, false, rows)
  api.nvim_win_set_cursor(0, { 2, 0 })
  llmfe.edit('adjust')
  api.nvim_win_set_cursor(0, { 3, 0 })
]])
assert(vim.wait(2000, function() return exec('return reply ~= nil') end, 5))
exec([[reply(nil, { edits = { { target = 'file_1', before = 'row 80', after = 'new row' } } })]])
assert(vim.wait(2000, function() return exec("return llmfe.status().phase == 'paused'") end, 5))
exec("vim.cmd('redraw!')")
click('◆', "llmfe.status().phase == 'review' and vim.fn.line('.') == 80")
assert(exec("return vim.fn.getline(80) == 'row 80' and vim.fn.winnr('$') == 1"))
exec([[
  vim.api.nvim_feedkeys(vim.keycode('<Esc>'), 'mx', false)
  vim.cmd('normal! ggV')
  vim.cmd('redraw!')
]])
click('◆', "llmfe.status().phase == 'review' and vim.fn.line('.') == 80 and vim.fn.mode() == 'n'")
exec([[vim.api.nvim_feedkeys(vim.keycode('<BS>'), 'mx', false)]])
assert(exec("return llmfe.status().phase == 'idle' and vim.fn.getline(80) == 'row 80'"))
fn.jobstop(ch)
print('ok - click navigates from line 3 to line 80 without applying')
