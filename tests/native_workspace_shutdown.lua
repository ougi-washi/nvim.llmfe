local uv = vim.uv
if uv.os_uname().sysname ~= 'Linux' then return end
local root, script, report = vim.fn.tempname(), vim.fn.tempname(), vim.fn.tempname()
vim.fn.mkdir(root, 'p')
assert(vim.fn.writefile({ 'source' }, root .. '/source') == 0)
local fixture = [[
local ws, err
local cancel = require('llmfe.native_workspace').open({ root = arg[1] }, function(problem, workspace)
  ws, err = workspace, problem
end)
assert(vim.wait(10000, function() return ws or err end, 5))
if err and err:find('Bubblewrap') then
  vim.fn.writefile({ 'unavailable' }, arg[2])
  return
end
assert(ws, err)
ws:watch(function() end)
assert(vim.uv.fs_symlink(arg[1], ws.path .. '/alias'))
local worker = vim.fn.jobpid(ws.worker)
vim.fn.writefile({ ws.private, tostring(worker) }, arg[2])
if arg[3] == 'disconnect' then
  vim.uv.kill(vim.fn.getpid(), 9)
elseif arg[3] == 'worker-exit' then
  assert(vim.uv.kill(worker, 9))
  assert(vim.wait(5000, function() return ws.closed end, 5))
elseif arg[3] == 'cancel' then
  cancel()
end
vim.cmd('qa!')
]]
assert(vim.fn.writefile(vim.split(fixture, '\n'), script) == 0)
local function unmounted(path)
  for _, line in ipairs(vim.fn.readfile('/proc/self/mountinfo')) do
    if line:find(path, 1, true) then return false end
  end
  return true
end
for _, mode in ipairs({ 'quit', 'cancel', 'disconnect', 'worker-exit' }) do
  local process = vim
    .system({
      vim.v.progpath,
      '--headless',
      '-u',
      'NONE',
      '-i',
      'NONE',
      '-n',
      '--cmd',
      'set rtp^=.',
      '-l',
      script,
      root,
      report,
      mode,
    })
    :wait()
  assert(process.code == 0 or mode == 'disconnect' and process.signal == 9, process.stderr)
  local path, pid = unpack(vim.fn.readfile(report))
  if path == 'unavailable' then
    assert(arg[1] ~= 'required', 'Bubblewrap unavailable')
    return
  end
  assert(
    pid
      and vim.wait(
        5000,
        function()
          return not uv.fs_lstat(path) and not uv.fs_lstat('/proc/' .. pid .. '/exe') and unmounted(path)
        end,
        5
      ),
    mode .. ' left a private mount, directory or live worker'
  )
  assert(vim.fn.readfile(root .. '/source')[1] == 'source', 'cleanup followed a link')
end
print('ok - quit · cancellation · abrupt editor and worker exit · mount cleanup')
