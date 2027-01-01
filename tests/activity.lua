-- Exercise actual progress marks, the searchable model transcript, and
-- review navigation while provider callbacks race user input.
local api, fn, llmfe = vim.api, vim.fn, require('llmfe')
local dir = fn.tempname()
local root = dir .. '/repo'
vim.env.XDG_STATE_HOME = dir .. '/state'
fn.mkdir(root, 'p')
fn.writefile({ 'old', 'same', ('long '):rep(50), 'last' }, root .. '/a.txt')
fn.writefile({ 'other' }, root .. '/b.txt')
vim.cmd.edit(root .. '/a.txt')
vim.cmd('set nowrap signcolumn=yes')
local source = api.nvim_get_current_buf()
local calls, cancelled = {}, {}
local opts = {
  root = root, discovery = false, key = ',a', provider = 'test',
  providers = { test = {
    request = function(req, done)
      assert(type(req.on_output) == 'function')
      calls[#calls + 1] = { send = req.on_output, done = done, id = req.id }
    end,
    cancel = function(id) cancelled[id] = true end,
  } },
}
llmfe.setup(opts)
local function feed(s) api.nvim_feedkeys(vim.keycode(s), 'mx', false) end
local function wait(check)
  assert(vim.wait(3000, check, 2), vim.inspect(llmfe.status()))
end
local function phase(p) wait(function() return llmfe.status().phase == p end) end
local function request(command)
  local n = #calls
  vim.cmd(command)
  wait(function() return #calls > n end)
  return calls[n + 1]
end
local function buffer() return table.concat(api.nvim_buf_get_lines(0, 0, -1, true), '\n') end
local function mark(row)
  for _, m in ipairs(api.nvim_buf_get_extmarks(source, -1, 0, -1, { details = true })) do
    if m[2] == row - 1 and m[4].line_hl_group == 'LlmfeProgress' then
      return m[4].virt_text or m[4].virt_lines[1], m[4]
    end
  end
  return {}
end
local function shows(row, value)
  wait(function()
    local first = mark(row)[1]
    return first and first[1]:find(value, 1, true) ~= nil
  end)
end
local function has(text) return buffer():find(text, 1, true) end

local first = request('LLMFE @*.txt update')
shows(1, 'test')
assert(not llmfe.status().activity:find('generating'))
first.send('checking ', 'commentary')
first.send('two files.\n', 'commentary')
shows(1, 'checking two files.')
first.send('hidden thought', 'reasoning')
first.send('tool data', 'tool')
local payload = [[{"edits":[{"before":"other","after":"first\nreturn \"\u6771\ud83d\ude00\";","target":"file_2"}]}]]
for i = 1, #payload do first.send(payload:sub(i, i)) end
shows(1, '+ b.txt  return "東😀";')
assert(mark(1)[1][2] == 'Added')
assert(vim.fn.getline(1) == 'old' and not vim.bo.modified)
vim.cmd('LLMFEHistory')
assert(not vim.bo.modifiable and not vim.bo.modeline and not vim.bo.swapfile and not vim.bo.undofile)
assert(has('checking two files.') and has('return "東😀";') and has('❯ @*.txt update'))
assert(not has('hidden thought') and not has('tool data') and not has('{"edits"'))
local panel = api.nvim_get_current_buf()
api.nvim_win_set_cursor(0, { 2, 3 })
first.send('Working.', 'commentary')
wait(function() return has('Working.') end)
assert(vim.deep_equal(api.nvim_win_get_cursor(0), { 2, 3 }))
first.done(nil, payload)
phase('paused')
wait(function() return has('+ first') and has('edit  b.txt') end)
assert(panel == api.nvim_get_current_buf() and not vim.bo.modifiable)
feed('<Esc>')
assert(not api.nvim_buf_is_valid(panel) and api.nvim_get_current_buf() == source)
vim.cmd('LLMFE')
phase('review')
assert(fn.expand('%:t') == 'b.txt')
feed('<BS>')
phase('idle')
print('ok - streamed output across byte and escape boundaries, correct target, history without focus theft')

vim.cmd('hide buffer ' .. source)
api.nvim_win_set_cursor(0, { 3, 0 })
local delayed = request('3LLMFE long line')
delayed.send(('長'):rep(5000) .. ' tail', 'commentary')
shows(3, 'tail')
local line, detail = mark(3)
assert(detail.virt_lines and fn.strdisplaywidth(line[1][1]) <= api.nvim_win_get_width(0))
local secret = 'sk-' .. ('z'):rep(24)
delayed.send('\n' .. secret, 'commentary')
shows(3, '[redacted]')
assert(not llmfe.status().activity:find(secret, 1, true))
vim.cmd('LLMFE! all')
assert(cancelled[delayed.id])
delayed.send('late', 'commentary')
delayed.done(nil, { edits = {} })
vim.wait(15)
phase('idle')
assert(#mark(3) == 0)
llmfe.setup(opts)
vim.cmd.edit(root .. '/b.txt')
vim.cmd('LLMFEHistory')
assert(has('checking two files.') and has('edit  b.txt') and has('cancelled'))
assert(not has('hidden thought') and not has('late') and not has(secret))
vim.cmd('LLMFEForget')
assert(fn.expand('%:t') == 'b.txt')
vim.cmd('LLMFEHistory')
assert(vim.trim(buffer()) == '∅')
feed('q')
print('ok - long-line output, secret filtering, cancellation races, persistent project history, forget')

local function result(req, before, after)
  req.done(nil, { edits = { { target = 'file_1', before = before, after = after } } })
end
local b = request('LLMFE first')
result(b, 'other', 'changed')
phase('review')
feed('<CR>')
vim.cmd('hide buffer ' .. source)
local a = request('LLMFE second')
vim.cmd('LLMFEChanges')
assert(fn.getline('.'):find('b.txt:1', 1, true))
result(a, 'old', 'new')
wait(function() return has('a.txt:1') end)
assert(fn.getline('.'):find('b.txt:1', 1, true))
feed('<CR>')
phase('review')
assert(fn.expand('%:t') == 'b.txt' and llmfe.status().decision == 'accepted')
feed('<Left><Up>')
assert(fn.getline('.'):find('a.txt:1', 1, true))
feed('<Down>')
assert(fn.getline('.'):find('b.txt:1', 1, true))
feed('<Up><CR>')
phase('review')
assert(fn.expand('%:t') == 'a.txt' and not llmfe.status().decision)
feed('<BS>')
phase('idle')
assert(llmfe.status().ready == 0)
print('ok - an arriving review never moves list selection or resurrects completed siblings')

local function ordinary_arrows()
  feed('gg0<Down><Right>')
  assert(api.nvim_get_current_buf() == source and vim.deep_equal(api.nvim_win_get_cursor(0), { 2, 1 }))
  feed('<Up><Left>')
  assert(api.nvim_get_current_buf() == source and vim.deep_equal(api.nvim_win_get_cursor(0), { 1, 0 }))
end

local batch = request('LLMFE two edits')
result(batch, buffer(), buffer():gsub('old', 'OLD'):gsub('last', 'LAST'))
phase('review')
feed('<Esc>')
phase('paused')
ordinary_arrows()
feed(',a')
phase('review')
feed('<CR>')
vim.cmd('LLMFE! all')
ordinary_arrows()
vim.cmd('LLMFEChanges')
assert(has('✓ a.txt:1') and not has('● a.txt:4'))
feed('<CR><BS>')
phase('idle')
ordinary_arrows()
assert(fn.getline(1) == 'old' and fn.getline(4) == 'last')
print('ok - cancel discards outstanding proposals and retains reviewed changes')

api.nvim_buf_set_lines(0, 0, -1, true, { 'one', '', '' })
local move = request('LLMFE move text')
result(move, buffer(), '\n\ntwo')
phase('review')
feed('<Down><BS><CR>')
assert(llmfe.status().error == 'deletion' and fn.getline(1) == 'one')
vim.cmd('LLMFE! all')
fn.delete(dir, 'rf')
print('ok - out-of-order rejection cannot bypass whole-file deletion check')
