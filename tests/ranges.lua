local range = require('llmfe.range')
local api = vim.api
local buf = api.nvim_get_current_buf()
api.nvim_buf_set_lines(buf, 0, -1, false, { 'αβ東abc', '\tindented', '', 'tail' })
local function capture(keys)
  api.nvim_win_set_cursor(0, { 1, 0 })
  vim.cmd('normal! ' .. keys)
  local o = assert(range.capture())
  vim.cmd('normal! ' .. vim.keycode('<Esc>'))
  return o
end
local a = capture('llvhh')
assert(a.text == 'αβ東', vim.inspect(a))
vim.o.selection = 'exclusive'
assert(capture('vll').text == 'αβ')
vim.o.selection = 'inclusive'
local b = capture('jVj')
assert(b.text == '\tindented\n', vim.inspect(b))
api.nvim_buf_set_lines(buf, 0, 0, false, { 'unrelated' })
local live = assert(range.position(a.span))
assert(live.row == 1 and live.col == 0 and live.end_col == 7)
assert(vim.deep_equal(range.read(live), { 'αβ東' }))
range.apply(live, { 'γ' })
assert(vim.fn.getline(2) == 'γabc')
vim.cmd('silent undo')
assert(vim.fn.getline(2) == 'αβ東abc')
local c = assert(range.position(b.span))
assert(c.row == 2 and c.end_row == 4)
range.apply(c, { 'replaced' })
assert(
  vim.deep_equal(api.nvim_buf_get_lines(0, 0, -1, false), { 'unrelated', 'αβ東abc', 'replaced', 'tail' })
)
vim.cmd('silent undo')
assert(vim.fn.getline(3) == '\tindented')
range.clear()
print('ok - UTF-8, moving anchors and undo')

api.nvim_buf_set_lines(buf, 0, -1, false, { 'abc', 'def', '', 'ghi' })
assert(capture('lv$').text == 'bc\n')
assert(capture('lv$o').text == 'bc\n')
assert(capture('lvl').text == 'bc')
assert(capture('jjv').text == '\n')
assert(capture('Gv$').text == 'ghi')
vim.o.selection = 'exclusive'
assert(capture('lv$').text == 'bc')
assert(capture('lvj0').text == 'bc\n')
vim.o.selection = 'inclusive'
range.clear()
print('ok - exact newline and EOF selections')
