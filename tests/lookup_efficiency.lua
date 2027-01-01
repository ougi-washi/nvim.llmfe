-- Exercise the model query boundary with common syntax and no live project.
local root, env = vim.fn.tempname(), vim.env.PATH
local Project, lookup = require('llmfe.project'), require('llmfe.lookup')
local function put(path, line)
  vim.fn.mkdir(vim.fs.dirname(root .. '/' .. path), 'p')
  assert(vim.fn.writefile(vim.split(line, '\n', { plain = true }), root .. '/' .. path) == 0)
end
local function batch(p, requests, opts)
  local results, failure
  lookup.batch(p, assert(lookup.decode({ queries = requests })).queries, function(value, err)
    results, failure = value, err
  end, opts)
  assert(vim.wait(10000, function() return results or failure end, 2))
  return assert(results, p.failure or failure)
end
local words, consumers, references = {}, {}, {}
for i = 1, 48 do
  words[i] = 'dependency_' .. i
  consumers[i] = { op = 'consumers', query = words[i] }
  references[i] = { op = 'references', query = words[i]:upper() }
end
put('consumer', 'calls ' .. table.concat(words, ' '))
for i = 1, 400 do put('noise/' .. i .. '.c', 'int unique_' .. i .. '(void) { return 42; }') end
for _, use_rg in ipairs({ false, true }) do
  vim.env.PATH = use_rg and env or ''
  local p = Project.new({ root = root, targets = {} })
  local lines, rg, documents, scans, processes, reads = p.lines, p.rg, p.document, 0, 0, 0
  function p:lines(...)
    scans = scans + 1
    return lines(self, ...)
  end
  function p:rg(args, ...)
    if args[1] ~= '--files' then processes = processes + 1 end
    return rg(self, args, ...)
  end
  function p:document(...)
    reads = reads + 1
    return documents(self, ...)
  end
  local result = batch(p, consumers, { reader = 'impact', positions = {} })
  assert(#result == #words)
  for i, query in ipairs(result) do
    assert(#query.items == 1 and query.items[1].path == 'consumer' and query.items[1].symbol == words[i])
  end
  if p.has_rg then
    assert(processes == 1, 'repeated search processes: ' .. processes)
  else
    assert(scans == #p.files, 'repeated Lua scans: ' .. scans)
  end
  assert(reads == 1, 'same document fetched ' .. reads .. ' times')
  scans, processes = 0, 0
  result = batch(p, references)
  assert(#result == #words)
  for i, query in ipairs(result) do
    assert(#query.items == 1 and query.items[1].path == 'consumer' and query.items[1].symbol == words[i]:upper())
  end
  assert(p.has_rg and processes == 1 or not p.has_rg and scans == #p.files, 'repeated reference scan')
  p:stop()
end
vim.env.PATH = env
print('ok - 48 consumer and reference lookups share scans, returning each matching symbol in order')

-- No parser for these paths. The dependency traversal still needs to
-- distinguish outgoing calls from shared language syntax and callers.
put('service', 'int cpu_service(void) { return cpu_helper(42); }')
put('helper', 'int cpu_helper(int value) { return value; }')
put('caller', 'void main() { cpu_service(); }')
vim.env.PATH = ''
local project = Project.new({ root = root, targets = {} })
local scans, lines = {}, project.lines
function project:lines(name, consume)
  scans[name] = (scans[name] or 0) + 1
  return lines(self, name, consume)
end
local deps = batch(project, { { op = 'dependencies', query = 'cpu_service' } })[1]
assert(#deps.items == 1 and deps.items[1].path == 'helper', 'unexpected parserless edges: ' .. #deps.items)
assert(scans['noise/1.c'] == 1, 'unrelated document scanned again on another hop')
project:stop()
vim.env.PATH = env
print('ok - parserless traversal finds calls and leaves unrelated files alone on later hops')

if vim.treesitter.language.add('c') then
  put('lib/widget.c', '/* widget */ int widget(int x) { return helper(x); }')
  put('lib/helper.c', 'int helper(int value) { return value; }')
  put('lib/caller.c', 'void usage(void) { const char *msg = "widget"; widget(1); widget(2); }')
  put('lib/shared.c', 'int shared(void) { return 1; } void second(void) { shared(); }')
  put('noise/x.c', 'int x(void) { return 1; }')
  put('noise/value.c', 'int value(void) { return 1; }')
  put('noise/comment.c', '// widget and helper')
  for _, use_rg in ipairs({ false, true }) do
    vim.env.PATH = use_rg and env or ''
    local p = Project.new({ root = root, targets = {} })
    local deps = batch(p, { { op = 'dependencies', query = 'widget' } })[1]
    assert(#deps.items == 1 and deps.items[1].path == 'lib/helper.c', 'irrelevant dependencies: ' .. #deps.items)
    assert(p.stats.parsed <= 4, 'expanding syntax keywords')
    local roles = batch(p, {
      { op = 'definition', query = 'widget' }, { op = 'consumers', query = 'widget' },
      { op = 'definition', query = 'shared' }, { op = 'consumers', query = 'shared' },
    })
    for i, name in ipairs({ 'widget', 'caller', 'shared', 'shared' }) do
      local items = roles[i].items
      assert(#items == 1 and items[1].path == 'lib/' .. name .. '.c', 'missed or duplicated role ' .. i)
    end
    p:stop()
    -- The same name outside a scoped lookup must not trigger syntax work.
    put('noise/other.c', 'int widget(int a) { return a; }')
    local scoped = Project.new({ root = root, targets = {} })
    local documents = scoped.document
    function scoped:document(path)
      assert(path:match('^lib/'), 'parsed a file outside lookup scope')
      return documents(self, path)
    end
    deps = batch(scoped, { { op = 'dependencies', query = 'widget', path = 'lib' } })[1]
    assert(#deps.items == 1 and deps.items[1].path == 'lib/helper.c')
    scoped:stop()
    vim.fn.delete(root .. '/noise/other.c')
  end
  print('ok - outgoing calls ignore common syntax, unrelated callers and scoped-out files')
end
if vim.treesitter.language.add('lua') then
  put('lua/a.lua', [[local M = {}
function M.api(x) return M.helper(x) end
function M.helper(x) return x * 2 end
function M:run(y) return self:worker(y) end
function M:worker(y) return y + 2 end
return M]])
  put('lua/b.lua', [[local M = {}
function M.unrelated() return 1 end
function M.somethingElse() return 2 end
function M.self() return 3 end
function M.x() return 4 end
function M.y() return 5 end
return M]])
  for _, use_rg in ipairs({ false, true }) do
    vim.env.PATH = use_rg and env or ''
    local p = Project.new({ root = root, targets = {} })
    local read = p.document
    function p:document(path)
      assert(path ~= 'lua/b.lua', 'queried a local receiver or parameter across modules')
      return read(self, path)
    end
    local results = batch(p, {
      { op = 'dependencies', query = 'api', path = 'lua' },
      { op = 'dependencies', query = 'run', path = 'lua' },
    })
    for i, line in ipairs({ 3, 5 }) do
      local items = results[i].items
      assert(#items == 1 and items[1].path == 'lua/a.lua' and items[1].line == line, vim.inspect(items))
    end
    p:stop()
  end
  print('ok - Lua membership and lexical scope keep module locals out of dependency traversal')
end
vim.env.PATH = env
Project.forget(root)
vim.fn.delete(root, 'rf')
