local T = dofile('tests/fixtures/native_editor.lua')
local llmfe, api, fn = T.llmfe, T.api, T.fn
local main = T.open('main.txt', { 'x', 'y', 'z' })
T.write('other.txt', { 'unchanged' })
T.write('info.txt', { ('context'):rep(50000) })
api.nvim_buf_set_lines(main, 1, 2, true, { 'y unsaved' })
T.setup({
  memory = { persist = true, instructions = 'Use small diffs', conventions = { 'No tabs' } },
}, { provider = 'codex', model = 'example', effort = 'high', fast = false })
api.nvim_win_set_cursor(0, { 2, 0 })
vim.cmd('2Llmfe #info.txt fix')
local a = T.take()
assert(a.prompt:find('Focus main.txt:2-2', 1, true) and a.prompt:find('Read only info.txt', 1, true))
assert(a.prompt:find('Use small diffs', 1, true) and a.prompt:find('No tabs', 1, true))
assert(not a.prompt:find('unsaved') and not a.prompt:find('context') and not a.prompt:find('JSON'))
assert(
  a.adapter.config.model == 'example' and a.adapter.config.effort == 'high' and a.adapter.config.fast == false
)
assert(fn.readfile(a.path .. '/main.txt')[2] == 'y unsaved')
a.output({ kind = 'activity', action = 'reading', detail = 'main.txt:2', path = 'main.txt' })
T.wait(function() return llmfe.status().activity:find('reading  main.txt:2', 1, true) end)
T.feed(',a')
T.wait(function() return T.contents():find('reading  main.txt:2', 1, true) end)
T.feed('<Esc>')
assert(api.nvim_get_current_buf() == main)
a:write('main.txt', { 'x', 'Y', 'z' })
a:checkpoint()
T.wait(function() return T.contents(main) == 'x\nY\nz' end, 'live')
assert(llmfe.status().decision == nil and llmfe.status().running == 1)
assert(fn.readfile(T.root .. '/main.txt')[2] == 'y')
a:write('other.txt', { 'OTHER' })
a:checkpoint()
T.wait(function() return T.buffer('other.txt') and T.contents(T.buffer('other.txt')) == 'OTHER' end)
local other = T.buffer('other.txt')
assert(vim.bo[other].modified and fn.readfile(T.root .. '/other.txt')[1] == 'unchanged')
-- Simulate missing terminal file events from a child. The mandatory final
-- scan must still discover the file and supply the actual diff to review.
a:write('folder/new.txt', { 'brand new' })
a:finish('Generator claims success.')
local r = T.take(true)
assert(not r.prompt:find('Generator claims') and r.prompt:find('fix', 1, true))
assert(r.adapter ~= a.adapter and r.patch and T.contents(T.buffer('folder/new.txt')) == 'brand new')
local patch = table.concat(fn.readfile(r.patch), '\n')
assert(patch:find('-y unsaved', 1, true) and patch:find('+Y', 1, true))
r:finish(
  'WHY main.txt:2 | lower case → capital | main.txt:2\nWHY other.txt:1 | consistency → update | ?\nPASS'
)
T.idle()
if llmfe.status().phase == 'paused' then vim.cmd('Llmfe') end
local status = llmfe.status()
assert(status.phase == 'review' and status.total == 3 and not status.error, vim.inspect(status))
assert(llmfe.report().reviews.independent == 'reviewed')
local rendered = table.concat(require('llmfe.report').lines(llmfe.report()), '\n')
assert(
  rendered:find('workspace %d+ ms', 1)
    and rendered:find('read %d+ B', 1)
    and rendered:find('private %d+ B', 1)
    and rendered:find('%d+ changed', 1),
  rendered
)
assert(not vim.uv.fs_stat(T.root .. '/folder'))
T.feed('<Left>')
assert(
  T.contents():find('● + folder/new.txt', 1, true) and T.contents():find('lower case → capital', 1, true),
  T.contents()
)
assert(not T.contents():find('accepted'))
api.nvim_win_set_cursor(0, { 2, 0 })
T.feed('<CR>')
assert(api.nvim_get_current_buf() == main and fn.line('.') == 2)
T.feed('<Esc><Down>')
assert(llmfe.status().phase == 'paused' and api.nvim_get_current_buf() == main and fn.line('.') == 3)
T.feed('<Up>,a<Down>')
assert(api.nvim_get_current_buf() == other)
T.feed('<Esc>')
assert(llmfe.status().phase == 'paused' and fn.maparg('<Up>', 'n') == '')
vim.cmd('Llmfe')
T.feed('<Up>')
assert(api.nvim_get_current_buf() == main)
local marks = vim.inspect(api.nvim_buf_get_extmarks(main, -1, 0, -1, { details = true }))
assert(marks:find('lower case → capital', 1, true) and not marks:find('✓ verified', 1, true), marks)
T.feed('<CR>')
assert(api.nvim_get_current_buf() == other and llmfe.status().extra)
T.feed('<BS>')
assert(T.contents(other) == 'unchanged' and not vim.bo[other].modified)
T.feed('<CR>')
assert(llmfe.status().phase == 'idle')
for _, buf in ipairs({ main, other, T.buffer('folder/new.txt') }) do
  api.nvim_buf_call(buf, function()
    for _, key in ipairs({ '<Left>', '<Right>', '<Up>', '<Down>' }) do
      assert(fn.maparg(key, 'n') == '', 'review shortcut leaked ' .. key)
    end
  end)
end
vim.cmd('Llmfe changes')
assert(
  T.contents():find('✓ main.txt', 1, true) and T.contents():find('✗ + other.txt', 1, true),
  T.contents()
)
T.feed('<Esc>')
assert(llmfe.rollback())
assert(T.contents(main) == 'x\ny unsaved\nz' and vim.bo[main].modified)
assert(not vim.uv.fs_stat(T.root .. '/folder'))
print('ok - incremental live buffers, diffs, decisions, navigation, disk safety, rollback and evidence')
T.clean()
