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
  source = T.open('source.txt', { 'original' })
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
        text = T.contents(), original = T.api.nvim_get_current_buf() == source, calls = #T.calls,
      }
    ]])
    return condition(state)
  end, 5)
  assert(ready and state.calls == 0, label .. ' ' .. vim.inspect(state))
end

local function picker()
  wait('provider picker', function(s) return s.mode == 'n' and s.title:find('Provider') end)
end
local function choose(key)
  picker()
  keys('gg<CR>')
  wait('model list', function(s) return s.mode == 'n' and s.text:find('Second') end)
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
choose('gg')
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
choose('G')
prompt('model-b', 'hello world\npart two', 2, 5)
keys('new ')
prompt('model-b', 'hello world\npart new two', 2, 9)
keys('<Esc>')
wait('source', function(s) return s.original and s.mode == 'n' and s.text == 'original' end)
assert(exec('return not vim.bo.modified and T.llmfe.status().model == "model-b"'))
fn.jobstop(ch)
print('ok - first model selection and live Tab switching preserve Insert mode and multiline draft cursor')
