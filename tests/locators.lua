local api, fn, llmfe = vim.api, vim.fn, require('llmfe')
local root, lines, pending = fn.tempname(), {}, {}
fn.mkdir(root, 'p')
for i = 1, 100 do lines[i] = ('row %03d'):format(i) end
fn.writefile(lines, root .. '/source')
fn.writefile({ 'other', 'unrelated' }, root .. '/other')
vim.cmd('set lines=24 columns=90 hidden laststatus=2 signcolumn=yes nowrap number termguicolors')
vim.cmd.edit(root .. '/source')
local source, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
dofile('tests/fixtures/adapter.lua')({ request = function(req, reply) pending[req.instruction] = reply end })
llmfe.setup({
  root = root,
  key = ',a',
  discovery = false,
  memory = { persist = false },
})

local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function at(row) api.nvim_win_set_cursor(win, { row, 0 }) end
local function wait(f) assert(vim.wait(2000, f, 5), vim.inspect(llmfe.status())) end
local function phase(name) wait(function() return llmfe.status().phase == name end) end
local function start(row, name)
  at(row)
  feed((llmfe.status().running > 0 and ',ai' or ',a') .. name .. '<CR>')
  wait(function() return pending[name] end)
end
local function finish(name, row)
  pending[name](nil, { edits = { { target = 'file_1', before = lines[row], after = name } } })
end
local function screen(row)
  vim.cmd('redraw!')
  local y = row and fn.screenpos(win, row, 1).row or fn.win_screenpos(win)[1] + api.nvim_win_get_height(win)
  local cells = {}
  for x = 1, vim.o.columns do cells[x] = fn.screenstring(y, x) end
  return table.concat(cells)
end
local function markers(buf)
  local rows = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf or source, -1, 0, -1, { details = true })) do
    if m[4].line_hl_group == 'LlmfeReady' then rows[m[2] + 1] = true end
  end
  return rows
end
local function status(count, target)
  local bar
  local ok = vim.wait(800, function()
    bar = screen()
    if count == 0 then return not bar:find('◆', 1, true) end
    return bar:find('◆ ' .. count, 1, true) and bar:find(target, 1, true)
  end, 5)
  assert(ok, bar)
end

-- The only marker used to land on line 80, outside the visible window.
local tick = vim.b.changedtick
start(2, 'updated')
at(3)
finish('updated', 80)
phase('paused')
assert(fn.line('.') == 3 and fn.line('w$') < 80)
local origin = screen(2)
assert(origin:find('◆', 1, true) and origin:find('→ 80', 1, true) and origin:find(',a', 1, true), origin)
assert(markers()[2] and markers()[80])
status(1, 'source:80')
at(2)
feed(',a')
phase('review')
assert(fn.line('.') == 80 and not next(markers()))
feed('<Esc>')
phase('paused')
assert(markers()[2] and markers()[80] and screen(80):find('◆', 1, true))
status(1, 'source:80')
assert(vim.b.changedtick == tick)
feed(',a<CR>')
phase('idle')
assert(fn.getline(80) == 'updated' and not next(markers()))
status(0)
print('ok - off-screen edit · jump from origin · pause · resume at destination · accept')

at(1)
vim.cmd('normal! zt')
start(2, 'shifted')
at(3)
finish('shifted', 70)
phase('paused')
api.nvim_buf_set_lines(source, 0, 0, false, { 'inserted' })
vim.cmd('doautocmd TextChanged')
wait(function() return screen(3):find('→ 71', 1, true) end)
status(1, 'source:71')
assert(markers()[3] and markers()[71])
at(3)
feed(',a')
phase('review')
assert(fn.line('.') == 71)
feed('<BS>')
phase('idle')
assert(fn.getline(71) == lines[70] and not next(markers()))
status(0)
print('ok - both locators track inserted lines · reject clears both')

for i = 1, 5 do start(i + 3, 'task' .. i) end
vim.cmd.edit(root .. '/other')
at(2)
local other = api.nvim_get_current_buf()
for i = 5, 1, -1 do
  finish('task' .. i, 80 + i)
  wait(function() return llmfe.status().ready == 6 - i end)
  assert(api.nvim_get_current_buf() == other and fn.line('.') == 2)
end
assert(vim.tbl_count(markers()) == 10)
for i = 1, 5 do
  status(6 - i, 'source:' .. (81 + i))
  vim.cmd('Llfme')
  phase('review')
  assert(api.nvim_get_current_buf() == source and fn.line('.') == 81 + i)
  assert(api.nvim_get_current_win() == win and fn.winnr('$') == 1)
  feed('<BS>')
  assert(vim.tbl_count(markers()) == (5 - i) * 2)
end
phase('idle')
status(0)
assert(vim.deep_equal(fn.readfile(root .. '/source'), lines))
print('ok - cross-buffer visibility · reverse replies · oldest request first · independent cleanup')

-- Both files are loaded. Cancel one request at the destination, then resume its sibling.
at(1)
llmfe.edit('@other cancel')
wait(function() return pending.cancel end)
at(2)
llmfe.edit('@other elsewhere')
wait(function() return pending.elsewhere end)
at(3)
pending.cancel(nil, { edits = { { target = 'file_1', before = 'other', after = 'skip' } } })
pending.elsewhere(nil, { edits = { { target = 'file_1', before = 'unrelated', after = 'changed' } } })
wait(function() return llmfe.status().ready == 2 end)
assert(api.nvim_get_current_buf() == source and fn.line('.') == 3)
assert(screen(2):find('→ other:2', 1, true))
assert(markers(other)[1] and markers(other)[2])
vim.cmd('buffer ' .. other)
at(1)
vim.cmd('Llfme!')
assert(not markers()[1] and not markers(other)[1] and markers()[2] and markers(other)[2])
status(1, 'other:2')
at(2)
feed(',a')
phase('review')
assert(fn.expand('%:t') == 'other' and fn.line('.') == 2 and api.nvim_get_current_win() == win)
feed('<BS>')
phase('idle')
assert(not next(markers()) and not next(markers(other)) and fn.getline(2) == 'unrelated')
fn.delete(root, 'rf')
print('ok - loaded target · paired markers · targeted cancel · resume at destination')
