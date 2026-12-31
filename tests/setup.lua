local api = vim.api
vim.g.mapleader = ','
vim.cmd('runtime plugin/ai_fe.lua')
local ai = require('ai_fe')
local function mapped(key, mode) return vim.fn.maparg(key, mode or 'n', false, true).callback end
assert(vim.fn.exists(':AI') == 2 and vim.fn.exists(':AIForget') == 2)
assert(mapped(',a') and mapped(',a', 'x'))
local shadow = function() end
vim.keymap.set('n', ',a', shadow, { buf = 0 })
ai.setup({ key = false })
assert(mapped(',a') == shadow)
vim.keymap.del('n', ',a', { buf = 0 })
assert(not mapped(',a') and not mapped(',a', 'x'), 'global mapping leaked')
vim.keymap.set('n', ',a', shadow)
ai.setup({})
assert(mapped(',a') == shadow)
vim.keymap.del('n', ',a')
for _, option in ipairs({
  { timeout = 0 },
  { context_bytes = -1 },
  { max_bytes = false },
  { max_files = 1.5 },
  { memory = { compact = 'each' } },
  { model = 42 },
  { fast = 'yes' },
  { command = 'unsafe' },
}) do
  assert(not pcall(ai.setup, option), vim.inspect(option))
end
local system, prompts, sessions = nil, {}, 0
local adapter = {
  start = function() sessions = sessions + 1 end,
  request = function(req, cb)
    system = system or req.system
    assert(req.system == system)
    prompts[#prompts + 1] = req.prompt
    cb(nil, { edits = {} })
  end,
}
ai.setup({
  key = ',g',
  provider = adapter,
  context_bytes = 0,
  memory = {
    persist = false,
    instructions = 'Keep public names',
    conventions = { 'Use snake_case', 'No tabs' },
  },
})
assert(not mapped(',a') and mapped(',g') and mapped(',g', 'x'))
assert(sessions == 0)
api.nvim_buf_set_lines(0, 0, -1, false, { 'local x = 1' })
for _, instr in ipairs({ 'simplify', 'optimize' }) do
  ai.edit(instr)
  assert(vim.wait(1000, function() return ai.status().phase == 'idle' end, 5), vim.inspect(ai.status()))
end
assert(sessions == 1 and #prompts == 2 and prompts[1] ~= prompts[2])
assert(
  system:find('Keep public names', 1, true)
    and system:find('Use snake_case', 1, true)
    and system:find('No tabs', 1, true)
)
print('ok - plugin startup, remap, validation, stable instructions + conventions')
