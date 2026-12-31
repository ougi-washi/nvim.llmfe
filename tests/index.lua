local root, api = vim.fn.tempname(), vim.api
local function put(path, lines)
  vim.fn.mkdir(vim.fs.dirname(root .. '/' .. path), 'p')
  assert(vim.fn.writefile(lines, root .. '/' .. path) == 0)
  return root .. '/' .. path
end
local function id(i) return 'n' .. vim.fn.sha256(root .. i):sub(1, 9) end
local word, missing, filename, late, other = id(1), id(2), id(3), id(4), id(5)
local rows = {}
for i = 1, 85 do rows[i] = word .. ' ' .. id(i + 10) end
local path = put(filename, rows)
put(other, { id(6) })
vim.fn.mkdir(root .. '/empty/nested', 'p')
local lookup = require('llmfe.lookup')
local Project = require('llmfe.project')
local project = Project.new({ root = root, targets = {} })
local function batch(requests, budget)
  local parsed = assert(lookup.decode({ queries = requests }, 262144))
  local result, problem
  lookup.batch(project, parsed.queries, budget or 32768, function(r, err) result, problem = r, err end)
  assert(vim.wait(3000, function() return result or problem end, 5))
  assert(result, project.failure or problem)
  return result
end
local function query(op, text)
  return batch({ { op = op, query = text } })[1]
end
local function verify(item, relation)
  assert(item.revision and item.fingerprint == vim.fn.sha256(item.text))
  assert(item.line <= item.last and item.relation == relation)
end
local responses = batch({
  { op = 'read', path = './' .. filename, line = 0 },
  { op = 'read', path = filename, line = 1 },
  { op = 'search', query = word },
  { op = 'search', query = word:upper() },
})
assert(#responses == 2 and responses[1].items[1].last == #rows)
verify(responses[1].items[1], 'read')
assert(#responses[2].items == #rows and responses[2].pages > 1)
for _, item in ipairs(responses[2].items) do verify(item, 'search') end
assert(project.stats.scans == 1)
local pages = batch({ { op = 'search', query = word, count = 3 } })
assert(#pages[1].items == 3 and pages[1].next_offset == 3)
local expanded = batch({ { op = 'read', path = filename }, { op = 'find', query = other } }, 2000)
assert(expanded[1].items[1].last == #rows, 'unused query budget did not reach a truncated read')
assert(project.stats.inventory_hits >= 2 and project.stats.scans == 1)
local first = query('references', missing)
assert(#first.items == 0 and not first.cached)
local second = query('references', missing)
assert(second.cached and second.revision == first.revision)
put(filename, { missing })
local changed = query('references', missing)
assert(not changed.cached and changed.items[1].text == missing and changed.revision ~= first.revision)
local buf = vim.fn.bufadd(path)
vim.fn.bufload(buf)
api.nvim_buf_set_lines(buf, 0, -1, false, { late })
assert(#query('references', missing).items == 0, 'disk text superseded the live document')
local live = query('references', late)
assert(live.items[1].revision == 'b:' .. buf .. ':' .. api.nvim_buf_get_changedtick(buf))
verify(live.items[1], 'references')
local newpath = 'empty/nested/' .. id(7)
assert(#query('find', '*' .. id(7)).items == 0)
put(newpath, { word })
assert(query('find', '*' .. id(7)).items[1].path == newpath)
local policy = project.policy
put('.ignore', { newpath })
assert(#query('find', '*' .. id(7)).items == 0 and project.policy ~= policy)
assert(not query('list', '').cached)
local utf8 = id(8)
put(utf8, { '⚡' })
local need = { { op = 'read', path = utf8 } }
assert(#batch(need, 1)[1].items == 0)
assert(batch(need, 100)[1].items[1].text == '⚡')
local missing_symbol = id(9)
local function outstanding()
  return vim.iter(project.evidence.unresolved):any(function(item)
    return item.required and item.symbol == missing_symbol
  end)
end
query('definition', missing_symbol)
assert(outstanding())
put(other, { missing_symbol .. '_suffix', 'prefix_' .. missing_symbol })
batch({ { op = 'read', path = other } })
assert(outstanding(), 'partial tokens incorrectly resolved a dependency')
put(other, { '(' .. missing_symbol .. ')' })
batch({ { op = 'read', path = other } })
assert(not outstanding(), 'an alternate live read should resolve the dependency')
local inventory = project.inventory
project:stop()
Project.forget(root)
assert(not next(inventory.watchers), 'watchers survived a project reset')
vim.fn.delete(root, 'rf')
print('ok - normalized queries, dynamic pagination, negative cache, inventory and live revision invalidation')
