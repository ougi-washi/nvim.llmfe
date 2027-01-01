local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.env.XDG_STATE_HOME = root .. '/state'
vim.g.mapleader = ','
local function feed(s) api.nvim_feedkeys(vim.keycode(s), 'mx', false) end
local function at(row) api.nvim_win_set_cursor(0, { row, 0 }) end
local function wait(check) assert(vim.wait(3000, check, 3), vim.inspect(llmfe.status())) end
local function phase(name) wait(function() return llmfe.status().phase == name end) end

local pending, cancelled, ids, started, stopped = {}, {}, {}, 0, 0
local provider = {
  start = function() started = started + 1 end,
  stop = function() stopped = stopped + 1 end,
  cancel = function(id) cancelled[id] = true end,
  request = function(req, cb)
    assert(not ids[req.id], 'request id collision')
    ids[req.id] = true
    pending[req.instruction] = { req = req, reply = cb }
  end,
}
local function answer(name, before, after)
  local call = assert(pending[name], name)
  local t = call.req.targets[1]
  call.reply(nil, { edits = { { target = t.id, before = before or t.text, after = after or name } } })
end
local n, lines = 12, {}
for i = 1, n do lines[i] = 'line ' .. i end
vim.fn.writefile(lines, root .. '/source')
vim.cmd.edit(root .. '/source')
local buf = api.nvim_get_current_buf()
llmfe.setup({ root = root, provider = provider, discovery = false })
for i = 1, n do
  at(i)
  feed('V,aedit' .. i .. '<CR>')
end
wait(function() return vim.tbl_count(pending) == n end)
assert(started == 1 and llmfe.status().running == n)
for i = 1, n do
  assert(pending['edit' .. i].req.targets[1].text == lines[i])
end
answer('edit12')
phase('review')
local enter = vim.fn.maparg('<CR>', 'n', false, true).callback
assert(enter)
for i = n - 1, 2, -1 do answer('edit' .. i) end
wait(function() return llmfe.status().ready == n - 1 end)
assert(vim.fn.line('.') == n and vim.fn.maparg('<CR>', 'n', false, true).callback == enter)
feed('<CR>')
assert(vim.fn.getline(n) == 'edit12')
at(1)
answer('edit1', nil, 'extra\nedit1')
wait(function() return llmfe.status().running == 0 end)
feed(',a<CR>')
assert(vim.fn.getline(1) == 'extra' and vim.fn.getline(2) == 'edit1')
for row = 3, n do
  at(row)
  feed(row % 2 == 0 and ',a<CR>' or ',a<BS>')
  assert(vim.fn.getline(row) == (row % 2 == 0 and 'edit' .. (row - 1) or lines[row - 1]))
end
phase('idle')
assert(not vim.fn.maparg('<CR>', 'n', false, true).callback)
local file = vim.fn.stdpath('state') .. '/llmfe/' .. vim.fn.sha256(root) .. '.json'
local record = vim.json.decode(table.concat(vim.fn.readfile(file)))
assert(#record.decisions == n)
assert(vim.deep_equal(vim.fn.readfile(root .. '/source'), lines))
print('ok - concurrent selections · reverse completion · independent anchors · shared decisions')

at(1)
feed('V,acancel<CR>')
at(3)
feed('V,akeep<CR>')
wait(function() return pending.cancel and pending.keep end)
at(1)
vim.cmd('LLMFE!')
assert(cancelled[pending.cancel.req.id] and not cancelled[pending.keep.req.id])
answer('cancel')
answer('keep')
wait(function() return llmfe.status().running == 0 end)
at(3)
feed(',a<CR>')
phase('idle')
assert(vim.fn.getline(1) == 'extra' and vim.fn.getline(3) == 'keep')
assert(started == 1 and stopped == 0)
print('ok - targeted cancel · ignore late reply · sibling unaffected')

-- Two whole-file requests see the same snapshot. The first accepted edit
-- shifts the second before its response even arrives.
at(3)
feed(',alower<CR>')
at(1)
feed(',aiupper<CR>')
wait(function() return pending.upper and pending.lower end)
assert(pending.upper.req.targets[1].mode == 'file')
assert(pending.lower.req.targets[1].line == nil)
answer('upper', 'extra', 'extra\nmore')
phase('review')
feed('<CR>')
answer('lower', 'keep', 'lower')
phase('paused')
at(4)
feed(',a')
phase('review')
assert(not llmfe.status().stale)
feed('<CR>')
phase('idle')
assert(vim.fn.getline(4) == 'lower')
print('ok - unrelated whole-file changes can shift pending edits')

at(4)
feed(',aoverlap<CR>')
wait(function() return pending.overlap end)
api.nvim_buf_set_lines(buf, 3, 4, false, { 'manual' })
answer('overlap', 'lower', 'unsafe')
phase('review')
feed('<CR>')
assert(llmfe.status().stale and vim.fn.getline(4) == 'manual')
feed('<BS>')
phase('idle')
print('ok - overlapping edit blocks acceptance')

at(1)
feed('V,afirst<CR>')
vim.cmd('enew')
local other = api.nvim_get_current_buf()
api.nvim_buf_set_lines(other, 0, -1, false, { 'other' })
feed('V,asecond<CR>')
wait(function() return pending.first and pending.second end)
answer('first')
answer('second')
phase('review')
assert(api.nvim_get_current_buf() == other)
feed('<BS>')
vim.cmd('hide buffer ' .. buf)
at(1)
feed(',a<CR>')
phase('idle')
assert(vim.fn.getline(1) == 'first')

-- A background result must leave the next draft, focus, and source intact.
at(1)
feed('V,abackground<CR>')
wait(function() return pending.background end)
at(3)
llmfe.edit()
local draft = api.nvim_get_current_buf()
assert(draft ~= buf and llmfe.status().phase == 'prompt')
api.nvim_buf_set_lines(draft, 0, -1, false, { 'draft', '  continued' })
answer('background')
wait(function() return llmfe.status().ready == 1 end)
assert(api.nvim_get_current_buf() == draft and llmfe.status().phase == 'prompt')
assert(vim.deep_equal(vim.fn.getline(1, '$'), { 'draft', '  continued' }))
vim.cmd('LLMFE!')
phase('paused')
assert(api.nvim_get_current_buf() == buf and not api.nvim_buf_is_valid(draft))
vim.cmd('LLMFE')
phase('review')
feed('<BS>')
phase('idle')
assert(vim.fn.getline(1) == 'first' and not pending.draft)
llmfe.edit()
draft = api.nvim_get_current_buf()
llmfe.setup({ provider = provider, discovery = false })
assert(stopped == 1 and api.nvim_get_current_buf() == buf and not api.nvim_buf_is_valid(draft))
print('ok - parallel completion preserves draft · cancel and setup wipe prompt')

-- Explicitly single-stream transports queue turns, never drop requests or
-- dispatch a waiting request while cancelling the entire batch.
provider.capabilities = function() return { history = true } end
llmfe.setup({ provider = provider, root = root, discovery = false, memory = { persist = false } })
pending, ids = {}, {}
local function batch()
  for row = 1, 3 do
    at(row)
    feed('V,aturn' .. row .. '<CR>')
  end
  wait(function() return pending.turn1 end)
  vim.wait(15)
  assert(not pending.turn2 and not pending.turn3)
end
batch()
at(2)
vim.cmd('LLMFE!')
answer('turn1')
wait(function() return pending.turn3 end)
assert(not pending.turn2)
answer('turn3')
wait(function() return llmfe.status().ready == 2 end)
vim.cmd('LLMFE! all')
phase('idle')
pending = {}
batch()
vim.cmd('LLMFE! all')
answer('turn1')
vim.wait(15)
assert(not pending.turn2 and not pending.turn3 and llmfe.status().phase == 'idle')
pending = {}
batch()
vim.cmd('LLMFEForget')
answer('turn1')
vim.wait(15)
assert(not pending.turn2 and not pending.turn3 and llmfe.status().phase == 'idle')
assert(not vim.uv.fs_stat(file))
print('ok - single stream · queued cancel · cancel all · forget while busy')
local compact
provider.compact = function(_, done) compact = done end
llmfe.setup({ provider = provider, root = root, discovery = false, memory = { persist = false } })
pending, ids = {}, {}
at(1)
feed('V,acompact<CR>')
wait(function() return pending.compact end)
answer('compact')
phase('review')
feed('<CR>')
wait(function() return compact and llmfe.status().compacting end)
vim.cmd('LLMFE!')
assert(not llmfe.status().compacting)
compact('late')
vim.wait(10)
assert(not llmfe.status().warning)
print('ok - cancel a stalled compaction after review')
vim.fn.delete(root, 'rf')
print('ok - independent buffers · focus stays put · one provider stopped')
