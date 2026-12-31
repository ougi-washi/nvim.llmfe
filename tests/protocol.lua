-- Real provider boundary. A model can ask for checks but cannot certify its own work.
local llmfe = require('llmfe')
local api, root = vim.api, vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local path, name = 'input', 'id' .. vim.fn.sha256(root):sub(1, 14)
vim.fn.writefile({ 'left', name, 'right' }, root .. '/' .. path)
vim.cmd.edit(root .. '/' .. path)
local function wait(fn)
  assert(vim.wait(3000, fn, 2), vim.inspect(llmfe.status()))
end
local pending = {}
local adapter = {
  request = function(req, cb)
    pending[#pending + 1] = { request = req, done = cb, json = vim.json.decode(req.prompt) }
  end,
}
llmfe.setup({ root = root, provider = adapter, memory = { persist = false } })
local function input()
  local n = #pending
  llmfe.edit('use a different value')
  wait(function() return #pending > n end)
  return pending[#pending]
end
local turn = input()
local schema = turn.request.schema
for _, field in ipairs({ 'edits', 'queries', 'findings', 'required_targets', 'assumptions', 'verification', 'status' }) do
  assert(schema.properties[field], 'missing response field ' .. field)
end
local tick = vim.b.changedtick
local edits = { { target = 'file_1', before = name, after = 'next' } }
local condition = { requirement = 'use a different value', condition = 'value changes', target = 'file_1',
  kind = 'behavior', example = name, expected = 'next' }
turn.done(nil, {
  edits = edits, queries = {}, status = 'complete', verification = { condition }, assumptions = { 'one reader' },
  findings = {}, required_targets = {},
})
wait(function() return llmfe.status().phase == 'review' end)
local report = llmfe.report()
assert(report.status == 'unverified' and report.verification.status ~= 'passed', vim.inspect(report))
assert(report.requirements[1].condition == condition.condition and report.requirements[1].path == path)
local at = report.requirements[1].locations[1]
assert(at.path == path and at.line == 2 and at.last == 2 and at.removed == 1 and at.added == 1)
assert(report.assumptions[1] == 'one reader' and report.metrics.model_ms >= 0)
assert(vim.b.changedtick == tick)
api.nvim_feedkeys(vim.keycode('<BS>'), 'mx', false)
assert(llmfe.report().decisions.rejected == 1)
for _, invalid in ipairs({
  { edits = edits, verification = { { status = 'passed', command = { 'unknown' } } } },
  { edits = edits, status = 'passed' },
  { edits = edits, findings = { { evidence = name, path = '../other' } } },
  { edits = edits, required_targets = { { path = '../other' } } },
  { edits = edits, assumptions = 'not an array' },
  { edits = edits, run = 'never' },
}) do
  input().done(nil, invalid)
  wait(function() return llmfe.status().phase == 'error' end)
  assert(llmfe.status().error == 'schema', vim.inspect(llmfe.status()))
  assert(llmfe.report().status == 'invalid')
end
assert(vim.b.changedtick == tick and not vim.bo.modified)
local rendered = table.concat(require('llmfe.report').lines(report), '\n')
assert(rendered:find(condition.condition, 1, true) and rendered:find('one reader', 1, true))
vim.cmd('LLMFEForget')
assert(vim.tbl_isempty(llmfe.report()))
vim.fn.delete(root, 'rf')
print('ok - structured responses · linked criteria · no model-certified checks or execution')
