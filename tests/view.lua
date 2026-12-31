local api, fn = vim.api, vim.fn
local view = require('llmfe.view').new()
vim.cmd('set number relativenumber signcolumn=yes nowrap tabstop=4 scrolloff=8 hidden')
local buf, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
local source = {}
for n = 1, 80 do
  source[n] = '    source line ' .. n
end
api.nvim_buf_set_lines(buf, 0, -1, false, source)
vim.bo.modified = false
local tick = vim.b.changedtick
local accepted, rejected, paused, cycled = 0, 0, 0, 0
local function opts(overrides)
  return vim.tbl_extend('force', {
    win = win,
    buf = buf,
    row = 20,
    col = 0,
    end_row = 21,
    end_col = 0,
    linewise = true,
    old = { source[21] },
    new = { '    source word 21' },
    pending = function(i) return ({ [3] = 18, [4] = 23 })[i] end,
    key = ',a',
    index = 2,
    total = 5,
    variant = 1,
    variants = 1,
    actions = {
      accept = function() accepted = accepted + 1 end,
      reject = function() rejected = rejected + 1 end,
      pause = function() paused = paused + 1 end,
      cycle = function() cycled = cycled + 1 end,
    },
  }, overrides or {})
end
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function maps()
  local result = {}
  for _, key in ipairs({ 'y', 'n', '<CR>', '<BS>', '<Esc>', '<Tab>', '<C-I>', '<PageUp>', '<PageDown>' }) do
    result[key] = fn.maparg(key, 'n', false, true)
  end
  return result
end
local function screen()
  vim.cmd('redraw!')
  local rows = {}
  for y = 1, api.nvim_win_get_height(win) do
    local cells = {}
    for x = 1, api.nvim_win_get_width(win) do
      cells[x] = fn.screenstring(y, x)
    end
    rows[y] = table.concat(cells):gsub('%s+$', '')
  end
  return table.concat(rows, '\n')
end
local function has(s, pattern) assert(s:find(pattern, 1, true), 'missing ' .. pattern .. '\n' .. s) end
local function marks() return api.nvim_buf_get_extmarks(buf, view.ns, 0, -1, { details = true }) end

-- Capture the actual terminal grid, including indentation and word spans.
vim.keymap.set('n', 'y', 'yy', { silent = true })
vim.keymap.set('n', 'n', function() return 'j' end, { buf = buf, expr = true, desc = 'local' })
vim.keymap.set('x', 'y', '<Nop>', { buf = buf })
vim.keymap.set('n', '<CR>', '<Nop>', { silent = true })
vim.keymap.set('n', '<BS>', function() return 'h' end, { buf = buf, expr = true })
vim.keymap.set('n', '<Esc>', '<Cmd>echo 1<CR>', { buf = buf, remap = true })
vim.keymap.set('n', '<Tab>', function() end, { buf = buf, nowait = true })
vim.keymap.set('n', '<PageDown>', 'L', { buf = buf })
vim.cmd('noremap <buffer> <PageUp> H')
local original = maps()
vim.cmd('19,23fold')
assert(fn.foldclosed(21) > 0)
view:show(opts())
local grid = screen()
has(
  grid,
  '− 21      source line 21\n+         source word 21\n      2/5   ↵ ✓   ⌫ ✗   ,a ↻   Esc ⏸'
)
has(grid, '●')
assert(fn.foldclosed(21) == -1)
local y = fn.screenpos(win, 21, 1).row
assert(fn.screenattr(y, 18) ~= fn.screenattr(y, 11))
assert(fn.screenattr(y + 1, 18) ~= fn.screenattr(y + 1, 11))
assert(view:contains(win, buf, 20, 8) and not view:contains(win, buf, 21, 0))
assert(vim.deep_equal(maps()['<Tab>'], original['<Tab>']))
assert(vim.deep_equal(maps().y, original.y) and vim.deep_equal(maps().n, original.n))
assert(fn.maparg('y', 'x') == '<Nop>')
feed('<CR>')
feed('<BS>')
feed('<Esc>')
assert(accepted == 1 and rejected == 1 and paused == 1)
view:clear()
assert(vim.deep_equal(original, maps()))
assert(#marks() == 0 and fn.winnr('$') == 1)

-- The launch line stays visible even if the proposed edit is off-screen.
local origin = { buf = buf, row = 20, path = 'start' }
local target = { buf = buf, row = 79, path = 'start' }
view:progress(buf, origin.row, 'generating')
view:ready(origin, target, 3, ',a')
grid = screen()
has(grid, '→ 80   ,a')
has(grid, '◆')
assert(not grid:find('generating', 1, true))
local locators = marks()
assert(#locators == 2 and locators[1][2] == 20 and locators[2][2] == 79)
for _, m in ipairs(locators) do
  assert(m[4].line_hl_group == 'LlmfeReady' and vim.trim(m[4].sign_text) == '◆')
end
view:ready(origin, origin, 3, ',a')
has(screen(), '◆ 3   ,a')
assert(#marks() == 1)
view:ready(origin, { row = 7, path = 'next' }, 1, nil, 'stale')
grid = screen()
has(grid, '→ next:8')
has(grid, '! stale')
has(grid, ':LLMFE')

local second = api.nvim_create_buf(false, true)
api.nvim_buf_set_lines(second, 0, -1, false, { 'first', 'last' })
target = { buf = second, row = 1, path = 'other' }
view:ready(origin, target, 2, ',a')
has(screen(), '→ other:2   ,a')
api.nvim_buf_set_lines(second, 0, 0, false, { 'prepended' })
assert(api.nvim_buf_get_extmarks(second, view.ns, 0, -1, {})[1][2] == 2)
api.nvim_win_set_buf(win, second)
has(screen(), '◆ 2   ,a')
api.nvim_win_set_buf(win, buf)
view:show(opts())
assert(#api.nvim_buf_get_extmarks(second, view.ns, 0, -1, {}) == 0)
view:ready(origin, target, 1, ',a')
assert(vim.deep_equal(original, maps()))
assert(#api.nvim_buf_get_extmarks(buf, view.signs, 0, -1, {}) == 0)
api.nvim_buf_delete(second, { force = true })
view:clear()
assert(#marks() == 0 and vim.b.changedtick == tick)

-- Exact byte-range preview, untouched surrounding text, retry and lock.
local part = opts({
  linewise = false,
  col = 11,
  end_row = 20,
  end_col = 15,
  old = { 'line' },
  new = { 'index' },
  variant = 2,
  variants = 3,
  issue = '! match',
})
view:show(part)
grid = screen()
has(grid, 'source index 21')
has(grid, '! match')
has(grid, 'Tab ②/③')
assert(view:contains(win, buf, 20, 11) and not view:contains(win, buf, 20, 15))
assert(not view:contains(win + 1, buf, 20, 11))
feed('<Tab>')
assert(cycled == 1)
view:status(buf, 20, '…', 'Comment')
has(screen(), '…')
assert(#marks() == 1 and not view:contains(win, buf, 20, 11))
assert(vim.deep_equal(original, maps()))
view:show(opts({ stale = true }))
has(screen(), '! stale   ,a ↻')
feed('<CR>')
assert(accepted == 1)
view:show(opts({ readonly = true }))
has(screen(), '↵ 🔒')
feed('<CR>')
assert(accepted == 2) -- the owner rechecks writability on each press
view:show(opts({ new = {} }))
assert(not screen():find('+', 1, true))
has(screen(), '↵ ✓   ⌫ ✗')
assert(vim.b.changedtick == tick and not vim.bo.modified)
assert(vim.deep_equal(source, api.nvim_buf_get_lines(buf, 0, -1, false)))
view:clear()

-- Virtual diagnostics already in the buffer must stay intact, without
-- pushing the end of the preview off the screen.
local diagnostics = api.nvim_create_namespace('')
local notes, proposal = {}, {}
for i = 1, 12 do
  notes[i] = { { 'lens ' .. i, 'Comment' } }
end
for i = 1, 8 do
  proposal[i] = 'replacement ' .. i
end
api.nvim_buf_set_extmark(buf, diagnostics, 19, 0, { virt_lines = notes })
api.nvim_buf_set_extmark(buf, diagnostics, 20, 0, { virt_lines = { notes[1] } })
view:show(opts({ new = proposal }))
grid = screen()
has(grid, 'replacement 8')
has(grid, '↵ ✓')
view:clear()
assert(#api.nvim_buf_get_extmarks(buf, diagnostics, 0, -1, {}) == 2)
api.nvim_buf_clear_namespace(buf, diagnostics, 0, -1)

-- Every preview row must be on screen on some page, including BOF/EOF.
vim.cmd('split')
win = api.nvim_get_current_win()
api.nvim_win_set_height(win, 10)
vim.o.scrolloff = 999
local local_options = { win = win, scope = 'local' }
local initial_so = api.nvim_get_option_value('scrolloff', local_options)
view:show(opts({ old = vim.list_slice(source, 21, 43), end_row = 43, new = {} }))
assert(view.pages > 1)
for page = 1, view.pages do
  grid = screen()
  has(grid, '2/5   ↵ ✓   ⌫ ✗')
  has(grid, 'Pg↑↓ ' .. page .. '/' .. view.pages)
  assert(not grid:find('+', 1, true))
  if page < view.pages then feed('<PageDown>') end
end
view:clear()

-- At minimum width, the decision keys take precedence over counters.
vim.cmd('leftabove 8vsplit')
win = api.nvim_get_current_win()
view:show(opts({ new = {} }))
assert(api.nvim_win_get_width(win) == 8 and view.pages > 1)
has(screen(), '↵ ✓ ⌫ ✗')
view:clear()
vim.cmd('close')
win = api.nvim_get_current_win()

local added = {}
for i = 1, 23 do
  added[i] = '\titem_' .. i .. ';'
end
for _, row in ipairs({ 0, 20, #source }) do
  view:show(opts({ row = row, end_row = row, old = {}, new = added }))
  local before, skipped, visible = accepted, rejected, ''
  assert(view.pages > 1)
  for page = 1, view.pages do
    grid = screen()
    visible = visible .. grid
    has(grid, '↵ ✓   ⌫ ✗')
    has(grid, 'Pg↑↓ ' .. page .. '/' .. view.pages)
    feed('<CR><BS>')
    assert(accepted == before + page and rejected == skipped + page)
    if page < view.pages then feed('<PageDown>') end
  end
  for i = 1, #added do
    has(visible, '    item_' .. i .. ';')
  end
  feed('<PageUp>')
  assert(view.page == view.pages - 1)
  view:clear()
  assert(api.nvim_get_option_value('scrolloff', local_options) == initial_so)
  assert(vim.deep_equal(original, maps()))
end

-- Long virtual rows are wrapped on display-cell boundaries before paging.
local long = ('a界é'):rep(220) .. 'END_OF_EDIT'
view:show(opts({ new = { long } }))
local pieces = {}
for page = 1, view.pages do
  for _, mark in ipairs(marks()) do
    local lines = mark[4].virt_lines or {}
    for i = 1, #lines - 1 do
      local cells = 0
      for k, chunk in ipairs(lines[i]) do
        cells = cells + fn.strdisplaywidth(chunk[1])
        if k > 1 then pieces[#pieces + 1] = chunk[1] end
      end
      assert(cells <= api.nvim_win_get_width(win))
    end
  end
  if page < view.pages then feed('<PageDown>') end
end
assert(table.concat(pieces) == long)
has(screen(), 'EDIT')
local visible = (view.page - 1) * view.capacity + 1
api.nvim_win_set_height(win, 14)
view:resize()
assert(view:contains(win, buf, 20, 0))
assert((view.page - 1) * view.capacity < visible and visible <= view.page * view.capacity)

-- Late maps belong to their owner, even if cleanup happens in another buffer.
vim.keymap.set('n', '<BS>', 'k', { buf = buf })
vim.cmd('enew')
local other = api.nvim_get_current_buf()
view:clear()
view:clear()
assert(api.nvim_get_current_buf() == other and #marks() == 0)
api.nvim_buf_call(buf, function()
  assert(fn.maparg('<BS>', 'n') == 'k')
  assert(vim.deep_equal(maps()['<CR>'], original['<CR>']) and vim.b.changedtick == tick)
end)

-- Long lines still page. An undersized split requires a resize to accept.
buf = other
local prefix = ('a'):rep(1000)
source[21] = prefix .. 'value;'
api.nvim_buf_set_lines(buf, 0, -1, false, source)
vim.wo.wrap = false
api.nvim_win_set_cursor(win, { 21, 0 })
view:status(buf, 20, '● 2')
has(screen(), '●')
vim.wo.wrap = true
view:show(opts({
  col = #prefix,
  end_row = 20,
  end_col = #prefix + 5,
  linewise = false,
  old = { 'value' },
  new = { 'amount' },
}))
grid = screen()
has(grid, 'Pg↑↓')
assert(not vim.wo.wrap and api.nvim_win_get_cursor(win)[2] == #prefix)
local before = paused
api.nvim_buf_set_lines(buf, 20, 21, false, { 'edited' })
feed('<PageDown>')
assert(paused == before + 1)
view:clear()
assert(vim.wo.wrap)
api.nvim_win_set_height(win, 4)
view:show(opts({ old = { 'edited' } }))
local count = accepted
feed('<CR>')
assert(accepted == count)
api.nvim_win_set_height(win, 12)
view:resize()
feed('<CR>')
assert(accepted == count + 1)
view:clear()
print('ok - inline view')
