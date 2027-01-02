local llmfe, api, fn = require('llmfe'), vim.api, vim.fn
local replies = {}
dofile('tests/fixtures/adapter.lua')({ request = function(req, cb) replies[req.instruction] = cb end })
local config = {
  key = ',a',
  discovery = false,
  memory = { persist = false },
}
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait(check) assert(vim.wait(2000, check, 5), vim.inspect(llmfe.status())) end
local function at(row) api.nvim_win_set_cursor(0, { row, 0 }) end
local function active()
  local rows = {}
  for _, mark in ipairs(api.nvim_buf_get_extmarks(0, -1, 0, -1, { details = true })) do
    if mark[4].line_hl_group == 'LlmfeProgress' then rows[mark[2] + 1] = mark[4] end
  end
  return rows
end
local function timers()
  local count = 0
  for _, timer in ipairs(fn.timer_info()) do
    if timer['repeat'] == -1 then count = count + 1 end
  end
  return count
end
local function frame(row)
  vim.cmd('redraw!')
  return fn.screenstring(fn.screenpos(0, row, 1).row, 1)
end

vim.cmd('set signcolumn=yes nowrap termguicolors cursorline')
local lines = { 'first', 'short', 'middle', string.rep('long ', 60) }
for i = 5, 60 do lines[i] = tostring(i) end
api.nvim_buf_set_lines(0, 0, -1, false, lines)
vim.bo.modified = false
local tick, idle = vim.b.changedtick, timers()
llmfe.setup(config)
at(2)
vim.cmd('redraw!')
local row = fn.screenpos(0, 2, 1).row
local edge = api.nvim_win_get_width(0) - 1
local cursorline = fn.screenattr(row, edge)
feed(',afirst<CR>')
wait(function() return replies.first end)
local mark = assert(active()[2], 'missing full-line highlight at request origin')
local initial = frame(2)
assert(initial ~= ' ' and initial == vim.trim(mark.sign_text))
assert(not vim.inspect(mark.virt_text):find('generating', 1, true))
assert(vim.inspect(mark.virt_text):find('model', 1, true))
assert(fn.screenattr(row, edge) ~= cursorline, 'tint hidden under cursorline')
assert(fn.screenattr(row, edge) ~= fn.screenattr(row + 1, edge), 'no tint at right edge')
wait(function() return frame(2) ~= initial end)

at(4)
feed('V,asecond<CR>')
wait(function() return replies.second end)
assert(active()[2] and active()[4] and timers() == idle + 1)
assert(frame(4) ~= ' ', 'spinner clipped on long line')
at(60)
vim.cmd('redraw!')
local top = fn.winsaveview().topline
vim.wait(150)
assert(fn.winsaveview().topline == top and fn.line('.') == 60)
assert(vim.b.changedtick == tick and not vim.bo.modified)
api.nvim_buf_set_lines(0, 0, 0, false, { 'inserted' })
at(3)
vim.cmd('normal! zt')
local moved = frame(3)
wait(function() return frame(3) ~= moved end)
assert(active()[3] and active()[5] and not active()[2] and not active()[4])
vim.cmd('Llfme!')
assert(not active()[3] and active()[5] and timers() == idle + 1)
replies.first(nil, { edits = {} })
replies.second(nil, { edits = { { target = 'file_1', before = lines[4], after = 'shorter' } } })
wait(function() return llmfe.status().phase == 'paused' end)
assert(not next(active()) and timers() == idle)
print('ok - one shared spinner · full-width tint · scrolling · shifted anchors · independent cancellation')

at(5)
feed(',a')
wait(function() return llmfe.status().phase == 'review' end)
feed(',arefine<CR>')
wait(function() return replies.refine end)
assert(active()[5])
replies.refine('offline')
wait(function() return llmfe.status().phase == 'review' end)
assert(not next(active()) and timers() == idle)
feed('<BS>')
at(3)
feed(',aclose<CR>')
wait(function() return replies.close end)
assert(active()[3])
llmfe.setup(config)
assert(not next(active()) and timers() == idle)
print('ok - refinement · provider error · setup cleanup')

vim.wo.signcolumn = 'no'
local view = require('llmfe.view').new()
local buf = api.nvim_get_current_buf()
view:progress(buf, 2, 'searching')
local function inline()
  vim.cmd('redraw!')
  local pos = fn.screenpos(0, 3, 1)
  local cells = {}
  for x = pos.col + #fn.getline(3), pos.col + #fn.getline(3) + 20 do
    cells[#cells + 1] = fn.screenstring(pos.row, x)
  end
  return table.concat(cells)
end
local first = inline()
assert(first:find('searching', 1, true))
wait(function() return inline() ~= first end)
view:progress(buf, 2, 'reading 2 files')
assert(inline():find('reading 2 files', 1, true))
api.nvim_buf_delete(buf, { force = true })
wait(function() return timers() == idle end)
view:clear()
print('ok - inline spinner without signcolumn · stage updates · wipe cleanup')
