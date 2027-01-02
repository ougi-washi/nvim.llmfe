-- Measure the editor and real worker, without provider/network latency.
local home = vim.fn.tempname()
vim.fn.mkdir(home, 'p')
vim.env.HOME, vim.env.CODEX_HOME = home, home .. '/.codex'
vim.env.XDG_STATE_HOME, vim.env.XDG_CACHE_HOME = home .. '/state', home .. '/cache'
local isolate = require('llmfe.native_isolate')
local runtime = isolate.runtime
local T = dofile('tests/fixtures/native_editor.lua')
local api, uv, llmfe = T.api, vim.uv, T.llmfe
local Workspace = require('llmfe.native_workspace')
local function now() return uv.hrtime() / 1e6 end
local function p95(times)
  table.sort(times)
  return times[math.ceil(#times * 0.95)]
end
local function prepare(root, count)
  local pending, sessions, times, errors = count, {}, {}, {}
  for i = 1, count do
    local start = now()
    Workspace.open({ root = root }, function(problem, ws)
      times[i], sessions[i] = now() - start, ws
      if problem then errors[#errors + 1] = problem end
      pending = pending - 1
    end)
  end
  assert(vim.wait(15000, function() return pending == 0 end, 1), 'workspace setup stalled')
  assert(#errors == 0, table.concat(errors, '\n'))
  return sessions, times
end
local function close(sessions)
  for _, ws in ipairs(sessions) do
    ws:close()
  end
  assert(vim.wait(5000, function()
    for _, ws in ipairs(sessions) do
      if uv.fs_lstat(ws.private) then return false end
    end
    return true
  end, 5))
end
local bootstrap, build = prepare(T.root, 1)
close(bootstrap)
io.stdout:write(('Empty project · uncached helper build and mount %.1f ms\n'):format(build[1]))
local count = 8700
assert(vim.system({ 'git', 'init', '--quiet', '--template=' }, { cwd = T.root }):wait().code == 0)
local asset = 'assets/unused.bin'
T.write(asset, { 'unused' })
local fd = assert(uv.fs_open(T.root .. '/' .. asset, 'r+', 0))
assert(uv.fs_ftruncate(fd, 1024 * 1024 * 1024 + 1))
uv.fs_close(fd)
for i = 1, count - 2 do
  T.write(('d%d/%d.txt'):format(i % 64, i), { 'context ' .. i })
end
local main = T.open('main.txt', { 'first' })
T.setup()
local function drawn(word)
  for _, mark in ipairs(api.nvim_buf_get_extmarks(main, -1, 0, { 1, -1 }, { details = true })) do
    local info = mark[4]
    if info.line_hl_group == 'LlmfeProgress' then
      local row = info.virt_text or (info.virt_lines or {})[1]
      return row and row[1][1]:find(word, 1, true)
    end
  end
end
local function sample(label, lines, next_lines)
  if lines then api.nvim_buf_set_lines(main, 0, -1, false, lines) end
  local bytes = #T.contents(main)
  local start = now()
  llmfe.edit('Update values')
  local call = T.take()
  local sent = now() - start
  local setup = llmfe.report().metrics
  assert(setup.copied_bytes == (lines and bytes + 1 or 0), vim.inspect(setup))
  assert(setup.read_bytes <= bytes + 1 and setup.changed_files == 0, vim.inspect(setup))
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
  local metrics = llmfe.report().metrics
  assert(metrics.changed_files == 1 and metrics.read_bytes < 1024 * 1024 * 4, vim.inspect(metrics))
  assert(metrics.copied_bytes > 0 and metrics.copied_bytes < 1024 * 1024 * 4, vim.inspect(metrics))
  assert(vim.fn.readfile(T.root .. '/main.txt')[1] == 'first')
  io.stdout:write(
    (
      '%s · %d files with Git and 1 GiB sparse asset · target %d B · preparation %.1f ms · '
      .. 'first request %.1f ms (%d B) · first visible %.1f ms (write to buffer %.1f ms) · '
      .. 'stream p95 %.2f ms · read %d B · private %d B · %d changed\n'
    ):format(
      label,
      count,
      bytes,
      setup.preparation_ms,
      sent,
      #call.prompt,
      seen - start,
      seen - changed,
      p95(latency),
      metrics.read_bytes,
      metrics.copied_bytes,
      metrics.changed_files
    )
  )
  return #call.prompt, setup.preparation_ms
end

local bytes, cold = sample('Cold', nil, { 'new' })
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
local repeated_bytes, repeated = sample('Repeated', rows, next_rows)
assert(repeated_bytes == bytes, 'initial prompt grew with source')
assert(llmfe.status().total == edits, vim.inspect(llmfe.status()))
local times = {}
for i = 1, 200 do
  local started = now()
  T.feed('<Down>')
  vim.cmd('redraw')
  assert(llmfe.status().index == i + 1)
  times[i] = now() - started
end
local result = p95(times)
io.stdout:write(
  ('%d edits · Down + redraw p95 %.2f ms · max %.2f ms\n'):format(edits, result, times[#times])
)
assert(result < 16, 'navigation p95 exceeded 16 ms')
assert(llmfe.rollback())
isolate.runtime = runtime
vim.cmd('silent edit!')
local sessions, parallel = prepare(T.root, 2)
for _, ws in ipairs(sessions) do
  assert(ws.stamps[asset] and not uv.fs_lstat(ws.path .. '/.git'))
  assert(ws.metrics.read_bytes == 0 and ws.metrics.copied_bytes == 0, vim.inspect(ws.metrics))
end
local ws = sessions[1]
local notified = false
local stop = ws:watch(function() notified = true end)
local function checkpoint(expected)
  local elapsed, problem, list
  local start = now()
  ws:scan(function(err, changes)
    elapsed, problem, list = now() - start, err, changes
  end)
  assert(vim.wait(5000, function() return elapsed end, 1), 'checkpoint stalled')
  assert(not problem and #list == expected, problem or vim.inspect(list))
  return elapsed
end
checkpoint(0)
local edit = vim.system(assert(ws:wrap({ '/bin/sh', '-ec', 'echo changed > main.txt' }))):wait()
assert(edit.code == 0, edit.stderr)
assert(vim.wait(5000, function() return notified end, 1), 'close notification missing')
checkpoint(1)
assert(vim.fn.readfile(sessions[2].path .. '/main.txt')[1] == 'first')
local checkpoints = {}
for i = 1, 100 do
  checkpoints[i] = checkpoint(1)
end
stop()
local cost = p95(checkpoints)
io.stdout:write(
  ('Parallel · %.1f ms and %.1f ms · unchanged checkpoint p95 %.2f ms\n')
    :format(parallel[1], parallel[2], cost)
)
close(sessions)
T.clean()
vim.fn.delete(home, 'rf')
assert(math.max(cold, repeated, parallel[1], parallel[2]) < 250, 'workspace preparation exceeded 250 ms')
assert(cost < 2, 'unchanged checkpoint p95 exceeded 2 ms')
