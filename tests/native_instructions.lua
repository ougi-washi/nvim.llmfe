local T = dofile('tests/fixtures/native_editor.lua')
local llmfe = T.llmfe
local rules = "<rules>\nDon't add comments.\n  Run tests only in /tmp/.\n</rules>"
local conventions = { 'Check every allocation.', 'Measure latency.' }

local function once(prompt, text)
  local start, stop = prompt:find(text, 1, true)
  assert(start and not prompt:find(text, stop + 1, true), prompt)
end

for _, provider in ipairs({ 'codex', 'opencode' }) do
  local file = provider .. '.txt'
  T.open(file, { 'zero' })
  local instructions = provider == 'codex' and rules or vim.split(rules, '\n')
  local selection = { provider = provider, model = 'test/example' }
  local config = {
    memory = { persist = true, instructions = instructions, conventions = conventions },
  }
  T.setup(config, selection)
  local function take(reviewer)
    local call = T.take(reviewer)
    assert(call.provider == provider)
    once(call.prompt, rules)
    once(call.prompt, '<rules>')
    once(call.prompt, table.concat(conventions, '\n'))
    return call
  end

  llmfe.edit('count up')
  local first = take()
  assert(not first.request.session_id)
  first:write(file, { 'one' })
  first:finish()
  take(true):finish('FIX ' .. file .. ':1 | should be two')
  local correction = take()
  assert(correction.request.session_id == 'edit')
  correction:write(file, { 'two' })
  correction:finish()
  take(true):finish('PASS')
  T.idle()
  assert(llmfe.report().metrics.prompt_bytes == #first.prompt)
  T.feed(',amake it three<CR>')
  local refine = take()
  once(refine.prompt, 'make it three')
  refine:write(file, { 'three' })
  refine:finish()
  take(true):finish('PASS')
  T.idle()
  T.feed('<BS>')
  vim.cmd('Llfme history')
  assert(T.contents():find('make it three', 1, true) and not T.contents():find('<rules>', 1, true))
  T.feed('<Esc>')
  local recalled = require('llmfe.prompt_history').open(T.root, { config = config })
  assert(recalled[#recalled] == 'make it three' and not table.concat(recalled):find('<rules>', 1, true))

  T.setup(config, selection)
  llmfe.edit('resume')
  assert(take().request.session_id == 'edit')
  T.open('parallel-' .. file, { 'other' })
  llmfe.edit('parallel')
  assert(not take().request.session_id)
  vim.cmd('Llfme! all')

  T.setup({ memory = { persist = true, conventions = conventions } }, selection)
  llmfe.edit('different rules')
  local changed = T.take()
  assert(not changed.request.session_id and not changed.prompt:find('<rules>', 1, true))
  once(changed.prompt, table.concat(conventions, '\n'))
  vim.cmd('Llfme! all')

  config.memory.persist = false
  T.setup(config, selection)
  llmfe.edit('no persistence')
  assert(not take().request.session_id)
  vim.cmd('Llfme! all')
  T.setup(nil, selection)
  llmfe.edit('no rules')
  assert(vim.startswith(T.take().prompt, 'no rules\nFocus '))
  vim.cmd('Llfme! all')
  print('ok - ' .. provider .. ' instructions on every native turn and session isolation')
end
T.clean()
