local module = require('llmfe.providers.native_codex')
local process = require('llmfe.providers.process')
local saved = process.spawn
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function wrap(argv)
  assert(vim.deep_equal({ 'codex', 'app-server', '--stdio' }, argv))
  return { 'isolated' }
end
local config = { root = root, wrap = wrap, model = 'custom', effort = 'high', fast = true }
local function start(client, prompt, id)
  local result = { events = {}, startup = {}, replies = 0 }
  result.cancel = client:run({ prompt = prompt, session_id = id }, function(event)
    if event.kind == 'model' or event.kind == 'activity' and not result.started then
      if event.action == 'waiting' then result.started = true end
      result.startup[#result.startup + 1] = event
      return
    end
    result.events[#result.events + 1] = event
    event.dismiss = function() event.dismissed = true end
  end, function(err, reply)
    result.replies = result.replies + 1
    result.error, result.answer = err, reply
  end)
  return result
end
local function wait(test) assert(vim.wait(3000, test, 5)) end
local function expect(result, err)
  wait(function() return result.answer end)
  assert(result.error == err and result.replies == 1, vim.inspect(result))
end

-- No provider is ever launched without an isolated workspace, including
-- fallback and early cancellation paths.
local launches = 0
local connections = {}
process.spawn = function(argv, opts)
  launches = launches + 1
  assert(vim.deep_equal(argv, { 'isolated' }) and opts.cwd == root and opts.group)
  local frames = {}
  local proc = { alive = function(self) return not self.stopped end }
  function proc:stop() self.stopped = true end
  function proc:send(frame)
    assert(not self.stopped)
    frames[#frames + 1] = frame
    return true
  end
  function proc:take(method)
    wait(function() return #frames > 0 end)
    local frame = table.remove(frames, 1)
    assert(frame.method == method, vim.inspect(frame))
    return frame
  end
  function proc:reply(method, result)
    local frame = self:take(method)
    opts.on_message({ id = frame.id, result = result or {} })
    return frame.params
  end
  function proc:fail(method, message)
    opts.on_message({ id = self:take(method).id, error = { message = message } })
  end
  function proc:notify(method, params, request_id)
    opts.on_message({ id = request_id, method = method, params = params })
  end
  function proc:empty() return #frames == 0 end
  connections[launches] = proc
  return proc
end
expect(start(module.new({ root = root }), 'missing'), 'isolation')
expect(start(module.new({ root = root, wrap = function() return nil, 'denied' end }), 'blocked'), 'denied')
local editing = module.new(config)
local early = start(editing, 'cancel')
early.cancel()
expect(early, 'cancelled')
assert(launches == 0)
local function handshake(index)
  wait(function() return connections[index] end)
  local proc = connections[index]
  proc:reply('initialize')
  proc:take('initialized')
  return proc
end
local entry = {
  id = 'alias',
  model = 'custom',
  displayName = 'Custom',
  serviceTiers = { { id = 'priority', name = 'Fast' } },
  supportedReasoningEfforts = { { reasoningEffort = 'low' }, { reasoningEffort = 'high' } },
  defaultReasoningEffort = 'low',
  isDefault = true,
}
local function initialize(index)
  local proc = handshake(index)
  assert(proc:reply('config/read', { config = {} }).cwd == root)
  assert(proc:reply('account/read', { account = { type = 'apiKey' } }).refreshToken == false)
  proc:reply('model/list', { data = { entry } })
  return proc
end
local first = start(editing, 'inspect')
local proc = initialize(1)
local params = proc:reply('thread/start', {
  thread = { id = 'main' },
  cwd = root,
  model = 'custom',
  serviceTier = 'priority',
})
assert(params.cwd == root and params.model == 'custom' and params.serviceTier == 'priority')
assert(not params.sandbox and not params.approvalPolicy and not params.baseInstructions)
proc:notify('turn/started', { threadId = 'main', turn = { id = 'turn' } })
local generation = proc:reply('turn/start', { turn = { id = 'turn' } })
assert(first.startup[1].action == 'connecting' and first.startup[#first.startup].action == 'waiting')
assert(vim.iter(first.startup):any(function(e)
  return e.kind == 'model' and e.source == 'API' and e.model == 'custom' and e.effort == 'high' and e.fast
end))
assert(generation.model == 'custom' and generation.effort == 'high' and generation.serviceTier == 'priority')
assert(not generation.outputSchema and not generation.sandboxPolicy and not generation.approvalPolicy)
assert(vim.deep_equal(generation.input, { { type = 'text', text = 'inspect' } }))
local function event(method, data, id)
  proc:notify(method, vim.tbl_extend('force', { turnId = 'turn', threadId = 'main' }, data), id)
end
event('item/reasoning/textDelta', { itemId = 'r', delta = 'private' })
event('item/commandExecution/outputDelta', { itemId = 'c', delta = 'raw' })
event('item/agentMessage/delta', { itemId = 'a', delta = 'stale', turnId = 'previous' })
event('item/agentMessage/delta', { itemId = 'a', delta = 'foreign', threadId = 'other' })
assert(#first.events == 0)
event('item/started', { item = { type = 'agentMessage', phase = 'commentary', id = 'a' } })
event('item/agentMessage/delta', { itemId = 'a', delta = 'Working' })
event(
  'item/completed',
  { item = { type = 'agentMessage', phase = 'commentary', text = 'Working…', id = 'a' } }
)
assert(first.events[1].text == 'Working' and first.events[2].text == '…')
event(
  'item/commandExecution/requestApproval',
  { command = 'test', availableDecisions = { 'accept', 'decline' } },
  7
)
local permission = first.events[#first.events]
assert(permission.kind == 'permission' and permission.detail == 'test', vim.inspect(first))
permission.reply(1)
permission.reply(2)
local response = proc:take()
assert(response.id == 7 and response.result.decision == 'accept' and proc:empty())
event('item/commandExecution/requestApproval', { command = 'test' }, 8)
event('serverRequest/resolved', { requestId = 8 })
assert(first.events[#first.events].dismissed)
first.events[#first.events].reply(1)
assert(proc:empty())
event('item/started', { item = { type = 'fileChange', id = 'f', changes = { { path = root .. '/file' } } } })
assert(first.events[#first.events].path == 'file')
event('item/fileChange/requestApproval', { itemId = 'f' }, 'file')
permission = first.events[#first.events]
assert(permission.detail == root .. '/file')
permission.reply(nil)
assert(proc:take().result.decision == 'decline')
event('item/permissions/requestApproval', { permissions = { network = { enabled = true } } }, 9)
first.events[#first.events].reply(1)
local grant = proc:take().result
assert(grant.scope == 'turn' and grant.permissions.network.enabled)
event('item/tool/requestUserInput', {
  questions = {
    { id = 'opt', question = 'Pick', options = { { label = 'Keep', description = 'same' } } },
    { id = 'custom', question = 'Which?', isOther = true, options = { { label = 'Default' } } },
    { id = 'free', question = 'Type' },
  },
}, 10)
local question = first.events[#first.events]
assert(question.kind == 'question' and question.choices[1] == 'Keep · same')
question.reply(1)
assert(first.events[#first.events].choices[2] == 'Other…')
first.events[#first.events].reply(2)
assert(not first.events[#first.events].choices)
first.events[#first.events].reply('different')
first.events[#first.events].reply('freeform')
local answers = proc:take().result.answers
assert(answers.custom.answers[1] == 'different')
assert(answers.opt.answers[1] == 'Keep' and answers.free.answers[1] == 'freeform')
event('item/fileChange/requestApproval', { itemId = 'f', threadId = 'other' }, 11)
assert(proc:take().result.decision == 'decline')
event('mcpServer/elicitation/request', {
  serverName = 'fixture',
  mode = 'form',
  requestedSchema = { properties = { field = { type = 'string' } } },
}, 12)
first.events[#first.events].reply('{"field":"value"}')
assert(proc:take().result.content.field == 'value')
event('unknown', {}, 13)
assert(proc:take().error.code == -32601)
event('item/fileChange/patchUpdated', { itemId = 'f', changes = { { path = root .. '/file' } } })
local previous = #first.events
event(
  'item/completed',
  { item = { type = 'fileChange', id = 'f', changes = { { path = root .. '/file' } } } }
)
assert(#first.events == previous + 1 and first.events[#first.events].kind == 'checkpoint')
event('item/agentMessage/delta', { itemId = 'b', delta = 'Done' })
local final = { type = 'agentMessage', id = 'b', phase = 'final_answer', text = 'Done!' }
event('item/completed', { item = final })
event('turn/completed', { turn = { id = 'turn', status = 'completed', items = { final } } })
expect(first)
assert(first.answer.text == 'Done!' and first.answer.session_id == 'main')
assert(first.events[#first.events].text == '!')
local delayed = start(editing, 'late child', 'main')
proc:reply('turn/start', { turn = { id = 'parent' } })
event('thread/started', { thread = { id = 'child', parentThreadId = 'main' } })
event('turn/started', { threadId = 'child', turn = { id = 'delegate' } })
event('turn/completed', { turn = { id = 'parent', status = 'completed', items = { final } } })
assert(not delayed.answer)
event('item/completed', {
  threadId = 'child',
  turnId = 'delegate',
  item = { type = 'fileChange', id = 'late', changes = { { path = root .. '/late' } } },
})
event('turn/completed', { threadId = 'child', turn = { id = 'delegate', status = 'completed' } })
expect(delayed)
assert(delayed.events[2].actor == 'agent' and delayed.events[2].path == 'late')
-- A closing snapshot can repeat an earlier start after the delegated
-- turn already ended. Historical activity must never restart a child.
local quick = start(editing, 'quick child', 'main')
proc:reply('turn/start', { turn = { id = 'parent2' } })
event('thread/started', { thread = { id = 'child2', parentThreadId = 'main' } })
event('turn/started', { threadId = 'child2', turn = { id = 'delegate2' } })
event('warning', { threadId = 'child2', turnId = 'delegate2', message = 'Tool unavailable' })
local warning = quick.events[#quick.events]
assert(warning.kind == 'warning' and warning.actor == 'agent' and warning.detail == 'Tool unavailable')
event('turn/completed', { threadId = 'child2', turn = { id = 'delegate2', status = 'completed' } })
local completed = #quick.events
proc:notify('warning', { threadId = 'child2', message = 'late child warning' })
assert(#quick.events == completed)
local old_start = { type = 'subAgentActivity', id = 'a2', agentThreadId = 'child2', kind = 'started' }
event('turn/completed', { turn = { id = 'parent2', status = 'completed', items = { old_start, final } } })
expect(quick)
local follow = start(editing, 'follow', 'main')
proc:reply('turn/start', { turn = { id = 'next' } })
local unavailable = 'Code Mode is unavailable because failed to spawn code-mode host '
  .. '/private/codex-code-mode-host: host executable was not found. Code mode will fail closed; '
  .. 'enable `features.code_mode_host` and install `codex-code-mode-host`.'
event('warning', { turnId = 'parent2', message = unavailable })
assert(not follow.answer and #follow.events == 0)
first.cancel()
expect(start(editing, 'busy'), 'busy')
follow.cancel()
expect(follow, 'cancelled')
assert(proc:take('turn/interrupt').params.turnId == 'next' and proc.stopped)
event('turn/completed', { turn = { id = 'next', status = 'completed' } })
assert(follow.replies == 1)
editing:close()

local readonly = module.new({ root = root, wrap = wrap, readonly = true })
local review = start(readonly, 'review', 'main')
local reviewer = initialize(2)
local policy = reviewer:reply('thread/start', {
  thread = { id = 'review' },
  cwd = root,
  sandbox = { type = 'readOnly', networkAccess = false },
  approvalPolicy = 'never',
})
assert(policy.sandbox == 'read-only' and policy.approvalPolicy == 'never' and not policy.model)
local request = reviewer:reply('turn/start', { turn = { id = 'r' } })
assert(request.sandboxPolicy.type == 'readOnly' and not request.sandboxPolicy.networkAccess)
assert(request.approvalPolicy == 'never' and not request.effort and not request.serviceTier)
reviewer:notify(
  'item/commandExecution/requestApproval',
  { threadId = 'review', turnId = 'r', command = 'write' },
  1
)
assert(reviewer:take().result.decision == 'decline' and #review.events == 0)
readonly:close()
expect(review, 'cancelled')

local recovery = module.new({ root = root, wrap = wrap, fast = false })
local missing = start(recovery, 'recover', 'missing')
local b = initialize(3)
b:fail('thread/resume', 'no rollout found')
b:reply('thread/start', { thread = { id = 'fresh' }, cwd = root })
local settings = b:reply('turn/start', { turn = { id = 'new' } })
assert(settings.threadId == 'fresh' and settings.serviceTierForTurn == 'default')
local err = { codexErrorInfo = { httpConnectionFailed = { httpStatusCode = 401 } }, message = 'private' }
b:notify('error', { threadId = 'fresh', turnId = 'new', willRetry = true, error = err })
assert(missing.events[1].action == 'retrying' and missing.events[1].detail == 'http_401')
b:notify('turn/completed', { threadId = 'fresh', turn = { id = 'new', status = 'failed', error = err } })
expect(missing, 'http_401')
assert(b.stopped)
local wrong = start(recovery, 'wrong root')
local c = initialize(4)
c:reply('thread/start', { thread = { id = 'other' }, cwd = root .. '/other' })
expect(wrong, 'workspace')
assert(c.stopped and c:empty())

-- A fail-closed warning can arrive before turn/started, with no turn ID.
local blocked = start(recovery, 'missing host')
local d = initialize(5)
d:notify('warning', { threadId = 'fresh', message = unavailable })
d:reply('thread/start', { thread = { id = 'current' }, cwd = root })
assert(not blocked.answer and #blocked.events == 0)
d:notify('warning', { threadId = 'current', message = 'Under-development features enabled: code_mode.' })
assert(not blocked.answer and #blocked.events == 1)
assert(blocked.events[1].kind == 'warning' and blocked.events[1].detail:find('code_mode', 1, true))
for i, message in ipairs({ 'Tool unavailable\n/private/args', 'password=' .. string.rep('a', 16) }) do
  d:notify('warning', { threadId = 'current', message = message })
  assert(blocked.events[i + 1].detail == '[redacted]')
  assert(not vim.inspect(blocked.events):find(message, 1, true))
end
d:notify('warning', { threadId = 'current', message = unavailable })
assert(blocked.error == 'codex-code-mode-host' and d.stopped, vim.inspect(blocked))
assert(not vim.inspect(blocked.events):find('/private/', 1, true))
d:notify('turn/completed', { threadId = 'current', turn = { id = 'late', status = 'completed' } })
expect(blocked, 'codex-code-mode-host')

-- A warning may even precede the thread/start response. Match the
-- thread first and avoid sending a turn to a broken runtime.
local startup = start(recovery, 'startup')
local e = initialize(6)
e:notify('warning', { threadId = 'startup', message = unavailable })
assert(not startup.answer)
e:reply('thread/start', { thread = { id = 'startup' }, cwd = root })
expect(startup, 'codex-code-mode-host')
assert(e.stopped and e:empty() and #startup.events == 0)
recovery:close()
local function catalog()
  local client = module.new({ root = root, wrap = wrap })
  local outcome = { calls = 0, progress = {} }
  outcome.cancel = client:catalog(function(err, result)
    outcome.calls, outcome.err, outcome.result = outcome.calls + 1, err, result
    client:close()
  end, function(event)
    outcome.progress[#outcome.progress + 1] = event.detail
  end)
  return outcome, handshake(launches + 1)
end
local listed, server = catalog()
server:reply('config/read', {
  config = { model = 'custom', model_reasoning_effort = 'high', service_tier = 'fast' },
})
server:reply('account/read', { account = { type = 'chatgpt', planType = 'go', email = 'private' } })
server:reply('model/list', { data = { { model = 'hidden', hidden = true } }, nextCursor = 'more' })
local page = server:reply('model/list', { data = { entry, entry }, nextCursor = vim.NIL })
assert(page.cursor == 'more')
assert(listed.calls == 1 and not listed.err and server.stopped and server:empty(), vim.inspect(listed))
assert(vim.deep_equal(listed.progress, { 'app-server', 'configuration', 'account', 'models' }))
local data = listed.result
assert(data.default == 'custom' and data.effort == 'high' and data.fast)
assert(data.source == 'ChatGPT Go' and not vim.inspect(data):find('private', 1, true))
local model = data.models[1]
assert(#data.models == 1 and model.id == 'custom' and model.name == 'Custom' and model.fast)
assert(model.default_effort == 'low' and vim.deep_equal(model.efforts, { 'low', 'high' }))
local noauth, login = catalog()
login:reply('config/read', { config = {} })
login:reply('account/read', { account = vim.NIL, requiresOpenaiAuth = true })
assert(noauth.calls == 1 and noauth.err == 'auth' and login.stopped)
local cancelled, waiting = catalog()
cancelled.cancel()
waiting:reply('config/read', { config = {} })
assert(cancelled.calls == 1 and cancelled.err == 'cancelled' and waiting.stopped)
local repeated, pages = catalog()
pages:reply('config/read', { config = {} })
pages:reply('account/read', { account = { type = 'apiKey' } })
for _ = 1, 2 do
  pages:reply('model/list', { data = {}, nextCursor = 'duplicate' })
end
assert(repeated.calls == 1 and repeated.err == 'protocol' and pages.stopped)
local pinned = module.new(vim.tbl_extend('force', config, { source = 'ChatGPT Plus' }))
local changed = start(pinned, 'changed')
local other = handshake(launches + 1)
other:reply('config/read', { config = {} })
other:reply('account/read', { account = { type = 'apiKey' } })
expect(changed, 'route')
assert(other.stopped and other:empty())
local wrong_provider = start(module.new(config), 'resumed elsewhere')
local override = initialize(launches + 1)
override:reply('thread/start', {
  thread = { id = 'unexpected' },
  cwd = root,
  model = 'custom',
  modelProvider = 'other',
  serviceTier = 'priority',
})
expect(wrong_provider, 'route')
assert(override.stopped and override:empty())
local rerouted = start(module.new(config), 'alternate')
local redirected = initialize(launches + 1)
redirected:reply('thread/start', {
  thread = { id = 'pinned' }, cwd = root, model = 'custom', serviceTier = 'priority',
})
redirected:reply('turn/start', { turn = { id = 'turn' } })
redirected:notify('model/rerouted', { threadId = 'pinned', turnId = 'turn', fromModel = 'custom', toModel = 'alternate' })
expect(rerouted, 'rerouted')
assert(rerouted.startup[#rerouted.startup].model == 'alternate' and redirected.stopped)
for _, selection in ipairs({ { model = 'typo' }, { effort = 'typo' } }) do
  local unknown = start(module.new(vim.tbl_extend('force', config, selection)), 'blocked')
  local cli = initialize(launches + 1)
  expect(unknown, next(selection))
  assert(cli.stopped and cli:empty())
end
process.spawn = saved

-- A detached group is local to one request. Its descendants may inherit
-- provider pipes and must not outlive a cancellation.
if vim.fn.has('linux') == 1 then
  local child
  local group = assert(process.spawn({ '/bin/sh', '-c', [[sleep 60 & echo "{\"pid\":$!}"; wait]] }, {
    group = true,
    on_message = function(msg) child = msg.pid end,
  }))
  wait(function() return child end)
  group:stop()
  wait(function()
    local f = io.open('/proc/' .. child .. '/stat', 'r')
    if not f then return true end
    local state = f:read('*l')
    f:close()
    return state and state:find('%) Z ')
  end)
end
vim.fn.delete(root, 'rf')
