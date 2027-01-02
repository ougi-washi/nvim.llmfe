local sessions = require('llmfe.session')
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, 'p')
vim.env.XDG_STATE_HOME = dir

-- A pending request or compaction stays live until completion or explicit
-- cancellation. Catch deadline scheduling without waiting on a wall clock.
local late, cancelled, stopped
local adapter = {
  request = function(_, cb) late = cb end,
  cancel = function(id) cancelled = id end,
  compact = function(_, cb) late = cb end,
  stop = function() stopped = true end,
}
local session = sessions.new({
  adapter = adapter,
  memory = { persist = false, compact = 'after_review' },
})
local defer = vim.defer_fn
vim.defer_fn = function() error('unexpected provider deadline') end
session:request(dir, { id = 1 }, function() error('cancelled request delivered') end)
assert(late and session.tasks[1])
session:cancel(1)
assert(cancelled == 1 and not session.tasks[1])
late(nil, '{"edits":[]}')
late = nil
assert(vim.fn.writefile({ 'source' }, dir .. '/a') == 0)
session:finish(dir, { { path = 'a', accepted = true } })
assert(vim.wait(1000, function() return late and session.compacting end, 5))
session:cancel()
assert(stopped and not session.compacting)
late('late')
vim.defer_fn = defer
vim.wait(10)
assert(not session.warning)
print('ok - pending request and compaction can be cancelled, late replies ignored')

-- Neither child acknowledges initialization or cancellation. A subsequent
-- request must launch a replacement even when queued during the interrupt.
local adapters, interrupted, recovered = {}, {}, {}
package.loaded['llmfe.providers.command'] = function(provider)
  return {
    'python3', '-I', '-c',
    'import os,sys,time; path=sys.argv[1]; first=not os.path.exists(path); '
      .. 'open(path,"a").write("start\\n"); time.sleep(10 if first else 0)',
    dir .. '/' .. provider,
  }
end
for _, provider in ipairs({ 'codex', 'opencode' }) do
  local a = require('llmfe.providers.' .. provider).new()
  adapters[provider] = a
  a.start({ root = dir })
  a.request({ id = 1 }, function(reason) interrupted[provider] = reason end)
end
assert(vim.wait(2000, function()
  return vim.uv.fs_stat(dir .. '/codex') and vim.uv.fs_stat(dir .. '/opencode')
end, 5))
for provider, a in pairs(adapters) do
  assert(not interrupted[provider])
  a.cancel(1)
  a.request({ id = 2 }, function(reason) recovered[provider] = reason end)
end
assert(vim.wait(5000, function() return vim.tbl_count(recovered) == 2 end, 5), vim.inspect(recovered))
for provider, a in pairs(adapters) do
  a.stop()
  assert(interrupted[provider] == 'cancelled', provider)
  assert(recovered[provider] == 'exit' and #vim.fn.readfile(dir .. '/' .. provider) == 2, provider)
  print('ok - ' .. provider .. ' interrupt without acknowledgement and restart')
end
vim.fn.delete(dir, 'rf')
