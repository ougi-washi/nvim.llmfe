-- Interleave RPC replies deliberately. Neither prompt may wait for the other.
local process = require('llmfe.providers.process')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.env.XDG_STATE_HOME = root
local launches, stops, sent, receive = 0, 0, {}
process.spawn = function(cmd, opts)
  assert(cmd[2] == '--acp' and vim.tbl_contains(cmd, '--admin-policy'))
  launches, receive = launches + 1, opts.on_message
  local alive = true
  return {
    alive = function() return alive end,
    send = function(_, frame)
      assert(alive)
      sent[#sent + 1] = frame
      return true
    end,
    stop = function()
      assert(alive)
      alive, stops = false, stops + 1
    end,
  }
end

local function take(method)
  local msg = table.remove(sent, 1)
  assert(msg and msg.method == method, vim.inspect({ method, msg }))
  return msg
end
local function result(frame, value) receive({ jsonrpc = '2.0', id = frame.id, result = value }) end
local function init()
  result(take('initialize'), {
    protocolVersion = 1,
    agentInfo = { name = 'gemini-cli' },
    agentCapabilities = { loadSession = true },
  })
end
local function chunk(id, text)
  receive({
    method = 'session/update',
    params = {
      sessionId = id,
      update = { sessionUpdate = 'agent_message_chunk', content = { type = 'text', text = text } },
    },
  })
end
local function ask(adapter, name)
  local res = { streamed = '' }
  local function output(text) res.streamed = res.streamed .. text end
  adapter.request({ id = 1, system = 'test', prompt = name, on_output = output }, function(err, out, sid)
    assert(not res.done, 'duplicate callback')
    res.done, res.err, res.out, res.sid = true, err, out, sid
  end)
  return res
end
local function done(frame) result(frame, { stopReason = 'end_turn' }) end

local a = require('llmfe.providers.acp').new()
local fork = a.fork
local b = fork()
local config = { root = root }
a.start(config)
b.start(config)
local first, second = ask(a, 'one'), ask(b, 'two')
assert(launches == 1 and #sent == 1)
init()
local x, y = take('session/new'), take('session/new')
assert(x.id ~= y.id and x.params.cwd == y.params.cwd)
result(y, { sessionId = 'B' })
result(x, { sessionId = 'A' })
local p, q = take('session/prompt'), take('session/prompt')
assert(p.id ~= q.id and p.params.sessionId == 'B' and q.params.sessionId == 'A')
if p.params.prompt[1].text:sub(-3) == 'one' then
  p, q = q, p
end
local left, right = q.params.sessionId, p.params.sessionId
assert(q.params.prompt[1].text:sub(-3) == 'one' and p.params.prompt[1].text:sub(-3) == 'two')
chunk(left, '1')
chunk(right, '2')
chunk('unknown', 'ignored')
chunk(left, 'a')
assert(first.streamed == '1a' and second.streamed == '2' and not first.done and not second.done)
done(q)
assert(first.out == '1a' and first.sid == left and not second.done)
chunk(right, 'b')
done(p)
assert(second.out == '2b' and second.sid == right)
print('ok - concurrent Gemini prompts, interleaved sessions and reverse replies')

-- Same external request IDs must still cancel only the issuing branch.
local abandoned, kept = ask(a, 'abort'), ask(b, 'ok')
local abort, pending = take('session/prompt'), take('session/prompt')
a.cancel(1)
chunk(left, 'ignored after cancellation')
assert(take('session/cancel').params.sessionId == left)
result(abort, { stopReason = 'cancelled' })
assert(abandoned.err == 'cancelled' and stops == 0)
chunk(left, 'late')
done(abort)
chunk(right, 'ok')
done(pending)
assert(kept.out == 'ok' and kept.streamed == 'ok' and abandoned.streamed == '')
a.stop()
assert(stops == 0)
local c = fork()
c.start(config)
c.resume(right)
local separate = ask(c, 'duplicate')
result(take('session/new'), { sessionId = right })
assert(separate.err == 'session' and #sent == 0 and stops == 0)
local denied = ask(c, 'permission')
result(take('session/new'), { sessionId = 'blocked' })
local blocked = take('session/prompt')
local sibling = ask(b, 'safe')
local safe = take('session/prompt')
receive({ id = safe.id, method = 'session/request_permission', params = { sessionId = 'blocked' } })
local denial = table.remove(sent, 1)
assert(denial.id == safe.id and denial.result.outcome.outcome == 'cancelled')
assert(take('session/cancel').params.sessionId == 'blocked' and denied.err == 'permission')
done(blocked)
chunk(right, 'safe')
done(safe)
assert(sibling.out == 'safe' and stops == 0)
print('ok - permission requests denied independently of client RPC ids')
local current = ask(c, 'fresh')
result(take('session/new'), { sessionId = 'C' })
local inflight = take('session/prompt')
local survivor = ask(b, 'other')
local other = take('session/prompt')
c.stop()
assert(take('session/cancel').params.sessionId == 'C' and current.err == 'stopped')
chunk('C', 'old')
done(inflight)
chunk(right, 'still here')
done(other)
assert(survivor.out == 'still here' and launches == 1 and stops == 0)
b.stop()
assert(stops == 1)
print('ok - scoped cancellation, duplicate session rejection and shared transport lifetime')

local last = receive
local d = fork()
d.start(config)
local fresh = ask(d, 'again')
assert(launches == 2)
init()
result(take('session/new'), { sessionId = 'A' })
local final = take('session/prompt')
last({ jsonrpc = '2.0', id = final.id, result = { stopReason = 'end_turn' } })
chunk('A', 'fresh')
done(final)
assert(fresh.out == 'fresh')
d.stop()
assert(stops == 2 and #sent == 0)
vim.fn.delete(root, 'rf')
print('ok - lazy reopen after last stop, stale transport ignored')
