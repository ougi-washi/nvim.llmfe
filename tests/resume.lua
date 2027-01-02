-- A cancelled investigation is replayable through the local inventory, even
-- when the next provider has no history. Only query metadata goes to disk.
local llmfe, api = require('llmfe'), vim.api
local restart = arg[1] == '--restart' and arg[3]
local dir = restart and arg[2] or vim.fn.tempname()
vim.env.XDG_STATE_HOME = dir .. '/state'
local root = dir .. '/project'
vim.fn.mkdir(root, 'p')
local function id(i) return 'x' .. vim.fn.sha256(root .. i):sub(1, 11) end
local src, dep, token, old, fresh = id(1), id(2), id(3), id(4), id(5)
vim.fn.writefile({ restart == 'after' and fresh or token }, root .. '/' .. src)
if restart ~= 'after' then vim.fn.writefile({ old }, root .. '/' .. dep) end
vim.cmd.edit(root .. '/' .. src)
local turns = {}
local function setup()
  dofile('tests/fixtures/adapter.lua')({ request = function(req, done)
    turns[#turns + 1] = { body = vim.json.decode(req.prompt), done = done }
  end })
  llmfe.setup({
    root = root,
  })
  llmfe.edit('update behavior')
end
local function wait(cond) assert(vim.wait(2500, cond, 1), vim.inspect(llmfe.status())) end
local function turn(n)
  wait(function() return turns[n] ~= nil end)
  return turns[n]
end
local function proposal(value)
  return { edits = { { target = 'file_1', before = token, after = value } } }
end
local state = vim.fn.stdpath('state') .. '/llmfe/' .. vim.fn.sha256(root) .. '.json'
-- A new process can reuse the same buffer number and changedtick even
-- though the file changed. Replay the lookup, but discard the old question.
if restart then
  local stamp = api.nvim_get_current_buf() .. ':' .. vim.b.changedtick
  local question = 'Which value is valid for ' .. token .. '?'
  setup()
  if restart == 'before' then
    vim.fn.writefile({ stamp }, dir .. '/stamp')
    turn(1).done(nil, { queries = { { op = 'read', path = dep } } })
    turn(2).done(nil, { edits = {}, questions = { question } })
    assert(turn(3).body.questions[1] == question)
    vim.cmd('Llmfe!')
    assert(table.concat(vim.fn.readfile(state)):find(question, 1, true))
  else
    assert(stamp == vim.fn.readfile(dir .. '/stamp')[1])
    local body = turn(1).body
    assert(llmfe.report().resumed and body.targets[1].text == fresh)
    assert(body.results[1].items[1].text == old)
    assert(not vim.json.encode(body):find(question, 1, true), 'restored a question about replaced source')
    vim.cmd('Llmfe forget')
  end
  return
end
for _, stage in ipairs({ 'before', 'after' }) do
  local result = vim.system({
    vim.v.progpath, '--headless', '-u', 'NONE', '-i', 'NONE', '-n', '--cmd', 'set rtp^=.',
    '-l', 'tests/resume.lua', '--restart', dir .. '/restart', stage,
  }):wait(6000)
  assert(result.code == 0, result.stderr)
end
print('ok - a reused buffer revision after restart cannot resurrect an obsolete question')

setup()
turn(1).done(nil, { queries = { { op = 'read', path = dep }, { op = 'read', path = './' .. dep, line = 1 } } })
local result = turn(2).body.results
assert(#result == 1 and result[1].items[1].text == old)
vim.cmd('Llmfe!')
local raw = table.concat(vim.fn.readfile(state))
assert(raw:find(dep, 1, true) and not raw:find(old, 1, true))
assert(bit.band(vim.uv.fs_stat(state).mode, 511) == 384)
local buf = vim.fn.bufadd(root .. '/' .. dep)
vim.fn.bufload(buf)
api.nvim_buf_set_lines(buf, 0, -1, true, { fresh })
setup()
local resumed = turn(3)
assert(resumed.body.results[1].items[1].text == fresh and not vim.json.encode(resumed.body):find(old, 1, true))
assert(llmfe.report().resumed)
resumed.done(nil, proposal(fresh))
wait(function() return llmfe.status().phase == 'review' end)
api.nvim_feedkeys(vim.keycode('<BS>'), 'mx', false)
assert(not vim.json.decode(table.concat(vim.fn.readfile(state))).investigations)
setup()
local repeated = turn(4)
assert(#repeated.body.decisions == 1 and not repeated.body.decisions[1].accepted)
assert(not repeated.body.decisions[1].references and not vim.json.encode(repeated.body):find(dep, 1, true),
  'a previous decision carried lookup paths into a new request')
repeated.done(nil, proposal('  ' .. fresh .. '  '))
wait(function() return llmfe.status().phase == 'review' end)
assert(llmfe.report().recurrences == 1)
vim.cmd('Llmfe!')
api.nvim_buf_set_lines(0, 0, -1, true, { 'different source' })
setup()
assert(#turn(5).body.decisions == 0)
vim.cmd('Llmfe forget')
assert(not vim.uv.fs_stat(state))
api.nvim_buf_set_lines(0, 0, -1, true, { token })
setup()
turn(6).done(nil, { queries = { { op = 'read', path = dep } } })
local reading = turn(7)
local newest = id(6)
api.nvim_buf_set_lines(buf, 0, -1, true, { newest })
reading.done(nil, proposal(fresh))
local refreshed = turn(8)
assert(refreshed.body.results[1].items[1].text == newest)
assert(not vim.json.encode(refreshed.body):find(fresh, 1, true))
refreshed.done(nil, proposal(newest))
wait(function() return llmfe.status().phase == 'review' end)
assert(llmfe.report().metrics.refreshes == 1)
api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
assert(vim.fn.getline(1) == newest and vim.fn.readfile(root .. '/' .. src)[1] == token)
vim.cmd('Llmfe forget')

-- Cancellation can land between the provider reply and the first byte of a
-- requested file. Only the query plan should survive, never the old text.
local Project = require('llmfe.project')
local new, reading_dep = Project.new, false
function Project.new(plan)
  local project = new(plan)
  local read = project.read
  function project:read(name, ...)
    if name == dep then
      reading_dep = true
      return coroutine.yield(function() end)
    end
    return read(self, name, ...)
  end
  return project
end
setup()
turn(9).done(nil, { queries = { { op = 'read', path = dep } } })
wait(function() return reading_dep end)
vim.cmd('Llmfe!')
Project.new = new
assert(llmfe.status().running == 0)
api.nvim_buf_set_lines(buf, 0, -1, true, { old })
setup()
local restarted = turn(10).body
assert(llmfe.report().resumed and restarted.results[1].items[1].text == old)
vim.cmd('Llmfe forget')
vim.fn.delete(dir, 'rf')
print('ok - checkpoints · normalized query replay · changed live dependency · rejection identity · source scoping')
