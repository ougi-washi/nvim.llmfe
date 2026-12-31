-- Run only against a local model on synthetic text.
local ai = require('ai_fe')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.fn.writefile({ 'local function answer()', '  return 41', 'end' }, root .. '/example.lua')
vim.cmd.edit(root .. '/example.lua')
vim.api.nvim_win_set_cursor(0, { 2, 0 })
local provider = assert(vim.env.AI_FE_LIVE_PROVIDER)
local url = assert(vim.env.AI_FE_LIVE_URL)
ai.setup({
  key = false,
  root = root,
  url = url,
  provider = provider,
  memory = { persist = true, compact = 'after_review' },
  model = provider == 'pi' and 'inline/example' or nil,
})
local function run(prompt, expected)
  local tick = vim.b.changedtick
  ai.edit(prompt)
  assert(
    vim.wait(90000, function() return ai.status().phase ~= 'generating' end, 25),
    vim.inspect(ai.status())
  )
  assert(ai.status().phase == 'review', vim.inspect(ai.status()))
  assert(vim.b.changedtick == tick)
  vim.api.nvim_feedkeys('y', 'mx', false)
  assert(vim.trim(vim.fn.getline(2)) == expected, 'unexpected proposal ' .. vim.inspect(vim.fn.getline(2)))
  assert(vim.fn.readfile(root .. '/example.lua')[2] == '  return 41')
  assert(vim.wait(30000, function() return not ai.status().compacting end, 10))
  assert(not ai.status().warning, vim.inspect(ai.status()))
  print('ok - ' .. provider .. ' real inference ' .. expected)
end
run('Replace the number 41 with 42. Keep indentation and return statement.', 'return 42')
run('Replace the number 42 with 43. Keep indentation and return statement.', 'return 43')
vim.fn.delete(root, 'rf')
