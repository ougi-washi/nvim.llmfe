-- Inspect the complete provider input, including persisted decisions.
local api, llmfe = vim.api, require('llmfe')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.env.XDG_STATE_HOME = root .. '/state'
local function write(name, lines) assert(vim.fn.writefile(lines, root .. '/' .. name) == 0) end
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait(fn) assert(vim.wait(5000, fn, 5), vim.inspect(llmfe.status())) end
local function phase(p) wait(function() return llmfe.status().phase == p end) end
local marker = 'outside_selected_text'
write('source', { 'first', 'second', ('x'):rep(1200000) .. marker })
vim.cmd.edit(root .. '/source')
local calls = {}
local function setup(name)
  local provider = {
    capabilities = function() return { review = true } end,
    request = function(req, done)
      calls[#calls + 1] = req.prompt
      if req.stage ~= 'generate' then return done(nil, { edits = {} }) end
      local t = req.targets[1]
      done(nil, { edits = { { target = t.id, before = t.text, after = 'replacement' } } })
    end,
  }
  llmfe.setup({
    root = root, discovery = false, review = { independent = false },
    provider = name, providers = { [name] = provider },
  })
end

local function reject(range)
  calls = {}
  vim.cmd(range .. 'LLMFE update')
  phase('review')
  feed('<BS>')
  phase('idle')
  assert(#calls == 2)
end

setup('first_provider')
reject('')
assert(calls[1]:find(marker, 1, true))
setup('second_provider')
reject('1')
for _, payload in ipairs(calls) do
  assert(not payload:find(marker, 1, true) and #vim.json.decode(payload).decisions == 0)
end
reject('2')
for _, payload in ipairs(calls) do
  assert(not payload:find('first', 1, true) and #vim.json.decode(payload).decisions == 0)
end
reject('1')
for _, payload in ipairs(calls) do
  local decisions = vim.json.decode(payload).decisions
  assert(#decisions == 1 and decisions[1].before == 'first')
end
print('ok - whole-file, disjoint and identical selection history after provider switch')

write('a.txt', { 'a' })
write('b.txt', { 'b' })
vim.cmd.edit(root .. '/a.txt')
local buf = api.nvim_get_current_buf()
local compact
llmfe.setup({
  root = root,
  provider = {
    request = function(req, done)
      local edits = {}
      for i, t in ipairs(req.targets) do
        edits[i] = { target = t.id, before = t.text, after = 'new\nline\ntext' }
      end
      done(nil, { edits = edits })
    end,
    compact = function(data, done)
      compact = data
      done()
    end,
  },
})
llmfe.edit('@*.txt improve')
phase('review')
feed('<CR>')
phase('review')
assert(vim.fn.expand('%:t') == 'b.txt')
write('.ignore', { 'a.txt' })
local late = 'new_text_after_exclusion'
api.nvim_buf_set_lines(buf, 1, 2, true, { ('x'):rep(400), late })
feed('<BS>')
phase('idle')
wait(function() return not llmfe.status().compacting end)
assert(not compact)
local path = vim.fn.stdpath('state') .. '/llmfe/' .. vim.fn.sha256(root) .. '.json'
assert(not table.concat(vim.fn.readfile(path)):find(late, 1, true))
print('ok - a new ignore rule prevents retaining or compacting reconciled text')

-- A pending model turn may postpone compaction after all decisions are in.
local sessions = require('llmfe.session')
local reply
local session = sessions.new({
  provider = {
    request = function(_, cb) reply = cb end,
    compact = function(data, cb)
      compact = data
      cb()
    end,
  },
  memory = { persist = false, compact = 'after_review' },
})
session:request(root, { id = 1 }, function(err) assert(not err) end)
local ref = { path = 'source', line = 1 }
session:finish(root, { { path = 'b.txt', accepted = true, references = { ref } } })
assert(#session.queue == 1)
write('.ignore', { 'source' })
reply(nil, { edits = {} })
wait(function() return not next(session.tasks) and #session.queue == 0 and not session.compacting end)
assert(not compact)
session:stop()
print('ok - compaction rechecks reference permissions after leaving the queue')

-- Eviction can change the first row for shared values. Each saved list
-- must remain independently readable, including after a process restart.
local memory = require('llmfe.memory')
local config = { provider = 'custom', memory = { persist = true } }
local record = memory.open(root, config)
local instruction = ('preserve every word '):rep(1000)
local refs = { { path = 'shared', line = 1 } }
for i = 1, 40 do
  assert(record:append({ path = 'choice' .. i, accepted = false, instruction = instruction, references = refs }))
end
local stored = vim.json.decode(table.concat(vim.fn.readfile(record.path))).decisions
assert(stored[1].instruction == instruction and stored[1].references[1].path == 'shared')
for i = 2, #stored do
  assert(stored[i].instruction_from == 1 and stored[i].references_from == 1)
  assert(not stored[i].instruction and not stored[i].references)
end
local history = memory.open(root, config):history({})
assert(#history == #stored and history[#history].path == 'choice40')
for _, choice in ipairs(history) do
  assert(choice.instruction == instruction and vim.deep_equal(choice.references, refs))
end
vim.fn.delete(root, 'rf')
print('ok - shared instructions and evidence survive eviction and restart')
