-- Exercise real Insert mode, closing one editor and reopening another in a
-- different file. The test uses only its own state directory.
local fn, uv = vim.fn, vim.uv
local base = fn.tempname()
local project, other = base .. '/one', base .. '/two'
for _, root in ipairs({ project, other }) do
  fn.mkdir(root .. '/sub', 'p')
  fn.writefile({}, root .. '/.p4config')
  fn.writefile({ 'alpha', 'beta' }, root .. '/a')
  fn.writefile({ 'gamma', 'delta' }, root .. '/sub/b')
end
local ch
local function exec(code, ...) return vim.rpcrequest(ch, 'nvim_exec_lua', code, { ... }) end
local function keys(text) assert(vim.rpcrequest(ch, 'nvim_input', text) == #text) end
local function start(path, persist)
  ch = fn.jobstart({
    vim.v.progpath, '--embed', '--headless', '-n', '-i', 'NONE', '-u', 'NONE', '--cmd', 'set rtp^=.',
  }, { rpc = true, env = { XDG_STATE_HOME = base .. '/state' } })
  return exec([[
    local path, persist = ...
    api, llmfe, calls = vim.api, require('llmfe'), {}
    vim.cmd.edit(path)
    source = api.nvim_get_current_win()
    dofile('tests/fixtures/adapter.lua')({ request = function(req, done)
      calls[#calls + 1] = req.prompt
      local target = req.targets[1]
      done(nil, { edits = { { target = target.id, before = target.text, after = 'revision_' .. #calls } } })
    end })
    llmfe.setup({
      key = ',a', discovery = false, memory = { persist = persist },
    })
    return require('llmfe.journal').open(require('llmfe.scope').root(0, {}), 'prompts').path
  ]], path, persist)
end
local function quit()
  vim.rpcnotify(ch, 'nvim_command', 'qa!')
  assert(fn.jobwait({ ch }, 5000)[1] == 0)
end
local function wait(phase, expected, count)
  local state
  assert(vim.wait(3000, function()
    state = exec([[
      return { phase = llmfe.status().phase,
        text = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n'),
        mode = vim.fn.mode(), count = #calls }
    ]])
    return state.phase == phase and (not expected or (state.text == expected and state.mode == 'i'))
      and (not count or count == state.count)
  end, 5), vim.inspect(state))
end
local function prompt(input, text)
  keys(input)
  wait('prompt', text)
end

local path = start(project .. '/a', true)
exec("vim.cmd('Llfme from command')")
wait('review', nil, 1)
prompt(',arefine', 'refine')
keys('<CR>')
wait('review', nil, 2)
exec("vim.cmd('Llfme!')")
wait('idle')
prompt(',acancelled<C-J>調整', 'cancelled\n調整')
keys('<Esc>')
wait('idle')
local secret = 'sk-' .. ('z'):rep(24)
prompt(',a' .. secret, secret)
keys('<Esc>')
wait('idle')
prompt(',ahidden draft', 'hidden draft')
exec('api.nvim_set_current_win(source); vim.cmd.edit(...)', project .. '/sub/b')
wait('idle')
prompt(',aopen at exit', 'open at exit')
quit()
assert(bit.band(uv.fs_stat(path).mode, 511) == 384)
local records = fn.readfile(path)
assert(#records == 5 and not table.concat(records):find(secret, 1, true), vim.inspect(records))

start(project .. '/a', false)
prompt(',a<Up>ephemeral', 'ephemeral')
quit()
assert(vim.deep_equal(fn.readfile(path), records))
local separate = start(other .. '/a', true)
prompt(',a<Up>other project', 'other project')
quit()
assert(separate ~= path and uv.fs_stat(separate))

assert(start(project .. '/sub/b', true) == path)
prompt('G,a<Up>', 'open at exit')
prompt('<Up>', 'hidden draft')
prompt('<Up>', 'cancelled\n調整')
prompt('<Up>', 'refine')
prompt('<Up>', 'from command')
assert(exec('return #calls') == 0)
keys('<Esc>')
wait('idle')
exec("vim.cmd('Llfme fresh')")
wait('review', nil, 1)
local request = exec('return calls[1]')
local private_inputs = { 'hidden draft', 'cancelled', 'open at exit', 'other project', 'ephemeral', secret }
for _, private in ipairs(private_inputs) do
  assert(not request:find(private, 1, true), 'local history reached provider')
end
exec("vim.cmd('Llfme!')")
prompt(',aforget while open', 'forget while open')
exec("vim.cmd('Llfme forget')")
wait('idle')
quit()
assert(not uv.fs_lstat(path) and uv.fs_lstat(separate))
start(project .. '/a', true)
prompt(',a<Up>', '')
quit()
assert(not uv.fs_lstat(path))
start(other .. '/sub/b', true)
prompt(',a<Up>', 'other project')
quit()

start(project .. '/a', true)
prompt(',afirst', 'first')
exec('api.nvim_set_current_win(source); vim.cmd.edit(...)', project .. '/sub/b')
wait('idle')
prompt(',asecond', 'second')
exec('api.nvim_set_current_win(source); vim.cmd.buffer(vim.fn.bufnr(...))', project .. '/a')
wait('prompt', 'first')
prompt(' edited', 'first edited')
quit()
start(project .. '/sub/b', true)
prompt(',a<Up>', 'first edited')
prompt('<Up>', 'second')
quit()
fn.delete(base, 'rf')
print('ok - project command, refinement and draft recall across restarts, opt-out and forget')
