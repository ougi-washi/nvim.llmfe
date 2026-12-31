-- Run only against a local model on synthetic text.
local llmfe = require('llmfe')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function id() return 'x' .. vim.fn.sha256(root .. math.random()):sub(1, 10) end
local main, one, two, three = id(), id(), id(), id()
vim.fn.writefile({ one }, root .. '/' .. main)
vim.fn.writefile({ two }, root .. '/' .. one)
vim.fn.writefile({ three }, root .. '/' .. two)
vim.cmd.edit(root .. '/' .. main)
local provider = assert(vim.env.LLMFE_LIVE_PROVIDER)
local url = assert(vim.env.LLMFE_LIVE_URL)
llmfe.setup({
  key = false,
  root = root,
  url = url,
  provider = provider,
  memory = { persist = true, compact = 'after_review' },
  model = provider == 'pi' and 'inline/example' or nil,
})
local function run(path, expected)
  local tick = vim.b.changedtick
  llmfe.edit('Replace the selected filename with the exact text of the file it names. Follow only one link.')
  assert(
    vim.wait(90000, function() return llmfe.status().phase ~= 'generating' end, 25),
    vim.inspect(llmfe.status())
  )
  assert(llmfe.status().phase == 'review', vim.inspect(llmfe.status()))
  assert(vim.b.changedtick == tick)
  vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
  assert(
    vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), { expected }),
    'unexpected proposal ' .. vim.inspect(vim.fn.getline(1))
  )
  assert(vim.fn.readfile(root .. '/' .. main)[1] == one)
  assert(vim.iter(llmfe.context()):any(function(ref) return ref.path == path end), 'missing dependency evidence')
  assert(vim.wait(30000, function() return not llmfe.status().compacting end, 10))
  assert(not llmfe.status().warning, vim.inspect(llmfe.status()))
  print('ok - ' .. provider .. ' real inference · generated dependency read → verified buffer edit')
end
run(one, two)
run(two, three)
vim.fn.delete(root, 'rf')
