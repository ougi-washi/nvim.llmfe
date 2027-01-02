local tmp = vim.fn.tempname()
vim.env.XDG_STATE_HOME = tmp
local fixture = vim.fn.fnamemodify('tests/fixtures/codex_parallel.py', ':p')
package.loaded['llmfe.providers.command'] = function(name)
  assert(name == 'codex')
  return { 'python3', '-I', fixture }
end
local opts = {
  root = tmp .. '/project',
  model = 'example',
  effort = 'low',
  fast = true,
}
local launches, system = {}, vim.system
vim.system = function(...)
  local child = system(...)
  launches[#launches + 1] = child
  return child
end
local count = 0
local function send(adapter, prompt)
  local result = { text = '', commentary = '' }
  -- IDs are local to the caller. Different adapters can submit the same one.
  -- Change the permissible target on every turn, including thread reuse.
  local schema = require('llmfe.protocol').schema({ prompt }, true)
  local request = { id = 1, prompt = prompt, system = 'json', schema = schema }
  request.on_output = function(text, kind)
    local field = kind or 'text'
    result[field] = result[field] .. text
  end
  adapter.request(request, function(err, output, id)
    assert(not result.order, 'duplicate callback')
    count = count + 1
    result.order, result.err, result.id = count, err, id
    if output then
      result.data = vim.json.decode(output)
      result.output = output
    end
  end)
  return result
end
local function await(result, expected)
  assert(vim.wait(3000, function() return result.order end, 5), 'timeout: ' .. expected)
  if result.err then
    assert(result.err == expected, vim.inspect(result))
    assert(result.text == '' and result.commentary == '')
  else
    assert(result.data.prompt == expected and result.data.thread == result.id, vim.inspect(result))
    assert(result.text == result.output and result.commentary == 'working', vim.inspect(result))
  end
  return result
end

local a = require('llmfe.providers.codex').new()
local fork = a.fork
local b = fork()
a.start(opts)
b.start(opts)
assert(#launches == 0)
local first, second = send(a, 'first'), send(b, 'second')
await(second, 'second')
await(first, 'first')
assert(second.order == 1 and first.order == 2)
assert(first.id ~= second.id and first.data.pid == second.data.pid and #launches == 1)

local held, sibling = send(a, 'hold'), send(b, 'sibling')
a.cancel(1)
await(held, 'cancelled')
assert(await(sibling, 'sibling').id == second.id)
assert(await(send(a, 'again'), 'again').id == first.id)

-- Even a server ignoring one interrupt must leave its other threads usable.
local stalled = send(a, 'stall')
local compacted
b.compact('decisions', function(err) compacted = err or true end)
assert(vim.wait(3000, function() return compacted end, 5) and compacted == true)
a.cancel(1)
await(stalled, 'cancelled')
assert(await(send(b, 'after'), 'after').id == second.id and #launches == 1)
local fresh = await(send(a, 'fresh'), 'fresh')
assert(fresh.id ~= first.id and fresh.data.pid == first.data.pid)

-- All callers see the exit. One new handshake restores both independent IDs.
local interrupted, crash = send(a, 'hold'), send(b, 'crash')
await(interrupted, 'exit')
await(crash, 'exit')
local left, right = send(a, 'first'), send(b, 'second')
assert(await(left, 'first').id == fresh.id and await(right, 'second').id == second.id)
assert(#launches == 2 and left.data.pid == right.data.pid)

-- Stop can race the turn/start reply. Its delayed interrupt must still reach
-- the old thread, and the adapter factory must outlive the original adapter.
local stopping, survivor = send(a, 'hold'), send(b, 'sibling')
a.stop()
await(stopping, 'stopped')
assert(await(survivor, 'sibling').id == second.id)
local c = fork()
c.start(opts)
c.resume(second.id)
local extra = await(send(c, 'extra'), 'extra')
assert(extra.id ~= second.id and extra.data.pid == right.data.pid)
assert(c.switch_project(tmp .. '/other', nil))
assert(await(send(c, 'switched'), 'switched').id ~= extra.id)
c.stop()
assert(await(send(b, 'last'), 'last').id == second.id and #launches == 2)
b.stop()
assert(vim.wait(2000, function() return launches[2]:is_closing() end, 5))
vim.system = system
-- Exercise cold startup through the actual editor, including the case
-- where the four independent requests resolve scope in a different order.
local llmfe = require('llmfe')
vim.fn.mkdir(opts.root, 'p')
vim.g.mapleader = ','
vim.fn.writefile({ 'a', 'b', 'c', 'd' }, opts.root .. '/source')
vim.cmd.edit(opts.root .. '/source')
local spawned = 0
vim.system = function(argv, ...)
  if argv[1] == 'python3' then spawned = spawned + 1 end
  return system(argv, ...)
end
require('llmfe.model').load = function()
  return { provider = 'codex', model = opts.model, effort = opts.effort, fast = true }
end
llmfe.setup({ root = opts.root, discovery = false })
local function key(s) vim.api.nvim_feedkeys(vim.keycode(s), 'mx', false) end
for row = 1, 4 do
  vim.api.nvim_win_set_cursor(0, { row, 0 })
  key('V,arow' .. row .. '<CR>')
end
assert(vim.wait(3500, function() return llmfe.status().ready == 4 end, 5), vim.inspect(llmfe.status()))
assert(spawned == 1 and llmfe.status().phase == 'review')
key('<CR>')
for row = 3, 1, -1 do
  vim.api.nvim_win_set_cursor(0, { row, 0 })
  key(',a<CR>')
end
assert(vim.deep_equal(vim.fn.getline(1, '$'), { 'row1', 'row2', 'row3', 'row4' }))
assert(vim.wait(2000, function() return not llmfe.status().compacting end, 5))
assert(not llmfe.status().warning and spawned == 1)
local path = vim.fn.stdpath('state') .. '/llmfe/' .. vim.fn.sha256(opts.root) .. '.json'
local record = vim.json.decode(table.concat(vim.fn.readfile(path)))
assert(#record.decisions == 4 and vim.tbl_count(record.sessions) == 1)
vim.cmd('Llfme forget')
assert(not vim.uv.fs_stat(path))
vim.system = system
vim.fn.delete(tmp, 'rf')
print('ok - parallel Codex turns, isolated cancel, compact, restart, resume and shutdown')
