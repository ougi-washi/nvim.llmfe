local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
vim.env.XDG_STATE_HOME = root .. '/.state'
local function id() return 'p' .. vim.fn.sha256(root .. math.random()):sub(1, 14) end
local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(root .. '/' .. path), 'p')
  assert(vim.fn.writefile(lines, root .. '/' .. path) == 0)
end
local function wait(phase)
  assert(vim.wait(5000, function() return llmfe.status().phase == phase end, 5), vim.inspect(llmfe.status()))
end
local function key(k) api.nvim_feedkeys(vim.keycode(k), 'mx', false) end
local function query(op, path, term, line, count, offset)
  return {
    op = op,
    path = path or '',
    query = term or '',
    line = line or 0,
    count = count or 0,
    offset = offset or 0,
  }
end
local source
local function edit(text)
  return { queries = {}, edits = { { target = 'file_1', before = source, after = text } } }
end

local dir, name, word, target, hidden = id(), id(), id(), id(), id()
source = id()
local file = dir .. '/' .. name
local dependency, alternate = id() .. '.' .. id(), id()
write(target, { 'left', source, 'right' })
write(file, { word, dependency })
local lines = {}
for i = 1, 250 do
  lines[i] = id()
end
lines[203] = hidden
write(dependency, lines)
vim.cmd.edit(root .. '/' .. target)
api.nvim_win_set_cursor(0, { 2, 0 })
local launches, calls, compact, submitted = 0, 0, 0, {}
local resumed
local provider = {
  start = function() launches = launches + 1 end,
  resume = function(id) resumed = id end,
  request = function(req, done)
    calls = calls + 1
    submitted[calls] = { p = vim.json.decode(req.prompt), done = done, schema = req.schema }
  end,
  compact = function(records, done)
    compact = compact + 1
    assert(records:find(dependency, 1, true))
    assert(not records:find(alternate, 1, true), 'discarded alternative in decision')
    done()
  end,
}
local function turn(i)
  assert(vim.wait(4500, function() return submitted[i] ~= nil or llmfe.status().phase == 'error' end, 5))
  assert(submitted[i], vim.inspect(llmfe.status()))
  local p = submitted[i].p
  local expected = p.previous and source or ('left\n' .. source .. '\nright')
  assert(#p.targets == 1 and p.targets[1].text == expected and p.targets[1].id == 'file_1')
  assert(submitted[i].schema.properties.queries)
  return p
end
local function answer(i, ...)
  submitted[i].done(nil, vim.json.encode({ edits = {}, queries = { ... } }), 'test-session')
end
dofile('tests/fixtures/adapter.lua')(provider)
llmfe.setup({ root = root })
llmfe.edit(id())
local tick = vim.b.changedtick
local first = turn(1)
assert(not vim.json.encode(first.context):find(hidden, 1, true))
answer(1, query('list', dir), query('find', nil, '*' .. name), query('find', nil, '*' .. name))
local second = turn(2)
assert(#second.results == 2 and second.results[1].items[1].path == file)
assert(second.results[2].items[1].path == file)
answer(2, query('read', file), query('references', nil, word))
local third = turn(3)
assert(third.results[1].items[1].text == word .. '\n' .. dependency)
assert(third.results[2].items[1].path == file)
answer(3, query('search', nil, lines[200]), query('expand', dependency, nil, 202, 3))
local fourth = turn(4)
assert(fourth.results[1].items[1].line == 200)
assert(fourth.results[2].items[1].text:find(hidden, 1, true))
submitted[4].done(nil, edit(hidden))
wait('review')
assert(vim.b.changedtick == tick and launches == 1 and calls == 4)
assert(vim.tbl_contains(vim.fn.getcompletion('Llfme co', 'cmdline'), 'context'))
local report = vim.api.nvim_exec2('Llfme context', { output = true }).output
assert(report:find(dependency, 1, true) and not report:find(hidden, 1, true))
assert(vim.b.changedtick == tick)
local updated = id()
lines[203] = updated
write(dependency, lines)
write(alternate, { id() })
llmfe.edit(id())
local refined = turn(5)
assert(refined.previous == hidden and vim.json.encode(refined.context):find(updated, 1, true))
assert(not vim.json.encode(refined.context):find(hidden, 1, true))
answer(5, query('read', alternate))
assert(turn(6).results[1].items[1].path == alternate)
submitted[6].done(nil, edit(updated))
wait('review')
assert(llmfe.status().variants == 2 and launches == 1)
assert(vim.json.encode(llmfe.context()):find(alternate, 1, true))
key('<Tab>')
assert(not vim.json.encode(llmfe.context()):find(alternate, 1, true), 'wrong alternative context')
key('<CR>')
wait('idle')
assert(vim.wait(1000, function() return compact == 1 and not llmfe.status().compacting end, 5))
assert(not llmfe.status().warning)
assert(vim.fn.getline(2) == hidden and vim.fn.readfile(root .. '/' .. target)[2] == source)
assert(vim.fn.getline(1) == 'left' and vim.fn.getline(3) == 'right')
key('u')
assert(vim.fn.getline(2) == source)
print(
  'ok - six query operations · parallel batch · dedup · refreshed refinement · review · compact · undo'
)
local memory_path = vim.fn.stdpath('state') .. '/llmfe/' .. vim.fn.sha256(root) .. '.json'
local record = vim.json.decode(table.concat(vim.fn.readfile(memory_path)))
assert(record.version == 2 and #record.decisions == 1)
assert(vim.json.encode(record.decisions[1].references):find(dependency, 1, true))
assert(not vim.json.encode(record):find(alternate, 1, true))
llmfe.setup({ root = root })
llmfe.edit(id())
local restored = turn(7)
assert(resumed == 'test-session')
assert(#restored.context == 0 and not restored.results, 'new task replayed a previous investigation')
answer(7, query('read', dependency, nil, 203, 1))
assert(turn(8).results[1].items[1].text == updated, 'a new task can still request the same evidence')
vim.cmd('Llfme!')
record.version = 1
vim.fn.writefile({ vim.json.encode(record) }, memory_path)
llmfe.setup({ root = root })
llmfe.edit(id())
assert(#turn(9).decisions == 0 and resumed == nil, 'unsupported record loaded')
vim.cmd('Llfme forget')
assert(#llmfe.context() == 0 and not vim.uv.fs_stat(memory_path))
print('ok - resume session without unrelated reads · ignore unsupported records · forget')
vim.fn.delete(root, 'rf')
