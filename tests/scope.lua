local uv, api = vim.uv, vim.api
local root = vim.fn.tempname()
vim.env.XDG_STATE_HOME = root .. '/.state'
local function write(path, lines)
  local absolute = root .. '/' .. path
  vim.fn.mkdir(vim.fs.dirname(absolute), 'p')
  assert(vim.fn.writefile(lines or { path }, absolute) == 0)
  return absolute
end

local function eq(expected, actual)
  assert(vim.deep_equal(expected, actual), vim.inspect({ expected = expected, actual = actual }))
end

local function run()
  local scope = require('llmfe.scope')
  vim.fn.mkdir(root .. '/.git', 'p')
  root = assert(uv.fs_realpath(root))
  local path = write('src/main.c', { 'int main(void) {', '  return allocate();', '}' })
  vim.cmd.edit(vim.fn.fnameescape(path))
  local buf = api.nvim_get_current_buf()
  local origin = { root = root, path = path, buf = buf, row = 1, col = 10 }
  eq(root, scope.root(buf, {}))
  eq(
    root .. '/src',
    scope.root(buf, {
      root = function(b)
        eq(buf, b)
        return root .. '/src'
      end,
    })
  )
  eq(nil, scope.root(buf, { root = root .. '/missing-dir' }))

  local function resolve(prompt, opts, expected_err)
    local done, err, plan
    scope.resolve(opts or {}, origin, prompt, function(e, p)
      assert(not done, 'multiple results')
      done, err, plan = true, e, p
    end)
    assert(vim.wait(3000, function() return done end, 5), prompt)
    eq(expected_err, err)
    return plan
  end

  local plan = resolve('remove unnecessary allocations')
  eq({ { path = path, relative = 'src/main.c', kind = 'selection' } }, plan.targets)
  eq(nil, plan.confirm)
  eq('remove unnecessary allocations', plan.instruction)

  local function allowed(name, deny, new) return scope.allowed(root, root .. '/' .. name, deny or {}, new) end
  assert(allowed('src/main.c'))
  assert(not allowed('src/main.c', { '**/main.c' }))
  assert(not allowed('src/main.c', { 'src/**' }))
  assert(scope.excluded('src/main.c', { 'src/' }))
  assert(not scope.excluded('src/main.c', { 'tests/' }))
  assert(scope.excluded('../outside.c', {}))
  assert(scope.excluded('src/main.c', 'bad'))
  assert(scope.excluded('src/bad\255.c', {}))
  assert(not allowed('src/main.c', { 'bad[' }))
  assert(not allowed('src/../src/main.c'))
  assert(not allowed('src'))
  assert(not scope.allowed(root, root .. '-other/secret', {}, true))
  assert(not allowed('src/missing.c'))
  assert(allowed('src/new.c', {}, true))
  assert(not allowed('src/main.c', {}, true))
  assert(not allowed('missing/test.c', {}, true))
  assert(uv.fs_symlink(root .. '/src', root .. '/alias'))
  assert(uv.fs_symlink(path, root .. '/link.c'))
  assert(uv.fs_symlink(root .. '/missing', root .. '/dangling.c'))
  assert(not allowed('link.c'))
  assert(not allowed('alias/main.c'))
  assert(not allowed('alias/new.c', {}, true))
  assert(not allowed('dangling.c', {}, true))
  resolve('change', { exclude = { '**/main.c' } }, 'excluded')
  resolve('change', { exclude = 'bad' }, 'scope')

  eq('int main(void) {\n  return allocate();\n}', scope.read(path))
  local crlf = write('note.txt', { 'one\r', 'two\r', '\r' })
  eq('one\ntwo\n', scope.read(crlf))
  eq('header', scope.read(write('bom.txt', { '\239\187\191header' })))
  eq('bracket', scope.read(write('odd[file.txt', { 'bracket' })))
  eq('', scope.read(write('empty.txt', {})))
  local binary = write('binary.dat', { 'A\nB' }) -- writefile encodes internal LF as NUL
  local data, err = scope.read(binary)
  eq(nil, data)
  eq('binary', err)
  eq(nil, scope.read(write('bad-utf8.dat', { '\255' })))
  assert(scope.is_text('fn(é) 日本 語 🔥'))
  assert(not scope.is_text('a\192\128b'))
  assert(not scope.is_text('fire 🔥\0'))
  assert(not scope.is_text('abc\237\160\128'))
  eq(nil, scope.read(root .. '/link.c'))
  eq(nil, scope.read(root .. '/missing.txt'))
  api.nvim_buf_set_lines(buf, 1, 2, true, { '  return fast_allocate();' })
  eq('int main(void) {\n  return fast_allocate();\n}', scope.read(path))

  write('src/util.h')
  write('src/vendor/private.c')
  write('tests/test.c')
  write('src/generated/auto.c')
  write('src/b.c')
  write('src/ignored.c')
  write('src/space file.c')
  write('.gitignore', { 'src/ignored.c' })
  local function names(result)
    return vim.tbl_map(function(t) return t.relative end, result.targets)
  end
  local config = { exclude = { '**/generated/**' } }
  plan = resolve('@src/**/*.{c,h} !src/vendor/** remove unnecessary allocations', config)
  eq({ 'src/b.c', 'src/main.c', 'src/space file.c', 'src/util.h' }, names(plan))
  eq('remove unnecessary allocations', plan.instruction)
  eq('file', plan.targets[1].kind)
  eq(nil, plan.confirm)
  eq({ 'src/**/*.{c,h}' }, plan.include)
  eq({ '**/generated/**', 'src/vendor/**' }, plan.exclude)
  eq({ '**/generated/**' }, config.exclude)
  eq({ 'src/space file.c' }, names(resolve('@"src/space file.c" fix')))
  eq('@"src/space file.c" !**/tests/**', resolve('@"src/space file.c" fix, skip tests').confirm)
  resolve('@src/**/*.rs fix', {}, 'empty')
  resolve('@../* fix', {}, 'scope')
  resolve('@**/*.c !bad[ fix', {}, 'scope')
  resolve('@src/**', {}, 'empty')
  resolve('@link.c fix', {}, 'empty')
  resolve('@alias/main.c fix', {}, 'empty')

  plan = resolve('remove unnecessary allocations in this file')
  eq('file', plan.targets[1].kind)
  eq('remove unnecessary allocations', plan.instruction)
  eq(nil, plan.confirm)
  plan = resolve('remove unnecessary allocations in C files, skip generated and tests')
  eq({ 'src/b.c', 'src/main.c', 'src/space file.c', 'src/vendor/private.c' }, names(plan))
  eq('remove unnecessary allocations', plan.instruction)
  eq('@**/*.c !**/generated/** !**/tests/**', plan.confirm)
  local confirmed = resolve(plan.confirm .. ' ' .. plan.instruction)
  eq(nil, confirmed.confirm)
  eq(plan.targets, confirmed.targets)
  write('src/render.lua')
  write('tests/render.lua')
  plan = resolve('rename only Lua, skip tests')
  eq('@**/*.lua !**/tests/**', plan.confirm)
  eq({ 'src/render.lua' }, names(plan))
  eq('rename', plan.instruction)
  plan = resolve('rename in .c and .h files, do not touch src/vendor or tests')
  eq('@**/*.c @**/*.h !src/vendor/** !**/tests/**', plan.confirm)
  eq('selection', resolve('translate this into C').targets[1].kind)
  eq('selection', resolve('skip allocations in the loop').targets[1].kind)
  eq('skip allocations in the loop', resolve('skip allocations in the loop').instruction)
  eq('simplify, skip null checks', resolve('simplify, skip null checks').instruction)
  eq('update but do not touch global state', resolve('update but do not touch global state').instruction)
  eq('@**/*.c !**/tests/** !**/generated/**', resolve('optimize in C files, skip tests, generated').confirm)
  eq('@**/*.c !**/tests/**', resolve('optimize in C files and do not touch tests').confirm)
  eq('@**/*.c !**/tests/**', resolve('optimize in *.c, skip tests').confirm)
  eq('@**/*.c !**/main.c', resolve('optimize across C files and not touch main.c').confirm)
  resolve('simplify except src/main.c', {}, 'excluded')
  resolve('simplify but do not edit src/main.c', {}, 'excluded')
  resolve('+ src/test.h', {}, 'empty')

  plan = resolve('create src/cache.h for these declarations')
  eq('+ src/cache.h', plan.confirm)
  eq('new', plan.targets[1].kind)
  eq({ 'src/cache.h' }, names(plan))
  local changed = resolve('+ src/faster.h ' .. plan.instruction)
  eq(nil, changed.confirm)
  eq({ 'src/faster.h' }, names(changed))
  assert(not changed.instruction:find('cache.h', 1, true))
  eq('selection', resolve('create a function for this').targets[1].kind)
  resolve('create src/main.c for this', {}, 'exists')
  resolve('create src/cache.h for this', { exclude = { '**/cache.h' } }, 'excluded')
  resolve('create ../cache.h for this', {}, 'path')
  resolve('+ /tmp/cache.h create', {}, 'path')
  resolve('+ src/*.h create', {}, 'path')
  resolve('+ alias/cache.h create', {}, 'path')
  plan = resolve('+ fresh.lua !f.lua implement')
  eq({ 'f.lua' }, plan.exclude)
  eq('implement', plan.instruction)
  eq(nil, plan.confirm)
  plan = resolve('+ fresh.lua implement, do not touch f.lua')
  eq({ '**/f.lua' }, plan.exclude)
  eq('implement', plan.instruction)
  plan = resolve('create fresh.lua for this, do not touch f.lua')
  eq('+ fresh.lua !**/f.lua', plan.confirm)
  eq('create the file for this', plan.instruction)
  local moved = resolve(plan.confirm:gsub('fresh', 'moved') .. ' ' .. plan.instruction)
  eq({ 'moved.lua' }, names(moved))
  eq({ '**/f.lua' }, moved.exclude)
  eq(nil, moved.confirm)
  eq({ 'f.lua' }, resolve('create fresh.lua !f.lua for this').exclude)
  resolve('+ fresh.lua !fresh.lua implement', {}, 'excluded')
  resolve('+ fresh.lua @src/** implement', {}, 'scope')
  resolve('@src/** + fresh.lua implement', {}, 'scope')
  resolve('+ one.lua + two.lua implement', {}, 'scope')
  resolve('+ fresh.lua !f.lua', {}, 'empty')
  plan = resolve('#src/util.h simplify')
  eq('selection', plan.targets[1].kind)
  eq({ 'src/util.h' }, plan.references)
  eq('simplify', plan.instruction)
  plan = resolve('@src/*.{c,h} #src/util.h #"src/space file.c" #src/util.h simplify')
  eq({ 'src/b.c', 'src/main.c' }, names(plan))
  eq({ 'src/util.h', 'src/space file.c' }, plan.references)
  eq('simplify', plan.instruction)
  plan = resolve('create src/api.h !f.lua #src/util.h for this')
  eq('+ src/api.h !f.lua #src/util.h', plan.confirm)
  moved = resolve(plan.confirm:gsub('api.h', 'api2.h') .. ' ' .. plan.instruction)
  eq({ 'src/util.h' }, moved.references)
  eq({ 'f.lua' }, moved.exclude)
  resolve('#src/*.h simplify', {}, 'path')
  resolve('#/tmp/file simplify', {}, 'path')
  resolve('#../file simplify', {}, 'path')
  resolve('#src/util.h', {}, 'empty')
  resolve('+ x.lua #x.lua implement', {}, 'scope')
  local pending = api.nvim_create_buf(true, false)
  api.nvim_buf_set_name(pending, root .. '/src/cache.h')
  api.nvim_buf_set_lines(pending, 0, -1, true, { 'unsaved' })
  assert(allowed('src/cache.h', {}, true))
  resolve('create src/cache.h for this', {}, 'exists')
  origin.path, origin.buf = root .. '/src/cache.h', pending
  plan = resolve('simplify')
  eq('selection', plan.targets[1].kind)
  eq(true, plan.targets[1].bind_absent)
  plan = resolve('rename in this file')
  eq('file', plan.targets[1].kind)
  eq(true, plan.targets[1].bind_absent)
  eq(pending, plan.targets[1].buf)
  plan = resolve('@src/cache.h rename')
  eq(true, plan.targets[1].bind_absent)
  eq(pending, plan.targets[1].buf)
  resolve('@src/cache.h !src/cache.h rename', {}, 'empty')
  resolve('simplify', { exclude = { '**/cache.h' } }, 'excluded')
  origin.path = root .. '/src/nonexistent.h'
  resolve('simplify', {}, 'missing')
  origin.path, origin.buf = path, buf
  api.nvim_buf_delete(pending, { force = true })

  local function scratch(name)
    local id = api.nvim_create_buf(true, false)
    api.nvim_buf_set_name(id, root .. '/' .. name)
    api.nvim_buf_set_lines(id, 0, -1, true, { 'unsaved ' .. name })
    return id
  end
  local local_buf = scratch('unsaved.lua')
  local ignored_buf = scratch('ignored.lua')
  local hidden_buf = scratch('.hidden.lua')
  local denied_buf = scratch('denied.lua')
  write('.gitignore', { 'src/ignored.c', 'ignored.lua' })
  plan = resolve('@*.lua !denied.lua update')
  eq({ 'unsaved.lua' }, names(plan))
  eq(true, plan.targets[1].bind_absent)
  eq(local_buf, plan.targets[1].buf)
  eq(nil, uv.fs_stat(root .. '/unsaved.lua'))
  for _, id in ipairs({ local_buf, ignored_buf, hidden_buf, denied_buf }) do
    api.nvim_buf_delete(id, { force = true })
  end

  local context = require('llmfe.context')
  local function collect(options, prompt, expected_err)
    local result, problem, project
    local request = type(prompt) == 'table' and prompt or resolve(prompt or 'simplify', options)
    context.collect(options, origin, request, function(parts, err, view)
      assert(not result, 'multiple context callbacks')
      result, problem, project = parts, err, view
    end)
    assert(not result, 'blocked on context')
    assert(vim.wait(2000, function() return result ~= nil end, 5), 'missing context callback')
    eq(expected_err, problem)
    if problem then eq({}, result) end
    local by_path = {}
    for _, part in ipairs(result) do
      assert(part.line >= 1 and #part.text > 0)
      by_path[part.path] = (by_path[part.path] or '') .. part.text
    end
    return by_path, result, request, project
  end
  local function lookup(options, operations, callback)
    local initial, _, _, project = collect(options)
    for name in pairs(initial) do eq('src/main.c', name) end
    local queries, result = {}, nil
    for _, op in ipairs(operations) do queries[#queries + 1] = { op = op, query = 'fast_allocate' } end
    local protocol = require('llmfe.lookup')
    protocol.batch(project, assert(protocol.decode({ queries = queries })).queries, function(batch, err)
      assert(batch, project.failure or err)
      result = {}
      for _, matches in ipairs(batch) do
        for _, item in ipairs(matches.items) do result[item.path] = item.text end
      end
      project:stop()
      if callback then callback(result) end
    end)
    if callback then return function() project:stop() end end
    assert(vim.wait(3000, function() return result ~= nil end, 5), 'missing lookup callback')
    return result
  end
  local parts, chunks = collect({})
  eq(scope.read(path), parts['src/main.c'])
  eq(1, chunks[1].line)
  eq({}, collect({ discovery = false }))
  eq({}, collect({}, '+ x.lua !src/main.c implement'))
  eq({}, collect({}, '+ x.lua implement, do not touch src/main.c'))
  eq({}, collect({}, 'create x.lua for this, do not touch src/main.c'))
  parts, chunks = collect({}, '#src/util.h fix')
  eq('src/util.h', parts['src/util.h'])
  eq(1, chunks[1].line)
  collect({ discovery = false }, '#src/util.h fix', 'context')
  parts = collect({}, '#src/util.h #src/b.c fix')
  eq('src/util.h', parts['src/util.h'])
  eq('src/b.c', parts['src/b.c'])
  collect({}, '#src/util.h !src/util.h fix', 'excluded')
  collect({}, '#src/no-file.h fix', 'missing')
  collect({}, '#link.c fix', 'symlink')
  collect({}, '#binary.dat fix', 'binary')
  local unsaved = scratch('src/context.h')
  parts, chunks = collect({}, '#src/context.h simplify')
  eq('unsaved src/context.h', parts['src/context.h'])
  eq('src/context.h', chunks[1].path)
  api.nvim_buf_delete(unsaved, { force = true })
  local revision = {
    root = root,
    instruction = '#src/util.h refine',
    references = { 'src/b.c' },
    exclude = {},
    targets = { { path = path, kind = 'file', revision = true } },
  }
  parts = collect({}, revision)
  eq('refine', revision.instruction)
  eq('src/util.h', parts['src/util.h'])
  eq('src/b.c', parts['src/b.c'])
  eq(scope.read(path), parts['src/main.c'])
  write('guide-notes', { 'one', 'two', 'three', 'four', 'five' })
  revision.hints = {
    { path = 'guide-notes', line = 1, last = 3, explicit = true },
    { path = 'guide-notes', line = 2, last = 5, explicit = true },
    { path = 'src/space file.c', line = 1, last = 1, explicit = false },
  }
  parts, chunks = collect({}, revision)
  local refreshed = {}
  for _, part in ipairs(chunks) do
    if part.path == 'guide-notes' then refreshed[#refreshed + 1] = part.text end
  end
  eq('one\ntwo\nthree\nfour\nfive', table.concat(refreshed, '\n'))
  eq(nil, parts['src/space file.c'])
  revision.hints = nil
  local restricted = vim.deepcopy(revision)
  restricted.instruction = '#src/util.h refine'
  collect({ exclude = { '**/util.h' } }, restricted, 'excluded')
  revision.instruction = '#src/*.c refine'
  collect({}, revision, 'path')
  local called = false
  local cancel = context.collect({}, origin, resolve('simplify'), function() called = true end)
  cancel()
  vim.wait(15, function() return called end, 5)
  assert(not called)

  write('src/alloc.c', { 'int fast_allocate(void) { return 42; }' })
  write('src/ignored.c', { 'fast_allocate();' })
  write('tests/test.c', { 'assert(fast_allocate());' })
  local function dirty(name, disk, current)
    local n = vim.fn.bufadd(write(name, { disk }))
    vim.fn.bufload(n)
    api.nvim_buf_set_lines(n, 0, -1, true, { current })
    return n
  end
  dirty('src/pending.c', 'old()', 'new(fast_allocate());')
  dirty('src/old.c', 'gone(fast_allocate())', 'changed();')
  dirty('src/generated/protected.c', 'hidden()', 'secret(fast_allocate());')
  local before = api.nvim_buf_get_changedtick(buf)
  parts = lookup({ exclude = { '**/tests/**', '**/generated/**' } }, { 'references' })
  eq('int fast_allocate(void) { return 42; }', parts['src/alloc.c'])
  eq('new(fast_allocate());', parts['src/pending.c'])
  eq(nil, parts['src/ignored.c'])
  eq(nil, parts['src/old.c'])
  eq(nil, parts['tests/test.c'])
  eq(nil, parts['src/generated/protected.c'])
  eq(buf, api.nvim_get_current_buf())
  eq(before, api.nvim_buf_get_changedtick(buf))
  eq({}, collect({}, '@src/pending.c !src/main.c simplify'))

  -- Use a real Neovim LSP client with a tiny in-process server. These files
  -- deliberately contain no lexical match for the current identifier.
  local definition = write('src/definition.h', { 'struct definition {};' })
  local caller = write('src/caller.c', { 'use_alias();' })
  local forbid = write('src/denied.c', { 'never_send();' })
  local range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 1 } }
  local delay, release, stopped
  local function server(dispatch)
    local closed, id = false, 0
    local function stop()
      if not closed then
        closed = true
        dispatch.on_exit(0, 0)
      end
    end
    return {
      request = function(method, params, reply, completed)
        id = id + 1
        local result
        if method == 'initialize' then
          result = { capabilities = { definitionProvider = true, referencesProvider = true } }
        elseif method == 'textDocument/definition' then
          result = { { targetUri = vim.uri_from_fname(definition), targetSelectionRange = range } }
        elseif method == 'textDocument/references' then
          result = {
            { uri = vim.uri_from_fname(caller), range = range },
            { uri = vim.uri_from_fname(forbid), range = range },
          }
          if delay then
            local current = id
            release = function()
              if completed then completed(current) end
              reply(nil, result, current)
            end
            return true, id
          end
        end
        if completed then completed(id) end
        reply(nil, result, id)
        return true, id
      end,
      notify = function(method)
        if method == '$/cancelRequest' then stopped = true end
        if method == 'exit' then stop() end
      end,
      terminate = stop,
      is_closing = function() return closed end,
    }
  end
  local client = assert(vim.lsp.start({ name = 'llmfe-test', cmd = server, root_dir = root }))
  assert(vim.wait(1000, function() return #vim.lsp.get_clients({ bufnr = buf }) > 0 end))
  parts = lookup({ exclude = { '**/denied.c' } }, { 'definition', 'consumers' })
  eq('struct definition {};', parts['src/definition.h'])
  eq('use_alias();', parts['src/caller.c'])
  eq(nil, parts['src/denied.c'])
  delay = true
  local delivered = false
  local cancel = lookup({}, { 'consumers' }, function() delivered = true end)
  assert(vim.wait(2000, function() return release ~= nil end, 5))
  cancel()
  assert(vim.wait(1000, function() return stopped end, 5), 'LSP request was not cancelled')
  release()
  vim.wait(15)
  assert(not delivered, 'late LSP reply after cancellation')
  -- An exited server cannot answer its pending request. Lexical discovery
  -- must complete without a timer and without accepting late results.
  release = nil
  local fallback
  lookup({}, { 'consumers' }, function(found) fallback = found end)
  assert(vim.wait(2000, function() return release ~= nil end, 5))
  vim.lsp.get_client_by_id(client):stop(true)
  assert(vim.wait(2000, function() return fallback ~= nil end, 5), 'discovery waited for an exited LSP')
  eq('new(fast_allocate());', fallback['src/pending.c'])

  vim.bo[buf].filetype = 'c'
  if vim.treesitter.get_parser(buf) then
    local lines = { 'int unrelated();', 'int containing_function(void) {' }
    for _ = 1, 28 do
      table.insert(lines, '  /* context */')
    end
    vim.list_extend(lines, { '  return fast_allocate();', '}', 'int unrelated_after();' })
    api.nvim_buf_set_lines(buf, 0, -1, true, lines)
    origin.row = 30
    parts, chunks = collect({})
    eq(2, chunks[1].line)
    eq(table.concat(lines, '\n', 2, #lines - 1), parts['src/main.c'])
  end
  for i = 1, 96 do
    write('many/use' .. i .. '.c', { 'fast_allocate();' })
  end
  local later = dirty('src/new-reference.c', 'no_match()', '// first')
  api.nvim_buf_set_lines(later, -1, -1, true, { 'latest(fast_allocate());' })
  parts = lookup({}, { 'references' })
  eq('latest(fast_allocate());', parts['src/new-reference.c'])
  for i = 1, 96 do eq('fast_allocate();', parts['many/use' .. i .. '.c']) end

  local declarations = {}
  for i = 1, 48 do
    declarations[i] = ('int declaration_%d(void);'):format(i)
  end
  api.nvim_buf_set_lines(buf, 0, -1, true, declarations)
  origin.row, origin.col = 47, 0
  origin.span = { row = 0, end_row = #declarations, linewise = true }
  origin.text = table.concat(declarations, '\n')
  parts = collect({}, 'create src/cache.h for these declarations')
  eq(origin.text, parts['src/main.c'])

  local git = vim.fn.exepath('git')
  if git ~= '' then
    local init = vim.system({ git, 'init', '--quiet', '--template=', root }):wait()
    assert(init.code == 0, init.stderr)
    local bin = root .. '/.bin'
    vim.fn.mkdir(bin, 'p')
    assert(uv.fs_symlink(git, bin .. '/git'))
    local saved = scratch('new-regression.lua')
    local hidden = scratch('ignored.lua')
    local rg_hidden = scratch('skip-rg.lua')
    write('.rgignore', { 'skip-rg.lua' })
    eq({ 'new-regression.lua' }, names(resolve('@*.lua rename')))
    local old = vim.env.PATH
    vim.env.PATH = bin
    local files = names(resolve('@src/*.lua simplify'))
    eq({ 'new-regression.lua' }, names(resolve('@*.lua rename')))
    vim.env.PATH = old
    eq({ 'src/render.lua' }, files)
    for _, id in ipairs({ saved, hidden, rg_hidden }) do
      api.nvim_buf_delete(id, { force = true })
    end
  end
end

local ok, err = xpcall(run, debug.traceback)
vim.fn.delete(root, 'rf')
if not ok then error(err, 0) end
print('scope ok')
