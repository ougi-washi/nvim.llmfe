-- Exercise uncapped changes all the way through live Neovim buffers.
local T = dofile('tests/fixtures/native_editor.lua')
local llmfe, api, fn = T.llmfe, T.api, T.fn
local payload = ('x'):rep(17 * 1024 * 1024)
local buf = T.open('large.txt', { 'head', 'original', payload })
local n = 64
for i = 1, n do
  T.write(('side-%02d'):format(i), { 'initial' })
end
T.setup()
api.nvim_win_set_cursor(0, { 2, 0 })
vim.cmd('2LLMFE change values')
local a = T.take()
assert(not a.prompt:find('original', 1, true) and a.prompt:find('large.txt:2-2', 1, true))
local next_lines = { 'head', 'updated', payload }
a:write('large.txt', next_lines)
a:checkpoint()
T.wait(function() return fn.getline(2) == 'updated' end, 'visible selection')
assert(not llmfe.status().extra)
local original, changed = {}, {}
for i = 1, 1025 do
  original[2 * i - 1], original[2 * i] = 'original ' .. i, 'separator ' .. i
  changed[2 * i - 1], changed[2 * i] = 'changed ' .. i, original[2 * i]
end
for i = 1, n do
  a:write(('side-%02d'):format(i), { 'edited' })
end
a:finish()
T.take(true):finish('PASS')
T.idle()
assert(llmfe.status().total == n + 1 and llmfe.status().phase == 'review')
for i = 1, n do
  local path = ('side-%02d'):format(i)
  assert(T.contents(T.buffer(path)) == 'edited' and fn.readfile(T.root .. '/' .. path)[1] == 'initial')
end
assert(fn.readfile(T.root .. '/large.txt')[2] == 'original')
assert(llmfe.rollback() and fn.getline(2) == 'original' and not vim.bo[buf].modified)
for i = 1, n do
  assert(T.contents(T.buffer(('side-%02d'):format(i))) == 'initial')
end

-- A whole minified file is a single very wide diff. Only the visible
-- virtual rows should be materialized, including at a page boundary.
llmfe.edit('change the last byte')
a = T.take()
local updated = payload:sub(1, -2) .. 'z'
a:write('large.txt', { 'head', 'original', updated })
a:finish()
T.take(true):finish('PASS')
T.idle()
assert(llmfe.status().total == 1 and fn.getline(3) == updated)
T.feed('<PageDown><PageUp><BS>')
assert(fn.getline(3) == payload and not vim.bo[buf].modified)
local text = require('llmfe.view_text')
local count, row = text.index(
  text.layout(
    { linewise = true, applied = true, old = { 'left', 'ABCDEFGHIJ', 'end' }, new = { 'hi', 'abcdefghijk' } },
    0,
    2,
    4,
    2,
    true
  )
)
assert(count == 9 and row(3)[2][1] == 'EFGH' and row(5)[2][1] == 'end' and row(9)[2][1] == 'ijk')

T.open('hunks.txt', original)
llmfe.edit('change values')
a = T.take()
a:write('hunks.txt', changed)
a:finish()
T.take(true):finish('PASS')
T.idle()
assert(llmfe.status().total == 1025 and not llmfe.status().error)
T.feed('<M-Up>')
assert(llmfe.status().index == 1025 and fn.line('.') == 2049)
T.feed('<BS>')
assert(fn.getline(2049) == 'original 1025' and fn.getline(1) == 'changed 1')
assert(llmfe.rollback() and vim.deep_equal(T.lines(), original))
T.clean()
print('ok - 17 MiB live selection, 65 files and 1,025 separately reviewable changes')
