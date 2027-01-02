-- Float ownership, root selection, redraw and navigation in real Neovim.
local api, fn, llmfe = vim.api, vim.fn, require('llmfe')
local base, cwd = fn.tempname(), fn.getcwd()
local one, two = base .. '/one', base .. '/two'
local name = 'long-source-name-東東東東東.c'
vim.env.XDG_STATE_HOME = base .. '/state'
for _, root in ipairs({ one, two }) do
  fn.mkdir(root, 'p')
  fn.writefile({}, root .. '/.p4config')
  fn.writefile({ 'old', 'keep', 'later' }, root .. '/' .. name)
end
local jobs = {}
dofile('tests/fixtures/adapter.lua')({ request = function(req, done) jobs[req.instruction] = { req = req, done = done } end })
llmfe.setup({
  discovery = false,
})
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function open(root) vim.cmd('hide edit ' .. fn.fnameescape(root .. '/' .. name)) end
local function wait(check) assert(vim.wait(3000, check, 2), vim.inspect(llmfe.status())) end
local function phase(p) wait(function() return llmfe.status().phase == p end) end
local function first(buf) return api.nvim_buf_get_lines(buf, 0, 1, true)[1] end
local function start(label)
  llmfe.edit(label)
  wait(function() return jobs[label] end)
  return jobs[label]
end
local function result(label)
  start(label).done(nil, { edits = { { target = 'file_1', before = 'old\nkeep\nlater',
    after = 'new\nkeep\nreturn INITIAL_VALUE;' } } })
  phase('review')
  feed('<CR><BS>')
  phase('idle')
  return api.nvim_get_current_buf()
end

open(one)
local pending = start('one')
pending.req.on_output('project one activity', 'commentary')
assert(llmfe.status().activity == 'project one activity')
open(two)
assert(llmfe.status().running == 1 and not llmfe.status().activity)
vim.cmd('Llmfe history')
assert(api.nvim_win_get_config(0).footer_pos == 'left')
assert(not llmfe.status().activity and vim.trim(first(0)) == '∅')
feed('<Esc>')
pending.done(nil, { edits = {} })
phase('idle')

open(one)
local a = result('change one')
open(two)
local secret = 'sk-' .. ('z'):rep(24)
local b = result('change two ' .. secret)
for _, kind in ipairs({ 'prompts', 'activity', 'json' }) do
  local file = require('llmfe.journal').open(two, kind).path
  if vim.uv.fs_stat(file) then assert(not table.concat(fn.readfile(file)):find(secret, 1, true)) end
end
local report = llmfe.report().id
vim.cmd.cd(one)
vim.cmd('Llmfe changes')
assert(llmfe.report().id == report and fn.line('$') == 2)
feed('G<Tab>gg<Tab>')
assert(fn.line('.') == 2 and fn.getline('.'):find('✗') and fn.getline('.'):find('INITIAL_VALUE;'))
feed('<Tab>')
assert(fn.line('.') == 1)
feed('<Tab>')
local columns = vim.o.columns
vim.o.columns = 32
vim.cmd('doautocmd VimResized')
wait(function() return api.nvim_win_get_width(0) <= 28 end)
assert(api.nvim_win_get_config(0).footer_pos == 'left')
for i, glyph in ipairs({ '✓', '✗' }) do
  local row = fn.getline(i)
  assert(fn.strdisplaywidth(row) <= api.nvim_win_get_width(0), row)
  assert(row:find(glyph) and row:find('.c:' .. (i == 1 and 1 or 3), 1, true), row)
end
assert(fn.line('.') == 2)
vim.o.columns = columns
vim.cmd('Llmfe rollback')
wait(function() return vim.trim(first(0)) == '∅' end)
assert(first(a) == 'new' and first(b) == 'old')
feed('<Esc>')
assert(api.nvim_get_current_buf() == b)
vim.cmd.cd(cwd)
print('ok - project-local output, report and rollback, compact Unicode list, Tab and resize preserve focus')

-- A picker can reuse our floating window for an unsaved user buffer.
local parent = api.nvim_get_current_win()
vim.cmd('Llmfe history')
local panel, draft = api.nvim_get_current_win(), api.nvim_create_buf(true, false)
vim.bo[draft].bufhidden = 'wipe'
api.nvim_buf_set_lines(draft, 0, -1, true, { 'unsaved draft' })
api.nvim_win_set_buf(panel, draft)
vim.wait(30)
assert(api.nvim_win_is_valid(panel) and api.nvim_win_get_buf(panel) == draft)
assert(vim.bo[draft].modified and first(draft) == 'unsaved draft')
api.nvim_set_current_win(parent)
api.nvim_win_close(panel, true)
fn.delete(base, 'rf')
print('ok - closing a repurposed inspector leaves its new buffer intact')
