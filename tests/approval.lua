local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function id(i) return 's' .. vim.fn.sha256(root .. i):sub(1, 11) end
local main, called, input, first, second = id(0), id(1), id(2), id(3), id(4)
local main_path, other_path = root .. '/' .. main, root .. '/' .. called
vim.fn.writefile({ input, second }, main_path)
vim.fn.writefile({ first, input, second }, other_path)
vim.cmd.edit(main_path)
local origin, pending = api.nvim_get_current_buf(), {}
local function wait(fn) assert(vim.wait(2000, fn, 2), vim.inspect(llmfe.status())) end
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function request()
  local n = #pending
  vim.cmd('1LLMFE change value')
  wait(function() return #pending > n end)
  return pending[#pending]
end
local function need(req, path, line, evidence)
  req.done(nil, { status = 'blocked', edits = {}, required_targets = { {
    path = path, line = line, last = line, evidence = evidence,
    dependency = 'reader', correction = 'change the corresponding value',
  } } })
end
local provider = {
  request = function(req, done)
    pending[#pending + 1] = { id = req.id, body = vim.json.decode(req.prompt), done = done }
  end,
}
llmfe.setup({ root = root, provider = provider, memory = { persist = false } })
local function waiting() wait(function() return llmfe.status().approval end) end
local function phase(p) wait(function() return llmfe.status().phase == p end) end
local tick = vim.b.changedtick
local req = request()
need(req, called, 2, input)
waiting()
assert(vim.fn.bufloaded(other_path) == 0 and #pending == 1)
assert(llmfe.report().required_targets[1].dependency == 'reader')
feed('<Esc>')
phase('paused')
assert(vim.fn.maparg('<CR>', 'n') == '')
vim.cmd('LLMFE')
phase('review')
feed('<BS>')
phase('error')
assert(#pending == 1 and vim.b.changedtick == tick and vim.fn.bufloaded(other_path) == 0)
req = request()
need(req, called, 2, input)
waiting()
vim.fn.writefile({first, 'moved', input, second}, other_path)
feed('<CR>')
phase('error')
assert(llmfe.status().error == 'stale' and #pending == 2)
vim.fn.writefile({first, input, second}, other_path)
req = request()
need(req, called, 2, 'invented')
phase('error')
assert(not llmfe.status().approval and llmfe.status().error == 'evidence')
req = request()
need(req, called, 2, input)
waiting()
feed('<CR>')
wait(function() return #pending == 5 end)
local approved = pending[5]
assert(approved.id == req.id)
local t = approved.body.targets[2]
assert(t.path == called and t.line == 2 and t.text == input and t.id == 'file_2')
assert(approved.body.targets[1].text == input and approved.body.approved[1].path == called)
approved.done(nil, { edits = {
  { target = 'file_1', before = input, after = 'value' },
  { target = 'file_2', before = input, after = 'value' },
} })
phase('review')
assert(vim.b.changedtick == tick)
feed('<CR><CR>')
phase('idle')
assert(api.nvim_buf_get_lines(origin, 0, 1, true)[1] == 'value' and vim.fn.getline(2) == 'value')
assert(vim.fn.getline(1) == first and vim.fn.getline(3) == second)
assert(vim.fn.readfile(main_path)[1] == input and vim.fn.readfile(other_path)[2] == input)
vim.cmd('LLMFERollback')
assert(vim.fn.getline(2) == input and api.nvim_buf_get_lines(origin, 0, 1, true)[1] == input)
vim.cmd('hide buffer ' .. origin)
req = request()
need(req, main, 2, second)
waiting()
feed('<CR>')
wait(function() return #pending == 7 end)
assert(pending[7].body.targets[2].text == second)
pending[7].done(nil, { edits = {
  { target = 'file_1', before = input, after = 'a' }, { target = 'file_2', before = second, after = 'b' },
} })
phase('review')
feed('<CR><CR>')
assert(vim.deep_equal(vim.fn.getline(1, '$'), { 'a', 'b' }))
assert(llmfe.rollback())
assert(vim.deep_equal(vim.fn.getline(1, '$'), { input, second }))
local unopened = id(8)
vim.fn.writefile({ first, 'keep', second }, root .. '/' .. unopened)
req = request()
req.done(nil, { edits = {}, required_targets = {
  { path = unopened, line = 1, last = 1, evidence = first, dependency = 'one', correction = 'fix' },
  { path = unopened, line = 3, last = 3, evidence = second, dependency = 'two', correction = 'fix' },
} })
waiting()
feed('<CR><CR>')
wait(function() return #pending >= 9 or llmfe.status().phase == 'error' end)
assert(pending[9], vim.inspect(llmfe.status()))
local accepted = pending[9].body.targets
assert(accepted[2].text == first and accepted[3].text == second)
vim.cmd('LLMFE!')
vim.fn.delete(root, 'rf')
print('ok - consent per exact target · no focus change · declined / changed source · multiple ranges')
