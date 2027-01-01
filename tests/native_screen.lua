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
    if not rpc('get_mode').blocking and exec('return ' .. expr) then return end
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
expect([[not here() and visible('Output') and visible('↵ review')]])
exec([[emit(' more')]])
expect([[fn.getline('.'):find('tail more', 1, true) and fn.col('.') == #fn.getline('.')]])
input('6gk')
expect([[fn.line('.') == fn.line('$') and fn.col('.') < #fn.getline('.')]])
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
input('<M-Down>')
expect([[visible('second note') and visible('↳ example.txt:4') and llmfe.status().extra]])
rpc('ui_try_resize', 32, 13)
expect([[vim.o.columns == 32 and visible('second note') and visible('↵ ✓') and visible('⌫ ✗')]])
rpc('ui_try_resize', 72, 18)
input('<M-Right>')
expect([[not here() and visible('Output') and visible('second note')]])
input('<M-Left>')
expect([[visible('Changes') and visible('confirm') and visible('644 → 755')]])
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
  T.clean()
]])
send({ 2, 'nvim_command', { 'qa!' } })
assert(fn.jobwait({ child }, 3000)[1] == 0)
print('ok - live UI, native g, wrapped streaming, focused evidence, resize, disk prompt and resume')
