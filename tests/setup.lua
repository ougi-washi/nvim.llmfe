local api = vim.api
vim.g.mapleader = ','
local before = api.nvim_get_commands({})
vim.cmd('runtime plugin/llmfe.lua')
local llmfe = require('llmfe')
local function mapped(key, mode) return vim.fn.maparg(key, mode or 'n', false, true).callback end
assert(vim.fn.exists(':Llmfe') == 2 and vim.g.loaded_llmfe)
for command in pairs(api.nvim_get_commands({})) do
  assert(before[command] or command == 'Llmfe', command)
end
assert(mapped(',a') and mapped(',a', 'x'))
local shadow = function() end
vim.keymap.set('n', ',a', shadow, { buf = 0 })
llmfe.setup({ key = false })
assert(llmfe.status().key == ':llmfe')
assert(mapped(',a') == shadow)
vim.keymap.del('n', ',a', { buf = 0 })
assert(not mapped(',a') and not mapped(',a', 'x'), 'global mapping leaked')
vim.keymap.set('n', ',a', shadow)
llmfe.setup({})
assert(mapped(',a') == shadow)
vim.keymap.del('n', ',a')
for _, option in ipairs({
  { unknown = true },
  { discovery = 0 },
  { timeout = 120000 },
  { context_bytes = 0 },
  { max_bytes = 262144 },
  { max_files = 50 },
  { review = { max_rounds = 20 } },
  { review = { max_corrections = 2 } },
  { review = { unknown = true } },
  { memory = { unknown = true } },
  { verification = { checks = {}, unknown = true } },
  { verification = { checks = { { name = 'test', command = { 'test' }, unknown = true } } } },
  { memory = { compact = 'each' } },
  { model = 42 },
  { fast = 'yes' },
  { command = 'unsafe' },
}) do
  assert(not pcall(llmfe.setup, option), vim.inspect(option))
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
dofile('tests/fixtures/adapter.lua')(adapter)
llmfe.setup({
  key = ',g',
  discovery = false,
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
  llmfe.edit(instr)
  assert(vim.wait(1000, function() return llmfe.status().phase == 'idle' end, 5), vim.inspect(llmfe.status()))
end
assert(sessions == 1 and #prompts == 2 and prompts[1] ~= prompts[2])
assert(
  system:find('Keep public names', 1, true)
    and system:find('Use snake_case', 1, true)
    and system:find('No tabs', 1, true)
)
print('ok - plugin startup, remap, validation, stable instructions + conventions')
