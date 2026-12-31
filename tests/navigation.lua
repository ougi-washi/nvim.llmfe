-- Real mappings, extmarks and redraw. No model or network time in the sample.
local api, ai = vim.api, require('ai_fe')
local count = tonumber(vim.env.AI_FE_BENCH) or 200
local source, replacement = {}, {}
for i = 1, count do
  source[2 * i - 1], source[2 * i] = 'local k' .. i .. ' = 1', '-- separator ' .. i
  replacement[2 * i - 1], replacement[2 * i] = 'local k' .. i .. ' = 2', source[2 * i]
end
api.nvim_buf_set_lines(0, 0, -1, false, source)
vim.cmd('set number relativenumber signcolumn=yes nowrap scrolloff=8')
local fake = {
  request = function(req, cb)
    local t = req.targets[1]
    cb(nil, { edits = { { target = t.id, before = t.text, after = table.concat(replacement, '\n') } } })
  end,
}
vim.env.XDG_STATE_HOME = vim.fn.tempname()
ai.setup({ provider = fake, context_bytes = 0 })
vim.cmd('AI update in this file')
assert(vim.wait(2000, function() return ai.status().phase == 'review' end, 5), vim.inspect(ai.status()))
assert(ai.status().total == count, vim.inspect(ai.status()))
local times = {}
for i = 1, count do
  assert(ai.status().index == i and not ai.status().stale)
  local start = vim.uv.hrtime()
  api.nvim_feedkeys(vim.keycode(i % 2 == 0 and '<CR>' or '<BS>'), 'mx', false)
  vim.cmd('redraw')
  times[i] = (vim.uv.hrtime() - start) / 1e6
end
table.sort(times)
local p95 = times[math.ceil(0.95 * count)]
print(
  ('ok - %d decisions, p50 %.2f ms, p95 %.2f ms, max %.2f ms'):format(
    count,
    times[math.ceil(count / 2)],
    p95,
    times[count]
  )
)
assert(ai.status().phase == 'idle')
for i = 1, count do
  assert(vim.fn.getline(2 * i - 1) == (i % 2 == 0 and replacement or source)[2 * i - 1])
end
assert(p95 <= 16, 'p95 > 16 ms')
