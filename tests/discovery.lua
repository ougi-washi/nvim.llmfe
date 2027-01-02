-- Generated graphs only. No syntax, parser, language or file layout assumptions.
local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
local function id() return 'x' .. vim.fn.sha256(tostring(math.random()) .. root):sub(1, 10) end
local function file(name, lines)
  vim.fn.mkdir(vim.fs.dirname(root .. '/' .. name), 'p')
  assert(vim.fn.writefile(lines, root .. '/' .. name) == 0)
end
local function capture(instruction, queries)
  local turns = {}
  dofile('tests/fixtures/adapter.lua')({
    request = function(req, done)
      turns[#turns + 1] = vim.json.decode(req.prompt)
      done(nil, #turns == 1 and { queries = queries } or { edits = {} })
    end,
  })
  llmfe.setup({
    root = root,
    memory = { persist = false },
  })
  llmfe.edit(instruction)
  assert(vim.wait(10000, function() return llmfe.status().phase ~= 'generating' end, 5))
  assert(#turns == 2 and llmfe.status().phase == 'idle', vim.inspect(llmfe.status()))
  return turns[1], turns[2].results
end

local common, last, hint, hop, endpoint, repeated = id(), id(), id(), id(), id(), id()
local main, ref, final = id(), id() .. ' ' .. id() .. '/' .. id() .. '.' .. id(), id() .. '/' .. id()
local first, second, third = id(), id(), id()
local lines = {}
for i = 1, 6420 do
  lines[i] = common .. ' ' .. id()
end
lines[6140], lines[6375] = last .. ' ' .. first .. ' ' .. hop, hint .. ' ' .. second
file(ref, lines)
file(final, { hop .. ' ' .. endpoint .. ' ' .. third })
-- Multiple occurrences in one line must not drown out a separate rare match.
local fourth = id()
file(id(), { (repeated .. ' '):rep(5000) })
file(id(), { repeated .. ' ' .. fourth })
local fanout = 150
for i = 1, fanout do
  file(id() .. '/' .. id(), { common .. ' ' .. id() })
end
local long, linked = id():rep(12000), id()
file(id(), { long .. ' ' .. linked })
local selection = {}
for i = 1, 75 do
  selection[i] = common .. ' ' .. id()
end
selection[68], selection[69], selection[70] = last, repeated, long
file(main, selection)
vim.cmd.edit(root .. '/' .. main)
local function check()
  vim.cmd('normal! GVgg')
  local request, results = capture('resolve ' .. hint, {
    { op = 'list' },
    { op = 'references', query = common },
    { op = 'references', query = repeated },
    { op = 'references', query = long },
    { op = 'definition', query = last },
    { op = 'search', query = hint },
    { op = 'dependencies', query = last },
  })
  assert(request.targets[1].text == table.concat(selection, '\n'))
  assert(not request.project_paths and not request.results, 'unexpected project discovery before first turn')
  for _, part in ipairs(request.context) do assert(part.path == main, 'unrequested excerpt') end
  assert(#results[1].items > fanout and not results[1].next_offset, 'lost catalog entries')
  local matched = {}
  for _, item in ipairs(results[2].items) do matched[item.path] = true end
  local expected = #lines - 2 + #selection - 3 + fanout
  assert(vim.tbl_count(matched) == fanout + 2 and #results[2].items == expected, 'lost matching files or lines')
  assert(#results[3].items == 3 and vim.json.encode(results[3]):find(fourth, 1, true),
    'duplicate tokens on one line should count once')
  assert(vim.json.encode(results[4]):find(linked, 1, true), 'missing long identifier')
  local excerpt = vim.iter(results[5].items):find(function(item) return item.path == ref end)
  assert(excerpt and excerpt.text == table.concat(lines, '\n'), 'clipped paragraph around a rare match')
  assert(results[6].items[1].line == 6375 and results[6].items[1].text == hint .. ' ' .. second)
  assert(vim.json.encode(results[7]):find(third, 1, true), 'dependency two edges away')
end
check()
local path = vim.env.PATH
vim.env.PATH = ''
assert(vim.fn.executable('rg') == 0 and vim.fn.executable('git') == 0)
local lsp = package.loaded['vim.lsp']
assert(vim.bo.filetype == '' and (not lsp or #lsp.get_clients({ bufnr = 0 }) == 0))
check()
vim.env.PATH = path
assert(vim.fn.readfile(root .. '/' .. main)[68] == last)
assert(not vim.bo.modified)
print('ok - whole selection → explicit batched queries → late regions and dependencies · native fallback')

-- A directory is a literal path, even when it looks like options or a glob.
-- Observe the actual search processes as well as which files reach Lua.
local dir, word = '-odd [*] {dir}?', id()
local disk, live = dir .. '/nested/entry', dir .. '/live'
file(disk, { word })
file(live, { 'old' })
file(dir .. '/ignored', { word })
file(dir .. '/.ignore', { 'ignored' })
file(dir .. '/forbidden', { word })
file(dir .. '-other/sibling', { word })
assert(vim.uv.fs_symlink(root .. '/' .. dir, root .. '/alias'))
local buf = api.nvim_create_buf(true, false)
api.nvim_buf_set_name(buf, root .. '/' .. live)
api.nvim_buf_set_lines(buf, 0, -1, false, { word })
local lookup = require('llmfe.lookup')
for _, backend in ipairs({ path, '' }) do
  vim.env.PATH = backend
  local p = require('llmfe.project').new({ root = root, targets = {}, exclude = { '**/forbidden' } })
  local process, read, searches = p.process, p.lines, {}
  function p:process(args, ...)
    if args[1] == 'rg' and not vim.tbl_contains(args, '--files') then searches[#searches + 1] = args end
    return process(self, args, ...)
  end
  function p:lines(name, ...)
    assert(name == disk or name == live or name == dir .. '/.ignore', 'out-of-scope read of ' .. name)
    return read(self, name, ...)
  end
  local function scoped(prefix, expected)
    local queries, results, err = {}
    for _, op in ipairs({ 'search', 'references', 'definition' }) do
      queries[#queries + 1] = { op = op, query = word, path = prefix }
    end
    lookup.batch(p, assert(lookup.decode({ queries = queries })).queries, function(r, e) results, err = r, e end)
    assert(vim.wait(5000, function() return results or err end, 5))
    assert(results and #results == #queries, p.failure or err)
    for _, result in ipairs(results) do
      local found = {}
      for _, item in ipairs(result.items) do
        assert(item.text == word)
        found[item.path] = true
      end
      assert(vim.deep_equal(found, expected), vim.inspect(result))
    end
  end
  scoped(dir, { [disk] = true, [live] = true })
  local count = #searches
  assert((count > 0) == p.has_rg)
  for _, args in ipairs(searches) do
    assert(args[#args - 1] == '--' and args[#args] == './' .. dir, vim.inspect(args))
    assert(vim.tbl_contains(args, '--no-follow'))
  end
  scoped(disk, { [disk] = true })
  scoped(live, { [live] = true })
  scoped('alias', {})
  scoped('missing', {})
  assert(#searches == count, 'unexpected rg scan for a single file or absent subtree')
  p:stop()
end
vim.env.PATH = path
api.nvim_buf_delete(buf, { force = true })
print('ok - scoped searches use a literal permitted directory, direct file reads and no out-of-scope scans')
vim.fn.delete(root, 'rf')
