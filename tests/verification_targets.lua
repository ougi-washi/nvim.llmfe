-- Exercise the entire grant → generation → review path. The model can suggest
-- a test in another file without obtaining edit access to that file.
local api, fn, llmfe = vim.api, vim.fn, require('llmfe')
local root = fn.tempname()
local main, shared, spec = 'entry.txt', 'lib/shared.txt', 'spec/example.txt'
fn.mkdir(root .. '/lib', 'p')
fn.mkdir(root .. '/spec', 'p')
fn.writefile({ 'entry', 'private second line' }, root .. '/' .. main)
fn.writefile({ 'first', 'old', 'last' }, root .. '/' .. shared)
fn.writefile({ 'example' }, root .. '/' .. spec)
vim.cmd.edit(root .. '/' .. main)
local origin = api.nvim_get_current_buf()
local pending, checks = {}, {}
local verifier = require('llmfe.verify')
local run = verifier.run
function verifier.run(config, project, files, done, refs, criteria)
  checks[#checks + 1] = vim.deepcopy(criteria)
  return run(config, project, files, done, refs, criteria)
end

local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait(check)
  assert(vim.wait(3000, function() return check() or llmfe.status().phase == 'error' end, 2) and check(),
    vim.inspect(llmfe.status()))
end
local function phase(p) wait(function() return llmfe.status().phase == p end) end
local function provider()
  return {
    capabilities = function() return { review = true } end,
    fork = provider,
    request = function(req, done)
      pending[#pending + 1] = { stage = req.stage, body = vim.json.decode(req.prompt), done = done }
    end,
  }
end
local function turn(stage)
  wait(function() return #pending > 0 end)
  local item = table.remove(pending, 1)
  assert(item.stage == stage, item.stage)
  return item
end
local function start(discovery, verification)
  assert(#pending == 0)
  vim.cmd('hide buffer ' .. origin)
  dofile('tests/fixtures/adapter.lua')(provider())
  llmfe.setup({ root = root, discovery = discovery, verification = verification,
    review = { independent = 'required' }, memory = { persist = false } })
  vim.cmd('1LLMFE change value')
  return turn('generate')
end
local function criterion(target, kind)
  return { target = target, kind = kind or 'behavior', requirement = 'update value',
    condition = 'example observes the new value', example = 'old', expected = 'new' }
end
local function grant(line, before)
  return { path = shared, line = line, last = line, evidence = before,
    dependency = 'shared value', correction = 'change the value' }
end
local function edit(target, before)
  return { target = target, before = before, after = 'new' }
end
local function preview(complete, self_checks, independent_checks)
  turn('self_review').done(nil, { edits = {}, verification = self_checks })
  turn('independent_review').done(nil, { edits = {}, verification = independent_checks })
  phase('review')
  local r = llmfe.report()
  assert(r.reviews.self == 'reviewed' and r.reviews.independent == 'reviewed')
  if complete then
    assert(r.status == 'complete' and #r.coverage.gaps == 0, vim.inspect(r))
  else
    assert(r.status == 'unverified' and #r.coverage.gaps > 0, vim.inspect(r))
  end
  assert(r.totals.verified == (complete and 1 or 0), vim.inspect(r.totals))
  return r.requirements
end
local function unmapped(row)
  assert(row.unmapped and row.target == '' and not row.path and #row.locations == 0 and #row.checks == 0,
    vim.inspect(row))
end

local req = start(true)
req.done(nil, { status = 'blocked', required_targets = { grant(2, 'old') },
  verification = { criterion(shared), criterion(spec, 'regression') } })
phase('review')
assert(llmfe.status().approval and #pending == 0 and fn.bufloaded(root .. '/' .. shared) == 0)
feed('<CR>')
req = turn('generate')
local approved = req.body.targets
assert(#approved == 2 and approved[2].path == shared and approved[2].text == 'old')
local id = approved[2].id
req.done(nil, vim.json.encode({
  status = 'complete', edits = { edit(id, 'old') },
  verification = { criterion(shared, 'invariant'), criterion(spec, 'regression') },
}))
local rows = preview()
assert(#rows == 2 and rows[1].target == id and rows[1].path == shared)
assert(#rows[1].locations == 1 and rows[1].locations[1].line == 2)
assert(rows[2].kind == 'regression')
unmapped(rows[2])
assert(checks[1][1].target == id and checks[1][2].target == '')
assert(fn.bufloaded(root .. '/' .. spec) == 0 and fn.getline(2) == 'old')
feed('<CR>')
phase('idle')
assert(vim.deep_equal(fn.getline(1, '$'), { 'first', 'new', 'last' }))
assert(api.nvim_buf_get_lines(origin, 0, 1, true)[1] == 'entry')
assert(fn.readfile(root .. '/' .. shared)[2] == 'old' and fn.readfile(root .. '/' .. spec)[1] == 'example')
assert(llmfe.rollback())
print('ok - test paths preserve a separately approved edit and grant no file access')

-- A filename cannot uniquely identify two independently approved ranges.
req = start(true)
req.done(nil, { required_targets = { grant(1, 'first'), grant(3, 'last') } })
phase('review')
feed('<CR><CR>')
req = turn('generate')
assert(#req.body.targets == 3)
req.done(nil, {
  edits = { edit('file_2', 'first'), edit('file_3', 'last') },
  verification = { criterion(shared), criterion('file_3') },
})
rows = preview()
unmapped(rows[1])
assert(rows[2].target == 'file_3')
assert(#rows[2].locations == 1 and rows[2].locations[1].line == 3)
feed('<BS><BS>')
phase('idle')
print('ok - ambiguous filenames never select one of several approved ranges')

-- A reviewer can be the first to suggest a criterion. Discovery disabled
-- still restricts the reviewer to the original selection.
req = start(false)
req.done(nil, { edits = { edit('file_1', 'entry') } })
local reviewer = turn('self_review')
assert(#reviewer.body.files == 1 and reviewer.body.files[1].before == 'entry')
reviewer.done(nil, { edits = {}, verification = { criterion(main), criterion('file_999') } })
turn('independent_review').done(nil, { edits = {} })
phase('review')
local report = llmfe.report()
assert(report.requirements[1].target == 'file_1')
unmapped(report.requirements[2])
assert(#report.coverage.gaps > 0 and report.status == 'unverified')
feed('<BS>')
phase('idle')
print('ok - late reviewer criteria stay inside a discovery-disabled selection')

-- Invalid test suggestions never gain command authority or displace a valid
-- neighboring suggestion. Even a successful authorized check leaves a gap.
local marker = root .. '/unapproved'
local fake = { status = 'passed', command = { 'touch', marker } }
req = start(false)
req.done(nil, { edits = { edit('file_1', 'entry') }, verification = { fake, criterion('file_1') } })
rows = preview()
assert(#rows == 1 and rows[1].target == 'file_1' and #rows[1].checks == 0)
local criteria = checks[#checks]
assert(#criteria == 1 and criteria[1].target == 'file_1' and not criteria[1].command)
assert(llmfe.report().verification.status ~= 'passed' and not vim.uv.fs_stat(marker))
feed('<BS>')
phase('idle')
function verifier.run(_, _, files, done)
  local coverage = files[1].applied and {} or { 1 }
  vim.schedule(function()
    done({ status = 'passed', checks = { { name = 'authorized', status = 'passed', coverage = coverage } } })
  end)
  return function() end
end
req = start(false)
req.done(nil, { edits = { edit('file_1', 'entry') }, verification = { criterion(spec) } })
unmapped(preview()[1])
assert(llmfe.report().verification.status == 'passed')
feed('<BS>')
phase('idle')
-- An explicitly project-wide test may legitimately cover the whole edit.
req = start(false)
req.done(nil, { edits = { edit('file_1', 'entry') }, verification = { criterion('') } })
rows = preview(true)
assert(not rows[1].unmapped and #rows[1].locations == 1 and rows[1].checks[1] == 'authorized')
feed('<BS>')
phase('idle')
print('ok - malformed criteria cannot claim execution or hide incomplete coverage')

-- A passing check for the generator's condition cannot resolve a gap
-- newly reported by either reviewer.
for _, review in ipairs({ { self = { criterion(spec) } }, { independent = { fake } } }) do
  req = start(false)
  req.done(nil, { edits = { edit('file_1', 'entry') }, verification = { criterion('file_1') } })
  rows = preview(false, review.self, review.independent)
  assert(rows[1].target == 'file_1' and rows[1].checks[1] == 'authorized')
  feed('<BS>')
  phase('idle')
end
print('ok - reviewer gaps prevent a fully verified claim despite a passing generator check')

-- Only the replacement candidate is under review after a correction.
for _, suggestion in ipairs({ criterion(spec), fake }) do
  req = start(false)
  req.done(nil, { edits = { { target = 'file_1', before = 'entry', after = 'wrong' } },
    verification = { suggestion } })
  turn('self_review').done(nil, { edits = {}, findings = { {
    path = main, line = 1, last = 1, evidence = 'wrong', severity = 'error',
    cause = 'wrong value', consequence = 'example fails', correction = 'use new',
  } } })
  turn('correct').done(nil, { edits = { edit('file_1', 'entry') }, verification = { criterion('file_1') } })
  rows = preview(true)
  assert(llmfe.report().metrics.corrections == 1 and rows[1].checks[1] == 'authorized')
  feed('<BS>')
  phase('idle')
end
print('ok - superseded criteria cannot leave gaps on a verified correction')

-- The same authorized command succeeds twice, but its final result has
-- no evidence for the behavior exercised during preview.
req = start(false, { checks = { { name = 'authorized', command = { 'true' } } } })
req.done(nil, { edits = { edit('file_1', 'entry') }, verification = { criterion('file_1') } })
assert(preview(true)[1].checks[1] == 'authorized')
feed('<CR>')
phase('idle')
wait(function() return llmfe.report().stage == 'finished' end)
report = llmfe.report()
assert(fn.getline(1) == 'new' and report.verification.status == 'passed')
assert(report.status == 'unverified' and #report.requirements[1].checks == 0)
assert(vim.tbl_contains(report.coverage.gaps, 'unmapped behavior'))
assert(llmfe.rollback())
verifier.run = run
print('ok - accepted text cannot inherit missing coverage from its preview')

-- The edit contract stays strict for paths and unapproved IDs, even when
-- another edit in the same response is valid.
for _, target in ipairs({ main, spec, 'file_999' }) do
  req = start(false)
  req.done(nil, { edits = { edit('file_1', 'entry'), edit(target, 'example') },
    verification = { criterion(target) } })
  phase('error')
  assert(llmfe.status().error == 'scope' and llmfe.status().total == 0)
  assert(fn.getline(1) == 'entry' and not vim.bo.modified and fn.bufloaded(root .. '/' .. spec) == 0)
end
vim.cmd('LLMFE! all')
fn.delete(root, 'rf')
print('ok - model test references never authorize an edit')
