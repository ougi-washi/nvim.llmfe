local api, fn = vim.api, vim.fn
local root = fn.tempname()
fn.mkdir(root, 'p')
vim.env.XDG_STATE_HOME = root .. '/state'
fn.writefile({ 'foo' }, root .. '/source')
vim.cmd.edit(root .. '/source')
local source = api.nvim_get_current_buf()
local llmfe = require('llmfe')
local model = require('llmfe.model')
local function text() return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n') end
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait(ready)
  assert(vim.wait(2000, ready, 2), vim.inspect({ text(), llmfe.status(), fn.execute('messages') }))
end
local function pick(label)
  wait(function() return text():find(label, 1, true) end)
  for i, line in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
    if line:find(label, 1, true) then
      api.nvim_win_set_cursor(0, { i, 0 })
      return feed('<CR>')
    end
  end
end
local opts = { root = root, discovery = false, memory = { persist = false } }
local process = require('llmfe.providers.process')
local spawn = process.spawn
for _, name in ipairs({ 'codex', 'opencode' }) do
  local args, options, failure
  process.spawn = function(argv, settings)
    args, options = argv, settings
    return nil, 'spawn'
  end
  require('llmfe.catalog').read({ provider = name, root = root, discovery = false }, function(err)
    failure = err
  end)
  wait(function() return failure end)
  assert(failure == 'spawn' and args[1] == name and options.cwd == process.workspace(root), failure)
  if name == 'codex' then
    assert(vim.tbl_contains(args, 'agents.enabled=false') and vim.tbl_contains(args, 'sandbox_mode="read-only"'))
  else
    assert(options.env.OPENCODE_DISABLE_PROJECT_CONFIG == '1')
    assert(vim.json.decode(options.env.OPENCODE_CONFIG_CONTENT).permissions[1].effect == 'deny')
  end
end
process.spawn = spawn
print('ok - isolated catalog uses neutral cwd and tool restrictions without Bubblewrap')

local http = require('llmfe.providers.http')
local endpoint = 'http://127.0.0.1:6001/v1'
local requests, cancels, submitted = {}, 0
http.request = function(request, callback)
  requests[#requests + 1] = request
  if vim.startswith(request.url, endpoint) then
    if request.method == 'GET' then
      vim.schedule(function()
        callback(nil, { data = { { id = 'test-local', supported_reasoning_efforts = { 'low', 'high' } } } })
      end)
    else
      submitted = request
      vim.schedule(function() callback('http_401') end)
    end
  end
  return function() cancels = cancels + 1 end
end
local picker, input, reply
vim.ui.input = function(_, done)
  reply = done
  input = api.nvim_open_win(api.nvim_create_buf(false, true), true, {
    relative = 'editor', width = 30, height = 1, row = 1, col = 1,
  })
end
local function location(url)
  feed('u')
  vim.wait(10)
  assert(api.nvim_win_is_valid(picker) and api.nvim_get_current_win() == input)
  api.nvim_win_close(input, true)
  reply(url)
  assert(api.nvim_get_current_win() == picker)
end
llmfe.setup(opts)
vim.cmd('Llfme model')
picker = api.nvim_get_current_win()
pick('Local')
assert(#requests == 1 and not llmfe.status().provider)
location('https://example.org')
assert(cancels == 1 and #requests == 1 and text():find('loopback'))
location(nil)
assert(#requests == 1 and text():find('loopback'))
location(endpoint .. '/')
pick('test-local')
pick('high')
local selected = model.load()
assert(selected.provider == 'local' and selected.url == endpoint and selected.effort == 'high')
assert(api.nvim_get_current_buf() == source)
llmfe.setup(opts)
vim.cmd('Llfme test')
wait(function() return llmfe.status().phase == 'error' end)
assert(llmfe.status().error == 'http_401' and submitted.url == endpoint .. '/chat/completions')
assert(submitted.body.model == 'test-local' and submitted.body.reasoning_effort == 'high')
assert(text() == 'foo' and not vim.bo.modified)
vim.cmd('Llfme!')
print('ok - URL input over a pending catalog, loopback validation, reasoning and local auth failure')

local adapter, next_adapter = 'adapter_A', 'adapter_B'
local finish, stopped, started = nil, 0, 0
llmfe.register(adapter, {
  start = function() started = started + 1 end,
  stop = function() stopped = stopped + 1 end,
  request = function(_, done) finish = done end,
})
llmfe.register(next_adapter, { request = function(_, done) done(nil, { edits = {} }) end })
local function choose(name)
  vim.cmd('Llfme model')
  pick(name)
  assert(model.load().provider == name)
end
choose(adapter)
llmfe.setup(opts)
assert(llmfe.status().provider == adapter)
vim.cmd('Llfme first')
wait(function() return finish end)
choose(next_adapter)
assert(stopped == 0 and started == 1)
finish(nil, { edits = {} })
wait(function() return stopped == 1 and llmfe.status().phase == 'idle' end)
choose(adapter)
finish = nil
vim.cmd('Llfme second')
wait(function() return finish end)
finish(nil, { edits = {} })
wait(function() return llmfe.status().phase == 'idle' end)
assert(stopped == 1 and started == 2)
choose(next_adapter)
assert(stopped == 2)
local path = require('llmfe.journal').selection().path
assert(bit.band(vim.uv.fs_stat(path).mode, 511) == 384)
fn.writefile({ '{"provider":"adapter_B","command":["untrusted"]}' }, path)
llmfe.setup(opts)
assert(not llmfe.status().provider)
vim.cmd('Llfme model')
assert(api.nvim_win_get_config(0).title[1][1]:find('Saved model unavailable'))
feed('<Esc>')
assert(vim.v.errmsg == '', vim.v.errmsg)
fn.delete(root, 'rf')
print('ok - registered adapters restore without aliases and release old sessions only once idle')
