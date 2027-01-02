-- The provider may receive a prepared request long after the initial read.
-- Check the adapter boundary, including requests held by the session queue.
local llmfe, api = require('llmfe'), vim.api
local root, requests
local function write(name, line)
  assert(vim.fn.writefile({ line }, root .. '/' .. name) == 0)
end
local function open(name) vim.cmd('hide edit ' .. vim.fn.fnameescape(root .. '/' .. name)) end
local function wait(fn) assert(vim.wait(4000, fn, 2), vim.inspect(llmfe.status())) end
local function capture(req, done)
  requests[#requests + 1] = { body = vim.json.decode(req.prompt), done = done }
end
local function start(instruction, provider, prepare)
  root, requests = vim.fn.tempname(), {}
  assert(vim.fn.mkdir(root, 'p') == 1)
  write('main', 'original')
  write('related', 'reference excerpt')
  write('other', 'another value')
  if prepare then prepare() end
  open('main')
  provider = provider or {}
  provider.request = capture
  dofile('tests/fixtures/adapter.lua')(provider)
  llmfe.setup({
    root = root, memory = { persist = false }, review = { independent = 'required' },
  })
  llmfe.edit(instruction)
  wait(function() return #requests == 1 end)
  assert(requests[1].body.targets[1].path == 'main')
  return requests[1]
end
local function blocked()
  wait(function() return #requests > 1 or llmfe.status().running == 0 end)
  assert(#requests == 1, 'provider received a revoked input')
  local status = llmfe.status()
  assert(status.phase == 'error' and vim.tbl_contains({ 'context', 'excluded', 'stale' }, status.error),
    vim.inspect(status))
  assert(not vim.bo.modified)
  vim.fn.delete(root, 'rf')
end

local first = start('change value')
write('.ignore', 'main')
first.done(nil, { edits = {}, questions = { 'which value?' } })
blocked()
print('ok - a follow-up question cannot resend a newly ignored target')

first = start('#related change value')
assert(vim.json.encode(first.body.context):find('reference excerpt', 1, true))
first.done(nil, { edits = {}, required_targets = { {
  path = 'other', line = 1, last = 1, evidence = 'another value',
  dependency = 'reader', correction = 'use the corresponding value',
} } })
wait(function() return llmfe.status().approval end)
assert(vim.fn.delete(root .. '/related') == 0)
api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
blocked()
print('ok - approving another target cannot resend a deleted reference')

first = start('first edit', { capabilities = function() return { history = true } end })
open('other')
llmfe.edit('second edit')
wait(function()
  local status = llmfe.status()
  return status.stage == 'generating' and status.running == 2
end)
assert(#requests == 1, 'the second request should be queued')
write('.ignore', 'other')
first.done('cancelled')
blocked()
print('ok - queued requests recheck permissions when the provider becomes available')

local function propose(turn)
  local next_turn = #requests + 1
  turn.done(nil, { risk = 'low', edits = { { target = 'file_1', before = 'original', after = 'updated' } } })
  wait(function() return requests[next_turn] or llmfe.status().phase == 'error' end)
  return assert(requests[next_turn], vim.inspect(llmfe.status()))
end

for _, same in ipairs({ true, false }) do
  local starts, resumes, stops = 0, 0, 0
  local generator = {
    start = function() starts = starts + 1 end,
    resume = function() resumes = resumes + 1 end,
    stop = function() stops = stops + 1 end,
    capabilities = function() return { history = true, review = true } end,
  }
  function generator.fork()
    if same then return generator end
    return {
      capabilities = function() return { history = true, review = false } end,
      request = capture,
    }
  end
  local review = propose(start('change value', generator))
  assert(review.body.stage == 'self_review')
  review.done(nil, { edits = {} })
  wait(function() return #requests > 2 or llmfe.status().running == 0 end)
  assert(#requests == 2, 'a fork that cannot review independently received a request')
  assert(starts == 1 and resumes == 1 and stops == 0, 'reviewer changed the generator session')
  assert(llmfe.status().phase == 'error' and llmfe.status().error == 'review', vim.inspect(llmfe.status()))
  assert(llmfe.report().reviews.independent == 'unavailable' and llmfe.status().ready == 0)
  vim.fn.delete(root, 'rf')
end
print('ok - required review rejects a reused session and a fork with review disabled')

local function git(...)
  local result = vim.system({ 'git', ... }, { cwd = root }):wait()
  assert(result.code == 0, result.stderr)
end
first = start('change value', { capabilities = function() return { review = true } end }, function()
  git('init', '--quiet', '--template=')
  write('main', 'former staged value')
  git('add', '--', 'main')
  write('main', 'original')
end)
assert(not vim.json.encode(first.body):find('former staged value', 1, true))
first.done(nil, { queries = { { op = 'history', path = 'main' } } })
wait(function() return requests[2] end)
assert(requests[2].body.results[1].items[1].text == 'former staged value')
-- The live buffer is unchanged. Only the staged image has been replaced.
git('add', '--', 'main')
local refreshed = propose(requests[2])
assert(not vim.json.encode(refreshed.body):find('former staged value', 1, true))
assert(refreshed.body.stage == 'generate' and refreshed.body.targets[1].text == 'original')
vim.cmd('Llmfe!')
vim.fn.delete(root, 'rf')
print('ok - restaging a live file invalidates its previous index evidence')

-- Exercise the adapter boundary on ordinary, repetitive code. Even one
-- speculative symbol request to this server would stall the first turn.
root, requests = vim.fn.tempname(), {}
assert(vim.fn.mkdir(root, 'p') == 1)
local initial = 'int main(void) { return 0; }'
local lines = { initial }
for i = 1, 8400 do lines[i + 1] = ('int worker_%04d(void) { return 1; }'):format(i) end
local text = table.concat(lines, '\n')
assert(#text > 256 * 1024)
assert(vim.fn.writefile(lines, root .. '/main.c') == 0)
for i = 1, 400 do write(i .. '.c', ('int other_%d(void) { return 0; }'):format(i)) end
assert(vim.fn.mkdir(root .. '/docs') == 1)
write('style.lua', 'return "ordinary code"')
write('testing.c', 'int test_result;')
write('docs/design.cpp', 'int sample;')
write('values.h', 'enum { result = 1 };')
open('values.h')
local live = 'enum { result = 2 };'
api.nvim_buf_set_lines(0, 0, -1, false, { live })
open('main.c')
vim.bo.filetype = 'c'
local loaded, parser = pcall(vim.treesitter.language.add, 'c')
local pending
local function server(dispatch)
  local closed, id = false, 0
  local function close()
    if not closed then
      closed = true
      dispatch.on_exit(0, 0)
    end
  end
  return {
    request = function(method, _, reply, complete)
      id = id + 1
      if method == 'initialize' then
        if complete then complete(id) end
        reply(nil, { capabilities = { definitionProvider = true, referencesProvider = true } }, id)
      else
        pending = method
      end
      return true, id
    end,
    notify = function(method) if method == 'exit' then close() end end,
    terminate = close,
    is_closing = function() return closed end,
  }
end
local client = assert(vim.lsp.start({ name = 'llmfe-delayed', cmd = server, root_dir = root }))
wait(function() return #vim.lsp.get_clients({ bufnr = 0 }) > 0 end)
dofile('tests/fixtures/adapter.lua')({ request = capture, capabilities = function() return { review = true } end })
llmfe.setup({
  root = root, memory = { persist = false },
})
local Project = require('llmfe.project')
local new, reads, searches = Project.new, {}, 0
function Project.new(plan)
  local project = new(plan)
  local read, rg = project.lines, project.rg
  function project:lines(name, ...)
    reads[name] = true
    return read(self, name, ...)
  end
  function project:rg(args, ...)
    if args[1] ~= '--files' then searches = searches + 1 end
    return rg(self, args, ...)
  end
  return project
end
llmfe.edit('#values.h use the recommended result')
wait(function() return requests[1] or pending end)
assert(not pending, 'unrequested language server query ' .. tostring(pending))
first = requests[1]
assert(first.body.targets[1].text == text and #first.body.targets == 1)
assert(#first.body.context == 1 and first.body.context[1].text == live and first.body.context[1].path == 'values.h')
assert(not first.body.project_paths and not first.body.results)
assert(searches == 0 and reads['values.h'])
for name in pairs(reads) do assert(name == 'main.c' or name == 'values.h', 'speculative read of ' .. name) end
Project.new = new
vim.lsp.get_client_by_id(client):stop(true)
local after = 'int main(void) { return 2; }'
first.done(nil, { risk = 'high', edits = { { target = 'file_1', before = initial, after = after } } })
for i, stage in ipairs({ 'self_review', 'independent_review' }) do
  wait(function() return requests[i + 1] end)
  local turn = requests[i + 1]
  assert(turn.body.stage == stage and turn.body.files[1].before == text)
  assert(turn.body.files[1].after == after .. text:sub(#initial + 1))
  turn.done(nil, { edits = {} })
end
wait(function() return llmfe.status().phase == 'review' end)
assert(#requests == 3 and llmfe.report().metrics.queries == 0)
if loaded and parser then assert(llmfe.report().validation.syntax == 'passed') end
assert(not vim.bo.modified and vim.fn.getline(1) == initial)
vim.cmd('Llmfe!')
requests = {}
api.nvim_win_set_cursor(0, { #lines, 8 })
vim.cmd('1,1Llmfe update the first line')
wait(function() return requests[1] end)
local selected = requests[1].body
assert(selected.targets[1].text == initial)
assert(#selected.context == 0, 'a range far from the cursor included unrelated functions')
vim.cmd('Llmfe!')
vim.fn.delete(root, 'rf')
print('ok - direct whole-file dispatch, live explicit reference and both reviews without speculative discovery')
