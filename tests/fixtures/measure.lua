-- Offline large-project benchmark. Measure actual adapter entry rather than
-- the earlier UI transition to generating, including both review turns.
local root, llmfe = vim.fn.tempname(), require('llmfe')
local function now() return vim.uv.hrtime() / 1e6 end
local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(root .. '/' .. path), 'p')
  assert(vim.fn.writefile(lines, root .. '/' .. path) == 0)
end

local count = 8689
local before = 'int main(void) { return 0; }'
local after = 'int main(void) { return 1; }'
local lines = { before }
for i = 1, 8500 do lines[i + 1] = ('int worker_%04d(void) { return 0; }'):format(i) end
write('main.c', lines)
local target = table.concat(lines, '\n')
local expected = after .. target:sub(#before + 1)
write('a/first', { 'entry_point first_link' })
write('b/second', { 'first_link second_link' })
write('c/third', { 'second_link expected_result' })
for i = 1, count - 4 do
  write(('dir_%d/%d.c'):format(i % 64, i), { ('int other_%d(void) { return 0; }'):format(i) })
end
vim.cmd.edit(root .. '/main.c')
vim.bo.filetype = 'c'
local loaded, parser = pcall(vim.treesitter.language.add, 'c')

local turn
local provider = {
  capabilities = function() return { review = true } end,
  request = function(req, done)
    turn = { time = now(), req = req, done = done }
  end,
}
local function wait(ready)
  assert(vim.wait(60000, function() return ready() or llmfe.status().phase == 'error' end, 1))
  assert(ready(), vim.inspect(llmfe.status()))
end
local function receive(stage)
  wait(function() return turn end)
  local call = turn
  turn = nil
  local body = vim.json.decode(call.req.prompt)
  assert(body.stage == stage and body.targets[1].text == target)
  return call, body
end

local function sample(i)
  collectgarbage('collect')
  local kb, start = collectgarbage('count'), now()
  llmfe.edit(i and 'Follow entry_point and update the return value, trial ' .. i or 'Update the return value')
  local initial, request = receive('generate')
  assert(not request.results and not request.project_paths and #request.context == 0)
  local bytes = #initial.req.prompt + #initial.req.system + #vim.json.encode(initial.req.schema)
  local generate, lookup = initial, 0
  if i then
    local asked = now()
    initial.done(nil, { queries = { { op = 'dependencies', query = 'entry_point' } } })
    local found, response = receive('generate')
    assert(vim.iter(response.results[1].items):any(function(part)
      return part.path == 'c/third' and part.text == 'second_link expected_result'
    end), 'third dependency missing')
    generate, lookup = found, found.time - asked
  end
  generate.done(nil, { risk = 'high', edits = { { target = 'file_1', before = before, after = after } } })
  for _, stage in ipairs({ 'self_review', 'independent_review' }) do
    local review, body = receive(stage)
    assert(body.files[1].before == target and body.files[1].after == expected)
    review.done(nil, { edits = {} })
  end
  wait(function() return turn or llmfe.status().phase == 'review' end)
  local result = { dispatch = initial.time - start, lookup = lookup,
    preview = now() - start, heap = collectgarbage('count') - kb, bytes = bytes }
  assert(not turn and not vim.bo.modified and llmfe.status().total == 1)
  local report = llmfe.report()
  assert(report.metrics.queries == (i and 1 or 0) and report.reviews.independent == 'reviewed')
  assert(report.metrics.retrieval.files == count, 'incomplete file inventory')
  if loaded and parser then assert(report.validation.syntax == 'passed', 'missing C syntax check') end
  vim.cmd('Llfme!')
  return result
end

local function show(label, result)
  print(('%s · first send %.1f ms · lookup %.1f ms · preview %.1f ms · first request %d B · heap delta %.0f KiB')
    :format(label, result.dispatch, result.lookup, result.preview, result.bytes, result.heap))
end
local function run(label)
  require('llmfe.project').forget(root)
  require('llmfe.diagnostics').forget()
  dofile('tests/fixtures/adapter.lua')(provider)
  llmfe.setup({ root = root, memory = { persist = false } })
  show(label .. ' simple cold', sample())
  require('llmfe.project').forget(root)
  require('llmfe.diagnostics').forget()
  show(label .. ' 3-hop cold', sample(0))
  local samples, medians = {}, {}
  for i = 1, 3 do samples[i] = sample(i) end
  for key in pairs(samples[1]) do
    local values = vim.tbl_map(function(row) return row[key] end, samples)
    table.sort(values)
    medians[key] = values[2]
  end
  show(label .. ' 3-hop warm p50', medians)
end

print(('offline · %d files · %d B target · C parser %s · 2 cold + 3 warm runs per backend')
  :format(count, #target, loaded and parser and 'enabled' or 'unavailable'))
if vim.fn.executable('rg') == 1 then run('rg') end
local env = vim.env.PATH
vim.env.PATH = ''
run('Lua')
vim.env.PATH = env
vim.fn.delete(root, 'rf')
