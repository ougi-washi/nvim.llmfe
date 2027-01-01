-- Hold only the post-acceptance callback. Deliver it even after cancellation
-- to exercise the editor's ownership guard without a sandbox or wall clock.
local api, llmfe = vim.api, require('llmfe')
local dir = vim.fn.tempname()
local root, other = dir .. '/first', dir .. '/other'
vim.env.XDG_STATE_HOME = dir .. '/state'
for _, folder in ipairs({ root, other }) do assert(vim.fn.mkdir(folder, 'p') == 1) end
local function record(folder)
  return vim.fn.stdpath('state') .. '/llmfe/' .. vim.fn.sha256(folder) .. '.json'
end
local function wait(test) assert(vim.wait(2000, test, 2), vim.inspect(llmfe.status())) end
local function line(buf) return api.nvim_buf_get_lines(buf, 0, 1, true)[1] end
local function result(status)
  return {
    status = status, required_failed = status == 'failed',
    checks = { { name = 'check', status = status, coverage = { 1 } } },
  }
end
local jobs, compacted = {}, {}
local verifier = require('llmfe.verify')
local run = verifier.run
function verifier.run(_, project, files, done)
  local file = assert(files[1])
  if not file.applied then
    vim.schedule(function() done(result('passed')) end)
    return function() end
  end
  local job = { root = project.root, path = file.path, cancellations = 0 }
  jobs[#jobs + 1] = job
  function job.finish(status) done(result(status)) end
  return function() job.cancellations = job.cancellations + 1 end
end
llmfe.setup({
  root = function(buf) return vim.fs.dirname(api.nvim_buf_get_name(buf)) end,
  discovery = false,
  verification = { checks = { { name = 'check', command = { 'true' } } } },
  provider = {
    request = function(req, done)
      local t = req.targets[1]
      done(nil, {
        edits = { { target = t.id, before = t.text, after = 'new' } },
        verification = { {
          target = t.id, kind = 'behavior', requirement = 'replace', condition = 'value updated',
          example = 'old', expected = 'new',
        } },
      })
    end,
    compact = function(data, done)
      compacted[#compacted + 1] = vim.json.decode(data)[1].path
      done()
    end,
  },
})

local function accept(folder, name)
  local path = folder .. '/' .. name
  assert(vim.fn.writefile({ 'old' }, path) == 0)
  vim.cmd('hide edit ' .. vim.fn.fnameescape(path))
  local buf = api.nvim_get_current_buf()
  llmfe.edit('replace')
  wait(function() return llmfe.status().phase == 'review' end)
  local count, id = #jobs, llmfe.report().id
  api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
  wait(function() return #jobs == count + 1 end)
  local job = jobs[#jobs]
  assert(job.root == folder and job.path == name)
  assert(llmfe.report().id == id and llmfe.report().stage == 'checking')
  assert(llmfe.report().verification.status == 'pending' and #llmfe.report().requirements[1].checks == 0)
  assert(llmfe.status().phase == 'idle' and line(buf) == 'new')
  job.buf, job.id = buf, id
  return job
end

local sibling = accept(root, 'sibling')
local cancelled = accept(root, 'cancelled')
assert(llmfe.status().checking == 2)
vim.cmd('LLMFE!')
assert(cancelled.cancellations == 1 and sibling.cancellations == 0 and llmfe.status().checking == 1)
assert(llmfe.report().stage == 'cancelled' and llmfe.report().status == 'unverified')
assert(llmfe.report().verification.status == 'skipped' and llmfe.report().preview_verification.status == 'passed')
cancelled.finish('failed')
assert(not llmfe.status().warning and llmfe.report().stage == 'cancelled')
assert(line(cancelled.buf) == 'new' and #compacted == 0)
print('ok - cancel after acceptance · keep edit · ignore late failure')

local reverted = accept(root, 'reverted')
assert(sibling.id ~= reverted.id and llmfe.status().checking == 2)
vim.cmd('silent LLMFERollback')
assert(reverted.cancellations == 1 and sibling.cancellations == 0 and llmfe.status().checking == 1)
assert(line(reverted.buf) == 'old' and line(sibling.buf) == 'new')
reverted.finish('passed')
assert(llmfe.report().stage == 'rolled_back' and #compacted == 0)
sibling.finish('passed')
wait(function() return #compacted == 1 and not llmfe.status().compacting end)
assert(compacted[1] == sibling.path and llmfe.status().checking == 0)
assert(llmfe.report().id == reverted.id and llmfe.report().stage == 'rolled_back')
print('ok - rollback cancels one group · sibling finishes and compacts independently')

local external = accept(other, 'external')
local first = accept(root, 'one')
local second = accept(root, 'two')
assert(llmfe.status().checking == 3 and vim.uv.fs_stat(record(root)))
vim.cmd('LLMFEForget')
assert(first.cancellations == 1 and second.cancellations == 1 and external.cancellations == 0)
assert(llmfe.status().checking == 1 and not llmfe.rollback())
first.finish('passed')
second.finish('failed')
assert(not next(llmfe.report()) and not next(llmfe.context()) and not llmfe.status().warning)
assert(not vim.uv.fs_stat(record(root)) and vim.uv.fs_stat(record(other)))
assert(#compacted == 1 and line(first.buf) == 'new' and line(second.buf) == 'new')
vim.cmd('hide buffer ' .. external.buf)
external.finish('passed')
assert(llmfe.status().checking == 0 and llmfe.report().id == external.id)
assert(llmfe.report().stage == 'finished' and llmfe.report().verification.status == 'passed')
print('ok - forget cancels every local check · no record resurrection · other project preserved')

local failed = accept(other, 'failed')
failed.finish('failed')
assert(llmfe.status().warning == 'failed' and llmfe.status().checking == 0)
vim.cmd('LLMFEForget')
assert(not llmfe.status().warning and not next(llmfe.report()) and not vim.uv.fs_stat(record(other)))
for _, job in ipairs(jobs) do
  assert(vim.fn.readfile(job.root .. '/' .. job.path)[1] == 'old')
end
verifier.run = run
vim.fn.delete(dir, 'rf')
print('ok - forget clears final failure indicator · disk untouched')
