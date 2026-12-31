local api, llmfe = vim.api, require('llmfe')
local source = 'call(only_this, untouched)'
api.nvim_buf_set_lines(0, 0, -1, false, { source })
vim.g.mapleader = ','
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function phase(name)
  assert(vim.wait(1200, function() return llmfe.status().phase == name end, 5), vim.inspect(llmfe.status()))
end
local calls = {}
local fake = {
  request = function(req, cb)
    calls[#calls + 1] = req
    if #calls % 2 == 1 then return cb(nil, 'incomplete') end
    local t = req.targets[1]
    cb(nil, { edits = { { target = t.id, before = t.text, after = 'renamed' } } })
  end,
}
llmfe.setup({ provider = fake, context_bytes = 0, memory = { persist = false } })
local before = vim.fn.undotree().seq_cur
feed('gg0f(lve,arename<CR>')
phase('error')
assert(calls[1].targets[1].text == 'only_this')
assert(before == vim.fn.undotree().seq_cur)
feed(',a<CR>')
phase('review')
assert(calls[2].instruction == 'rename' and calls[2].targets[1].text == 'only_this')
feed('<CR>')
assert(vim.fn.getline(1) == 'call(renamed, untouched)')
feed('u')
feed('gg0f(lve,arename<CR>')
phase('error')
api.nvim_buf_set_text(0, 0, 5, 0, 14, { 'different' })
feed(',a<CR>')
phase('idle')
assert(#calls == 3 and vim.fn.getline(1) == 'call(different, untouched)')
print('ok - visual retry without reselection, changed source invalidates retry')
