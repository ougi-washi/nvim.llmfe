local root, api = vim.fn.tempname(), vim.api
local function id(i) return 'j' .. vim.fn.sha256(root .. i):sub(1, 12) end
local function put(name, lines)
  vim.fn.mkdir(vim.fs.dirname(root .. '/' .. name), 'p')
  assert(vim.fn.writefile(lines, root .. '/' .. name) == 0)
  return root .. '/' .. name
end
local function collect(path, text, exclude)
  local spec = {
    root = root, instruction = text, exclude = exclude or {},
    targets = { { relative = path, path = root .. '/' .. path, text = text, kind = 'file' } },
  }
  local origin = { buf = api.nvim_get_current_buf(), path = root .. '/' .. path, row = 0, col = 0 }
  local result, reason, project
  require('llmfe.context').collect({}, origin, spec, function(parts, err, p) result, reason, project = parts, err, p end)
  assert(vim.wait(10000, function() return result ~= nil end, 5))
  assert(not reason, project.failure or reason)
  return result, project
end
local source, word = id(0), id(1)
vim.cmd.edit(put(source, { word }))
local chain = {}
for i = 1, 64 do
  chain[i] = id(200 + i) .. '/' .. id(300 + i) .. '.' .. id(400 + i)
  put(chain[i], { id(i) .. ' ' .. id(i + 1) })
end
put(id(500), { id(5) .. ' ' .. id(2) }) -- a cycle in the middle
local parts, project = collect(source, word)
local reached = {}
for _, item in ipairs(parts) do
  assert(not reached[item.path], 'overlapping region')
  reached[item.path] = true
  assert(item.path ~= source and item.fingerprint == vim.fn.sha256(item.text) and item.revision)
end
for _, file in ipairs(chain) do assert(reached[file], 'missed ' .. file) end
project:stop()

-- A real LSP transport backed by a generated in-process graph. Most paths
-- have no lexical overlap with the edited symbol. Include overloads,
-- inherited contracts, incoming/outgoing calls, a cycle and a denied edge.
local paths, names, depth = {}, {}, 96
for i = 1, depth do
  names[i] = id(600 + i)
  paths[i] = put(names[i], { id(700 + i), i == 4 and word or id(800 + i), id(900 + i) })
end
local function range(first, last)
  return { start = { line = first, character = 0 }, ['end'] = { line = last, character = 1 } }
end
local function item(i)
  if i == 0 then
    return { uri = vim.uri_from_fname(root .. '/' .. source), kind = 12, name = word,
      range = range(0, 0), selectionRange = range(0, 0) }
  end
  return { uri = vim.uri_from_fname(paths[i]), kind = 12, name = id(800 + i),
    range = range(0, 2), selectionRange = range(1, 1) }
end
local count, visited, successor = 0, {}, { [word] = 7 }
for i = 11, depth do successor[item(i == 11 and 7 or i - 1).name] = i end
local function serve(dispatch)
  local closed = false
  local function close()
    if not closed then dispatch.on_exit(0, 0) end
    closed = true
  end
  return {
    notify = function(method) if method == 'exit' then close() end end,
    terminate = close,
    is_closing = function() return closed end,
    request = function(method, args, reply, complete)
      count = count + 1
      local value
      if method == 'initialize' then
        value = { capabilities = {
          definitionProvider = true, declarationProvider = true, typeDefinitionProvider = true,
          implementationProvider = true, referencesProvider = true,
          callHierarchyProvider = true, typeHierarchyProvider = true,
        } }
      elseif method == 'textDocument/definition' then
        value = { item(0), item(1) }
      elseif method == 'textDocument/declaration' then
        value = { item(2) }
      elseif method == 'textDocument/implementation' then
        value = { item(3), item(5), item(10) }
      elseif method == 'textDocument/references' then
        value = { item(4), item(10) }
      elseif method == 'textDocument/typeDefinition' then
        value = { item(6) }
      elseif method == 'textDocument/prepareCallHierarchy' or method == 'textDocument/prepareTypeHierarchy' then
        value = { item(0) }
      elseif method == 'callHierarchy/incomingCalls' then
        value = { { from = item(4), fromRanges = { range(1, 1) } } }
      elseif method == 'callHierarchy/outgoingCalls' then
        local symbol = args.item.name
        visited[symbol] = (visited[symbol] or 0) + 1
        value = { { to = item(successor[symbol] or 0) } }
      elseif method == 'typeHierarchy/supertypes' then
        value = { item(8) }
      elseif method == 'typeHierarchy/subtypes' then
        value = { item(9) }
      end
      if complete then complete(count) end
      reply(nil, value, count)
      return true, count
    end,
  }
end
local id_client = assert(vim.lsp.start({ name = 'llmfe-graph', cmd = serve, root_dir = root }))
assert(vim.wait(1000, function() return #vim.lsp.get_clients({ bufnr = 0 }) > 0 end))
parts, project = collect(source, word, { names[10] })
local indexed = {}
for _, item in ipairs(parts) do
  assert(item.path ~= source and item.path ~= names[10])
  indexed[item.path] = item
end
for i = 1, 9 do
  local hit = assert(indexed[names[i]], 'missing LSP edge ' .. i)
  assert(hit.method == 'lsp' and hit.line == 1 and hit.last == 3, vim.inspect(hit))
end
for _, calls in pairs(visited) do assert(calls == 1, 'hierarchy cycle was revisited') end
assert(indexed[names[depth]] and indexed[names[depth]].relation == 'callee', 'deep LSP edge missing')
assert(#project.evidence.dependencies > 128, 'discarded dependency evidence')
assert(vim.iter(project.evidence.resolved_symbols):any(function(x)
  return x.path == source and x.fingerprint == vim.fn.sha256(word) and x.matched and x.method == 'lsp'
end))
assert(vim.iter(project.evidence.inspected_callers):any(function(x) return x.path == names[4] and x.matched end))
local lookup, queries = require('llmfe.lookup'), {}
for _, op in ipairs({ 'definition', 'declaration', 'implementation', 'consumers', 'dependencies' }) do
  queries[#queries + 1] = { op = op, query = word }
end
local parsed = assert(lookup.decode({ queries = queries }))
local results, err
lookup.batch(project, parsed.queries, function(r, e) results, err = r, e end)
assert(vim.wait(10000, function() return results or err end, 5))
assert(results, project.failure or err)
assert(results[1].items[1].relation == 'definition' and results[2].items[1].relation == 'declaration')
assert(results[3].items[1].relation == 'implementation')
assert(results[4].items[1].path == names[4] and results[4].items[1].method == 'lsp')
assert(vim.iter(results[5].items):any(function(x) return x.path == names[7] and x.relation == 'callee' end))
assert(not vim.json.encode(results):find(names[10], 1, true))
project:stop()
vim.lsp.get_client_by_id(id_client):stop(true)
require('llmfe.project').forget(root)
vim.fn.delete(root, 'rf')
print('ok - multi-hop graph with cycles, LSP aliases, overloads, inherited contracts and affected callers')
