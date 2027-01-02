-- Exercise ordering and failure paths that are difficult to force through
-- the installed CLI. The real offline transport test is native_opencode.py.
local process = require('llmfe.providers.process')
local http = require('llmfe.providers.http')
local native = require('llmfe.providers.native_opencode')
local children, requests = {}, {}
local root, url = '/project', 'http://127.0.0.1:10000'
local function wrap(argv) return vim.list_extend({ 'isolated' }, argv) end
local function await(fn) assert(vim.wait(1000, fn, 5)) end

process.spawn = function(argv, opts)
  assert(argv[1] == 'isolated' and opts.group and opts.cwd == root)
  assert(opts.env.OPENCODE_PASSWORD and not opts.env.OPENCODE_CONFIG_CONTENT)
  local proc = { opts = opts }
  function proc:alive() return not self.stopped end
  function proc:stop() self.stopped = true end
  children[#children + 1] = proc
  return proc
end

http.request = function(options, callback)
  assert(options.url:sub(1, #url) == url and options.headers.Authorization:match('^Basic '))
  local item = {
    method = options.method,
    body = options.body,
    path = options.url:match('/api/(.+)$'),
    reply = callback,
    event = options.on_event,
  }
  requests[#requests + 1] = item
  return function() item.cancelled = true end
end

local function take(path, method)
  await(function() return #requests > 0 end)
  local item = table.remove(requests, 1)
  assert(item.path == path and item.method == (method or 'GET'), vim.inspect(item))
  return item
end

local function run(client, session)
  local turn = { events = {}, startup = {}, calls = 0 }
  turn.cancel = client:run(
    { prompt = 'exact request', session_id = session },
    function(event)
      local events = turn.started and turn.events or turn.startup
      events[#events + 1] = event
      if event.action == 'waiting' and event.detail == 'model response' then turn.started = true end
    end,
    function(err, answer)
      turn.calls, turn.err, turn.answer = turn.calls + 1, err, answer
    end
  )
  return turn
end

local function failure(config, reason)
  local turn = run(native.new(config))
  await(function() return turn.calls > 0 end)
  assert(turn.err == reason and turn.calls == 1, vim.inspect(turn))
end

failure({ root = root, fast = true, wrap = wrap }, 'fast')
failure({ root = root }, 'isolation')
failure({ root = root, wrap = function() return nil, 'workspace' end }, 'workspace')
assert(#children == 0)

-- Failing or cancelling a first handshake releases waiting requests.
local config = { root = root, wrap = wrap }
local cold, adapter = native.new(config), native.new(config)
local bad, main = run(cold), run(adapter)
await(function() return #children > 0 end)
assert(#children == 1)
children[1].opts.on_message({ url = 'https://remote.invalid:9000' })
assert(bad.err == 'url' and children[1].stopped)
await(function() return #children == 2 end)
local child = children[2]
child.opts.on_message({ url = url })
take('info').reply(nil, { version = '2.6.4' })
local default = { providerID = 'opencode-go', id = 'flash', name = 'Flash', variants = { { id = 'high' } } }
local function ready()
  take('plugin').reply(nil, { location = { directory = root }, data = { { id = 'builtin' } } })
  take('model/default').reply(nil, { data = default })
end
ready()
local create = take('session', 'POST')
assert(not create.body.permissions and create.body.model.providerID == 'opencode-go')
local session = vim.tbl_extend('force', create.body, { id = 'root' })
create.reply(nil, { data = session })
local stream = take('event')
local function event(kind, target, data)
  data = data or {}
  data.sessionID = target
  stream.event({ type = kind, data = data })
end
event('server.connected')
local prompt = take('session/root/prompt', 'POST')
assert(vim.deep_equal(prompt.body, { text = 'exact request' }))
assert(vim.iter(main.startup):any(function(event)
  return event.kind == 'model' and event.model == 'opencode-go/flash' and event.source == 'OpenCode Go'
end))
assert(vim.iter(main.startup):any(function(event) return event.action == 'waiting' end))
event('session.inbox.delivered', 'root', { inboxID = 'previous' })
event('session.step.started', 'root', { assistantMessageID = 'old' })
event('session.text.delta', 'root', { assistantMessageID = 'old', delta = 'stale' })
event('session.inbox.delivered', 'root', { inboxID = 'message' })
event('session.step.started', 'root', { assistantMessageID = 'answer' })
event('session.reasoning.delta', 'root', { assistantMessageID = 'answer', delta = 'private' })
event('session.text.delta', 'other', { assistantMessageID = 'answer', delta = 'other' })
event('session.text.delta', 'root', { assistantMessageID = 'old', delta = 'late' })
event('session.text.delta', 'root', { assistantMessageID = 'answer', delta = 'ok' })
assert(#main.events == 0)
prompt.reply(nil, { data = { id = 'message', sessionID = 'root' } })
local wait = take('experimental/session/root/wait', 'POST')
assert(main.started and #main.events == 1 and main.events[1].text == 'ok', vim.inspect(main.events))

-- Nested agents can ask questions or request approval. They cannot stream
-- private reasoning, raw tool output or a replacement parent answer.
event('session.created', 'child', { parentID = 'root' })
event('experimental.job.updated', nil, { info = { sessionID = 'child', childSessionID = 'leaf' } })
event('session.step.started', 'leaf', { assistantMessageID = 'agent' })
event('session.text.delta', 'leaf', { assistantMessageID = 'agent', delta = 'peer-only' })
event('session.tool.input.started', 'leaf', { assistantMessageID = 'agent', id = 'call', name = 'edit' })
event('session.tool.called', 'leaf', {
  assistantMessageID = 'agent',
  id = 'call',
  input = { path = '/project/sub/test.lua', newString = 'unshown' },
})
event('session.tool.success', 'leaf', { assistantMessageID = 'agent', id = 'call', content = 'unshown' })
assert(main.events[2].actor == 'agent' and main.events[2].action == 'editing')
assert(main.events[2].path == 'sub/test.lua' and main.events[3].kind == 'checkpoint')
event('permission.asked', 'other', { id = 'wrong' })
local permission = { id = 'request', action = 'edit', resources = { 'sub/test.lua' } }
event('permission.asked', 'leaf', permission)
event('permission.asked', 'leaf', permission)
assert(#main.events == 4 and main.events[4].detail == 'sub/test.lua')
main.events[4].reply(nil)
main.events[4].reply(1)
local deny = take('session/leaf/permission/request/reply', 'POST')
assert(deny.body.decision == 'reject')
deny.reply()
event('form.created', nil, {
  form = {
    sessionID = 'child',
    id = 'form',
    title = 'Confirm',
    fields = {
      { type = 'boolean', key = 'a' },
      { type = 'string', key = 'skip', when = { { key = 'a', op = 'eq', value = true } } },
      { type = 'string', key = 'b', custom = true, options = { { value = 'default', label = 'Default' } } },
      { type = 'multiselect', key = 'c', options = { { value = 'one' }, { value = 'two' } } },
    },
  },
})
main.events[5].reply(2)
main.events[6].reply(2)
main.events[7].reply('custom')
main.events[8].reply(2)
main.events[9].reply(3)
local response = take('session/child/form/form/reply', 'POST')
assert(vim.deep_equal(response.body.answer, { a = false, b = 'custom', c = { 'two' } }))
response.reply()

-- The first wait can end before the child wakes the parent. Read through
-- arbitrary pages to validate the admitted user before accepting a reply.
local jobs = 'experimental/job?sessionID=root&descendants=true&status=running'
wait.reply()
take(jobs).reply(nil, { data = { { childSessionID = 'child' } } })
take('experimental/session/child/wait', 'POST').reply()
take('experimental/session/root/wait', 'POST').reply()
take(jobs).reply(nil, { data = {} })
take('session/active').reply(nil, { data = { root = { type = 'running' } } })
take('experimental/session/root/wait', 'POST').reply()
take(jobs).reply(nil, { data = {} })
take('session/active').reply(nil, { data = {} })
take('session/root/message?order=desc').reply(nil, {
  data = {
    { type = 'idle', outcome = 'succeeded' },
    {
      type = 'assistant',
      id = 'answer',
      content = {
        { type = 'reasoning', text = 'private' },
        { type = 'tool' },
        { type = 'text', text = 'ok!' },
      },
    },
  },
  cursor = { next = 'opaque' },
})
take('session/root/message?cursor=opaque').reply(nil, { data = { { type = 'user', id = 'message' } } })
assert(main.calls == 1 and not main.err and main.answer.text == 'ok!' and main.answer.session_id == 'root')
assert(main.events[10].text == '!' and stream.cancelled)

-- Reuse the server but reject a session belonging to another workspace.
local invalid = run(adapter, 'root')
take('session/root').reply(
  nil,
  { data = vim.tbl_extend('force', session, { location = { directory = '/else' } }) }
)
assert(invalid.err == 'isolation' and child.stopped)
main.cancel()
assert(main.calls == 1)

local resumed = run(adapter, 'missing')
await(function() return #children == 3 end)
children[3].opts.on_message({ url = url })
take('info').reply(nil, { version = '2.6.4' })
ready()
take('session/missing').reply('http_404', nil, 404)
take('session', 'POST').reply(nil, { data = session })
stream = take('event')
event('server.connected')
local in_flight = take('session/root/prompt', 'POST')
resumed.cancel()
assert(resumed.err == 'cancelled' and children[3].stopped and in_flight.cancelled and stream.cancelled)
in_flight.reply(nil, { data = { id = 'ignored', sessionID = 'root' } })
event('permission.asked', 'root', permission)
assert(resumed.calls == 1 and #resumed.events == 0 and #requests == 0)
adapter:close()
local missing = run(native.new({ root = root, wrap = wrap, model = 'missing' }))
await(function() return #children == 4 end)
children[4].opts.on_message({ url = url })
take('info').reply(nil, { version = '2.6.4' })
take('model').reply(nil, { data = {} })
take('plugin').reply(nil, { location = { directory = root }, data = {} })
take('plugin').reply(nil, { data = {} })
take('model').reply(nil, { data = {} })
assert(missing.calls == 1 and missing.err == 'model' and children[4].stopped)
local effort = run(native.new({ root = root, wrap = wrap, effort = 'high' }))
await(function() return #children == 5 end)
children[5].opts.on_message({ url = url })
take('info').reply(nil, { version = '2.6.4' })
take('plugin').reply(nil, { location = { directory = root }, data = { { id = 'builtin' } } })
take('model/default').reply(
  nil,
  { data = { providerID = 'user', id = 'chosen', variants = { { id = 'high' } } } }
)
local resolved = take('session', 'POST')
assert(resolved.body.model.id == 'chosen' and resolved.body.model.variant == 'high')
effort.cancel()
print('ok - native OpenCode isolation, approvals, public output, pagination, cancellation')

local function discover()
  local client = native.new(config)
  local result = { calls = 0, activity = {} }
  local count = #children
  result.cancel = client:catalog(function(err, list)
    result.err, result.list, result.calls = err, list, result.calls + 1
  end, function(event) result.activity[event.action] = event.detail end)
  await(function() return #children > count end)
  result.child = children[#children]
  result.child.opts.on_message({ url = url })
  take('info').reply(nil, { version = '2.6.4' })
  return result
end
local loaded = discover()
take('plugin').reply(nil, { location = { directory = root }, data = {} })
assert(loaded.activity.starting and loaded.activity.waiting == 'OpenCode plugins')
take('plugin').reply(nil, { location = { directory = root }, data = { { id = 'builtin' } } })
take('provider').reply(nil, { data = {
  { id = 'opencode', name = 'OpenCode', headers = { token = 'hidden' } },
  { id = 'opencode-go', name = 'OpenCode Go' },
  { id = 'custom', name = 'My gateway' },
  { id = 'inactive', activation = 'disabled' },
} })
take('model').reply(nil, {
  data = {
    { providerID = 'opencode', id = 'flash', name = 'Flash', settings = { secret = 'hidden' } },
    { providerID = 'opencode-go', id = 'old', enabled = false },
    { providerID = 'inactive', id = 'off' },
  },
  cursor = { next = 'page2' },
})
take('model?cursor=page2').reply(nil, {
  data = { default, default, { providerID = 'custom', id = 'org/flash', name = 'Flash' } },
})
take('model/default').reply(nil, { data = default })
assert(loaded.calls == 1 and not loaded.err and loaded.child.stopped, vim.inspect(loaded))
assert(loaded.list.default == 'opencode-go/flash' and #loaded.list.models == 3)
assert(loaded.list.models[1].source == 'OpenCode API' and loaded.list.models[1].id == 'opencode/flash')
assert(loaded.list.models[2].source == 'OpenCode Go' and loaded.list.models[2].efforts[1] == 'high')
assert(loaded.list.models[3].source == 'My gateway' and loaded.list.models[3].id == 'custom/org/flash')
assert(not vim.inspect(loaded.list):find('hidden', 1, true))
assert(#requests == 0)
local aborted = discover()
local stale = take('plugin')
aborted.cancel()
stale.reply(nil, { data = { { id = 'builtin' } } })
assert(aborted.err == 'cancelled' and aborted.calls == 1 and aborted.child.stopped and #requests == 0)
local failed = discover()
take('plugin').reply('connect')
assert(failed.err == 'connect' and failed.calls == 1 and failed.child.stopped)
local pending_activation = discover()
take('plugin').reply(nil, { location = { directory = root }, data = {} })
pending_activation.cancel()
vim.wait(120)
assert(pending_activation.err == 'cancelled' and pending_activation.child.stopped and #requests == 0)
print('ok - OpenCode catalog routes, variants, disabled models, startup and cancellation')

local function admitted()
  local count = #children
  local turn = run(native.new({ root = root, wrap = wrap, model = 'opencode-go/flash', effort = 'high' }))
  await(function() return #children > count end)
  children[#children].opts.on_message({ url = url })
  take('info').reply(nil, { version = '2.6.4' })
  take('model').reply(nil, { data = {
    { id = 'flash', providerID = 'opencode' },
    default,
  } })
  local opened = take('session', 'POST')
  assert(opened.body.model.providerID == 'opencode-go' and opened.body.model.variant == 'high')
  opened.reply(nil, { data = vim.tbl_extend('force', opened.body, { id = 'root' }) })
  stream = take('event')
  event('server.connected')
  take('session/root/prompt', 'POST').reply(nil, { data = { id = 'request', sessionID = 'root' } })
  event('session.inbox.delivered', 'root', { inboxID = 'request' })
  return turn, take('experimental/session/root/wait', 'POST')
end

local mismatch, pending = admitted()
event('session.step.started', 'root', {
  assistantMessageID = 'response',
  model = { id = 'flash', providerID = 'opencode', variant = 'high' },
})
assert(mismatch.err == 'model' and pending.cancelled and stream.cancelled)
assert(mismatch.events[1].source == 'OpenCode API')
local function finish_messages(complete, messages)
  complete.reply()
  take(jobs).reply(nil, { data = {} })
  take('session/active').reply(nil, { data = {} })
  take('session/root/message?order=desc').reply(nil, { data = messages })
end
local changed, complete = admitted()
finish_messages(complete, {
  {
    type = 'assistant', id = 'response', model = { id = 'flash', providerID = 'opencode' },
    content = { { type = 'text', text = 'unexpected' } },
  },
  { type = 'user', id = 'request' },
})
assert(changed.err == 'model' and changed.answer.text == '' and stream.cancelled)
assert(#changed.events == 1 and changed.events[1].source == 'OpenCode API')
local lost, finished = admitted()
event('session.retry.scheduled', 'root', { error = { type = 'provider.transport', message = 'hidden' } })
assert(lost.events[1].action == 'retrying' and lost.events[1].detail == 'connection failed')
finish_messages(finished, {
  { type = 'idle', outcome = 'failed', error = { status = 401, response = 'hidden' } },
})
assert(lost.err == 'http_401' and not vim.inspect(lost.events):find('hidden', 1, true))
print('ok - OpenCode actual model, transport retries and auth failures without diagnostics')
