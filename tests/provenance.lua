local root, api = vim.fn.tempname(), vim.api
local function id(i) return 'e' .. vim.fn.sha256(root .. i):sub(1, 12) end
local function put(path, lines)
  vim.fn.mkdir(vim.fs.dirname(root .. '/' .. path), 'p')
  assert(vim.fn.writefile(lines, root .. '/' .. path) == 0)
  return root .. '/' .. path
end
local function git(...)
  local args = { 'git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture', '-c', 'commit.gpgsign=false' }
  local result = vim.system(vim.list_extend(args, { ... }), { cwd = root }):wait()
  assert(result.code == 0, result.stderr)
end
local dir = id(1) .. ' ' .. id(2)
local name, excluded, sensitive = dir .. '/' .. id(3), id(4), id(5)
local word, first, second, third, unsaved, private = id(6), id(7), id(8), id(9), id(10), id(11) .. id(12)
local path = put(name, { word .. ' ' .. first })
local large = id(25)
local padding = ('x'):rep(1100000)
put(large, { first .. padding })
put(excluded, { word .. ' ' .. private })
put(sensitive, { word, 'api_' .. 'key = "' .. private .. '"' })
put('AGENTS.md', { 'root ' .. id(13) })
put(dir .. '/AGENTS.md', { 'scope ' .. id(14) })
put('docs/ARCHITECTURE.md', { id(15) })
put('README.md', { 'Build ' .. id(16) })
put('.editorconfig', { id(17) })
put(id(18) .. '/AGENTS.md', { private })
local historical = id(20)
put(historical, { id(21) })
git('init', '--quiet', '--template=')
git('add', '--', '.')
git('commit', '-qm', 'base')
put(name, { word .. ' ' .. second })
put(large, { second .. padding })
put(sensitive, { word, id(19) })
git('add', '--', name, sensitive, large)
put(large, { third .. padding })
put(name, { word .. ' ' .. third })
vim.cmd.edit(vim.fn.fnameescape(path))
api.nvim_buf_set_lines(0, 0, -1, false, { word .. ' ' .. unsaved })
local origin = { buf = api.nvim_get_current_buf(), path = path, row = 0, col = 0 }
local plan = {
  root = root, instruction = word, exclude = { excluded },
  targets = { { relative = name, path = path, text = word .. ' ' .. unsaved, kind = 'file' } },
}
local context, issue, project
require('llmfe.context').collect({}, origin, plan, function(parts, err, p) context, issue, project = parts, err, p end)
assert(vim.wait(4000, function() return context ~= nil end, 5))
assert(not issue, project.failure or issue)
local found = {}
for _, item in ipairs(context) do
  assert(item.revision and item.fingerprint == vim.fn.sha256(item.text) and item.line <= item.last)
  assert(not item.text:find(private, 1, true) and not item.text:find(third, 1, true))
  assert(not item.snapshot, 'unrequested Git history')
  found[item.path] = item.relation
end
assert(#context == 5, 'unrequested project files')
assert(found['AGENTS.md'] == 'instructions' and found[dir .. '/AGENTS.md'] == 'instructions')
assert(found['.editorconfig'] == 'conventions' and found['docs/ARCHITECTURE.md'] == 'constraints')
assert(found['README.md'] == 'validation' and #project.evidence.contracts == 5)
local lookup = require('llmfe.lookup')
local queries = assert(lookup.decode({ queries = {
  { op = 'history', path = name, query = first },
  { op = 'history', path = sensitive },
  { op = 'history', path = excluded },
  { op = 'history', path = large },
  { op = 'history', path = name },
} })).queries
local results
lookup.batch(project, queries, function(value, err) results, issue = value, err end)
assert(vim.wait(4000, function() return results or issue end, 5))
assert(results and not issue, project.failure or issue)
assert(#results[1].items == 1 and results[1].items[1].snapshot == 'HEAD')
assert(#results[2].items == 0 and #results[3].items == 0)
local big = results[4].items
assert(#big == 2 and big[1].text == second .. padding and big[2].text == first .. padding, 'large Git before-images missing')
local snapshots = {}
for _, item in ipairs(results[5].items) do
  assert(item.path == name and item.revision:find('git:', 1, true) == 1)
  assert(item.fingerprint == vim.fn.sha256(item.text) and item.line <= item.last)
  snapshots[item.snapshot] = item.text
end
assert(snapshots.HEAD == word .. ' ' .. first and snapshots.index == word .. ' ' .. second)
assert(not vim.json.encode(results):find(private, 1, true))
assert(vim.fn.readfile(path)[1] == word .. ' ' .. third and vim.fn.getline(1) == word .. ' ' .. unsaved)
project:stop()
require('llmfe.project').forget(root)
print('ok - hierarchical instructions, constraints, revisioned working and staged history, private history omitted')

-- The index stays fixed while the live file is restored between lookups.
-- This path has no lexical overlap with the task and no ordinary excerpt.
put(historical, { id(22) })
local llmfe, turns = require('llmfe'), {}
dofile('tests/fixtures/adapter.lua')({ request = function(req, done)
  turns[#turns + 1] = { body = vim.json.decode(req.prompt), done = done }
end })
llmfe.setup({
  root = root, memory = { persist = false }, exclude = { excluded },
})
local function turn(i)
  assert(vim.wait(5000, function() return turns[i] end, 5), vim.inspect(llmfe.status()))
  return turns[i]
end
llmfe.edit(id(23))
turn(1).done(nil, { queries = { { op = 'history', path = historical } } })
local second_turn = turn(2)
assert(second_turn.body.results[1].items[1].text == id(21))
put(historical, { id(21) })
second_turn.done(nil, { queries = { { op = 'find', query = name } } })
local current = turn(3)
assert(llmfe.report().metrics.refreshes == 1 and not vim.json.encode(current.body):find(id(21), 1, true))
current.done(nil, { edits = {} })
assert(vim.wait(3000, function() return llmfe.status().phase == 'idle' end, 5))
vim.fn.delete(root, 'rf')
print('ok - a restored working copy invalidates the prior Git comparison')
