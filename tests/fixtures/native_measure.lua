-- Measure the editor and real worker, without provider/network latency.
local T = dofile('tests/fixtures/native_editor.lua')
local api, uv, llmfe = T.api, vim.uv, T.llmfe
local function now() return uv.hrtime() / 1e6 end
local function p95(times)
  table.sort(times)
  return times[math.ceil(#times * 0.95)]
end
local home = vim.fn.tempname()
vim.fn.mkdir(home, 'p')
vim.env.HOME, vim.env.CODEX_HOME = home, home .. '/.codex'
vim.env.XDG_STATE_HOME = home .. '/state'
local count = 8689
for i = 1, count - 1 do
  T.write(('d%d/%d.txt'):format(i % 64, i), { 'context ' .. i })
end
local main = T.open('main.txt', { 'first' })
local function drawn(word)
  for _, mark in ipairs(api.nvim_buf_get_extmarks(main, -1, 0, { 1, -1 }, { details = true })) do
    local info = mark[4]
    if info.line_hl_group == 'LlmfeProgress' then
      local row = info.virt_text or (info.virt_lines or {})[1]
      return row and row[1][1]:find(word, 1, true)
    end
  end
end
local function sample(lines, next_lines)
  T.setup()
  api.nvim_buf_set_lines(main, 0, -1, false, lines)
  local start = now()
  llmfe.edit('Update values')
  local call = T.take()
  local sent = now() - start
  local prep = llmfe.report().metrics.preparation_ms
  local changed = now()
  call:write('main.txt', next_lines)
  call:checkpoint()
  T.wait(function() return vim.fn.getline(1) == next_lines[1] end)
  vim.cmd('redraw')
  local seen = now()
  local latency = {}
  for i = 1, 100 do
    local t, word = now(), 'part ' .. i
    call.output({ kind = 'message', text = word .. '\n' })
    assert(vim.wait(1000, function() return drawn(word) end, 1), 'activity failed to reach the screen')
    vim.cmd('redraw')
    latency[i] = now() - t
  end
  call:finish('done')
  T.take(true):finish('PASS')
  T.idle()
  io.stdout:write(
    (
      '%d files · target %d B · preparation %.1f ms · first request %.1f ms (%d B) · first visible %.1f ms '
      .. '(write to buffer %.1f ms) · stream p95 %.2f ms\n'
    ):format(
      count,
      #table.concat(lines, '\n'),
      prep,
      sent,
      #call.prompt,
      seen - start,
      seen - changed,
      p95(latency)
    )
  )
  return #call.prompt
end

local bytes = sample({ 'first' }, { 'new' })
assert(llmfe.rollback())
local rows, next_rows = {}, {}
local edits = 1025
for i = 1, edits do
  rows[2 * i - 1], rows[2 * i] = 'original ' .. i, 'context ' .. i
  next_rows[2 * i - 1], next_rows[2 * i] = 'changed ' .. i, rows[2 * i]
end
for i = 1, 8500 do
  local row = ('unchanged line %d for the large file'):format(i)
  rows[#rows + 1], next_rows[#next_rows + 1] = row, row
end
assert(sample(rows, next_rows) == bytes, 'initial prompt grew with source')
assert(llmfe.status().total == edits, vim.inspect(llmfe.status()))
local times = {}
for i = 1, 200 do
  local started = now()
  T.feed('<M-Down>')
  vim.cmd('redraw')
  assert(llmfe.status().index == i + 1)
  times[i] = now() - started
end
local result = p95(times)
io.stdout:write(
  ('%d edits · Alt-Down + redraw p95 %.2f ms · max %.2f ms\n'):format(edits, result, times[#times])
)
assert(result < 16, 'navigation p95 exceeded 16 ms')
assert(llmfe.rollback())
T.clean()
vim.fn.delete(home, 'rf')
