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
put(excluded, { word .. ' ' .. private })
put(sensitive, { word, 'api_' .. 'key = "' .. private .. '"' })
put('AGENTS.md', { 'root ' .. id(13) })
put(dir .. '/AGENTS.md', { 'scope ' .. id(14) })
put('docs/ARCHITECTURE.md', { id(15) })
put('README.md', { 'Build ' .. id(16) })
put('.editorconfig', { id(17) })
put(id(18) .. '/AGENTS.md', { private })
git('init', '--quiet', '--template=')
git('add', '--', '.')
git('commit', '-qm', 'base')
put(name, { word .. ' ' .. second })
put(sensitive, { word, id(19) })
git('add', '--', name, sensitive)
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
local found, snapshots = {}, {}
for _, item in ipairs(context) do
  assert(item.revision and item.fingerprint == vim.fn.sha256(item.text) and item.line <= item.last)
  assert(not item.text:find(private, 1, true) and not item.text:find(third, 1, true))
  if item.snapshot then
    snapshots[item.snapshot] = item.text
    assert(item.path == name and item.revision:find('git:', 1, true) == 1)
  else
    found[item.path] = item.relation
  end
end
assert(snapshots.HEAD == word .. ' ' .. first and snapshots.index == word .. ' ' .. second)
assert(found['AGENTS.md'] == 'instructions' and found[dir .. '/AGENTS.md'] == 'instructions')
assert(found['.editorconfig'] == 'conventions' and found['docs/ARCHITECTURE.md'] == 'constraints')
assert(found['README.md'] == 'validation' and #project.evidence.contracts == 5)
local lookup = require('llmfe.lookup')
local queries = assert(lookup.decode({ queries = {
  { op = 'history', path = name, query = first },
  { op = 'history', path = sensitive },
  { op = 'history', path = excluded },
} }, 262144)).queries
local results
lookup.batch(project, queries, 32768, function(value, err) results, issue = value, err end)
assert(vim.wait(4000, function() return results or issue end, 5))
assert(results and not issue, project.failure or issue)
assert(#results[1].items == 1 and results[1].items[1].snapshot == 'HEAD')
assert(#results[2].items == 0 and #results[3].items == 0)
assert(not vim.json.encode(results):find(private, 1, true))
assert(vim.fn.readfile(path)[1] == word .. ' ' .. third and vim.fn.getline(1) == word .. ' ' .. unsaved)
project:stop()
require('llmfe.project').forget(root)
vim.fn.delete(root, 'rf')
print('ok - hierarchical instructions, constraints, revisioned working and staged history, private history omitted')
