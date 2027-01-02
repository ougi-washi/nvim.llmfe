-- Exercise large data through real editor/worker RPC and the same
-- Bubblewrap mount used by both native providers.
local Workspace = require('llmfe.native_workspace')
local uv, root = vim.uv, vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function write(name, raw)
  local fd = assert(uv.fs_open(root .. '/' .. name, 'w', 420))
  assert(uv.fs_write(fd, raw, 0) == #raw)
  uv.fs_close(fd)
end
local large = ('x'):rep(17 * 1024 * 1024)
write('source', large .. '\n')
write('reference', large .. '\n')
for i = 1, 1050 do
  write('file-' .. i, 'old\n')
end

local ws, err
local events, stages = {}, {}
Workspace.open({
  root = root,
  readonly_paths = { 'reference' },
  progress = function(action, detail)
    events[#events + 1] = action .. ' ' .. detail
    stages[action] = detail
  end,
}, function(problem, workspace)
  ws, err = workspace, problem
end)
assert(vim.wait(20000, function() return ws or err end, 5), 'native open stalled')
if err and err:find('Bubblewrap') then
  assert(arg[1] ~= 'required', err)
  print('ok - large workspace unavailable without Bubblewrap')
  return
end
assert(ws, err)
assert(events[1] == 'reading buffers' and stages.scanning == 'workspace', vim.inspect(events))
assert(stages.mounting == 'workspace' and not stages.copying and not stages.copied, vim.inspect(events))
assert(events[#events] == 'checking Bubblewrap', vim.inspect(events))
assert(ws.metrics.copied_bytes == 0 and ws.metrics.changed_files == 0, vim.inspect(ws.metrics))
local finished = #events
local argv = assert(ws:wrap({
  '/bin/sh',
  '-ec',
  [[
cmp source reference
for f in file-*; do echo new > "$f"; done
echo tail >> source
]],
}))
local result = vim.system(argv):wait()
assert(result.code == 0, result.stderr)
local cancelled, changes
local stop = ws:scan(function() cancelled = true end)
stop()
ws:scan(function(problem, list)
  err, changes = problem, list
end)
assert(vim.wait(20000, function() return err or changes end, 5), 'native scan stalled')
assert(not err, err)
assert(not cancelled and #changes == 1051)
assert(ws.metrics.changed_files == 1051, vim.inspect(ws.metrics))
assert(ws.metrics.read_bytes >= 2 * #large, vim.inspect(ws.metrics))
assert(ws.metrics.copied_bytes >= #large and not uv.fs_lstat(ws.upper .. '/reference'))
for _, entry in ipairs(changes) do
  assert(entry.kind == 'text')
  if entry.path == 'source' then
    assert(entry.before == large and entry.after == large .. '\ntail')
  else
    assert(entry.before == 'old' and entry.after == 'new')
  end
end
assert(uv.fs_stat(root .. '/source').size == #large + 1)
assert(finished == #events)
ws:close()
assert(vim.wait(5000, function() return not uv.fs_stat(ws.private) end, 5))
print('ok - 17 MiB edit and read-only reference · 1,051 changed files · cancelled scan preserves deltas')
