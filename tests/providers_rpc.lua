local process = require('llmfe.providers.process')
local http = require('llmfe.providers.http')
local tmp = vim.fn.tempname()
vim.env.XDG_STATE_HOME = tmp
local fixture = vim.fn.fnamemodify('tests/rpc_fixture.py', ':p')
local function command(mode, arg) return { 'python3', '-I', fixture, mode, arg } end

local function await(start)
  local result
  start(function(...)
    assert(result == nil, 'duplicate callback')
    assert(not vim.in_fast_event())
    result = { ... }
  end)
  assert(vim.wait(3000, function() return result ~= nil end, 5), 'timeout')
  return unpack(result, 1, 3)
end

local received, failed = {}
local echo = assert(process.spawn(command('echo'), {
  on_error = function(err) failed = err end,
  on_message = function(msg)
    assert(not vim.in_fast_event())
    received[#received + 1] = msg
  end,
}))
local long = ('世'):rep(5600000)
assert(echo:send({ value = long }))
assert(echo:send({ value = 'two' }))
assert(vim.wait(10000, function() return #received == 2 or failed end, 5))
assert(not failed, failed)
assert(received[1].value == long and received[2].value == 'two')
echo:stop()
assert(not echo:alive() and not echo:send({}))
assert(not process.spawn({ '/nonexistent/llmfe' }))
assert(await(function(cb) assert(process.spawn(command('malformed'), { on_error = cb })) end) == 'json')
local saw_message
local closed = await(function(cb)
  assert(process.spawn({ 'python3', '-I', '-c',
    'import os,sys; print("{}",flush=True); os.close(1); sys.stdin.read()' }, {
    on_message = function() saw_message = true end,
    on_error = cb,
  }))
end)
assert(saw_message and closed == 'exit')
print('ok - NDJSON split UTF-8, framing failure + shutdown')

local function adapter(name, opts)
  opts = opts or {}
  package.loaded['llmfe.providers.command'] = function(provider)
    assert(provider == name)
    return command(provider, opts.arg)
  end
  local a = require('llmfe.providers.' .. name).new()
  local settings = {
    root = tmp .. '/project',
    model = opts.model or (name == 'opencode' and 'test/fixture' or 'fixture'),
    source = opts.source,
    effort = opts.effort or 'high',
    fast = opts.fast,
  }
  if opts.defaults then
    settings.model, settings.effort = nil, nil
  end
  a.start(settings)
  a.resume(opts.id)
  return a
end

local function req(id, prompt)
  return { id = id, system = 'json', prompt = prompt or '{}', schema = { type = 'object' } }
end

local function run(a, id, prompt)
  return await(function(cb) a.request(req(id, prompt), cb) end)
end

local function check_error(name, opts, expected)
  local a = adapter(name, opts)
  local err = run(a, 1)
  a.stop()
  assert(err == expected, ('expected %s, got %s'):format(expected, tostring(err)))
end

local function cancel_and_replace(a)
  local n = 0
  a.request(req(50, 'wait'), function(reason)
    assert(reason == 'cancelled')
    n = n + 1
  end)
  a.cancel(49)
  a.cancel(50)
  local err, answer = run(a, 51)
  assert(not err and answer and n == 1, tostring(err))
end

local function cancel_and_compact(a)
  local cancelled
  a.request(req(42, 'wait'), function(reason) cancelled = reason end)
  a.cancel(42)
  local err = await(function(cb) a.compact('decisions', cb) end)
  assert(not err and cancelled == 'cancelled', tostring(err))
end

local c = adapter('codex', { id = 'missing' })
local pid
for i = 1, 20 do
  local err, answer, session = run(c, i)
  assert(not err and session == 'codex-test', tostring(err))
  local data = vim.json.decode(answer)
  pid = pid or data.pid
  assert(data.sequence == i and data.pid == pid)
end
cancel_and_compact(c)
cancel_and_replace(c)
c:stop()
c = adapter('codex', { source = 'API' })
local actions = {}
local limited = await(function(cb)
  local query = req(1, 'rate-limit')
  query.on_activity = function(action, detail) actions[action] = detail end
  c.request(query, cb)
end)
assert(limited == 'http_429' and actions.retrying == 'http_429', vim.inspect({ limited, actions }))
assert(actions.connecting and actions.checking and actions.starting and actions.sending and actions.waiting)
assert(not vim.inspect(actions):find('private', 1, true))
c.stop()
check_error('codex', { source = 'ChatGPT Go' }, 'route')
c = adapter('codex', { id = 'codex-test' })
local message, commentary
local err, answer = await(function(cb)
  local query = req(1)
  query.on_output = function(text, kind)
    if kind == 'commentary' then commentary = text else message = text end
  end
  c.request(query, cb)
end)
assert(not err and vim.json.decode(answer).sequence == 11)
assert(message == answer and commentary == 'ignore')
assert(run(c, 2, 'approval') == 'permission')
c:stop()
check_error('codex', { model = 'unknown' }, 'model')
local rerouted = adapter('codex')
assert(run(rerouted, 1, 'reroute') == 'rerouted')
rerouted.stop()
check_error('codex', { effort = 'unknown' }, 'effort')
check_error('codex', { arg = 'unsafe' }, 'isolation')
for _, mode in ipairs({ 'agents-enabled', 'agents-missing', 'agents-v2' }) do
  check_error('codex', { arg = mode }, 'isolation')
end
check_error('codex', { fast = true }, 'fast')
check_error('codex', { fast = true, arg = 'mismatch' }, 'fast')
check_error('codex', { fast = true, arg = 'conflicting' }, 'fast')
check_error('codex', { fast = true, arg = 'priority', effort = 'unknown' }, 'effort')
check_error('codex', { fast = true, arg = 'priority', model = 'unknown' }, 'model')
for _, mode in ipairs({ 'priority', 'additionalSpeedTiers' }) do
  local quick = adapter('codex', { fast = true, arg = mode, id = 'codex-test' })
  local problem, answer = run(quick, 1)
  assert(not problem and vim.json.decode(answer).sequence == 11, problem)
  assert(not run(quick, 2))
  quick:stop()
end
for _, opts in ipairs({
  { arg = 'inherit', defaults = true },
  { arg = 'standard', defaults = true, fast = false },
  { arg = 'fast-default', defaults = true, fast = true },
}) do
  local implicit = adapter('codex', opts)
  for i = 1, 2 do
    local problem, output = run(implicit, i)
    assert(not problem and vim.json.decode(output).sequence == i, opts.arg .. ': ' .. tostring(problem))
  end
  implicit:stop()
end
print('ok - Codex Fast, standard, inherited speed, missing and mismatched tiers')
print('ok - Codex handshake, 20 turns / 1 PID, resume, compact, cancel, permissions + model checks')

-- Feed the actual HTTP parser in pieces without requiring a network sandbox
-- exception or binding any listening socket in the default test suite.
local function request(url, headers)
  return await(function(cb) http.request({ url = url, method = 'GET', headers = headers }, cb) end)
end
assert(request('http://127.0.0.1.example.com/') == 'url')
assert(request('http://localhost@evil/') == 'url')
assert(request('http://localhost/\r\n') == 'url')
assert(request('http://localhost/', { Test = 'value\r\nX: bad' }) == 'headers')

local mock, real_tcp = nil, vim.uv.new_tcp
vim.uv.new_tcp = function()
  local socket = {}
  function socket:connect(host, port, cb)
    assert(host == '127.0.0.1' and port == 45551)
    vim.schedule(cb)
    return true
  end
  function socket:close() self.closed = true end
  function socket:read_start(cb)
    self.read = cb
    return 0
  end
  function socket:write(data)
    local chunks = mock(data)
    vim.schedule(function()
      for _, chunk in ipairs(chunks) do
        if not self.closed then self.read(nil, chunk) end
      end
    end)
    return true
  end
  return socket
end
local url = 'http://localhost:45551/test'
mock = function()
  return { 'HTTP/1.1 200 OK\r\nTransfer-encoding: chu', 'nked\r\n\r\n3\r\n{"k\r\n', '4\r\n":1}\r\n0\r\n\r\n' }
end
local e, data, status = request(url)
assert(not e and data.k == 1 and status == 200)
mock = function() return { 'HTTP/1.1 403 Forbidden\r\n\r\nsecret' } end
assert(request(url) == 'http_403')
mock = function() return { 'HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n!' } end
assert(request(url) == 'json')
print('ok - private HTTP, headers, fragmented chunks + status failures')

-- A single chunk can span hundreds of network reads. Split both CRLF
-- delimiters and the UTF-8 payload at arbitrary byte positions.
for _, chunked in ipairs({ false, true }) do
  mock = function()
    local body = vim.json.encode({ text = long })
    local header = chunked and 'Transfer-Encoding: chunked' or 'Content-Length: ' .. #body
    local chunks = { 'HTTP/1.1 200 OK\r\nX-Info: ', ('x'):rep(65537), '\r\n' .. header .. '\r\n\r', '\n' }
    if chunked then chunks[#chunks + 1] = ('%x\r\n'):format(#body) end
    for i = 1, #body, 65536 do chunks[#chunks + 1] = body:sub(i, i + 65535) end
    if chunked then vim.list_extend(chunks, { '\r', '\n0\r\n\r\n' }) end
    return chunks
  end
  local problem, response = request(url)
  assert(not problem and response.text == long, tostring(problem))
end
mock = function() return { 'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}X\r\n' } end
assert(request(url) == 'http')
print('ok - large HTTP responses, fragmented length and chunk framing')

local timer = vim.uv.new_timer
local pending, reason
mock = function()
  pending = true
  return { 'HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{"partial":' }
end
vim.uv.new_timer = function() error('unexpected HTTP deadline') end
local cancel = http.request({ url = url }, function(err) reason = err end)
vim.uv.new_timer = timer
assert(vim.wait(500, function() return pending end, 5))
assert(not reason)
cancel()
assert(vim.wait(500, function() return reason end, 5) and reason == 'cancelled')
print('ok - pending HTTP body is cancellable without a deadline')

local sessions, replies, prompts, interrupts, compactions = {}, {}, 0, 0, 0
local catalog_reads, subscriptions = 0, 0
local unavailable
local cwd = assert(process.workspace(tmp .. '/project'))
local function reply(result)
  if not result then return { 'HTTP/1.1 204 No Content\r\n\r\n' } end
  local body = vim.json.encode(result)
  return { 'HTTP/1.1 200 OK\r\nContent-Len', 'gth: ' .. #body .. '\r\n\r\n', body:sub(1, 2), body:sub(3) }
end
do
  local model = require('llmfe.providers.local').new()
  model.start({ url = url })
  local scenario, pieces
  local function event(delta, reason)
    return 'data: ' .. vim.json.encode({ model = scenario == 'reroute' and 'wrong' or 'test', choices = { {
      index = 0, delta = delta, finish_reason = reason or vim.NIL,
    } } }) .. '\r\n\r\n'
  end
  mock = function(raw)
    if raw:match('GET /test/models ') then return reply({ data = { { id = 'test' } } }) end
    local payload = vim.json.decode(raw:match('\r\n\r\n(.*)$'))
    assert(payload.stream == true)
    assert(payload.messages[1].role == 'system' and payload.messages[1].content == 'json')
    if scenario == 'json' or scenario == 'wrong-json' then
      return reply({ model = scenario == 'wrong-json' and 'wrong' or nil,
        choices = { { finish_reason = 'stop', message = { content = 'answer' } } } })
    end
    local data = ': heartbeat\r\n\r\n' .. event({ reasoning_content = 'private' }) .. event({ content = 'λ' })
    if scenario == 'large' then
      data = event({ content = long }, 'stop')
    elseif scenario == 'tool' then
      data = data .. event({ tool_calls = { { name = 'denied' } } })
    elseif scenario == 'malformed' then
      data = data .. 'data: !\r\n\r\n'
    elseif scenario ~= 'partial' and scenario ~= 'cancel' then
      data = data .. event({ content = '好' }) .. event({}, scenario == 'length' and 'length' or 'stop')
    end
    if scenario ~= 'cancel' then data = data .. 'data: [DONE]\r\n\r\n' end
    local header = scenario == 'length-body' and ('Content-Length: ' .. #data) or 'Transfer-Encoding: chunked'
    if scenario ~= 'length-body' then data = ('%x\r\n%s\r\n'):format(#data, data) end
    local chunks = { 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n' .. header .. '\r\n\r\n' }
    local step = scenario == 'large' and 65536 or 1
    for i = 1, #data, step do chunks[#chunks + 1] = data:sub(i, i + step - 1) end
    return chunks
  end
  local function stream(mode)
    scenario, pieces = mode, {}
    local problem, answer = await(function(cb)
      local query = req(1)
      query.on_output = function(text)
        if not vim.in_fast_event() then pieces[#pieces + 1] = text end
      end
      model.request(query, cb)
      if mode == 'cancel' then
        assert(vim.wait(1000, function() return #pieces > 0 end))
        model.cancel(1)
      end
    end)
    return problem, answer, table.concat(pieces)
  end
  for _, mode in ipairs({ 'chunked', 'length-body' }) do
    local err, answer, text = stream(mode)
    assert(not err and answer == 'λ好' and text == answer, vim.inspect({ err, answer, text }))
  end
  assert(stream('tool') == 'permission')
  assert(stream('reroute') == 'rerouted' and #pieces == 0)
  assert(stream('wrong-json') == 'rerouted' and #pieces == 0)
  assert(stream('malformed') == 'json')
  assert(stream('partial') == 'turn')
  assert(stream('length') == 'turn')
  assert(stream('cancel') == 'cancelled' and table.concat(pieces) == 'λ')
  local problem, output, text = stream('large')
  assert(not problem and output == long and text == long)
  local err, answer = stream('json')
  assert(not err and answer == 'answer')
  model.stop()
  print('ok - local SSE, fragmented UTF-8, stop validation, tool denial, cancellation + JSON fallback')
end
mock = function(raw)
  local method, path = raw:match('^(%u+) /api/(%S+) HTTP')
  local auth = raw:match('Authorization: Basic (%S+)')
  assert(auth and vim.base64.decode(auth):match('^opencode:.+'))
  local bytes = raw:match('\r\n\r\n(.*)$')
  local p = #bytes > 0 and vim.json.decode(bytes) or {}
  if path == 'info' then return reply({ version = '2.6.4' }) end
  if path == 'event' then
    subscriptions = subscriptions + 1
    return {}
  end
  if path == 'model' then
    if unavailable then return reply({ data = {} }) end
    catalog_reads = catalog_reads + 1
    local models = { { providerID = 'test', id = 'built-in' } }
    if catalog_reads > 3 then
      models[#models + 1] = { providerID = 'test', id = 'fixture', variants = { { id = 'high' } } }
    end
    return reply({ location = { directory = cwd }, data = models })
  end
  if path == 'plugin' then
    local plugins = catalog_reads < 3 and {} or { { state = { status = 'active' } } }
    return reply({ location = { directory = cwd }, data = plugins })
  end
  if path == 'session' then
    assert(method == 'POST' and p.permissions[1].effect == 'deny' and p.model.variant == 'high')
    sessions[#sessions + 1] =
      { id = 'ses_ok', location = { directory = cwd }, permissions = p.permissions, model = p.model }
    return reply({ data = sessions[#sessions] })
  end
  if path == 'session/ses_ok' then return reply({ data = sessions[1] }) end
  if path == 'session/unsafe' then return reply({ data = { id = 'unsafe', permissions = {} } }) end
  if path == 'session/ses_ok/prompt' then
    assert(method == 'POST' and p.text:match('^json\n') and p.text:match('"schema"'))
    prompts = prompts + 1
    local id = 'm' .. prompts
    replies = {
      { type = 'assistant', content = { { type = 'reasoning' }, { type = 'text', text = '{"edits":[]}' } } },
      { type = 'user', id = p.text:match('stale$') and 'earlier' or id },
    }
    if p.text:match('offline$') then
      local failure = { type = 'provider.transport', message = 'private' }
      replies[1] = { type = 'idle', outcome = 'failed', error = failure }
    end
    return reply({ data = { id = id } })
  end
  if path == 'session/ses_ok/interrupt' then
    interrupts = interrupts + 1
    return reply({ interrupted = true })
  end
  if path == 'experimental/session/ses_ok/wait' then return reply() end
  if path == 'session/ses_ok/message?order=desc' then return reply({ data = replies }) end
  if path == 'session/ses_ok/synthetic' then
    assert(p.text == 'decisions' and p.resume == false)
    return reply({ data = { id = 'log' } })
  end
  if path == 'session/ses_ok/compact' then
    compactions = compactions + 1
    return reply({ data = { id = 'compact' } })
  end
  if path == 'session/ses_ok/message/compact' then
    return reply({ data = { type = 'compaction', status = 'completed' } })
  end
  error(path)
end
local o = adapter('opencode')
for i = 1, 3 do
  local problem, output, id = run(o, i)
  assert(not problem and output == '{"edits":[]}' and id == 'ses_ok', tostring(problem))
end
assert(catalog_reads == 4 and prompts == 3, 'catalog startup replayed a prompt')
assert(subscriptions == 1, 'route checks must run even without output callbacks')
assert(run(o, 4, 'stale') == 'stale')
assert(run(o, 5, 'offline') == 'connect')
cancel_and_compact(o)
cancel_and_replace(o)
o:stop()
o = adapter('opencode', { id = 'ses_ok' })
assert(not run(o, 9))
assert(#sessions == 1 and interrupts == 2 and compactions == 1)
o:stop()
check_error('opencode', { id = 'unsafe' }, 'isolation')
check_error('opencode', { model = 'fixture' }, 'model')
check_error('opencode', { model = 'unknown' }, 'model')
check_error('opencode', { effort = 'unknown' }, 'effort')
unavailable = true
check_error('opencode', { model = 'test/gone' }, 'model')
vim.uv.new_tcp = real_tcp
vim.fn.delete(tmp, 'rf')
print('ok - OpenCode V2 session, stale reply, cancel, compact, resume, permissions + variants')
