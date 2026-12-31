local sessions = require('ai_fe.session')
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, 'p')
vim.env.XDG_STATE_HOME = dir
for _, provider in ipairs({ 'codex', 'opencode' }) do
  local file = dir .. '/' .. provider
  local session = sessions.new({
    provider = provider,
    timeout = 175,
    memory = { persist = false },
    command = {
      'python3',
      '-I',
      '-c',
      'import sys,time; open(sys.argv[1],"a").write("start\\n"); time.sleep(5)',
      file,
    },
  })
  local function hung(id)
    local result
    session:request(dir, { id = id }, function(reason) result = reason end)
    assert(vim.wait(750, function() return result end, 5))
    assert(result == 'timeout', tostring(result))
  end
  hung(1)
  hung(2)
  session:stop()
  assert(#vim.fn.readfile(file) == 2, provider .. ' did not replace unresponsive adapter')
  print('ok - ' .. provider .. ' timeout → restart')
end

for _, provider in ipairs({ 'codex', 'opencode' }) do
  local a = require('ai_fe.providers.' .. provider).new()
  a.start({ root = dir, timeout = 500, command = { 'python3', '-I', '-c', 'import time;time.sleep(6)' } })
  local problem
  a.request({ id = 1 }, function(reason) problem = reason end)
  a.cancel(1)
  local delivered = vim.wait(1500, function() return problem end, 5)
  a.stop()
  assert(delivered and problem == 'cancelled', provider .. ' interrupt timeout')
  print('ok - ' .. provider .. ' interrupt without acknowledgement')
end
vim.fn.delete(dir, 'rf')
