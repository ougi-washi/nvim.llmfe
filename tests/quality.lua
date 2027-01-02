-- Force the provider through every stage without giving it editor access.
local api, llmfe = vim.api, require('llmfe')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local id = function(i) return 's' .. vim.fn.sha256(root .. i):sub(1, 12) end
local file, source, faulty, correct, bias = id(1), id(2), id(3), id(4), id(5)
vim.fn.writefile({ 'left', source, 'right' }, root .. '/' .. file)
vim.cmd.edit(root .. '/' .. file)
local phase, attempts, forked, stopped, held, cancelled
local function wait(expected)
  assert(vim.wait(3000, function() return llmfe.status().phase == expected end, 2),
    vim.inspect({ llmfe.status(), attempts, llmfe.report() }))
end
local function finding(text)
  return {
    path = file, line = 2, last = 2, severity = 'error', cause = 'wrong value in review ' .. forked,
    consequence = 'reader sees the wrong value', evidence = text, correction = 'use requested value',
  }
end
local function adapter(reader)
  local a = {}
  function a.capabilities() return { history = true, review = true, structured = true } end
  function a.cancel() cancelled = true end
  function a.fork()
    assert(not reader)
    forked = forked + 1
    return adapter(forked)
  end
  function a.resume(sid)
    if reader then assert(sid == nil) end
  end
  function a.stop() if reader then stopped = stopped + 1 end end
  function a.request(req, done)
    table.insert(attempts, req.stage)
    local p = vim.json.decode(req.prompt)
    assert(p.stage == req.stage and p.instruction == 'change the selected value')
    if reader then
      assert(req.stage == 'independent_review' and not req.prompt:find(bias, 1, true))
      assert(not p.previous and not p.diagnostics and #p.decisions == 0)
    end
    if p.stage == 'generate' or p.stage == 'correct' then
      assert(not reader)
      if p.stage == 'correct' then
        assert(p.diagnostics.proposal.edits[1].after == faulty and p.diagnostics.issues[1].evidence == faulty)
      end
      local after = p.stage == 'correct' and phase ~= 'cycle' and correct or faulty
      return done(nil, {
        edits = { { target = 'file_1', before = source, after = after } },
        assumptions = { bias }, risk = 'high',
        verification = { { requirement = 'change', condition = 'observed through reader', kind = 'behavior',
          target = 'file_1', example = source, expected = correct } },
      }, 'main')
    end
    assert(p.files[1].scoped and p.files[1].before == source and p.files[1].line == 2)
    local after = p.files[1].after
    if p.stage == 'self_review' then
      assert(not reader)
      return done(nil, { edits = {}, findings = {} }, 'main')
    end
    assert(reader)
    if phase == 'cancel' then held = done return end
    if phase == 'invent' then return done(nil, { findings = { finding('invented') }, edits = {} }) end
    done(nil, { edits = {}, findings = after == faulty and { finding(faulty) } or {} }, 'review-' .. reader)
  end
  return a
end
local function start(case)
  phase, attempts, forked, stopped, cancelled, held = case, {}, 0, 0, false, nil
  dofile('tests/fixtures/adapter.lua')(adapter())
  llmfe.setup({ root = root, discovery = false, memory = { persist = false } })
  vim.cmd('2Llfme change the selected value')
end
local tick = vim.b.changedtick
start('correct')
wait('review')
assert(forked == 2 and stopped == 2 and vim.b.changedtick == tick)
assert(table.concat(attempts, ' ') == 'generate self_review independent_review correct self_review independent_review')
local report = llmfe.report()
assert(report.reviews.self == 'reviewed' and report.reviews.independent == 'reviewed')
assert(report.metrics.corrections == 1 and report.metrics.rounds == 6 and report.status == 'unverified')
assert(report.capabilities.parallel and report.capabilities.structured == 'schema')
api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
wait('idle')
assert(vim.fn.getline(2) == correct and vim.fn.readfile(root .. '/' .. file)[2] == source)
assert(llmfe.rollback() and vim.fn.getline(2) == source)
assert(not llmfe.rollback() and llmfe.report().stage == 'rolled_back')
start('cycle')
wait('error')
assert(llmfe.status().error == 'cycle' and #attempts == 6 and vim.fn.getline(2) == source)
start('invent')
wait('error')
assert(llmfe.status().error == 'evidence' and vim.fn.getline(2) == source)
start('cancel')
assert(vim.wait(2000, function() return held end, 2))
vim.cmd('Llfme! all')
assert(cancelled and stopped == 1)
held(nil, { edits = {} })
vim.wait(20)
wait('idle')
assert(vim.fn.getline(2) == source)
vim.fn.delete(root, 'rf')
print('ok - fresh-context isolation · verified findings · correction loop · repeated result · scoped cancel')
