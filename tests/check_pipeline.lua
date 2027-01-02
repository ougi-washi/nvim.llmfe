-- A provider's pass claim cannot bypass a mandatory local invariant.
local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
assert(vim.fn.mkdir(root, 'p') == 1)
local original = 'left old\nuntouched\nright old'
local broken = 'left new\nuntouched\nright bad'
local corrected = 'left new\nuntouched\nright new'
local partial = 'left new\nuntouched\nright old'
local path = root .. '/pair'
assert(vim.fn.writefile(vim.split(original, '\n', { plain = true }), path) == 0)
vim.cmd.edit(path)
local tick = vim.b.changedtick
local function text() return table.concat(api.nvim_buf_get_lines(0, 0, -1, true), '\n') end
local function key(name) api.nvim_feedkeys(vim.keycode(name), 'mx', false) end
local events, resumes, started, cases = {}, {}, 0, {}
local criterion = {
  requirement = 'update both endpoints', target = 'file_1', kind = 'state',
  condition = 'Both endpoint values agree', example = 'old', expected = 'new',
}
local function proposal(after)
  return {
    status = 'complete',
    risk = 'high',
    verification = { criterion },
    edits = { { target = 'file_1', before = original, after = after } },
  }
end
local function adapter(fresh)
  return {
    start = function() started = started + 1 end,
    capabilities = function() return { isolated = true, history = true, review = true } end,
    fork = function() return adapter(true) end,
    resume = function(id) table.insert(resumes, id or false) end,
    request = function(req, done)
      events[#events + 1] = {
        stage = req.stage, prompt = vim.json.decode(req.prompt), fresh = fresh, detached = req.detached,
      }
      if req.stage == 'generate' then return done(nil, proposal(broken), 'generator') end
      if req.stage == 'correct' then return done(nil, proposal(corrected), 'generator') end
      return done(nil, { edits = {} }, fresh and 'reviewer' or 'generator')
    end,
  }
end
local command = { 'python3', '-I', '-S', '-c', [[
import pathlib
lines = pathlib.Path('pair').read_text().splitlines()
if lines[0].split()[-1] != lines[-1].split()[-1]:
    print('pair:3:1: error: mismatched endpoints')
    raise SystemExit(1)
]] }
dofile('tests/fixtures/adapter.lua')(adapter(false))
llmfe.setup({
  root = root, discovery = false,
  memory = { persist = false, compact = false },
  verification = {
    checks = { {
      name = 'agreement', command = command,
      cases = function(files, criteria)
        cases[#cases + 1] = files[1].after
        return {}, criteria[1] and { 1 } or {}
      end,
    } },
  },
})
llmfe.edit('update both endpoints')
assert(vim.wait(5000, function()
  return llmfe.status().phase == 'review' or llmfe.status().phase == 'error'
end, 5), vim.inspect(llmfe.status()))
local report = llmfe.report()
assert(vim.b.changedtick == tick and text() == original)
if report.verification.status == 'unavailable' and report.verification.checks[1].reason == 'sandbox' then
  assert(arg[1] ~= 'required', 'expected Bubblewrap to work')
  assert(llmfe.status().phase == 'error' and report.status == 'blocked')
  assert(#events == 1 and report.verification.required_failed)
  print('ok - unavailable mandatory isolation blocks the preview')
else
  assert(llmfe.status().phase == 'review' and llmfe.status().total == 2, vim.inspect(report))
  assert(#events == 4 and #cases == 2 and cases[1] == broken and cases[2] == corrected)
  assert(events[1].stage == 'generate' and events[2].stage == 'correct')
  local diagnostics = events[2].prompt.diagnostics
  assert(diagnostics.reason == 'verification' and #diagnostics.issues == 1)
  local issue = diagnostics.issues[1]
  assert(issue.path == 'pair' and issue.line == 3 and issue.check == 'agreement')
  assert(issue.message:find('mismatched endpoints', 1, true))
  assert(events[2].prompt.files[1].after == broken)
  assert(events[3].stage == 'self_review' and not events[3].fresh)
  assert(events[4].stage == 'independent_review' and events[4].fresh and events[4].detached)
  assert(started == 2 and #resumes == 2 and not resumes[2], 'review inherited generator identity')
  for _, event in ipairs({ events[3], events[4] }) do
    assert(event.prompt.files[1].before == original and event.prompt.files[1].after == corrected)
    assert(not event.prompt.diagnostics)
  end
  assert(not events[4].prompt.previous and #events[4].prompt.decisions == 0)
  assert(report.metrics.corrections == 1 and report.metrics.regressions == 1)
  assert(report.verification.status == 'passed' and report.verification.cache_hits == 1)
  assert(report.reviews.self == 'reviewed' and report.reviews.independent == 'reviewed')
  assert(report.requirements[1].checks[1] == 'agreement')
  assert(report.status == 'complete' and #report.requirements[1].locations == 2)
  print('ok - failed invariant → correction → verified → self review → fresh review')
  key('<CR>')
  assert(text() == partial and llmfe.status().phase == 'review')
  key('<BS>')
  assert(vim.wait(5000, function()
    return llmfe.status().phase == 'idle' and llmfe.report().verification.status == 'failed'
  end, 5), vim.inspect(llmfe.report()))
  assert(#cases == 3 and cases[3] == partial and #events == 4)
  assert(text() == partial and llmfe.report().status ~= 'complete')
  assert(llmfe.rollback())
  assert(text() == original)
  print('ok - partial acceptance rechecked in isolation · rollback')
end
vim.cmd('Llfme! all')
assert(table.concat(vim.fn.readfile(path), '\n') == original)
vim.fn.delete(root, 'rf')
