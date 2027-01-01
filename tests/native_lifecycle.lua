local T = dofile('tests/fixtures/native_editor.lua')
local llmfe, api, fn, uv = T.llmfe, T.api, T.fn, vim.uv
local function finish(a, id)
  a:finish('done', nil, id)
  T.take(true):finish('PASS')
  T.idle()
end
local function fresh()
  T.setup()
  if api.nvim_get_current_buf() ~= T.buffer('source.txt') then T.open('source.txt') end
end
local function start(task)
  llmfe.edit(task)
  return T.take()
end
local source = T.open('source.txt', { 'source' })
local helper = 'new/nested/helper.txt'
T.setup()
local call = start('create helper')
call:write(helper, { 'header', 'old comment', 'body' })
finish(call)
assert(llmfe.status().extra and vim.bo.modified)
T.feed('<CR>')
assert(not uv.fs_stat(T.root .. '/new'))
call = start('remove comment')
assert(fn.readfile(call.path .. '/' .. helper)[2] == 'old comment')
call:write(helper, { 'header', 'body' })
finish(call)
T.feed('<CR>')
fresh()
call = start('#' .. helper .. ' check helper')
assert(
  call.prompt:find('Read only ' .. helper, 1, true) and fn.readfile(call.path .. '/' .. helper)[2] == 'body'
)
finish(call)
assert(not uv.fs_stat(T.root .. '/new'))

-- Refine a deletion in another file. Its insertion point has no last line.
call = start('remove header')
call:write(helper, { 'body' })
finish(call)
assert(llmfe.status().extra)
T.feed(',aactually rewrite it<CR>')
call = T.take()
assert(call.prompt:find('Focus ' .. helper .. ':1 (insertion point)', 1, true), call.prompt)
call:write(helper, { 'revised', 'body' })
finish(call)
assert(llmfe.status().phase == 'review' and llmfe.status().extra and llmfe.status().variants == 2)
T.feed('<BS>')
assert(T.contents() == 'header\nbody' and vim.bo.modified)

fresh()
-- A tool can close a temporary file and remove it in a later step. The
-- final tree must not leave phantom changes for empty or no-EOL files.
call = start('use temporary files')
local scratch = { 'scratch-empty', 'scratch-line', 'scratch-plain', 'scratch-dos' }
for i, body in ipairs({ '', '\n', 'value', 'a\r\nb\r\n' }) do
  assert(fn.writefile(vim.split(body, '\n', { plain = true }), call.path .. '/' .. scratch[i], 'b') == 0)
end
call:checkpoint()
T.wait(function() return llmfe.status().total == #scratch end, 'temporary files visible')
for _, name in ipairs(scratch) do
  assert(uv.fs_unlink(call.path .. '/' .. name))
end
finish(call)
assert(llmfe.status().total == 0, vim.inspect(llmfe.status()))
for _, name in ipairs(scratch) do
  local buf = T.buffer(name)
  assert(not buf or not vim.bo[buf].modified and T.contents(buf) == '', name)
end

fresh()
-- A formatter can restore a final newline, then change its encoding.
-- Compare the intermediate version without modifying the current one.
call = start('format in stages')
local path = call.path .. '/source.txt'
assert(fn.writefile({ 'updated' }, path, 'b') == 0)
call:checkpoint()
T.wait(function() return fn.getline(1) == 'updated' and not vim.bo.endofline end)
assert(fn.writefile({ 'updated\r', '' }, path, 'b') == 0)
call:checkpoint()
T.wait(function() return vim.bo.fileformat == 'dos' and vim.bo.endofline end)
call:write('source.txt', { 'updated' })
finish(call)
assert(llmfe.status().total == 1 and llmfe.status().variants == 3 and not llmfe.status().conflict)
assert(vim.bo.fileformat == 'unix' and vim.bo.endofline and vim.bo.fixendofline)
T.feed('<Tab><Tab><M-Right>')
assert(T.contents():find('LF → CRLF', 1, true))
T.feed('<Esc><BS>')
assert(fn.getline(1) == 'source' and not vim.bo.modified and vim.bo.endofline and vim.bo.fixendofline)

-- A user owns any options they change between revisions. Undoing the
-- agent's missing newline must preserve an independent new fileformat.
call = start('preserve my options')
path = call.path .. '/source.txt'
assert(fn.writefile({ 'intermediate' }, path, 'b') == 0)
call:checkpoint()
T.wait(function() return fn.getline(1) == 'intermediate' and not vim.bo.endofline end)
vim.bo.fileformat = 'dos'
assert(fn.writefile({ 'updated' }, path, 'b') == 0)
finish(call)
assert(fn.getline(1) == 'updated' and vim.bo.fileformat == 'dos')
T.feed('<BS>')
assert(fn.getline(1) == 'source' and vim.bo.endofline and vim.bo.fileformat == 'dos' and vim.bo.modified)
vim.bo.fileformat = 'unix'

-- Withdrawing a text change and its fileformat together should leave
-- just the other hunk, with no blank decision for the reverted line.
local mixed = T.open('mixed.txt', { 'abc', 'mid', 'def' })
call = start('two edits')
call:write('mixed.txt', { 'ABC\r', 'mid\r', 'DEF\r' })
call:checkpoint()
T.wait(function() return llmfe.status().total == 2 and vim.bo.fileformat == 'dos' end)
call:write('mixed.txt', { 'abc', 'mid', 'DEF' })
finish(call)
assert(llmfe.status().total == 1 and fn.line('.') == 3 and vim.bo.fileformat == 'unix')
T.feed('<BS>')
assert(T.contents(mixed) == 'abc\nmid\ndef' and not vim.bo[mixed].modified)

call = start('no trailing newline')
assert(fn.writefile({ 'abc', 'mid', 'updated' }, call.path .. '/mixed.txt', 'b') == 0)
finish(call)
vim.bo.fileformat = 'dos'
T.feed('<BS>')
assert(T.contents(mixed) == 'abc\nmid\ndef' and vim.bo.fileformat == 'dos' and vim.bo.endofline)

fresh()
call = start('add empty files')
call:write('line.txt', { 'temporary value' })
call:checkpoint()
T.wait(function() return T.buffer('line.txt') and T.contents(T.buffer('line.txt')) == 'temporary value' end)
call:write('empty.txt', {})
call:write('line.txt', { '' })
finish(call)
assert(llmfe.status().total == 2)
for _, name in ipairs({ 'empty.txt', 'line.txt' }) do
  local buf = T.buffer(name)
  assert(buf and vim.bo[buf].modified and not uv.fs_stat(T.root .. '/' .. name))
end
T.feed('<M-Left>gg<CR><CR><BS>')
assert(not vim.bo[T.buffer('line.txt')].modified)
vim.cmd('LLMFEChanges')
T.feed('G<CR><CR>')
for i, name in ipairs({ 'empty.txt', 'line.txt' }) do
  T.open(name)
  assert(vim.bo.modified)
  vim.cmd('silent write')
  assert(uv.fs_stat(T.root .. '/' .. name).size == i - 1, name)
end

-- An async prompt cancelled without a callback cannot block the next
-- question or act on the next request if the original UI replies later.
fresh()
local prompts, callbacks = {}, {}
vim.ui.select = function(_, opts, cb)
  prompts[#prompts + 1], callbacks[#callbacks + 1] = opts.prompt, cb
end
call = start('overlap')
api.nvim_buf_set_lines(source, 0, -1, false, { 'mine' })
call:write('source.txt', { 'theirs' })
finish(call)
T.feed('<CR>')
T.wait(function() return #prompts == 1 end)
vim.cmd('LLMFE! all')
call = start('next')
local answer
call.output({
  kind = 'permission',
  title = 'Continue?',
  choices = { 'Yes', 'No' },
  reply = function(i) answer = i end,
})
T.wait(function() return #prompts == 2 end)
callbacks[1]('Use agent version', 2)
assert(T.contents(source) == 'mine' and not answer)
callbacks[2]('Yes', 1)
assert(answer == 1)
local expired = {
  kind = 'permission',
  title = 'Resolved remotely',
  choices = { 'Yes' },
  reply = function() error('expired answer forwarded') end,
}
call.output(expired)
T.wait(function() return #callbacks == 3 end)
expired.dismiss()
callbacks[3]('Yes', 1)
table.remove(callbacks)
table.remove(prompts)
vim.cmd('LLMFE! all')
fresh()
call = start('remove line file')
assert(uv.fs_unlink(call.path .. '/line.txt'))
finish(call)
T.feed('<CR>')
T.wait(function() return #prompts == 3 end)
assert(prompts[3]:find('Apply to disk?', 1, true))
vim.cmd('LLMFE! all')
callbacks[3]('Apply to disk', 2)
vim.wait(50)
assert(uv.fs_stat(T.root .. '/line.txt'))
vim.cmd('LLMFEChanges')
T.feed('<CR>')
T.wait(function() return #prompts == 4 end)
callbacks[4]('Cancel', 1)
T.feed('<Esc>')

-- Refine a secondary conversation while the first is still under review,
-- then refine it once more after the first task has completed.
fresh()
call = start('primary')
call:write('source.txt', { 'source revision' })
call:finish('done', nil, 'primary')
local review = T.take(true)
T.open('parallel.txt', { 'initial' })
call = start('parallel')
assert(not call.request.session_id)
call:write('parallel.txt', { 'one' })
call:finish('done', nil, 'other')
T.take(true):finish('PASS')
T.wait(function() return llmfe.status().running == 1 end)
T.feed(',asecond version<CR>')
call = T.take()
assert(call.request.session_id == 'other')
review:finish('PASS')
call:write('parallel.txt', { 'two' })
finish(call, 'other')
T.feed(',athird version<CR>')
call = T.take()
assert(call.request.session_id == 'other')
call:write('parallel.txt', { 'three' })
finish(call, 'other')
T.feed('<CR>')
call = start('new request')
assert(call.request.session_id == 'primary')
vim.cmd('LLMFE! all')
T.clean()
print('ok - unsaved nested files, empty files, deletion refinement, late approvals and parallel sessions')
