-- A child can stay alive forever without sending its startup response.
-- Cancelling one waiter preserves the handshake. Cancelling the last waiter
-- releases it even when idle forks share the transport.
local process = require('llmfe.providers.process')
local root = vim.fn.tempname()
vim.env.XDG_STATE_HOME = root
vim.fn.mkdir(root, 'p')
for _, name in ipairs({ 'acp', 'codex', 'opencode' }) do
  local launches, stops = 0, 0
  process.spawn = function()
    launches = launches + 1
    local alive = true
    return {
      alive = function() return alive end,
      send = function(_, msg) assert(msg.method == 'initialize') return true end,
      stop = function()
        assert(alive)
        alive, stops = false, stops + 1
      end,
    }
  end
  local a = require('llmfe.providers.' .. name).new()
  local b = a.fork()
  a.start({ root = root })
  b.start({ root = root })
  local left, right
  a.request({ id = 1 }, function(err) left = err end)
  b.request({ id = 2 }, function(err) right = err end)
  a.cancel(1)
  assert(left == 'cancelled' and not right and launches == 1 and stops == 0, name)
  b.cancel(2)
  assert(right == 'cancelled' and stops == 1, name)
  local retry
  a.request({ id = 3 }, function(err) retry = err end)
  assert(launches == 2 and not retry, name)
  a.cancel(3)
  assert(retry == 'cancelled' and stops == 2, name)
  local stopped
  a.request({ id = 4 }, function(err) stopped = err end)
  a.stop()
  assert(stopped == 'stopped' and stops == 3, name)
  b.stop()
  print('ok - ' .. name .. ' stalled shared startup, scoped cancellation and retry')
end
vim.fn.delete(root, 'rf')
