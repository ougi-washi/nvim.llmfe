-- Results from one query must not obscure a failed read in the same batch.
local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
local function id() return 'x' .. vim.fn.sha256(root .. math.random()):sub(1, 10) end
local filename, dir, value, initial, empty, term = id(), id(), id(), id(), id(), id()
vim.fn.mkdir(root .. '/' .. dir .. '/' .. empty, 'p')
local other = dir .. '/' .. filename
local main = id()
vim.fn.writefile({ initial }, root .. '/' .. main)
vim.fn.writefile({ term .. ' ' .. value }, root .. '/' .. other)
vim.cmd.edit(root .. '/' .. main)
local requests, launches, cancels = {}, 0, 0
local options = {
  root = root,
  memory = { persist = false },
  provider = {
    request = function(req, done)
      requests[#requests + 1] = { p = vim.json.decode(req.prompt), done = done, id = req.id }
    end,
    start = function() launches = launches + 1 end,
    cancel = function(n)
      assert(requests[#requests].id == n)
      cancels = cancels + 1
    end,
  },
}
llmfe.setup(options)
local function wait(fn) assert(vim.wait(3000, fn, 5), vim.inspect(llmfe.status())) end
local function turn(action)
  local n = #requests
  action()
  wait(function() return #requests > n or llmfe.status().phase == 'error' end)
  assert(requests[n + 1], vim.inspect(llmfe.status()))
  return requests[n + 1].p
end
local function ask(...)
  local req = { queries = { ... }, edits = {} }
  return turn(function() requests[#requests].done(nil, req) end).results
end
local function edit() llmfe.edit(id()) end
local function propose()
  requests[#requests].done(
    nil,
    { edits = { { target = 'file_1', before = initial, after = value } }, queries = {} }
  )
end
local function expect_error(reason)
  wait(function() return llmfe.status().phase == 'error' end)
  assert(llmfe.status().error == reason, vim.inspect(llmfe.status()))
  assert(vim.fn.getline(1) == initial and not vim.bo.modified)
end
local missing = { op = 'read', path = filename }
local list = { op = 'list', path = dir }
turn(edit)
local results = ask(missing, list)
assert(results[1].alternative and results[1].items[1].path == other)
propose()
expect_error('context')
turn(edit)
results = ask(missing, list)
assert(vim.iter(results[2].items):any(function(i) return i.path == dir .. '/' .. empty and i.directory end))
assert(ask({ op = 'read', path = other })[1].items[1].text == term .. ' ' .. value)
propose()
wait(function() return llmfe.status().phase == 'review' end)
api.nvim_feedkeys(vim.keycode('<BS>'), 'mx', false)
assert(llmfe.status().phase == 'idle' and not vim.bo.modified)
turn(edit)
local miss = ask({ op = 'references', query = id() .. '.' .. term })[1]
assert(miss.alternative and miss.items[1].path == other and miss.items[1].text:find(value, 1, true))
vim.cmd('LLMFE!')
assert(launches == 1 and cancels == 1)
propose()
vim.wait(15)
assert(llmfe.status().phase == 'idle' and not vim.bo.modified)
for _, bad in ipairs({
  { op = 'list', line = false },
  { op = 'read', path = '/' },
  {
    op = 'search',
    query = term,
    exec = true,
  },
}) do
  turn(edit)
  requests[#requests].done(nil, { queries = { bad }, edits = {} })
  expect_error('schema')
end
print(
  'ok - unresolved reads · alternate paths · recovery · nested empty directory · cancellation · schema'
)

options.timeout = 550
llmfe.setup(options)
turn(edit)
vim.wait(320)
ask({ op = 'read', path = other })
assert(
  vim.wait(400, function() return llmfe.status().phase == 'error' end, 5),
  'deadline restarted on a follow-up'
)
expect_error('timeout')
assert(cancels == 2)
propose()
vim.wait(20)
expect_error('timeout')
print('ok - deadline covers every turn and cancels the provider')
vim.fn.delete(root, 'rf')
