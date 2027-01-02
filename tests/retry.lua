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
dofile('tests/fixtures/adapter.lua')(fake)
llmfe.setup({ discovery = false, memory = { persist = false } })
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

-- The cursor finishes at the bottom of a forward Visual selection. The
-- persistent failure marker is at the top. Either line can retry it.
local attempts = {}
api.nvim_buf_set_lines(0, 0, -1, true, { 'before', 'first', 'second', 'after' })
dofile('tests/fixtures/adapter.lua')({
  request = function(req, cb)
    attempts[#attempts + 1] = req
    cb('offline')
  end,
})
llmfe.setup({
  discovery = false,
  memory = { persist = false },
})
feed('gg0jVj,acorrect<CR>')
phase('error')
assert(vim.fn.line('.') == 3)
feed(',a<CR>')
assert(vim.wait(1000, function() return #attempts == 2 and llmfe.status().phase == 'error' end, 5))
feed('k,a<CR>')
assert(vim.wait(1000, function() return #attempts == 3 end, 5))
for _, attempt in ipairs(attempts) do
  local target = attempt.targets[1]
  assert(attempt.instruction == 'correct' and target.mode == 'lines' and target.text == 'first\nsecond')
end
print('ok - multiline retry from cursor and failure marker retains selection')
