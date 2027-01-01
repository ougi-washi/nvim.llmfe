local T = dofile('tests/fixtures/native_editor.lua')
local api, fn, llmfe = T.api, T.fn, T.llmfe
local buf = T.open('counter.lua', { 'return 0' })
T.setup({ memory = { persist = true } })
llmfe.edit('change the number')
local call = T.take()
assert(not call.request.session_id)
local editors, reviewers = {}, {}
for i = 1, 5 do
  editors[call.adapter] = true
  call:write('counter.lua', { 'return ' .. i })
  call:finish('my answer')
  local review = T.take(true)
  assert(not reviewers[review.adapter] and not editors[review.adapter])
  reviewers[review.adapter] = true
  assert(fn.getline(1) == 'return ' .. i and vim.bo.modified)
  assert(not review.request.session_id and not review.prompt:find('my answer', 1, true))
  assert(not review.prompt:find('previous defect', 1, true))
  if i < 5 then
    review:finish(
      'WHY counter.lua:1 | previous defect → attempt '
        .. i
        .. ' | counter.lua:1\n'
        .. 'FIX counter.lua:1 | previous defect '
        .. i
    )
    call = T.take()
    assert(editors[call.adapter] and call.request.session_id == 'edit')
    assert(call.prompt:find('previous defect ' .. i, 1, true))
  else
    review:finish('WHY counter.lua:1 | zero → five | counter.lua:1\nPASS')
  end
end
T.idle()
assert(llmfe.report().reviews.independent == 'reviewed' and llmfe.report().metrics.corrections == 4)
assert(llmfe.report().validation.syntax == 'passed', vim.inspect(llmfe.report()))
assert(llmfe.status().variants == 5 and llmfe.status().phase == 'review', vim.inspect(llmfe.status()))
T.feed('<Tab>')
local function visual() return vim.inspect(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) end
assert(visual():find('attempt 1', 1, true) and not visual():find('zero → five', 1, true), visual())
assert(fn.getline(1) == 'return 5')
T.feed('<M-Right>')
local output = T.contents()
assert(output:find('- return 0\n+ return 1', 1, true), output)
assert(output:find('↳ counter.lua:1  return 1', 1, true), output)
T.feed('<Esc>')
assert(fn.getline(1) == 'return 5' and llmfe.status().variant == 1)
T.feed('<CR>')
assert(T.contents() == 'return 1')
vim.cmd('LLMFEChanges')
T.feed('<CR>')
assert(llmfe.status().decision == 'accepted')
T.feed(',amake this six<CR>')
call = T.take()
assert(call.prompt:find('make this six', 1, true) and call.request.session_id == 'edit')
assert(fn.readfile(call.path .. '/counter.lua')[1] == 'return 1')
call:write('counter.lua', { 'return 6' })
call:finish()
T.take(true):finish('WHY counter.lua:1 | one → six | missing.txt:9\nPASS')
T.idle()
assert(T.contents() == 'return 6' and llmfe.status().variants == 6, vim.inspect(llmfe.status()))
assert(visual():find('one → six', 1, true) and not visual():find('missing.txt', 1, true))
T.feed('<BS>')
assert(T.contents() == 'return 0' and not vim.bo.modified)
print('ok - separate reviewers, four corrections, version-specific hints and focused refinement')

-- An unchanged revision is a genuine cycle. Keep the usable change.
llmfe.edit('new work')
call = T.take()
assert(call.request.session_id == 'edit')
call:write('counter.lua', { 'return 7' })
call:finish()
T.take(true):finish('FIX counter.lua:1 | regression')
T.take():finish('no progress')
T.idle()
assert(llmfe.status().error == 'cycle' and T.contents() == 'return 7', vim.inspect(llmfe.status()))
T.feed('<BS>')
assert(T.contents() == 'return 0')
llmfe.edit('incomplete')
call = T.take()
call:write('counter.lua', { 'return 9' })
call:finish()
T.take(true):finish('incorrect metadata')
T.idle()
assert(llmfe.report().reviews.independent == 'incomplete' and llmfe.status().error == 'review')
assert(T.contents() == 'return 9' and not visual():find('✓ verified', 1, true))
T.feed('<BS>')
llmfe.edit('read only')
T.take():finish('answered')
T.take(true):finish('PASS')
T.idle()
assert(llmfe.status().phase == 'idle' and llmfe.report().reviews.independent == 'reviewed')
print('ok - cycle, incomplete reviewer output and read-only tasks')

T.setup({
  memory = { persist = true },
  semantic = function(files, phase)
    if files[1].text == 'return 11' and phase ~= 'baseline' then
      return { { path = 'counter.lua', line = 1, message = 'invalid number' } }
    end
    return {}
  end,
})
llmfe.edit('check it')
call = T.take()
assert(call.request.session_id == 'edit')
call:write('counter.lua', { 'return (' })
call:finish()
T.take(true):finish('PASS')
call = T.take()
assert(call.prompt:find('syntax', 1, true), call.prompt)
call:write('counter.lua', { 'return 11' })
call:finish()
T.take(true):finish('PASS')
call = T.take()
assert(call.prompt:find('invalid number', 1, true))
call:write('counter.lua', { 'return 12' })
call:finish()
T.take(true):finish('PASS')
T.idle()
assert(llmfe.report().validation.semantic == 'passed' and T.contents() == 'return 12')
assert(llmfe.rollback() and T.contents() == 'return 0')
T.clean()
