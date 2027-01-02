local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function id(i) return 's' .. vim.fn.sha256(root .. i):sub(1, 11) end
local main, called, input, first, second = id(0), id(1), id(2), id(3), id(4)
local main_path, other_path = root .. '/' .. main, root .. '/' .. called
vim.fn.writefile({ input, second }, main_path)
vim.fn.writefile({ first, input, second }, other_path)
vim.cmd.edit(main_path)
local origin, pending = api.nvim_get_current_buf(), {}
local function wait(fn) assert(vim.wait(2000, fn, 2), vim.inspect(llmfe.status())) end
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function screen()
  vim.cmd('redraw!')
  local rows = {}
  for y = 1, api.nvim_win_get_height(0) do
    local cells = {}
    for x = 1, api.nvim_win_get_width(0) do cells[x] = vim.fn.screenstring(y, x) end
    rows[y] = table.concat(cells)
  end
  return table.concat(rows, '\n')
end
local function visible(...)
  local grid = screen()
  for _, text in ipairs({ ... }) do assert(grid:find(text, 1, true), text .. '\n' .. grid) end
end
local function request()
  local n = #pending
  vim.cmd('1Llmfe change value')
  wait(function() return #pending > n end)
  return pending[#pending]
end
local function need(req, path, line, evidence)
  req.done(nil, { status = 'blocked', edits = {}, required_targets = { {
    path = path, line = line, last = line, evidence = evidence,
    dependency = 'reader', correction = 'change the corresponding value',
  } } })
end
local provider = {
  request = function(req, done)
    pending[#pending + 1] = { id = req.id, body = vim.json.decode(req.prompt), done = done }
  end,
}
dofile('tests/fixtures/adapter.lua')(provider)
llmfe.setup({ root = root, memory = { persist = false } })
local function waiting() wait(function() return llmfe.status().approval end) end
local function phase(p) wait(function() return llmfe.status().phase == p end) end
local tick = vim.b.changedtick
local req = request()
need(req, called, 2, input)
waiting()
assert(vim.fn.bufloaded(other_path) == 0 and #pending == 1)
visible('scope  ' .. called .. ':2–2', '2  ' .. input, 'Enter allow', '⌫ stop')
assert(llmfe.report().required_targets[1].dependency == 'reader')
feed('<Right>')
local log = table.concat(api.nvim_buf_get_lines(0, 0, -1, true), '\n')
assert(log:find(called .. ':2', 1, true) and log:find('change the corresponding value', 1, true), log)
feed('<Esc>')
phase('review')
visible('scope  ' .. called .. ':2–2', 'Enter allow')
assert(#pending == 1 and vim.fn.bufloaded(other_path) == 0)
feed('<Esc>')
phase('paused')
assert(vim.fn.maparg('<CR>', 'n') == '' and vim.fn.maparg('<Right>', 'n') == '')
vim.cmd('Llmfe')
phase('review')
feed('<BS>')
phase('error')
assert(#pending == 1 and vim.b.changedtick == tick and vim.fn.bufloaded(other_path) == 0)
req = request()
need(req, called, 2, input)
waiting()
vim.fn.writefile({first, 'moved', input, second}, other_path)
feed('<CR>')
phase('error')
assert(llmfe.status().error == 'stale' and #pending == 2)
vim.fn.writefile({first, input, second}, other_path)
req = request()
need(req, called, 2, 'invented')
phase('error')
assert(not llmfe.status().approval and llmfe.status().error == 'evidence')
req = request()
need(req, called, 2, input)
waiting()
feed('<CR>')
wait(function() return #pending == 5 end)
local approved = pending[5]
assert(approved.id == req.id)
local t = approved.body.targets[2]
assert(t.path == called and t.line == 2 and t.text == input and t.id == 'file_2')
assert(approved.body.targets[1].text == input and approved.body.approved[1].path == called)
approved.done(nil, { edits = {
  { target = 'file_1', before = input, after = 'value' },
  { target = 'file_2', before = input, after = 'value' },
} })
phase('review')
assert(vim.b.changedtick == tick)
feed('<CR><CR>')
phase('idle')
assert(api.nvim_buf_get_lines(origin, 0, 1, true)[1] == 'value' and vim.fn.getline(2) == 'value')
assert(vim.fn.getline(1) == first and vim.fn.getline(3) == second)
assert(vim.fn.readfile(main_path)[1] == input and vim.fn.readfile(other_path)[2] == input)
vim.cmd('Llmfe rollback')
assert(vim.fn.getline(2) == input and api.nvim_buf_get_lines(origin, 0, 1, true)[1] == input)
vim.cmd('hide buffer ' .. origin)
req = request()
need(req, main, 2, second)
waiting()
assert(api.nvim_get_current_buf() == origin and vim.fn.line('.') == 2)
visible('scope  ' .. main .. ':2–2', second)
feed('<CR>')
wait(function() return #pending == 7 end)
assert(pending[7].body.targets[2].text == second)
pending[7].done(nil, { edits = {
  { target = 'file_1', before = input, after = 'a' }, { target = 'file_2', before = second, after = 'b' },
} })
phase('review')
feed('<CR><CR>')
assert(vim.deep_equal(vim.fn.getline(1, '$'), { 'a', 'b' }))
assert(llmfe.rollback())
assert(vim.deep_equal(vim.fn.getline(1, '$'), { input, second }))
local unopened = id(8)
vim.fn.writefile({ first, 'keep', second }, root .. '/' .. unopened)
req = request()
req.done(nil, { edits = {}, required_targets = {
  { path = unopened, line = 1, last = 1, evidence = first, dependency = 'one', correction = 'fix' },
  { path = unopened, line = 3, last = 3, evidence = second, dependency = 'two', correction = 'fix' },
} })
waiting()
visible('1/2', '1  ' .. first)
local old_enter = vim.fn.maparg('<CR>', 'n', false, true).callback
feed('<CR>')
old_enter()
visible('2/2', '3  ' .. second)
assert(vim.fn.bufloaded(root .. '/' .. unopened) == 0 and #pending == 8)
feed('<CR>')
wait(function() return #pending >= 9 or llmfe.status().phase == 'error' end)
assert(pending[9], vim.inspect(llmfe.status()))
local accepted = pending[9].body.targets
assert(accepted[2].text == first and accepted[3].text == second)
vim.cmd('Llmfe!')
print('ok - exact scope source · advance without applying · declined / changed source')

-- A background reply waits for an explicit jump. Loaded files show their
-- unsaved contents and each approval moves to the next requested range.
local other = vim.fn.bufnr(other_path)
local unsaved = 'change still unsaved'
api.nvim_buf_set_lines(other, 1, 2, true, { unsaved })
req = request()
vim.cmd('enew')
local away = api.nvim_get_current_buf()
req.done(nil, { required_targets = {
  { path = called, line = 2, last = 3, evidence = unsaved, dependency = 'one', correction = 'fix' },
  { path = main, line = 2, last = 2, evidence = second, dependency = 'two', correction = 'fix' },
} })
phase('paused')
assert(api.nvim_get_current_buf() == away and vim.fn.maparg('<CR>', 'n') == '')
vim.cmd('Llmfe')
phase('review')
assert(api.nvim_get_current_buf() == other and vim.fn.line('.') == 2)
visible(called .. ':2–3', unsaved, second, '1/2')
assert(llmfe.status().index == 1 and llmfe.status().total == 2)
feed('<Esc>')
phase('paused')
feed('<Leader>a')
phase('review')
visible(called .. ':2–3', unsaved, second, '1/2')
feed('<CR>')
assert(api.nvim_get_current_buf() == origin and vim.fn.line('.') == 2)
visible(main .. ':2–2', '2/2')
assert(llmfe.status().index == 2 and llmfe.status().total == 2)
feed('<BS>')
phase('error')
assert(#pending == 10 and api.nvim_buf_get_lines(other, 1, 2, true)[1] == unsaved)
assert(vim.fn.readfile(other_path)[2] == input)
print('ok - background scope waits · jump across live buffers · preserve unsaved source')

local long, lines = id(9), {}
for i = 1, 27 do lines[i] = 'source ' .. i end
lines[4] = ('abcd'):rep(120) .. ' END'
vim.fn.writefile(lines, root .. '/' .. long)
req = request()
req.done(nil, { required_targets = { {
  path = long, line = 4, last = 27, evidence = 'abcd', dependency = 'one', correction = 'fix',
} } })
waiting()
visible('Pg↑↓', long .. ':4–27', ' END')
feed('<PageDown>')
visible('27  source 27', 'Enter allow')
feed('<Right><Esc>')
visible('27  source 27', 'Enter allow')
feed('<PageUp><Esc>')
phase('paused')
vim.fn.writefile({ long }, root .. '/.ignore')
vim.cmd('Llmfe')
phase('error')
assert(llmfe.status().error == 'excluded' and #pending == 11)
assert(vim.fn.bufloaded(root .. '/' .. long) == 0 and vim.fn.maparg('<CR>', 'n') == '')
print('ok - numbered wrapped source · no file load · revoke consent on ignore change')

-- Falling back to an inline snapshot protects buffers that would otherwise
-- be wiped on hide. A changed live target invalidates that preview too.
vim.bo.bufhidden = 'wipe'
req = request()
need(req, called, 2, unsaved)
waiting()
assert(api.nvim_get_current_buf() == origin and api.nvim_buf_is_loaded(origin))
visible(called .. ':2–2', '2  ' .. unsaved)
api.nvim_buf_set_lines(other, 1, 2, true, { 'newer version' })
feed('<CR>')
phase('error')
assert(llmfe.status().error == 'stale' and #pending == 12)
assert(api.nvim_buf_is_loaded(origin) and api.nvim_buf_get_lines(other, 1, 2, true)[1] == 'newer version')
vim.bo.bufhidden = ''

local tall = id(10)
lines[4] = 'source 4'
vim.fn.writefile(lines, root .. '/' .. tall)
local loaded = vim.fn.bufadd(root .. '/' .. tall)
vim.fn.bufload(loaded)
req = request()
req.done(nil, { required_targets = { {
  path = tall, line = 4, last = 27, evidence = 'source 4', dependency = 'one', correction = 'fix',
} } })
waiting()
assert(api.nvim_get_current_buf() == loaded and vim.fn.line('.') == 4)
visible('Pg↑↓', tall .. ':4–27', 'source 4')
feed('<PageDown>')
assert(vim.fn.line('.') > 4)
visible('source 27', 'Enter allow')
local page_row = vim.fn.line('.')
feed('<Right><Esc>')
assert(vim.fn.line('.') == page_row)
visible('source 27', 'Enter allow')
feed('<Esc>')
phase('paused')
api.nvim_buf_set_lines(loaded, 7, 8, true, { 'edited' })
vim.cmd('Llmfe')
phase('error')
assert(llmfe.status().error == 'stale' and #pending == 13)
assert(vim.fn.getline(8) == 'edited' and vim.fn.maparg('<PageDown>', 'n') == '')
print('ok - protect wipe-on-hide buffers · page live source · stale consent on resume')

-- A plugin can redirect the jump from a BufEnter hook. Never attach
-- decision keys to an unrelated destination or approve a hidden target.
vim.cmd('hide buffer ' .. origin)
req = request()
api.nvim_create_autocmd('BufEnter', {
  buffer = other, once = true,
  callback = function() vim.cmd('hide enew') end,
})
need(req, called, 2, 'newer version')
phase('error')
assert(llmfe.status().error == 'buffer' and #pending == 14)
assert(api.nvim_get_current_buf() ~= other and vim.fn.maparg('<CR>', 'n') == '')
vim.fn.delete(root, 'rf')
print('ok - redirected preview never binds an unrelated buffer')
