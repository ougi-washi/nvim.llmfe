vim.env.XDG_STATE_HOME = vim.fn.tempname()
local T = dofile('tests/fixtures/native_editor.lua')
local llmfe, api, fn = T.llmfe, T.api, T.fn
local model = require('llmfe.model')
local codex = { provider = 'codex', model = 'gpt-main', source = 'ChatGPT Pro', effort = 'high', fast = true }
local go = { provider = 'opencode', model = 'opencode-go/flash', source = 'OpenCode Go', effort = 'max' }
local direct = { provider = 'opencode', model = 'opencode/flash', source = 'OpenCode API', effort = 'low' }
local catalogs = {
  codex = {
    source = codex.source,
    models = { { id = codex.model, name = 'Main', fast = true, efforts = { 'high', 'xhigh' } } },
  },
  opencode = {
    models = {
      { id = go.model, name = 'Flash', source = go.source, efforts = { 'low', 'max' } },
      { id = direct.model, name = 'Flash', source = direct.source, efforts = { 'low', 'max' } },
    },
  },
}

local hold, pending
for provider, catalog in pairs(catalogs) do
  local factory = require('llmfe.providers.native_' .. provider)
  local new = factory.new
  factory.new = function(options)
    local client = new(options)
    function client:catalog(done)
      pending, self.reply = self, done
      if not hold then vim.schedule(function() done(nil, catalog) end) end
      return function() self.cancelled = true end
    end
    return client
  end
end

local function pick(label)
  local row
  assert(vim.wait(2000, function()
    for i, line in ipairs(T.lines()) do
      if line:find(label, 1, true) then
        row = i
        return true
      end
    end
  end, 5), label .. ' missing in ' .. T.contents())
  api.nvim_win_set_cursor(0, { row, 0 })
  T.feed('<CR>')
end

local function choose(choice)
  local buf = api.nvim_get_current_buf()
  vim.cmd('Llfme model')
  pick(model.names[choice.provider])
  pick(choice == codex and choice.model or choice.source)
  if choice.fast then pick('Fast') end
  pick(choice.effort)
  local saved = model.load()
  assert(api.nvim_get_current_buf() == buf and vim.deep_equal(saved, choice), vim.inspect(saved))
end

local function take(choice, session, reviewer)
  local call = T.take(reviewer)
  assert(call.provider == choice.provider and call.request.session_id == session, vim.inspect(call.request))
  local config = call.adapter.config
  assert(config.model == choice.model and config.source == choice.source)
  assert(config.fast == choice.fast and config.effort == choice.effort)
  call.output(vim.tbl_extend('force', { kind = 'model' }, choice))
  return call
end

local function finish(call, choice, id)
  call:finish('done', nil, id)
  take(choice, nil, true):finish('PASS')
end

local function inspect_from_review()
  vim.cmd('Llfme model')
  T.feed('<Esc>')
  assert(llmfe.status().phase == 'review' and fn.maparg('<CR>', 'n') ~= '', vim.inspect(llmfe.status()))
end

local alpha = T.open('alpha.txt', { 'one', 'original' })
api.nvim_buf_set_lines(alpha, 1, 2, true, { 'mine' })
local options = { root = T.root }
llmfe.setup(options)
choose(codex)
T.feed(',achange<Tab><Esc> alpha<CR>')
local a = take(codex)
assert(a.prompt:find('change alpha', 1, true), a.prompt)
hold = true
vim.cmd('Llfme model')
pick('OpenCode')
local stale, picker = pending, api.nvim_get_current_buf()
a:write('alpha.txt', { 'A', 'mine' })
a:checkpoint()
T.wait(function() return T.contents(alpha) == 'A\nmine' end)
assert(api.nvim_get_current_buf() == picker)
vim.cmd('Llfme!')
assert(stale.closed and stale.cancelled and not a.cancelled and llmfe.status().running == 1)
hold = false
choose(go)
stale.reply('auth')
vim.wait(10)
assert(api.nvim_get_current_buf() == alpha and vim.deep_equal(model.load(), go))
assert(llmfe.status().model == codex.model and llmfe.report().model:find(codex.source, 1, true))
local beta = T.open('beta.txt', { 'two' })
T.feed('ggV,achange beta<CR>')
local b = take(go)
assert(llmfe.status().running == 2 and vim.deep_equal(fn.readfile(b.path .. '/alpha.txt'), { 'A', 'mine' }))
b:write('beta.txt', { 'B' })
finish(b, go, 'go-thread')
T.wait(function() return llmfe.status().running == 1 end)
T.feed('<CR>')
finish(a, codex, 'codex-thread')
T.idle()
assert(T.contents(alpha) == 'A\nmine' and T.contents(beta) == 'B')
vim.cmd('Llfme')
assert(api.nvim_get_current_buf() == alpha and llmfe.status().model == codex.model)
inspect_from_review()
T.feed(',arevise alpha')
assert(api.nvim_win_get_config(0).title[1][1]:find(codex.model, 1, true))
T.feed('<CR>')
local revised = take(codex, 'codex-thread')
revised:write('alpha.txt', { 'A2', 'mine' })
finish(revised, codex, 'codex-thread')
T.idle()
T.feed('<CR>')
assert(T.contents(alpha) == 'A2\nmine' and T.contents(beta) == 'B')
print('ok - changing model keeps live tasks, revisions, unsaved edits and reviewers on the right profile')

llmfe.edit('retry after switching')
take(go, 'go-thread'):finish('', 'http_401')
T.wait(function() return llmfe.status().phase == 'error' end)
T.feed(',a')
assert(T.contents():find('401') and T.contents():find('/connect') and T.contents():find(go.source, 1, true))
choose(direct)
assert(T.contents():find(go.source, 1, true))
T.feed('<CR>')
assert(T.contents():find('retry after switching', 1, true))
assert(api.nvim_win_get_config(0).title[1][1]:find(direct.source, 1, true))
T.feed('<Esc>')
assert(llmfe.status().phase == 'error' and llmfe.status().source == go.source, vim.inspect(llmfe.status()))
T.feed(',a<CR><CR>')
local retry = take(direct)
assert(retry.prompt:find('retry after switching', 1, true))
finish(retry, direct, 'api-thread')
T.idle()
vim.cmd('Llfme changes')
pick('alpha.txt')
inspect_from_review()
T.feed(',arevisit alpha<CR>')
local archived = take(codex, 'codex-thread')
archived:write('alpha.txt', { 'A3', 'mine' })
finish(archived, codex, 'codex-thread')
T.idle()
T.feed('<CR>')
assert(T.contents(alpha) == 'A3\nmine' and T.contents(beta) == 'B')
assert(fn.readfile(T.root .. '/alpha.txt')[1] == 'one' and fn.readfile(T.root .. '/beta.txt')[1] == 'two')
print('ok - failed request retries with the new route, archived review retains its original conversation')

llmfe.setup(options)
assert(llmfe.status().source == direct.source)
vim.cmd('Llfme history')
for _, choice in ipairs({ codex, go, direct }) do
  assert(T.contents():find(choice.source, 1, true) and T.contents():find(choice.model, 1, true))
end
T.feed('<Esc>')
llmfe.edit('resume API')
local api_call = take(direct, 'api-thread')
choose(go)
T.open('gamma.txt', { 'three' })
llmfe.edit('resume Go')
local go_call = take(go, 'go-thread')
hold = true
vim.cmd('Llfme model')
pick('Codex')
vim.cmd('Llfme! all')
assert(pending.cancelled and pending.closed)
assert(api_call.cancelled and go_call.cancelled and llmfe.status().running == 0)
hold = false
choose(codex)
llmfe.edit('resume Codex')
local last = take(codex, 'codex-thread')
vim.cmd('Llfme forget')
assert(last.cancelled and vim.deep_equal(model.load(), codex))
choose(go)
llmfe.edit('fresh Go')
take(go)
vim.cmd('Llfme! all')
assert(T.contents(alpha) == 'A3\nmine' and T.contents(beta) == 'B')
assert(vim.v.errmsg == '', vim.v.errmsg)
T.clean()
print('ok - profile-specific session IDs survive restart and clear together on project forget')
