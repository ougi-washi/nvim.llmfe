local prompt = require('llmfe.prompt')
local function id(i) return 'z' .. vim.fn.sha256('test-' .. i):sub(1, 12) end
local target = { id = 'file_1', relative = id(1), text = id(2), kind = 'file' }
local required = { path = id(3), line = 1, text = id(4), relation = 'requested' }
local rules = { path = id(5), line = 1, text = id(6), relation = 'instructions' }
local optional = { path = id(7), line = 1, text = string.rep(id(8), 100), relation = 'identifier' }
local function make(parts, limit)
  return prompt.build(1, { instruction = 'change', targets = { target } }, parts, {}, nil,
    {}, { results = {} }, { stage = 'generate', input_bytes = limit })
end
local minimal, _, necessary = make({ required, rules })
local bounded, err, usage = make({ required, rules, optional }, necessary.bytes)
assert(bounded and not err and bounded.prompt == minimal.prompt)
assert(usage.omitted == 1 and usage.bytes == necessary.bytes)
assert(not make({ required, rules }, necessary.bytes - 1))
assert(not make({}, 1))
assert(vim.json.decode(bounded.prompt).targets[1].text == target.text)
print('ok - exact input limit · preserve explicit evidence, project instructions and targets')

local llmfe, root = require('llmfe'), vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.fn.writefile({ target.text }, root .. '/' .. target.relative)
vim.cmd.edit(root .. '/' .. target.relative)
local calls = 0
llmfe.setup({
  root = root, memory = { persist = false },
  provider = {
    capabilities = function() return { input_bytes = 1 } end,
    request = function() calls = calls + 1 end,
  },
})
llmfe.edit('replace')
assert(vim.wait(2000, function() return llmfe.status().phase == 'error' end, 2))
assert(calls == 0 and llmfe.status().error == 'capacity' and not vim.bo.modified)
assert(llmfe.report().metrics.prompt_bytes == 0)
vim.cmd('LLMFEForget')
vim.fn.delete(root, 'rf')
print('ok - negotiated capacity stops a truncated prompt before adapter dispatch')
