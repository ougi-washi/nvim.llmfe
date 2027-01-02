local api, fn = vim.api, vim.fn
local dir = fn.tempname()
vim.env.XDG_STATE_HOME = dir .. '/state'
vim.g.mapleader = ','
fn.mkdir(dir .. '/project', 'p')
fn.writefile({ 'before', 'line', 'last' }, dir .. '/project/one')
vim.cmd.edit(dir .. '/project/one')
local source = api.nvim_get_current_buf()
local llmfe = require('llmfe')
local opts = { root = dir .. '/project' }
local function setup() llmfe.setup(opts) end
local function contents() return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n') end
local function title() return api.nvim_win_get_config(0).title[1][1] end
local function has(text) return contents():find(text, 1, true) end
local function wait(test)
  assert(vim.wait(2000, test, 2), vim.inspect({ llmfe.status(), contents(), fn.execute('messages') }))
end
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function pick(text)
  for i, line in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
    if line:find(text, 1, true) then
      api.nvim_win_set_cursor(0, { i, 0 })
      return feed('<CR>')
    end
  end
  error(text .. ' missing in ' .. contents())
end
setup()
assert(vim.tbl_contains(fn.getcompletion('Llfme mo', 'cmdline'), 'model'))
assert(not llmfe.status().provider)
for _, option in ipairs({
  { provider = 'opencode' }, { provider = { request = function() end } },
  { providers = {} }, { model = 'label' }, { effort = 'high' }, { fast = true },
  { command = { 'false' } }, { url = 'http://127.0.0.1' },
}) do
  assert(not pcall(llmfe.setup, option), vim.inspect(option))
end
local catalogs, callbacks = {}, {}
local name = 'DeepSeek V4.1 Flash 1214 Fast'
catalogs.opencode = {
  models = {
    { id = 'opencode/flash-fast', name = name, source = 'OpenCode API', efforts = { 'low', 'high' } },
    { id = 'opencode-go/flash-fast', name = name, source = 'OpenCode Go', efforts = { 'high', 'max' } },
    { id = 'other/test', name = 'Another', source = 'Another' },
  },
}
catalogs.codex = {
  source = 'ChatGPT Pro',
  models = {
    { id = 'gpt-small', name = 'Small' },
    { id = 'gpt-big', name = 'Big', fast = true, efforts = { 'high', 'xhigh' } },
  },
}
local function mock(provider)
  package.loaded['llmfe.providers.native_' .. provider] = {
    new = function(opts)
      local client = {}
      function client:catalog(done)
        assert(opts.root == dir .. '/project' and opts.wrap)
        callbacks[#callbacks + 1] = self
        self.reply = done
        if catalogs[provider] then vim.schedule(function() done(nil, catalogs[provider]) end) end
        return function() self.cancelled = true end
      end
      function client:close() self.closed = true end
      return client
    end,
  }
end
mock('codex')
mock('opencode')
feed(':llfme model<CR>')
assert(has('OpenCode') and has('Codex') and not vim.bo.modifiable)
pick('OpenCode')
wait(function() return has('OpenCode Go') and has('OpenCode API') end)
assert(has(name) and callbacks[1].closed)
pick('OpenCode Go')
assert(has('max') and not has('Standard'))
pick('high')
local chosen = llmfe.status()
assert(chosen.provider == 'opencode' and chosen.model == 'opencode-go/flash-fast')
assert(chosen.effort == 'high' and chosen.fast == nil and chosen.source == 'OpenCode Go')
assert(api.nvim_get_current_buf() == source)
setup()
assert(llmfe.status().model == chosen.model)
feed(',ahello')
assert(title():find('OpenCode Go', 1, true) and title():find('flash-fast', 1, true) and title():find('high'))
feed('<Tab>')
pick('Codex')
wait(function() return has('gpt-big') end)
pick('gpt-big')
assert(has('Fast') and has('Standard'))
pick('Fast')
feed('<Left>')
pick('Standard')
pick('xhigh')
assert(has('hello') and title():find('gpt-big', 1, true) and title():find('Standard') and title():find('xhigh'))
assert(llmfe.status().fast == false)
feed('<Esc>')
assert(api.nvim_get_current_buf() == source and not vim.bo.modified)
setup()
assert(llmfe.status().fast == false)
catalogs.codex.source = 'API'
vim.cmd('Llfme model')
pick('Codex')
wait(function() return has('gpt-big') end)
assert(not has('✓') and title():find('Saved route unavailable', 1, true))
pick('gpt-big')
assert(not has('✓'))
pick('Fast')
assert(not has('✓'))
feed('<Esc>')
assert(llmfe.status().source == 'ChatGPT Pro' and llmfe.status().fast == false)
vim.cmd('Llfme model')
pick('Codex')
wait(function() return has('gpt-small') end)
pick('gpt-small')
assert(llmfe.status().model == 'gpt-small' and not llmfe.status().effort and llmfe.status().fast == nil)
catalogs.opencode = nil
vim.cmd('Llfme model')
pick('OpenCode')
local old = callbacks[#callbacks]
feed('<Esc>')
assert(old.cancelled and old.closed)
old.reply(nil, catalogs.codex)
vim.wait(15)
assert(api.nvim_get_current_buf() == source and llmfe.status().model == 'gpt-small')
vim.cmd('Llfme model')
pick('OpenCode')
callbacks[#callbacks].reply('http_401')
wait(function() return has('401') and has('connect') end)
feed('<Left><Esc>')
assert(llmfe.status().model == 'gpt-small' and api.nvim_get_current_buf() == source)
assert(vim.v.errmsg == '', vim.v.errmsg)
fn.delete(dir, 'rf')
print('ok - explicit route and model, live selection, cancellation, auth failure, restart, rejected options')
