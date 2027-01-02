local llmfe, api = require('llmfe'), vim.api
local lines = { 'a', 'stay 1', 'b', 'stay 2', 'c', 'stay 3', 'd' }
api.nvim_buf_set_lines(0, 0, -1, true, lines)
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function dots()
  local ids = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(0, -1, 0, -1, { details = true })) do
    if (m[4].sign_text or ''):find('●', 1, true) then ids[m[2] + 1] = { m[4].ns_id, m[1] } end
  end
  return ids
end
local fake = {
  request = function(req, cb)
    cb(nil, {
      edits = {
        {
          target = 'file_1',
          before = req.targets[1].text,
          after = 'A\nmore\nlines\nstay 1\nB\nstay 2\nC\nstay 3\nD',
        },
      },
    })
  end,
}
dofile('tests/fixtures/adapter.lua')(fake)
llmfe.setup({ key = ',a', discovery = false, memory = { persist = false } })
vim.cmd('Llmfe uppercase in this file')
assert(vim.wait(1000, function() return llmfe.status().phase == 'review' end, 5))
local original = dots()
assert(original[3] and original[5] and original[7])
feed('<CR>')
local moved = dots()
assert(vim.deep_equal(moved, { [7] = original[5], [9] = original[7] }), vim.inspect({ original, moved }))
feed('<Esc>')
assert(not next(dots()))
feed(',a')
assert(dots()[7] and dots()[9])
feed('<BS>')
assert(not dots()[7] and dots()[9])
feed('<CR><BS>')
assert(not next(dots()))
assert(llmfe.status().phase == 'idle')
print('ok - pending markers move with edits and clear on pause and finish')
