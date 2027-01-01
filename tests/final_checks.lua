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
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function result(status)
  return {
    status = status, required_failed = status == 'failed',
    checks = { { name = 'check', status = status, coverage = { 1 } } },
  }
end
local jobs, compacted = {}, {}
local last_compaction
local verifier = require('llmfe.verify')
local run = verifier.run
function verifier.run(_, project, files, done)
  local file = assert(files[1])
  if not file.applied then
    vim.schedule(function() done(result('passed')) end)
    return function() end
  end
  local job = { root = project.root, path = file.path, after = file.after, cancellations = 0 }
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
      local value = req.instruction == 'refine' and 'revised' or 'new'
      done(nil, {
        edits = { { target = t.id, before = t.text, after = t.text:gsub('old', value) } },
        verification = { {
          target = t.id, kind = 'behavior', requirement = 'replace', condition = 'value updated',
          example = 'old', expected = value,
        } },
      })
    end,
    compact = function(data, done)
      last_compaction = vim.json.decode(data)
      compacted[#compacted + 1] = last_compaction[1].path
      done()
    end,
  },
})

local function preview(folder, name, lines)
  local path = folder .. '/' .. name
  assert(vim.fn.writefile(lines or { 'old' }, path) == 0)
  vim.cmd('hide edit ' .. vim.fn.fnameescape(path))
  llmfe.edit('replace')
  wait(function() return llmfe.status().phase == 'review' end)
  return api.nvim_get_current_buf()
end

local function accept(folder, name)
  local buf = preview(folder, name)
  local count, id = #jobs, llmfe.report().id
  feed('<CR>')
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
print('ok - forget clears final failure indicator')

local function reopen(name, decision)
  vim.cmd('LLMFEChanges')
  assert(vim.fn.getline('.'):find(name .. ':1', 1, true))
  feed('<CR>')
  assert(llmfe.status().phase == 'review' and llmfe.status().decision == decision)
end

-- The first hunk's refinement owns the final check under its own request ID.
local held = accept(root, 'held')
local refined = preview(root, 'refined')
local original_id = llmfe.report().id
llmfe.edit('refine')
wait(function() return llmfe.status().phase == 'review' and llmfe.status().variant == 2 end)
local refined_id = llmfe.report().id
assert(original_id ~= refined_id)
feed('<CR>')
local pending = jobs[#jobs]
assert(pending.after == 'revised' and llmfe.report().id == refined_id and llmfe.status().checking == 2)
assert(llmfe.report().totals.revised == 1)
reopen('refined', 'accepted')
feed('<BS>')
assert(line(refined) == 'old' and pending.cancellations == 1)
assert(held.cancellations == 0 and llmfe.status().checking == 1)
local undone, count = llmfe.report(), #compacted
assert(undone.totals.accepted == 1 and undone.totals.rejected == 1 and undone.totals.revised == 1)
pending.finish('failed')
assert(vim.deep_equal(llmfe.report(), undone) and not llmfe.status().warning and #compacted == count)
held.finish('passed')
wait(function() return #compacted == count + 1 and not llmfe.status().compacting end)
assert(compacted[#compacted] == held.path and llmfe.status().checking == 0)
vim.cmd('LLMFEForget')
print('ok - changing a refinement cancels its final check and ignores late results · sibling unaffected')

-- Passing evidence describes the entire checked version. Reversing one
-- decision invalidates that evidence even on the untouched accepted hunk.
local function evidence(records, passed)
  assert(#records == 2, vim.inspect(records))
  for _, choice in ipairs(records) do
    assert(vim.deep_equal(choice.context.verified, passed and { 'check' } or {}), vim.inspect(choice))
  end
end
local function saved_decisions() return vim.json.decode(vim.fn.readfile(record(root))[1]).decisions end
local function check_pair(after, accepted, status)
  local job = jobs[#jobs]
  assert(job.path == 'pair' and job.after == after and llmfe.status().checking == 1)
  local count = #compacted
  evidence(saved_decisions(), false)
  job.finish(status)
  wait(function() return #compacted == count + 1 and not llmfe.status().compacting end)
  local report = llmfe.report()
  assert(report.verification.status == status)
  assert(report.decisions.accepted == accepted and report.decisions.rejected == 2 - accepted)
  assert(report.totals.accepted == accepted and report.totals.rejected == 2 - accepted)
  evidence(saved_decisions(), status == 'passed')
  evidence(last_compaction, status == 'passed')
  return report
end
preview(root, 'pair', { 'old', 'keep', 'old' })
feed('<CR><CR>')
local whole = 'new\nkeep\nnew'
check_pair(whole, 2, 'passed')
reopen('pair', 'accepted')
feed('<BS>')
local partial = check_pair('old\nkeep\nnew', 1, 'failed')
assert(partial.partial and partial.error == 'failed' and #partial.requirements[1].checks == 0)
reopen('pair', 'rejected')
feed('<CR>')
local restored = check_pair(whole, 2, 'passed')
assert(not restored.partial and not restored.error and not llmfe.status().warning)
assert(vim.deep_equal(restored.requirements[1].checks, { 'check' }))
print('ok - recheck current choices · replace verification evidence, partial status and decision totals')

for _, job in ipairs(jobs) do
  assert(vim.fn.readfile(job.root .. '/' .. job.path)[1] == 'old')
end
verifier.run = run
vim.fn.delete(dir, 'rf')
print('ok - disk untouched')
