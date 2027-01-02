-- Exercise real decisions and native edits, including the order in which
-- collapsed spans are restored. The provider only sees the selected text.
local api, fn, llmfe = vim.api, vim.fn, require('llmfe')
local dir = fn.tempname()
local root = dir .. '/project'
vim.env.XDG_STATE_HOME = dir .. '/state'
fn.mkdir(root, 'p')
vim.g.mapleader = ','
local replacement, requested, calls = nil, nil, 0
dofile('tests/fixtures/adapter.lua')({
  request = function(req, done)
    local t = req.targets[1]
    requested, calls = t.text, calls + 1
    done(nil, { edits = { { target = t.id, before = t.text, after = replacement } } })
  end,
})
llmfe.setup({
  root = root,
  discovery = false,
  memory = { persist = false },
  semantic = function(files)
    for _, file in ipairs(files) do
      if file.path == 'pair' and file.text == 'A\nkeep\nb' then
        return { { path = file.path, line = 3, message = 'inconsistent pair' } }
      end
    end
    return {}
  end,
})

local function key(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function phase(want)
  assert(vim.wait(2000, function() return llmfe.status().phase == want end, 2), vim.inspect(llmfe.status()))
end
local function equal(a, b) assert(vim.deep_equal(a, b), vim.inspect(a) .. ' ~= ' .. vim.inspect(b)) end
local function text() return table.concat(api.nvim_buf_get_lines(0, 0, -1, true), '\n') end
local function open(name, before, after, keys)
  local path = root .. '/' .. name
  assert(fn.writefile(vim.split(before, '\n', { plain = true }), path) == 0)
  vim.cmd('hide edit ' .. fn.fnameescape(path))
  replacement = after
  if keys then key(keys) else llmfe.edit(after == '' and 'delete all' or 'change') end
  phase('review')
end
local function reopen(name, index)
  local count = calls
  vim.cmd('Llmfe changes')
  local seen = 0
  for i, row in ipairs(api.nvim_buf_get_lines(0, 0, -1, true)) do
    if row:find(' ' .. name .. ':', 1, true) then
      seen = seen + 1
      if seen == index then
        api.nvim_win_set_cursor(0, { i, 0 })
        key('<CR>')
        phase('review')
        equal(llmfe.status().index, index)
        equal(calls, count)
        return
      end
    end
  end
  error('missing change ' .. name .. ' #' .. index)
end

-- A native undo can restore a deleted range before review finishes. A
-- rollback may refuse stale input, but must never insert the old lines twice.
-- Repeated lines can make both neighbors of the gap appear unchanged.
for name, prefix in pairs({ gap = '', repeated = 'remove\n' }) do
  local original = prefix .. 'remove\nkeep\nlast'
  open(name, original, prefix .. 'keep\nLAST')
  key('<CR><Esc>u')
  phase('paused')
  equal(text(), original)
  vim.cmd('Llmfe')
  phase('review')
  key('<Up>')
  assert(llmfe.status().stale)
  key('<BS>')
  equal(text(), original)
  key('<Down><CR>')
  phase('idle')
  local partial = prefix .. 'remove\nkeep\nLAST'
  equal(text(), partial)
  local rolled = llmfe.rollback()
  equal(text(), rolled and original or partial)
end
print('ok - native undo of a deletion never duplicates restored text during rollback')

open('insert', 'a\nkeep', 'a\na\nkeep')
key('<BS>')
phase('idle')
key('ggyyp')
equal(text(), 'a\na\nkeep')
reopen('insert', 1)
assert(llmfe.status().stale)
key('<CR><Esc>')
phase('idle')
equal(text(), 'a\na\nkeep')
print('ok - inserting at a rejected gap invalidates it even with repeated neighboring lines')

-- Saving a partially accepted file changes the on-disk baseline. Returning
-- to the initial text must leave the buffer dirty if it differs from disk.
open('saved', 'one\nkeep\ntwo', 'ONE\nkeep\nTWO')
key('<CR><Esc>')
vim.cmd('silent write')
reopen('saved', 1)
key('<BS><BS>')
phase('idle')
equal(text(), 'one\nkeep\ntwo')
assert(vim.bo.modified)
equal(fn.readfile(root .. '/saved'), { 'ONE', 'keep', 'two' })
key('u')
equal(text(), 'ONE\nkeep\ntwo')
key('<C-r>')
equal(text(), 'one\nkeep\ntwo')
assert(vim.bo.modified)
print('ok - write during review, change a decision, native undo and redo')

-- File format and encoding can change without touching changedtick. Neither
-- an individual reversal nor the group rollback should hide those edits.
open('format', 'old', 'new')
key('<CR>')
phase('idle')
vim.bo.fileformat = 'dos'
reopen('format', 1)
key('<BS>')
phase('idle')
equal(text(), 'old')
assert(vim.bo.fileformat == 'dos' and vim.bo.modified)
open('encoding', 'old', 'new')
key('<CR>')
phase('idle')
vim.bo.bomb = true
assert(llmfe.rollback())
equal(text(), 'old')
assert(vim.bo.bomb and vim.bo.modified)
print('ok - restoring reviewed text preserves unsaved file options')

-- Cancelling the middle proposal must not resurrect it when reopening the
-- later decision. The retained decisions still have their original extmarks.
open('cancel', 'a\nx\nb\ny\nc', 'A\nx\nB\ny\nC')
key('<Up><CR><BS>')
phase('review')
equal(llmfe.status().index, 2)
vim.cmd('Llmfe!')
phase('idle')
equal(text(), 'a\nx\nb\ny\nC')
reopen('cancel', 2)
equal(llmfe.status().total, 2)
equal(llmfe.status().decision, 'accepted')
equal(fn.line('.'), 5)
key('<BS>')
phase('idle')
equal(text(), 'a\nx\nb\ny\nc')
print('ok - cancellation retains only decided changes, in source order')

open('pair', 'a\nkeep\nb', 'A\nkeep\nB')
key('<CR><BS>')
phase('idle')
equal(llmfe.report().final.error, 'semantic')
equal(llmfe.status().warning, 'semantic')
reopen('pair', 2)
key('<CR>')
phase('idle')
local report = llmfe.report()
equal(report.decisions, { accepted = 2, rejected = 0, remaining = 0 })
equal(report.final.semantic, 'passed')
assert(not report.final.error and not report.error and not llmfe.status().warning)
assert(not report.partial and report.status == 'unverified', vim.inspect(report))
print('ok - corrected final decisions replace the previous validation failure')

-- Deleting the last line leaves Neovim's mandatory empty line. It must
-- disappear on restoration, even after cycling through the same decision.
open('empty', 'first\nlast', '')
key('<CR>')
phase('idle')
equal(fn.getline(1, '$'), { '' })
for _, action in ipairs({ '<BS>', '<CR>', '<BS>' }) do
  reopen('empty', 1)
  assert(not llmfe.status().stale)
  key(action)
  phase('idle')
  equal(fn.getline(1, '$'), action == '<BS>' and { 'first', 'last' } or { '' })
end
assert(not vim.bo.modified)
print('ok - whole-file deletion restores exactly the previous lines')

-- At the edge of a character selection two edits can meet at one byte.
-- Review may coalesce them, but either reversal order must be lossless.
local function visual(name, before, selected, after, expected, keys, reverse)
  open(name, before, after, keys .. ',achange selected<CR>')
  equal(requested, selected)
  local total = llmfe.status().total
  for _ = 1, total do key('<CR>') end
  phase('idle')
  equal(text(), expected)
  for i = 1, total do
    reopen(name, reverse and total + 1 - i or i)
    assert(not llmfe.status().stale, vim.inspect(llmfe.status()))
    key('<BS>')
    phase('idle')
  end
  equal(text(), before)
end
visual('middle', 'left a\n\nb right', 'a\n\nb', '', 'left  right', 'gg0wv2j0', true)
vim.o.selection = 'exclusive'
visual('edge', 'left\n\na\nright', '\na\n', '\n\nb', 'left\n\n\nbright', 'ggjv2j0', false)
vim.o.selection = 'inclusive'
print('ok - adjacent visual edits preserve newlines and unselected text on undo')

replacement = 'created'
vim.cmd('Llmfe + created-file implement')
phase('review')
key('<CR>')
phase('idle')
vim.cmd('silent write')
reopen('created-file', 1)
key('<BS>')
phase('idle')
equal(api.nvim_buf_get_name(0), root .. '/created-file')
equal(text(), '')
assert(vim.bo.modified)
equal(fn.readfile(root .. '/created-file'), { 'created' })
print('ok - reverting a saved new file preserves the disk file and marks its buffer modified')
fn.delete(dir, 'rf')
