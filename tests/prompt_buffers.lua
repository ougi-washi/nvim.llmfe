-- Drive a real input loop so WinLeave, BufEnter and InsertLeave see the
-- same mode transitions as a buffer switch made from a floating prompt.
local fn = vim.fn
local plugin = fn.fnamemodify(vim.api.nvim_get_runtime_file('lua/llmfe/init.lua', false)[1], ':h:h:h')
local ch = fn.jobstart({
  vim.v.progpath, '--embed', '--headless', '-n', '-i', 'NONE', '-u', 'NONE',
  '--cmd', 'set rtp^=' .. fn.fnameescape(plugin),
}, { rpc = true })
local function exec(code, ...) return vim.rpcrequest(ch, 'nvim_exec_lua', code, { ... }) end
local function keys(text) assert(vim.rpcrequest(ch, 'nvim_input', text) == #text) end
local root = fn.tempname()
fn.mkdir(root, 'p')
fn.writefile({ 'prefix focus suffix', 'unchanged' }, root .. '/alpha')
fn.writefile({ 'other token remains' }, root .. '/beta')
fn.writefile({ 'third source' }, root .. '/gamma')
local win, a, b, c = unpack(exec([[
  local root = ...
  api, llmfe, calls = vim.api, require('llmfe'), {}
  vim.cmd.edit(root .. '/alpha')
  local b, c = vim.fn.bufadd(root .. '/beta'), vim.fn.bufadd(root .. '/gamma')
  vim.fn.bufload(b)
  vim.fn.bufload(c)
  vim.bo[b].buflisted, vim.bo[c].buflisted = true, true
  dofile('tests/fixtures/adapter.lua')({ request = function(req, done)
    calls[#calls + 1] = vim.json.decode(req.prompt)
    local target = req.targets[1]
    done(nil, { edits = { { target = target.id, before = target.text, after = 'revision_' .. #calls } } })
  end })
  llmfe.setup({
    root = root, key = ',a', discovery = false, memory = { persist = false },
  })
  return { api.nvim_get_current_win(), api.nvim_get_current_buf(), b, c }
]], root))

local function wait(description, check)
  local state
  local ok = vim.wait(2500, function()
    state = exec([[
      local cfg = api.nvim_win_get_config(0)
      local floats = 0
      for _, w in ipairs(api.nvim_list_wins()) do
        if api.nvim_win_get_config(w).relative ~= '' then floats = floats + 1 end
      end
      return {
        win = api.nvim_get_current_win(), buf = api.nvim_get_current_buf(), parent = cfg.win,
        mode = api.nvim_get_mode().mode, phase = llmfe.status().phase, floats = floats,
        text = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n'),
        cursor = api.nvim_win_get_cursor(0), calls = #calls,
      }
    ]])
    return check(state)
  end, 5)
  assert(ok, description .. ' ' .. vim.inspect(state))
end

local function visit(buf)
  exec([[
    local win, buf = ...
    api.nvim_set_current_win(win)
    api.nvim_win_set_buf(win, buf)
  ]], win, buf)
end
local function normal(buf, phase, window)
  wait('expected source buffer ' .. buf, function(s)
    return s.buf == buf and s.win == (window or win) and s.mode == 'n' and s.floats == 0
      and (not phase or s.phase == phase)
  end)
end
local function prompt(text, row, col)
  wait('expected draft ' .. text, function(s)
    return s.phase == 'prompt' and s.mode == 'i' and s.parent == win and s.floats == 1
      and s.text == text and vim.deep_equal(s.cursor, { row, col })
  end)
end
local function draft(text)
  keys(',a' .. text)
  prompt(text, 1, #text)
end
local function submitted(index, buf, path, word, instruction)
  keys('<CR>')
  normal(buf, 'review')
  local req = exec('return calls[...]', index)
  assert(req and req.instruction == instruction and #req.targets == 1, vim.inspect(req))
  local target = req.targets[1]
  assert(target.path == path and target.text == word and target.mode == 'characters', vim.inspect(target))
  return req
end

keys('gg0wve,afirst line<C-J>edit alpha<Left><Left>')
prompt('first line\nedit alpha', 2, 8)
visit(b)
normal(b)
keys('gg0wve,aedit beta<Left>')
prompt('edit beta', 1, 8)
visit(a)
prompt('first line\nedit alpha', 2, 8)
assert(exec('return #calls') == 0)
keys('!')
local first = 'first line\nedit alp!ha'
prompt(first, 2, 9)
submitted(1, a, 'alpha', 'focus', first)
print('ok - returning to a visual draft restores its multiline cursor and exact target')

-- Keep a refinement open while the second draft goes through review.
draft('try another')
visit(b)
prompt('edit beta', 1, 8)
submitted(2, b, 'beta', 'token', 'edit beta')
keys('<BS>')
wait('second review was not dismissed', function(s) return s.buf == b and s.phase ~= 'review' end)
visit(a)
prompt('try another', 1, 11)
local revision = submitted(3, a, 'alpha', 'focus', 'try another')
assert(revision.previous == 'revision_1' and revision.original_instruction == first)
assert(exec('return llmfe.status().variants') == 2)
keys('<CR>')
normal(a, 'idle')
assert(exec('return vim.fn.getline(1)') == 'prefix revision_3 suffix')
assert(exec('return vim.fn.getbufline(..., 1)[1]', b) == 'other token remains')
print('ok - independent drafts, review and original refinement survive buffer switches')

for _, command in ipairs({ 'Llfme! all', 'Llfme forget' }) do
  draft('discard alpha')
  visit(b)
  normal(b)
  draft('discard beta')
  if command == 'Llfme forget' then
    visit(c)
    normal(c)
  end
  exec('vim.cmd(...)', command)
  normal(command == 'Llfme forget' and c or b, 'idle')
  visit(b)
  normal(b, 'idle')
  visit(a)
  normal(a, 'idle')
end
draft('')
keys('<Up>fresh')
prompt('fresh', 1, 5)
keys('<Esc>')
normal(a, 'idle')
print('ok - cancel all and forget clear hidden prompts without submitting them')

-- A buffer picker can change the current buffer directly inside the float.
draft('picker')
exec('api.nvim_set_current_buf(...)', b)
normal(b)
draft('discard only beta')
exec("vim.cmd('Llfme!')")
normal(b)
visit(a)
prompt('picker', 1, 6)
exec('api.nvim_set_current_win(...)', win)
wait('expected to browse the source alongside its prompt', function(s)
  return s.win == win and s.buf == a and s.floats == 1
end)
visit(b)
normal(b)
visit(a)
prompt('picker', 1, 6)
keys('<Esc>')
normal(a, 'idle')
print('ok - direct buffer selection and source browsing retain the prompt')

-- Relative commands in the unlisted prompt must resolve against its source.
exec([[
  switches = 0
  api.nvim_create_autocmd('BufEnter', { buffer = ..., callback = function() switches = switches + 1 end })
]], b)
draft('buffer list')
keys('<C-O>:bnext<CR>gg')
normal(b)
assert(exec('return vim.fn.getline(1)') == 'other token remains')
assert(exec('return switches') == 1, 'buffer switch replayed destination hooks')
keys(':bprevious<CR>')
prompt('buffer list', 1, 11)
keys('<Esc>')
normal(a, 'idle')
exec([[
  vim.keymap.set('i', '<F6>', '<Cmd>bnext<CR>')
  vim.keymap.set('i', '<F7>', '<Cmd>bprevious<CR>')
]])
draft('mapped next')
keys('<F6>gg')
normal(b)
assert(exec('return vim.fn.getline(1)') == 'other token remains')
draft('mapped previous')
keys('<F7>')
prompt('mapped next', 1, 11)
keys('<Esc>')
normal(a, 'idle')
visit(b)
prompt('mapped previous', 1, 15)
keys('<Esc>')
normal(b, 'idle')
visit(a)
normal(a, 'idle')
print('ok - relative buffer commands start at the source and return to the draft')

-- Queue the next keystroke with the command, before any scheduled callbacks.
local source = exec('return vim.fn.getline(1)')
draft('stay here')
keys('<C-O>:silent! buffer 99999<CR>!')
prompt('stay here!', 1, 10)
exec('vim.wo[...].winfixbuf = true', win)
keys('<C-O>:silent! bnext<CR>?')
prompt('stay here!?', 1, 11)
exec('api.nvim_set_current_buf(...)', b)
prompt('stay here!?', 1, 11)
exec('vim.wo[...].winfixbuf = false', win)
keys('<Esc>')
normal(a, 'idle')
assert(exec('return vim.fn.getline(1)') == source)
print('ok - failed and locked switches keep focus in the draft')

draft('wipe this')
local hidden = exec('return api.nvim_get_current_buf()')
visit(b)
normal(b)
exec('api.nvim_buf_delete(..., { force = true })', hidden)
visit(a)
normal(a, 'idle')
local messages = exec("return api.nvim_exec2('messages', {output=true}).output")
assert(not messages:find('Invalid buffer id', 1, true), messages)
draft('fresh scratch')
keys('<Esc>')
normal(a, 'idle')
print('ok - wiping a hidden prompt releases it without reopening an invalid buffer')

local split = exec([[
  vim.cmd('vsplit')
  api.nvim_win_set_buf(0, ...)
  api.nvim_win_set_cursor(0, { 1, 4 })
  local split = api.nvim_get_current_win()
  vim.cmd('wincmd p')
  return split
]], b)
normal(a, 'idle')
draft('across splits')
exec('api.nvim_set_current_win(...)', split)
normal(b, nil, split)
assert(exec('return api.nvim_win_get_cursor(0)[2]') == 4, 'switching displaced the destination cursor')
exec('api.nvim_set_current_win(...)', win)
prompt('across splits', 1, 13)
keys('<Esc>')
normal(a, 'idle')
print('ok - moving focus between splits restores only the source prompt')

local tab, tabwin = unpack(exec([[
  local original = api.nvim_get_current_tabpage()
  vim.cmd('tab split')
  api.nvim_win_set_buf(0, ...)
  local result = { api.nvim_get_current_tabpage(), api.nvim_get_current_win() }
  api.nvim_set_current_tabpage(original)
  return result
]], c))
draft('across tabs')
exec('api.nvim_set_current_tabpage(...)', tab)
normal(c, nil, tabwin)
keys('gt')
prompt('across tabs', 1, 11)
keys('<Esc>')
normal(a, 'idle')

assert(exec('return #calls') == 3, 'navigation submitted a draft')
-- A review launched elsewhere can open a refinement on the draft's source.
keys('gg0wve,aoriginal<Left>')
prompt('original', 1, 7)
visit(b)
normal(b)
exec([[vim.cmd('Llfme @"alpha" revise')]])
normal(a, 'review')
draft('refine')
keys('<Esc>')
normal(a, 'review')
keys('<BS>')
normal(a, 'idle')
visit(c)
normal(c)
visit(a)
prompt('original', 1, 7)
submitted(5, a, 'alpha', 'revision_3', 'original')
keys('<BS>')
normal(a, 'idle')
print('ok - a refinement from another buffer preserves the earlier draft and selection')

visit(b)
exec('vim.wo.wrap = false; vim.wo.scrolloff = 2')
visit(a)
exec([[
  vim.wo.wrap, vim.wo.scrolloff = true, 100
  api.nvim_buf_set_lines(0, 0, -1, false, { string.rep('a', 200) })
]])
keys(',achange<CR>')
normal(a, 'review')
draft('refine')
visit(b)
normal(b)
assert(exec('return not vim.wo.wrap and vim.wo.scrolloff == 2'))
visit(a)
prompt('refine', 1, 6)
keys('<Esc><BS>')
normal(a, 'idle')
assert(exec('return vim.wo.wrap and vim.wo.scrolloff == 100'))
print('ok - switching out of a refinement preserves both buffers’ window options')

draft('remove with source')
local scratch = exec('return api.nvim_get_current_buf()')
exec('api.nvim_set_current_tabpage(...)', tab)
normal(c, nil, tabwin)
exec('api.nvim_buf_delete(..., { force = true })', a)
wait('hidden draft survived its source', function(s)
  return s.phase == 'idle' and s.buf == c and s.floats == 0
    and not exec('return api.nvim_buf_is_valid(...)', scratch)
end)
assert(exec('return #calls') == 6, 'navigation submitted a draft')
fn.jobstop(ch)
fn.delete(root, 'rf')
print('ok - switching tabs preserves drafts and wiping their source frees the scratch buffer')
