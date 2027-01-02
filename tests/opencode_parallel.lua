local process = require('llmfe.providers.process')
local http = require('llmfe.providers.http')
local tmp = vim.fn.tempname()
vim.env.XDG_STATE_HOME = tmp
local fixture = vim.fn.fnamemodify('tests/rpc_fixture.py', ':p')
package.loaded['llmfe.providers.command'] = function(name)
  assert(name == 'opencode')
  return { 'python3', '-I', fixture, name }
end
local opts = { root = tmp .. '/project' }
local spawn, children = process.spawn, {}
process.spawn = function(...)
  local proc = assert(spawn(...))
  children[#children + 1] = proc
  return proc
end

-- A real stdio process, with a deterministic HTTP barrier. Both prompts must
-- arrive before either wait can finish, even during cold startup.
local sessions, waiting, interrupted, results = {}, {}, {}, {}
local events, streams, activity = {}, {}, {}
local go = { providerID = 'opencode-go', id = 'flash', variant = 'high' }
local api = { providerID = 'opencode', id = 'flash', variant = 'high' }
local function emit(id, kind, data)
  data.sessionID = id
  events[#events].on_event({ type = 'session.' .. kind, data = data })
end
http.request = function(req, callback)
  local path = assert(req.url:match('/api/(.+)'))
  local id = path:match('session/(%w+)')
  local cancelled = false
  local function reply(data)
    vim.schedule(function()
      if not cancelled then callback(nil, data) end
    end)
  end
  if path == 'info' then
    reply({ version = '2.6.4' })
  elseif path == 'event' then
    events[#events + 1] = req
    return function() req.closed = true end
  elseif path == 'model' then
    reply({ data = { api, { providerID = 'opencode-go', id = 'flash', variants = { { id = 'high' } } } } })
  elseif path == 'session' then
    local session = req.body
    assert(session.permissions[1].effect == 'deny')
    if session.model then assert(vim.deep_equal(session.model, go)) end
    session.id = 's' .. (vim.tbl_count(sessions) + 1)
    sessions[session.id] = session
    reply({ data = session })
  elseif path == 'session/' .. id then
    reply({ data = sessions[id] })
  elseif path:match('/prompt$') then
    -- OpenCode receives the per-turn schema as JSON in the prompt.
    local raw, prompt = req.body.text:match('([^\n]+)\n([^\n]+)$')
    local fields = vim.json.decode(raw).schema.properties
    assert(vim.deep_equal(fields.edits.items.properties.target.enum, { prompt }))
    local criteria = fields.verification.items.properties.target.enum
    assert(vim.deep_equal(vim.fn.sort(criteria), { '', prompt }))
    sessions[id].prompt = prompt
    -- All forks deliberately share message IDs. Emit a replay, private
    -- metadata, then output for the new turn before the prompt reply.
    emit(id, 'inbox.delivered', { inboxID = 'previous' })
    emit(id, 'step.started', { assistantMessageID = 'old', model = api })
    emit(id, 'retry.scheduled', { error = { type = 'provider.auth' } })
    emit(id, 'text.delta', { assistantMessageID = 'old', delta = 'stale' })
    emit(id, 'inbox.delivered', { inboxID = 'msg' })
    local model = prompt == 'early' and api or sessions[id].model
    emit(id, 'step.started', { assistantMessageID = 'reply', model = model })
    emit(id, 'reasoning.delta', { assistantMessageID = 'reply', delta = 'private' })
    emit(id, 'text.delta', { assistantMessageID = 'old', delta = 'late' })
    if prompt ~= 'final' then
      emit(id, 'text.delta', { assistantMessageID = 'reply', delta = prompt:sub(1, 1) })
    end
    if prompt == 'early' then emit(id, 'inbox.delivered', { inboxID = 'other' }) end
    reply({ data = { id = 'msg' } })
  elseif path:match('/wait$') then
    waiting[sessions[id].prompt] = { id = id, release = reply }
  elseif path:match('/interrupt$') then
    interrupted[id] = true
    reply()
  elseif path:match('/message%?') then
    local model = sessions[id].prompt == 'final' and api or sessions[id].model
    reply({ data = {
      { type = 'assistant', model = model, content = { { type = 'text', text = sessions[id].prompt } } },
      { type = 'user', id = 'msg' },
    } })
  else
    error(path)
  end
  return function() cancelled = true end
end
local function send(a, key)
  streams[key] = ''
  local function observe(text) streams[key] = streams[key] .. text end
  local schema = require('llmfe.protocol').schema({ key }, true)
  local request = { id = key, prompt = key, system = 'json', schema = schema, on_output = observe }
  activity[key] = {}
  request.on_activity = function(action, detail) activity[key][action] = detail end
  a.request(request, function(err, value, id)
    assert(not results[key])
    results[key] = { err = err, value = value, id = id }
  end)
end
local function await(fn) assert(vim.wait(2500, fn, 5), 'timeout') end
local first = require('llmfe.providers.opencode').new()
local fork = first.fork
local second = fork()
first.start(opts)
second.start(opts)
send(first, 'one')
send(second, 'two')
await(function() return waiting.one and waiting.two end)
assert(#children == 1 and waiting.one.id ~= waiting.two.id)
assert(#events == 1 and streams.one == 'o' and streams.two == 't')
assert(activity.one.starting and activity.one.sending and activity.one.waiting)
assert(not activity.one.retrying and not activity.two.retrying)
emit(waiting.one.id, 'retry.scheduled', { error = { type = 'provider.transport', message = 'private' } })
assert(activity.one.retrying == 'connect' and not activity.two.retrying)
emit(waiting.two.id, 'text.delta', { assistantMessageID = 'reply', delta = 'w' })
assert(streams.two == 'tw' and streams.one == 'o')
waiting.two.release()
await(function() return results.two end)
assert(results.two.value == 'two' and not results.one)
assert(streams.two == 'two')
first.cancel('one')
emit(waiting.one.id, 'text.delta', { assistantMessageID = 'reply', delta = 'ignore' })
assert(streams.one == 'o')
await(function() return results.one end)
assert(results.one.err == 'cancelled' and interrupted[waiting.one.id])
first.stop()
local third = fork()
third.start(opts)
third.resume(results.two.id)
send(third, 'three')
send(second, 'four')
await(function() return waiting.three and waiting.four end)
assert(waiting.three.id ~= results.two.id and waiting.four.id == results.two.id)
assert(#children == 1 and children[1]:alive())
third.stop()
assert(interrupted[waiting.three.id] and results.three.err == 'stopped')
local routed = fork()
routed.start({ root = opts.root, model = 'opencode-go/flash', effort = 'high' })
send(routed, 'early')
await(function() return results.early or waiting.early end)
assert(results.early and results.early.err == 'model' and streams.early == '' and not waiting.early)
assert(activity.early.rerouted == 'opencode/flash')
send(routed, 'late')
await(function() return waiting.late end)
emit(waiting.late.id, 'step.started', { assistantMessageID = 'next', model = api })
emit(waiting.late.id, 'text.delta', { assistantMessageID = 'next', delta = 'wrong provider' })
assert(results.late.err == 'model' and streams.late == 'l' and interrupted[waiting.late.id])
send(routed, 'variant')
await(function() return waiting.variant end)
emit(waiting.variant.id, 'step.started', {
  assistantMessageID = 'next', model = { providerID = 'opencode-go', id = 'flash', variant = 'low' },
})
assert(results.variant.err == 'effort' and interrupted[waiting.variant.id])
send(routed, 'final')
await(function() return waiting.final end)
waiting.final.release()
await(function() return results.final end)
assert(results.final.err == 'model' and streams.final == '' and activity.final.rerouted == 'opencode/flash')
send(routed, 'matched')
await(function() return waiting.matched end)
emit(waiting.matched.id, 'step.started', {
  assistantMessageID = 'next', model = { providerID = 'opencode-go', id = 'flash' },
})
waiting.matched.release()
await(function() return results.matched end)
assert(results.matched.value == 'matched' and streams.matched == 'matched' and not activity.matched.rerouted)
routed.stop()
assert(not results.four and not interrupted[waiting.four.id] and not events[1].closed)
print('ok - isolated OpenCode rejects provider and effort changes without interrupting a sibling')
waiting.four.release()
await(function() return results.four end)
assert(results.four.value == 'four')
assert(streams.four == 'four' and not events[1].closed)
second.stop()
assert(not children[1]:alive() and events[1].closed)
local last = fork()
last.start(opts)
send(last, 'last')
await(function() return waiting.last end)
assert(#children == 2 and #events == 2)
last.stop()
assert(not children[2]:alive() and events[2].closed)
vim.fn.delete(tmp, 'rf')
print('ok - parallel OpenCode sessions, cancellation and shared server lifetime')
