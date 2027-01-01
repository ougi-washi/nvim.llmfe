local sessions = require('llmfe.session')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local started, cancelled, completed = 0, 0, 0
local adapter = {
  start = function(config)
    assert(config.root == root)
    started = started + 1
  end,
  request = function(req, cb) cb(nil, '{"edits":[]}', 'example-id') end,
  cancel = function() cancelled = cancelled + 1 end,
}
local cfg = { provider = adapter, memory = { persist = false, compact = 'after_review' } }
local s = sessions.new(cfg)
for i = 1, 20 do
  s:request(root, { id = i }, function(err, proposal)
    assert(not err and proposal == '{"edits":[]}', tostring(err))
    completed = completed + 1
  end)
  assert(vim.wait(500, function() return completed == i end, 5))
end
assert(started == 1)
local late
adapter.request = function(_, cb) late = cb end
s:request(root, { id = 21 }, function() error('cancelled response') end)
s:cancel()
late(nil, '{"edits":[]}')
vim.wait(10)
assert(cancelled == 1)
s:stop()
print('ok - 20 requests, one provider, late cancellation')

vim.env.XDG_STATE_HOME = root
assert(vim.fn.writefile({ 'source' }, root .. '/src.a') == 0)
assert(vim.fn.writefile({ 'skip' }, root .. '/skip.b') == 0)
local resumed, compact_done, next_result
function adapter.resume(id) resumed = id end
function adapter.request(_, cb) cb(nil, { edits = {} }, 'persisted-session') end
function adapter.compact(decisions, cb)
  local d = vim.json.decode(decisions)
  assert(#d == 65 and d[1].path == 'src.a' and d[1].accepted and d[65].path == 'skip.b')
  compact_done = cb
end
cfg.memory.persist = true
s = sessions.new(cfg)
s:request(root, { id = 22 }, function(err)
  assert(not err)
  local decisions = {
    { path = 'src.a', instruction = 'rename', accepted = true },
    { path = 'skip.b', instruction = 'leave', accepted = false },
  }
  for _, d in ipairs(decisions) do
    s:record(root, d)
  end
  for i = 3, 65 do decisions[i] = decisions[2] end
  s:finish(root, decisions)
end)
assert(vim.wait(500, function() return compact_done ~= nil end, 5))
s:request(root, { id = 23 }, function(err)
  assert(not err)
  next_result = true
end)
vim.wait(10)
assert(not next_result)
compact_done()
assert(vim.wait(500, function() return next_result end, 5))
s:stop()
s = sessions.new(cfg)
assert(s:open(root))
assert(resumed == 'persisted-session', vim.inspect(resumed))
assert(#s:history(root, { '**/*.b' }) == 1)
s:forget(root)
assert(s:open(root))
assert(not resumed and #s:history(root, {}) == 0)
s:stop()
vim.fn.delete(root, 'rf')
print('ok - compact queue, memory + resume + forget')
cfg.memory.persist = false
adapter.capabilities = function() return { isolated = false, writes = true, shell = true } end
local unsafe = sessions.new(cfg)
local reason
unsafe:request(root, { id = 24 }, function(err) reason = err end)
assert(reason == 'isolation', tostring(reason))
unsafe:stop()
print('ok - reject unsafe adapter')

local optional = { request = function(_, cb) cb(nil, '{"edits":[]}') end }
cfg.provider, cfg.model = optional, 'named'
local no_caps = sessions.new(cfg)
local ok, err = no_caps:open(root)
assert(not ok and err == 'model', tostring(err))
function optional.capabilities() return { model = true, compact = false } end
local called = false
function optional.compact() called = true end
local fallback = sessions.new(cfg)
assert(fallback:open(root))
local decision = { path = 'main', accepted = true }
fallback:record(root, decision)
fallback:finish(root, { decision })
assert(not called and not fallback.compacting)
assert(#fallback:history(root, {}) == 1)
fallback:stop()
print('ok - custom capability checks, local summary fallback')

local active, id, starts, stops = nil, nil, 0, 0
cfg.model = nil
cfg.provider = {
  start = function(options)
    starts = starts + 1
    active = options.root
  end,
  switch_project = function(path, previous)
    active, id = path, previous
    return true
  end,
  request = function(req, cb)
    assert(active == req.root and id == req.expected)
    cb(nil, { edits = {} }, active .. '-session')
  end,
  stop = function() stops = stops + 1 end,
}
local shared = sessions.new(cfg)
for i, path in ipairs({ 'one', 'two', 'one' }) do
  local done, err
  shared:request(path, { id = i, root = path, expected = i == 3 and 'one-session' or nil }, function(problem)
    done, err = true, problem
  end)
  assert(vim.wait(500, function() return done end, 5))
  assert(not err and starts == 1 and stops == 0, 'expected project switch in same process')
end
shared:stop()
assert(stops == 1)
print('ok - one process, two isolated project sessions')
