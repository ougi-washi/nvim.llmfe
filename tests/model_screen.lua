local fn = vim.fn
local plugin = fn.fnamemodify(vim.api.nvim_get_runtime_file('lua/llmfe/init.lua', false)[1], ':h:h:h')
local ch = fn.jobstart({
  vim.v.progpath, '--embed', '--headless', '-n', '-i', 'NONE', '-u', 'NONE',
  '--cmd', 'set rtp^=' .. fn.fnameescape(plugin),
}, { rpc = true, env = { XDG_STATE_HOME = fn.tempname() } })
local function exec(code) return vim.rpcrequest(ch, 'nvim_exec_lua', code, {}) end
local function keys(text) assert(vim.rpcrequest(ch, 'nvim_input', text) == #text) end

exec([[
  T = dofile('tests/fixtures/native_editor.lua')
  list = dofile('tests/fixtures/model_picker.lua')
  source = T.open('source.txt', { 'original' })
  T.api.nvim_win_set_cursor(0, { 1, 4 })
  local factory = require('llmfe.providers.native_codex')
  local new = factory.new
  factory.new = function(opts)
    local client = new(opts)
    function client:catalog(done)
      vim.schedule(function()
        done(nil, { source = 'API', models = {
          { id = 'model-a', name = 'First' }, { id = 'model-b', name = 'Second' },
        } })
      end)
      return function() end
    end
    return client
  end
  T.llmfe.setup({ root = T.root })
]])

local function wait(label, condition)
  local state
  local ready = vim.wait(2500, function()
    state = exec([[
      local title = T.api.nvim_win_get_config(0).title
      return {
        title = title and title[1][1] or '', mode = vim.fn.mode(), cursor = T.api.nvim_win_get_cursor(0),
        text = T.contents(), rows = list.contents(), original = T.api.nvim_get_current_buf() == source,
        calls = #T.calls, error = vim.v.errmsg,
      }
    ]])
    return condition(state)
  end, 5)
  assert(ready and state.calls == 0 and state.error == '', label .. ' ' .. vim.inspect(state))
end

local function picker()
  wait('provider picker', function(s) return s.mode == 'i' and s.title:find('Provider') end)
end
local function choose(key)
  picker()
  keys('cod<CR>')
  wait('model list', function(s) return s.mode == 'i' and s.rows:find('Second') end)
  keys(key .. '<CR>')
end
local function prompt(model, text, row, col)
  wait('draft ' .. model, function(s)
    return s.mode == 'i' and s.title:find(model, 1, true) and s.text == text
      and vim.deep_equal(s.cursor, { row, col })
  end)
end

keys(',a')
picker()
keys('<Esc>')
prompt('Choose model', '', 1, 0)
keys('unsent<CR>')
picker()
keys('<Esc>')
prompt('Choose model', 'unsent', 1, 6)
keys('<Tab>')
choose('First')
prompt('model-a', 'unsent', 1, 6)
keys('<C-U>')
prompt('model-a', '', 1, 0)
keys('hello<Tab>')
picker()
keys('<Esc>')
prompt('model-a', 'hello', 1, 5)
keys(' world<C-J>part two<Left><Left><Left>')
prompt('model-a', 'hello world\npart two', 2, 5)
keys('<Tab>')
choose('model-b')
prompt('model-b', 'hello world\npart two', 2, 5)
keys('new ')
prompt('model-b', 'hello world\npart new two', 2, 9)
keys('<Esc>')
wait('source', function(s) return s.original and s.mode == 'n' and s.text == 'original' and s.cursor[2] == 4 end)
assert(exec('return not vim.bo.modified and T.llmfe.status().model == "model-b"'))
print('ok - first model selection and live Tab switching preserve Insert mode and multiline draft cursor')

exec([[
  require('llmfe.catalog').read = function(options, done)
    assert(options.provider == 'opencode')
    reply = done
    return function() cancelled = true end
  end
]])
local function results(query, text, missing)
  wait(query, function(s)
    return s.mode == 'i' and s.text == query and s.rows:find(text, 1, true)
      and not (missing and s.rows:find(missing, 1, true))
  end)
end
keys(':llmfe model<CR>open')
results('open', 'OpenCode', 'Codex')
keys('<CR>Flash GO')
results('Flash GO', 'connecting')
exec([[
  local models = {
    { id = 'opencode/flash-v2', name = 'Flash', source = 'OpenCode API', efforts = { 'high' } },
    { id = 'opencode/flash', name = 'Flash', source = 'OpenCode API', efforts = { 'low', 'high' } },
    { id = 'opencode-go/flash', name = 'Flash', source = 'OpenCode Go', efforts = { 'low', 'high' } },
    { id = 'google/gemini-flash', name = 'Gemini Flash', source = 'Google' },
    { id = 'test/query', name = 'Quark 中文', source = 'Test' },
  }
  for n = 1, 300 do models[#models + 1] = { id = 'test/item-' .. n, name = 'Other ' .. n } end
  reply(nil, { models = models, default = 'google/gemini-flash' })
]])
results('Flash GO', 'opencode-go/flash', 'OpenCode API')
keys('<BS>')
results('Flash G', 'OpenCode Go')
keys('<C-U>nonezz<CR>')
results('nonezz', 'No matches')
assert(exec('return T.llmfe.status().model == "model-b"'))
keys('<C-U>qur')
results('qur', 'Quark 中文')
keys('<C-U>中文')
results('中文', 'test/query')
keys('<C-U>item-300')
results('item-300', 'test/item-300')
keys('<C-U>item-<Up>')
results('item-', 'test/item-300')
keys('<Down>')
results('item-', 'test/item-1', 'item-300')
keys('<C-U>flash')
results('flash', 'opencode/flash-v2', 'Other')
keys('<Down><Down>')
results('flash', 'opencode-go/flash')
keys('<CR>')
results('', 'high')
keys('<Left>')
results('flash', 'opencode-go/flash')
keys('<C-U>')
results('', 'opencode-go/flash')
assert(vim.rpcrequest(ch, 'nvim_paste', 'API\nflash', false, -1))
results('API flash', 'OpenCode API', 'OpenCode Go')
keys('<C-U>opencode/flash')
results('opencode/flash', 'opencode/flash', 'flash-v2')
keys('<CR>hi<CR>')
wait('selected exact ID', function(s) return s.original and s.mode == 'n' and s.cursor[2] == 4 end)
assert(exec([[
  local status = T.llmfe.status()
  return status.model == 'opencode/flash' and status.effort == 'high' and status.source == 'OpenCode API'
]]))
keys(':llmfe model<CR>open<CR>pending')
results('pending', 'connecting')
exec([[vim.cmd('Llmfe!'); reply(nil, { models = { { id = 'late' } } })]])
wait('cancel', function(s) return s.original and s.mode == 'n' and s.cursor[2] == 4 end)
assert(exec('return cancelled and not vim.bo.modified and T.llmfe.status().model == "opencode/flash"'))
fn.jobstop(ch)
print('ok - live filtering, routes, exact IDs, paste, no matches, large lists, back and cancellation')
