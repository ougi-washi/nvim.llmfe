local name = vim.env.ADAPTER
local system, launches = vim.system, 0
vim.system = function(...)
  launches = launches + 1
  return system(...)
end
local models = {
  opencode = 'fixture/stub',
  pi = 'fixture/stub',
  claude = 'sonnet',
  acp = 'gemini-2.5-flash',
  codex = 'gpt-6.3-astra',
}
local function open(id)
  local a = require('ai_fe.providers.' .. name).new()
  local config = { root = vim.env.HOME, timeout = 8000, max_bytes = 262144 }
  if not vim.env.AI_FE_NATIVE_DEFAULTS then
    config.effort = name == 'codex' and 'low' or name ~= 'acp' and 'high' or nil
    config.model = models[name]
  end
  a.start(config)
  a.resume(id)
  return a
end

local function await(start)
  local done, err, output, session
  start(function(e, value, id)
    assert(not done)
    done, err, output, session = true, e, value, id
  end)
  assert(vim.wait(12000, function() return done end, 5), 'timeout')
  assert(not err, err)
  return output, session
end

local function edit(a, id)
  local targets = { { id = 'file_1', relative = 'example.lua', text = 'return 41', linewise = true } }
  local marker = id == 6 and 'project_fresh' or id == 4 and 'project_beta' or 'project_alpha'
  local plan = { targets = targets, instruction = marker .. ' replace 41 with 42' }
  local request = require('ai_fe.prompt').build(id, plan, {}, {}, nil, {})
  local output, session = await(function(cb) a.request(request, cb) end)
  local changes = assert(require('ai_fe.patch').build(targets, output, 262144))
  assert(session and #changes == 1 and changes[1].variants[1][1] == 'return 42')
  return session
end

local first = open()
local id = edit(first, 1)
assert(id == edit(first, 2))
if first.compact then
  await(function(cb) first.compact('[{"path":"offline.lua","accepted":true}]', cb) end)
end
if name ~= 'claude' then
  assert(first.switch_project(vim.env.HOME .. '/other', nil))
  assert(id ~= edit(first, 4))
  assert(first.switch_project(vim.env.HOME, id))
  assert(id == edit(first, 5))
end
assert(launches == 1, 'extra process')
first.stop()
local second = open(id)
assert(id == edit(second, 3))
assert(launches == 2)
second.stop()
local missing = id:sub(1, -2) .. (id:sub(-1) == 'a' and 'b' or 'a')
local third = open(missing)
local recovered = edit(third, 6)
assert(recovered ~= id and (name == 'pi' or recovered ~= missing))
if name == 'acp' then
  local unknown = (id:sub(1, 1) == 'a' and 'b' or 'a') .. id:sub(2)
  assert(third.switch_project(vim.env.HOME, unknown))
  local fresh = edit(third, 6)
  assert(fresh ~= id and fresh ~= unknown and fresh ~= recovered)
end
third.stop()
