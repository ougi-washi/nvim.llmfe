-- The progress hint is a per-request shortcut, including after other
-- requests have started or the original source has moved.
local api, fn, llmfe = vim.api, vim.fn, require('llmfe')
local root = fn.tempname()
fn.mkdir(root, 'p')
fn.writefile({ 'one alpha', 'two beta', 'three gamma', 'four delta' }, root .. '/a.txt')
fn.writefile({ 'other file' }, root .. '/b.txt')
vim.cmd.edit(root .. '/a.txt')
local source = api.nvim_get_current_buf()
local calls, cancelled = {}, {}
dofile('tests/fixtures/adapter.lua')({
  request = function(req, done)
    calls[req.instruction] = { send = req.on_output, id = req.id, done = done }
  end,
  cancel = function(id) cancelled[id] = true end,
})
local config = {
  root = root, discovery = false, memory = { persist = false },
}
vim.g.mapleader = ','
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait(check) assert(vim.wait(3000, check, 2), vim.inspect(llmfe.status())) end
local function see(text)
  return table.concat(api.nvim_buf_get_lines(0, 0, -1, true), '\n'):find(text, 1, true)
end
local function border(field, text)
  local chunks = api.nvim_win_get_config(0)[field]
  return chunks and chunks[1][1]:find(text, 1, true)
end
local function choose(name, other)
  assert(border('title', 'Requests') and see(name) and see(other))
  assert(fn.search(name, 'cw') > 0)
  feed('<CR>')
  assert(see('❯ ' .. name) and not see('❯ ' .. other))
end
local function marker(buf, line)
  for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    if mark[2] == line - 1 and mark[4].line_hl_group == 'LlmfeProgress' then
      local label = mark[4].virt_text or mark[4].virt_lines[1]
      local pieces = {}
      for _, part in ipairs(label) do pieces[#pieces + 1] = part[1] end
      return table.concat(pieces)
    end
  end
  error('missing marker on line ' .. line)
end

llmfe.setup(config)
feed('gg0wvj3l,afirst<CR>')
wait(function() return calls.first end)
assert(marker(source, 1):find(',a', 1, true))
api.nvim_win_set_cursor(0, { 2, 0 })
feed(',aisecond<CR>')
wait(function() return calls.second end)
calls.first.send('first content', 'commentary')
calls.second.send('second content', 'commentary')
api.nvim_buf_set_lines(source, 0, 0, true, { 'shift' })
api.nvim_win_set_cursor(0, { 2, 0 }) -- outside the selected character range
feed(',a')
local panel = api.nvim_get_current_buf()
assert(panel ~= source and not vim.bo.modifiable and see('first content') and not see('second content'))
assert(llmfe.status().activity == 'first content')
calls.first.send(' + more', 'commentary')
wait(function() return see('first content + more') end)
feed('<Tab><Tab>')
assert(see('first content') and not see('second content'))
vim.cmd('Llmfe history')
assert(see('first content') and see('second content'))
feed(',a')
assert(not api.nvim_buf_is_valid(panel) and api.nvim_get_current_buf() == source)
assert(vim.deep_equal(api.nvim_win_get_cursor(0), { 2, 0 }))
assert(llmfe.status().running == 2 and vim.tbl_count(calls) == 2)
feed(',a')
vim.cmd('Llmfe!')
assert(cancelled[calls.first.id] and not cancelled[calls.second.id] and llmfe.status().running == 1)
print('ok - running line follows moved extmark, targeted output and cancellation, project history remains available')

-- Visual input on a busy line still creates an independent selection.
api.nvim_win_set_cursor(0, { 3, 0 })
feed('V,athird<CR>')
wait(function() return calls.third end)
feed(',a')
choose('third', 'second')
vim.cmd('Llmfe!')
assert(cancelled[calls.third.id] and not cancelled[calls.second.id])
vim.cmd('hide edit ' .. fn.fnameescape(root .. '/b.txt'))
feed(',aifourth<CR>')
wait(function() return calls.fourth end)
calls.fourth.send('fourth content', 'commentary')
vim.cmd('hide buffer ' .. source)
api.nvim_win_set_cursor(0, { 3, 3 })
feed(',a')
panel = api.nvim_get_current_buf()
assert(see('second content') and not see('fourth content'))
calls.second.done(nil, { edits = { { target = 'file_1', before = 'two beta', after = 'TWO' } } })
wait(function() return see('+ TWO') and llmfe.status().ready == 1 end)
assert(api.nvim_get_current_buf() == panel and fn.line('.') == fn.line('$'))
feed(',a')
assert(api.nvim_get_current_buf() == source and fn.getline(3) == 'two beta')
feed(',a')
assert(llmfe.status().phase == 'review' and fn.line('.') == 3)
feed('<BS>')
assert(fn.getline(3) == 'two beta' and llmfe.status().running == 1)
vim.cmd('Llmfe! all')
print('ok - visual request on busy line, cross-buffer output, ready response keeps focus and review')

feed('ggVj,aspan<CR>')
wait(function() return calls.span end)
feed('G,ailater<CR>')
wait(function() return calls.later end)
api.nvim_win_set_cursor(0, { 2, 0 })
vim.cmd('Llmfe!')
assert(cancelled[calls.span.id] and not cancelled[calls.later.id])
vim.cmd('Llmfe! all')
api.nvim_win_set_cursor(0, { 3, 0 })

config.key = ',x'
llmfe.setup(config)
feed(',xcustom<CR>')
wait(function() return calls.custom end)
assert(marker(source, 3):find(',x', 1, true))
feed(',x')
assert(see('❯ custom') and not vim.bo.modifiable and border('title', 'model …'))
calls.custom.send('Working', 'commentary')
wait(function() return see('Working') and not border('title', 'model …') end)
feed(',x')
assert(api.nvim_get_current_buf() == source)
local columns = vim.o.columns
vim.o.columns = 32
calls.custom.send(('長'):rep(50) .. ' tail', 'commentary')
wait(function() return marker(source, 3):find('tail', 1, true) end)
local narrow = marker(source, 3)
assert(narrow:find(',x', 1, true) and fn.strdisplaywidth(narrow) <= api.nvim_win_get_width(0))
vim.o.columns = columns
vim.cmd('Llmfe! all')

-- An older pending edit must not steal the shortcut from the focused job.
config.discovery = true
llmfe.setup(config)
vim.cmd('1Llmfe older')
wait(function() return calls.older end)
vim.cmd('3Llmfe expand')
wait(function() return calls.expand end)
feed(',x')
assert(see('❯ expand') and not see('❯ older'))
calls.older.done(nil, { edits = { { target = 'file_1', before = 'shift', after = 'OLDER' } } })
local first = calls.expand
first.done(nil, { status = 'blocked', edits = {}, required_targets = { {
  path = 'b.txt', line = 1, last = 1, evidence = 'other file',
  dependency = 'reader', correction = 'change the corresponding value',
} } })
wait(function() return llmfe.status().ready == 2 and border('footer', '↵ scope') end)
assert(see('Generate  ·  scope request') and not see('Generate  ·  blocked'))
local old_enter = fn.maparg('<CR>', 'n', false, true).callback
feed('<CR>')
assert(fn.expand('%:t') == 'b.txt' and llmfe.status().approval and calls.expand == first)
feed('<CR>')
wait(function() return calls.expand ~= first end)
local other = api.nvim_get_current_buf()
assert(marker(other, 1):find(',x', 1, true))
feed(',x')
assert(see('❯ expand') and not see('❯ older'))
calls.expand.done(nil, { edits = { { target = 'file_2', before = 'other file', after = 'NEW' } } })
wait(function() return see('+ NEW') and border('footer', '↵ review') end)
old_enter()
assert(see('+ NEW') and not vim.bo.modifiable)
feed('<CR>')
assert(api.nvim_get_current_buf() == other and fn.getline(1) == 'other file' and llmfe.status().phase == 'review')
feed('<BS>')
assert(fn.getline(1) == 'other file' and llmfe.status().ready == 1)
vim.cmd('Llmfe! all')
vim.cmd('hide buffer ' .. source)
api.nvim_win_set_cursor(0, { 3, 0 })
print('ok - output follows approved target, Enter opens the pinned approval or review without accepting')

-- An empty completion releases its editor. Cancelling from that output
-- must not target another job still running on the same line.
vim.g.mapleader = ' '
config.discovery, config.key = false, '<leader>a'
llmfe.setup(config)
cancelled = {}
feed('<Space>asibling<CR>')
wait(function() return calls.sibling end)
assert(marker(source, 3):find('<Space>a', 1, true))
feed('V<Space>aempty<CR>')
wait(function() return calls.empty end)
feed('<Space>a')
choose('empty', 'sibling')
panel = api.nvim_get_current_buf()
calls.empty.done(nil, { edits = {} })
wait(function() return see('∅') and llmfe.status().running == 1 end)
feed('<CR>')
assert(api.nvim_get_current_buf() == panel)
vim.cmd('Llmfe!')
assert(api.nvim_get_current_buf() == source and not cancelled[calls.sibling.id] and llmfe.status().running == 1)
vim.cmd('Llmfe! all')
print('ok - Space leader is visible and a completed panel does not cancel the active sibling')

-- A background change can land on a still-running request. The progress
-- hint must continue opening that request. :llmfe reaches the waiting diff.
feed('<Space>arunning<CR>')
wait(function() return calls.running end)
feed('V<Space>awaiting<CR>')
wait(function() return calls.waiting end)
api.nvim_win_set_cursor(0, { 1, 0 })
calls.waiting.done(nil, { edits = { { target = 'file_1', before = 'two beta', after = 'ready' } } })
wait(function() return llmfe.status().ready == 1 end)
api.nvim_win_set_cursor(0, { 3, 0 })
feed('<Space>a')
assert(see('❯ running') and not see('❯ waiting'))
feed('<Esc>')
vim.cmd('Llmfe')
assert(llmfe.status().phase == 'review' and fn.line('.') == 3)
feed('<BS>')
vim.cmd('Llmfe! all')
print('ok - coincident running and ready markers keep both jobs reachable')

vim.cmd('Llmfe changes')
feed('<CR>')
assert(llmfe.status().decision == 'rejected')
feed('<Space>arefine<CR>')
wait(function() return calls.refine end)
feed('<Space>a')
assert(border('title', 'Output') and not border('footer', '↵ review'))
calls.refine.done(nil, { edits = { { target = 'file_1', before = 'two beta', after = 'revised' } } })
wait(function() return border('footer', '↵ review a.txt:3') end)
feed('<CR>')
assert(llmfe.status().variant == 2 and fn.getline(3) == 'two beta')
feed('<BS>')
print('ok - Output can jump to a new refinement of a previously declined edit')

config.key = false
llmfe.setup(config)
vim.cmd('Llmfe command')
wait(function() return calls.command end)
assert(fn.maparg('<Space>a', 'n') == '' and not marker(source, 3):find('<Space>a', 1, true))
vim.cmd('Llmfe history')
assert(see('❯ command') and fn.maparg('<Space>a', 'n') == '')
feed('<Esc>')
vim.cmd('Llmfe! all')
fn.delete(root, 'rf')
print('ok - output hint and toggle follow the configured key, command-only mode adds no mappings')
