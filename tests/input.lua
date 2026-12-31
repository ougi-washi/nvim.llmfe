-- An embedded editor processes terminal keystrokes and paste chunks separately.
local fn = vim.fn
local root = fn.fnamemodify(vim.api.nvim_get_runtime_file('lua/llmfe/init.lua', false)[1], ':h:h:h')
local ch = fn.jobstart({
  vim.v.progpath, '--embed', '--headless', '-n', '-i', 'NONE', '-u', 'NONE',
  '--cmd', 'set rtp^=' .. fn.fnameescape(root),
}, { rpc = true })
local function rpc(method, ...) return vim.rpcrequest(ch, 'nvim_' .. method, ...) end
local function exec(code) return rpc('exec_lua', code, {}) end
local function keys(text) assert(rpc('input', text) == #text) end
local function wait(test, desc) assert(vim.wait(1500, test, 5), desc) end
local function mode(m)
  wait(function() return rpc('get_mode').mode == m end, 'expected mode ' .. m)
end
local function phase(name)
  wait(function() return exec('return plugin.status().phase') == name end, name)
end
local function prompt(sequence)
  keys(sequence or ',a')
  mode('i')
  assert(exec('return vim.api.nvim_get_current_win() ~= source_win and vim.api.nvim_win_get_height(0) >= 3'))
end
local function body() return table.concat(rpc('buf_get_lines', 0, 0, -1, false), '\n') end
local function unchanged()
  mode('n')
  assert(exec([[
    return vim.api.nvim_get_current_win() == source_win and vim.api.nvim_get_current_buf() == source
      and #vim.api.nvim_list_wins() == 1 and vim.b.changedtick == tick
      and vim.fn.undotree().seq_cur == undo and vim.fn.getreg('"') == 'original'
      and vim.fn.getreg('a') == 'registered'
  ]]))
end
exec([[
  local api = vim.api
  local function clipboard() return { { 'copy', '  pasted' }, 'v' } end
  local function no_write() error('clipboard write') end
  vim.g.clipboard = {
    name = 'fixture',
    copy = { ['+'] = no_write, ['*'] = no_write },
    paste = { ['+'] = clipboard, ['*'] = clipboard },
    cache_enabled = 0,
  }
  source_win, source = api.nvim_get_current_win(), api.nvim_get_current_buf()
  api.nvim_buf_set_lines(0, 0, -1, true, { 'prefix focus suffix', 'untouched' })
  vim.bo.modified = false
  vim.fn.setreg('"', 'original')
  vim.fn.setreg('a', 'registered')
  tick, undo = vim.b.changedtick, vim.fn.undotree().seq_cur
  calls, plugin = {}, require('llmfe')
  plugin.setup({
    key = ',a',
    context_bytes = 0,
    memory = { persist = false },
    provider = { request = function(req, cb)
      calls[#calls + 1] = req
      if #calls == 1 then return cb('offline') end
      local edit = { target = 'file_1', before = req.targets[1].text, after = 'revised' .. #calls }
      cb(nil, { edits = { edit } })
    end },
  })
]])

prompt('gg0wve,a')
local height = rpc('win_get_height', 0)
local lines = { 'change this', '  αβ', '', '\tindent', ':quit', ',a', 'last line' }
assert(rpc('paste', 'change this\r\n  α', true, 1))
assert(rpc('paste', 'β\n\n\tindent\n:quit\n', true, 2))
assert(rpc('paste', ',a\nlast line', true, 3))
wait(function() return rpc('win_get_height', 0) > height end, 'prompt did not grow')
local expected = table.concat(lines, '\n')
assert(body() == expected, body())
assert(exec('return #calls') == 0)
keys('<CR>')
phase('error')
unchanged()
assert(exec('return calls[1].instruction') == expected)
assert(exec("return calls[1].targets[1].text == 'focus' and calls[1].targets[1].mode == 'characters'"))
prompt()
assert(body() == expected)
keys('<CR>')
phase('review')
unchanged()
assert(exec("return #calls == 2 and calls[2].targets[1].text == 'focus'"))
assert(exec('return calls[2].instruction') == expected)
print('ok - streamed paste · CRLF · exact selection · multiline retry')

prompt()
keys('part one<S-CR>part two<C-J>part three')
wait(function() return body() == 'part one\npart two\npart three' end, 'newline shortcuts submitted')
assert(exec('return #calls') == 2)
keys('<Esc>')
unchanged()
phase('review')
prompt()
local refinement = 'revise\n  without changing the scope'
assert(rpc('paste', refinement, true, -1))
assert(body() == refinement and exec('return #calls') == 2)
keys('<CR>')
phase('review')
assert(exec('return plugin.status().variants') == 2)
assert(exec('return calls[3].instruction') == refinement)
assert(exec("return calls[3].targets[1].text == 'focus'"))
assert(exec("return vim.json.decode(calls[3].prompt).previous == 'revised2'"))
keys('<BS>')
phase('idle')
unchanged()
print('ok - newlines · cancelled and submitted refinements preserve the review')

prompt()
local block = ('one\ntwo\n'):rep(120) .. 'last'
assert(rpc('paste', block, true, -1))
assert(body() == block and exec('return #calls') == 3)
keys('<CR>')
phase('review')
assert(exec('return calls[4].instruction') == block)
keys('<BS>')
phase('idle')
unchanged()
prompt()
keys('discard this<C-J>draft<Esc>')
phase('idle')
unchanged()
prompt()
keys('include <C-R>a')
wait(function() return body() == 'include registered' end, 'register paste failed')
keys(' <C-V>')
wait(function() return body() == 'include registered copy\n  pasted' end, 'clipboard paste failed')
assert(exec('return #calls') == 4)
keys('<CR>')
phase('review')
assert(exec('return #calls') == 5)
assert(exec('return calls[5].instruction') == 'include registered copy\n  pasted')
keys('<BS>')
phase('idle')
unchanged()
fn.jobstop(ch)
print('ok - large paste · cancellation · register and clipboard paste · source and undo preserved')
