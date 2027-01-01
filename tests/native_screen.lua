-- Use a real UI and input timeout. A feedkeys drain cannot distinguish a
-- standalone g from a command prefix, or show clipped virtual text.
local fn = vim.fn
local decoder, replies, sequence = vim.mpack.Unpacker(), {}, 0
local confirmation
local function receive(_, chunks)
  -- The job API represents NULs as newlines within individual chunks.
  for i, chunk in ipairs(chunks) do
    chunks[i] = chunk:gsub('\n', '\0')
  end
  local bytes, pos = table.concat(chunks, '\n'), 1
  while pos <= #bytes do
    local frame
    frame, pos = decoder(bytes, pos)
    if frame and frame[1] == 1 then
      replies[frame[2]] = frame
    elseif frame and frame[2] == 'redraw' and confirmation then
      -- The stock vim.ui.select blocks exec_lua while waiting for input.
      -- Read those visible lines directly from the UI's grid notifications.
      for _, batch in ipairs(frame[3]) do
        if batch[1] == 'grid_line' then
          for i = 2, #batch do
            local cells = {}
            for _, cell in ipairs(batch[i][4]) do
              cells[#cells + 1] = cell[1]:rep(cell[3] or 1)
            end
            confirmation[#confirmation + 1] = table.concat(cells)
          end
        end
      end
    end
  end
end

local child = fn.jobstart(
  { vim.v.progpath, '--embed', '--headless', '-n', '-i', 'NONE', '-u', 'NONE', '--cmd', 'set rtp^=.' },
  { on_stdout = receive }
)
assert(child > 0)
local function send(packet) assert(fn.chansend(child, vim.mpack.encode(packet)) > 0) end
local function rpc(method, ...)
  sequence = sequence + 1
  send({ 0, sequence, 'nvim_' .. method, { ... } })
  assert(vim.wait(5000, function() return replies[sequence] end, 3), method)
  local reply = replies[sequence]
  replies[sequence] = nil
  assert(reply[3] == vim.NIL, vim.inspect(reply))
  return reply[4]
end
local function exec(code) return rpc('exec_lua', code, {}) end
local function input(keys) rpc('input', keys) end
local function expect(expr)
  local deadline = vim.uv.now() + 5000
  repeat
    vim.wait(10)
    -- Convert a missing text match to false before RPC turns nil into vim.NIL.
    if not rpc('get_mode').blocking and exec('return not not (' .. expr .. ')') then return end
  until vim.uv.now() > deadline
  error(expr .. (rpc('get_mode').blocking and ' blocked' or '\n' .. exec('return screen()')))
end

rpc('ui_attach', 52, 14, { rgb = true, ext_linegrid = true })
exec([[
  T = dofile('tests/fixtures/native_editor.lua')
  api, fn, llmfe = T.api, T.fn, T.llmfe
  vim.o.timeoutlen, vim.o.laststatus = 80, 2
  main = T.open('example.txt', { 'one', 'beta', 'gamma', 'delta', 'last' })
  T.write('script', { 'file' })
  assert(vim.uv.fs_chmod(T.root .. '/script', 420))
  T.setup()
  function here() return api.nvim_get_current_buf() == main end
  function screen()
    vim.cmd('redraw!')
    local rows = {}
    for row = 1, vim.o.lines do
      local cells = {}
      for col = 1, vim.o.columns do cells[col] = fn.screenstring(row, col) end
      rows[row] = table.concat(cells):gsub('%s+$', '')
    end
    return table.concat(rows, '\n')
  end
  function visible(text) return screen():find(text, 1, true) end
  function emit(text) agent.output({ kind = 'message', text = text }) end
  vim.keymap.set('n', 'gd', function() jumped = true end)
  vim.cmd('1LLMFE change first')
]])
expect('#T.calls > 0')
exec([[
  agent = T.take()
  emit(('abcde'):rep(160) .. ' tail')
]])
expect([[visible('tail') and visible(',a output')]])
input('gd')
expect('jumped and here()')
exec([[
  agent:write('example.txt', { 'ONE', 'beta', 'gamma', 'DELTA', 'last' })
  agent:checkpoint()
]])
expect([[llmfe.status().phase == 'review' and fn.getline('.') == 'ONE' and visible('↵ ✓')]])
input('g')
expect([[not here() and visible('Output') and visible('↵ review example.txt:1')]])
exec([[emit(' more')]])
expect([[fn.getline('.'):find('tail more', 1, true) and fn.col('.') == #fn.getline('.')]])
input('6gk')
expect([[fn.line('.') == fn.line('$') and fn.col('.') < #fn.getline('.')]])
exec([[before_up = fn.col('.')]])
input('<Up>')
expect([[fn.line('.') == fn.line('$') and fn.col('.') < before_up]])
input('<Down>')
expect([[fn.line('.') == fn.line('$') and fn.col('.') == before_up]])
exec([[paused = fn.col('.') emit(' still reading')]])
expect([[fn.col('.') == paused and fn.getline('$'):find('still reading', 1, true)]])
input('gg')
expect([[fn.line('.') == 1]])
exec([[emit(' latest')]])
expect([[fn.line('.') == 1 and fn.getline('$'):find('latest', 1, true)]])
input('g')
expect([[fn.line('.') == fn.line('$') and fn.col('.') == #fn.getline('.')]])
input('<CR>')
expect([[here() and llmfe.status().phase == 'review' and not llmfe.status().decision]])
input('<Esc>')
expect([[llmfe.status().phase == 'paused' and visible('latest') and visible(',a output')]])
input('<Down><Right>')
expect([[here() and fn.line('.') == 2 and fn.col('.') == 2 and llmfe.status().phase == 'paused']])
input('<Left><Up>')
expect([[here() and fn.line('.') == 1 and fn.col('.') == 1]])
exec([[
  assert(vim.uv.fs_chmod(agent.path .. '/script', 493))
  agent:finish('done')
]])
expect('#T.calls > 0')
exec([[
  T.take(true):finish('WHY example.txt:1 | first note | example.txt:1\n'
    .. 'WHY example.txt:4 | second note | example.txt:4\nPASS')
]])
expect([[llmfe.status().running == 0 and fn.maparg('g', 'n') == '']])
input(':LLMFE<CR>')
expect([[visible('first note') and visible('↳ example.txt:1') and not visible('second note')]])
expect([[visible('↑↓') and not visible('Alt')]])
input('<Down>')
expect([[visible('second note') and visible('↳ example.txt:4') and llmfe.status().extra]])
input('<Up>')
expect([[llmfe.status().index == 1 and visible('first note') and not llmfe.status().decision]])
input('<Down>')
expect([[llmfe.status().index == 2 and visible('second note') and not llmfe.status().decision]])
rpc('ui_try_resize', 32, 13)
expect([[vim.o.columns == 32 and visible('second note') and visible('↑↓') and visible('←→')
  and visible('↵ ✓') and visible('⌫ ✗')]])
rpc('ui_try_resize', 72, 18)
expect([[visible('← list') and visible('→ output')]])
input('<Right>')
expect([[not here() and visible('Output') and visible('second note')]])
input('<Left>')
expect([[visible('Changes') and visible('confirm') and visible('644 → 755')]])
input('<Up>')
expect([[fn.line('.') == 1 and fn.getline('.'):find('example.txt:1', 1, true)]])
input('<Right>')
expect([[visible('Output') and fn.getline('$'):find('↳ example.txt:1  ONE', 1, true)]])
input('<Left>')
expect([[fn.line('.') == 1 and visible('Changes')]])
input('<Down>')
expect([[fn.line('.') == 2 and fn.getline('.'):find('example.txt:4', 1, true)]])
input('<Right>')
expect([[visible('Output') and fn.getline('$'):find('↳ example.txt:4  DELTA', 1, true)]])
input('<Left>')
expect([[visible('Changes') and visible('644 → 755')]])
input('G')
expect([[fn.getline('.'):find('script', 1, true)]])
confirmation = {}
input('<CR>')
assert(
  vim.wait(3000, function()
    local screen = table.concat(confirmation, '\n')
    return screen:find('Apply to disk?', 1, true) and screen:find('644 → 755', 1, true)
  end, 5),
  vim.inspect(confirmation)
)
confirmation = nil
input('<Esc>')
expect([[not here() and visible('Changes')]])
input('<Esc>')
expect([[here() and llmfe.status().index == 2 and visible('second note')]])
exec([[
  assert(bit.band(vim.uv.fs_stat(T.root .. '/script').mode, 511) == 420)
  assert(fn.readfile(T.root .. '/example.txt')[1] == 'one' and vim.bo.modified)
  assert(vim.v.errmsg == '', vim.v.errmsg)
  T.setup()
  vim.cmd('normal! gg')
  vim.cmd('LLMFE check input')
]])
-- A failed run with no changes must still have a destination for ,a.
expect('#T.calls > 0')
exec([[T.take():finish('Nothing changed')]])
expect('#T.calls > 0')
exec([[T.take(true):finish('Missing test fixture\nBLOCKED')]])
expect([[here() and llmfe.status().phase == 'error' and visible('! review') and visible(',a output')]])
input(',a')
expect([[not here() and visible('Output') and visible('↵ retry')
  and T.contents():find('❯ check input', 1, true) and visible('Missing test fixture')]])
input('<Esc>')
expect([[here() and llmfe.status().phase == 'error' and visible(',a output')]])
input(',a<CR>')
expect([[fn.mode() == 'i' and T.contents() == 'check input' and #T.calls == 0]])
input(' draft')
expect([[T.contents() == 'check input draft']])
exec([[
  parent = api.nvim_win_get_config(0).win
  other = fn.bufadd(T.root .. '/script')
  api.nvim_set_current_win(parent)
  api.nvim_win_set_buf(parent, other)
]])
expect([[fn.mode() == 'n' and api.nvim_get_current_buf() == other]])
exec([[api.nvim_win_set_buf(parent, main)]])
expect([[fn.mode() == 'i' and T.contents() == 'check input draft']])
input('<Esc>')
expect([[here() and llmfe.status().phase == 'error' and visible(',a output')]])
input(',a<CR><CR>')
expect('#T.calls > 0')
exec(
  [[agent = T.take() assert(agent.prompt:find('check input\nFocus example.txt:1', 1, true), agent.prompt)]]
)
-- Keep the same live window open through a second failure.
input(',a')
expect([[not here() and visible('Output') and not visible('↵ retry')]])
exec([[panel = api.nvim_get_current_win() agent:finish('No files changed')]])
expect('#T.calls > 0')
exec([[T.take(true):finish('New blocker\nBLOCKED')]])
expect([[api.nvim_get_current_win() == panel and visible('↵ retry') and visible('New blocker')
  and not T.contents():find('Missing test fixture', 1, true)]])
input('<CR>')
expect([[fn.mode() == 'i' and T.contents() == 'check input']])
input('<Esc>')
expect([[here() and visible('! review') and visible(',a output')]])
input(',a:LLMFE!<CR>')
expect([[here() and llmfe.status().phase == 'idle' and not visible('! review')]])
-- Keep both the cause and the shortcut visible on long, unwrapped lines.
exec([[
  vim.wo.wrap = false
  api.nvim_buf_set_lines(main, 0, 1, false, { ('long source '):rep(60) })
  vim.cmd('LLMFE try native tools')
]])
expect('#T.calls > 0')
exec([[T.take():finish('', 'codex-code-mode-host')]])
expect([[here() and visible('! codex  execution host unavailable') and visible(',a output')]])
input(',a')
expect([[visible('↵ retry') and visible('codex-code-mode-host') and visible('❯ try native tools')]])
input('<Esc>:LLMFE!<CR>')
expect([[here() and llmfe.status().phase == 'idle' and not visible('execution host unavailable')]])
exec([[
  assert(#T.calls == 0 and fn.readfile(T.root .. '/example.txt')[1] == 'one' and vim.bo.modified)
  assert(vim.v.errmsg == '', vim.v.errmsg)
  T.clean()
]])
send({ 2, 'nvim_command', { 'qa!' } })
assert(fn.jobwait({ child }, 3000)[1] == 0)
print('ok - live UI, native g, wrapped streaming, focused evidence, disk prompt, failure output and retry')
