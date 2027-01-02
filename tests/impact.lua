-- A small edit must never ask the language server to inspect every token.
if not vim.treesitter.language.add('c') then return end
local llmfe = require('llmfe')
local function changes(lang, before, after)
  local function parse(text)
    return vim.treesitter.get_string_parser(text, lang):parse()[1]:root()
  end
  return require('llmfe.impact').changes({ before = before, after = after },
    { before = parse(before), after = parse(after) })
end
local pair = 'int first(void), second(void);'
local removed = changes('c', pair, 'int first(void);')
assert(not removed.first and removed.second[1].reason == 'removed symbol' and removed.second[1].col == 17)
local edit = changes('c', pair, 'int first(void), second(int x);')
assert(not edit.first and edit.second[1].reason == 'changed signature')
local shared = changes('c', pair, 'long first(void), second(void);')
assert(shared.first[1].reason == 'changed signature' and shared.second[1].reason == 'changed signature')
assert(not next(changes('c', pair, 'int second(void); int first(void);')))
local pointer = changes('c', 'int (*first)(void), *second(void);', 'int (*first)(int n), *second(void);')
assert(pointer.first and not pointer.second)
assert(not next(changes('c', 'int first = 1, second = 2;', 'int first, second = 3;')))
assert(changes('c', 'int foo(int x);', 'static int foo(int x);').foo)
assert(changes('c', 'const int *foo(void);', 'int *foo(void);').foo)
if vim.treesitter.language.add('lua') then
  local moved = changes('lua', 'function A.foo(x) end', 'function B.foo(x) end')
  assert(moved.foo[1].reason == 'changed signature' and moved.foo[1].col == 11)
end

local root = vim.fn.tempname()
assert(vim.fn.mkdir(root, 'p') == 1)
local function write(name, lines)
  local path = root .. '/' .. name
  assert(vim.fn.writefile(lines, path) == 0)
  return path
end
local source = write('source.c', {
  'int calculate(int n) {',
  '  int scale = 2;',
  '  return n * scale;',
  '}',
})
local consumer = write('consumer.c', { 'int result(void) { return calculate(4); }' })
vim.cmd.edit(source)
vim.bo.filetype = 'c'
local calls, id = {}, 0
local function location(path, col)
  return { uri = vim.uri_from_fname(path),
    range = { start = { line = 0, character = col }, ['end'] = { line = 0, character = col + 9 } } }
end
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
      id = id + 1
      local value
      if method == 'initialize' then
        value = { capabilities = {
          definitionProvider = true, referencesProvider = true, callHierarchyProvider = true,
          typeHierarchyProvider = true, implementationProvider = true,
        } }
      elseif method:find('^textDocument/') then
        calls[#calls + 1] = { method = method, position = args.position }
        if method == 'textDocument/definition' then value = { location(source, 4) } end
        if method == 'textDocument/references' then value = { location(consumer, 26) } end
      end
      if complete then complete(id) end
      reply(nil, value, id)
      return true, id
    end,
  }
end
local client = assert(vim.lsp.start({ name = 'impact', root_dir = root, cmd = serve }))
assert(vim.wait(1500, function() return #vim.lsp.get_clients({ bufnr = 0 }) > 0 end))

local pending
local function take(stage)
  assert(vim.wait(3000, function() return pending or llmfe.status().phase == 'error' end, 3))
  local turn = pending
  pending = nil
  assert(turn and turn.body.stage == stage, vim.inspect(llmfe.status()))
  return turn
end
local function propose(before, after, risk)
  calls = {}
  dofile('tests/fixtures/adapter.lua')({
    capabilities = function() return { review = true } end,
    request = function(req, done) pending = { body = vim.json.decode(req.prompt), done = done } end,
  })
  llmfe.setup({
    root = root, memory = { persist = false },
  })
  llmfe.edit('adjust calculation')
  take('generate').done(nil, { risk = risk,
    edits = { { target = 'file_1', before = before, after = after } } })
  return take('self_review')
end
local function finish(turn)
  turn.done(nil, { edits = {} })
  assert(vim.wait(3000, function() return llmfe.status().ready == 1 end, 3), vim.inspect(llmfe.status()))
  assert(not vim.bo.modified)
  vim.cmd('Llfme!')
end

local turn = propose('int scale = 2;\n  return n * scale;', 'int factor = 4;\n  return n * factor;', 'high')
assert(#calls == 0 and llmfe.report().metrics.queries == 0, 'local rename searched the project')
turn.done(nil, { edits = {} })
finish(take('independent_review'))

turn = propose('int calculate(int n)', '/* Moved declaration. */\nint calculate(int n, int base)', 'low')
assert(llmfe.report().metrics.queries == 1 and #calls == 2, vim.inspect(calls))
for _, request in ipairs(calls) do
  assert(request.method == 'textDocument/definition' or request.method == 'textDocument/references')
  assert(request.position.line == 0 and request.position.character == 4)
end
local warning = turn.body.diagnostics.diagnostics[1]
assert(warning.symbol == 'calculate' and warning.message:match('changed signature'))
assert(llmfe.report().risk == 'high')
turn.done(nil, { edits = {} })
finish(take('independent_review'))
assert(vim.tbl_contains(llmfe.report().coverage.gaps, 'consumer compatibility'))

-- Evidence can arrive after the first decision about review risk.
turn = propose('= 2;', '= 4;', 'low')
assert(#calls == 0 and llmfe.report().risk == 'low')
turn.done(nil, { queries = { { op = 'consumers', query = 'calculate' } } })
turn = take('self_review')
assert(#turn.body.results[1].items > 0)
turn.done(nil, { edits = {}, risk = 'low' })
finish(take('independent_review'))
assert(llmfe.report().risk == 'high')
assert(not vim.tbl_contains(llmfe.report().coverage.gaps, 'consumer compatibility'))
vim.lsp.get_client_by_id(client):stop(true)
vim.fn.delete(root, 'rf')
print('ok - targeted impact, changed signatures and late reviewer evidence')
