local uv = vim.uv
local Project = require('llmfe.project')
local scope = require('llmfe.scope')
local M = {}

-- The project is data on stdin. No host working tree, home, scripts, PATH
-- or environment are mounted into the child. The only writable project
-- copy lives on a fresh size-limited tmpfs in its own PID/network namespace.
local bootstrap = [[
import json, os, sys
for path, text, executable in json.loads(sys.stdin.buffer.readline()):
    if path.startswith("/") or set(path.split("/")).intersection({"", ".", ".."}):
        raise ValueError()
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "xb") as file:
        file.write(text.encode("utf-8"))
    if executable:
        os.chmod(path, 0o700)
cases = sys.stdin.buffer.readline()
if cases.strip() != b"null":
    with open("/tmp/cases.json", "xb") as file:
        file.write(cases)
    os.environ["LLMFE_CASES"] = "/tmp/cases.json"
print("LLMFE_READY", flush=True)
try:
    os.execvpe(sys.argv[1], sys.argv[1:], os.environ)
except OSError:
    sys.exit(126)
]]

local function command(argv, timeout)
  local cmd = {
    '/usr/bin/bwrap', '--unshare-all', '--unshare-user', '--disable-userns', '--die-with-parent',
    '--new-session', '--clearenv', '--cap-drop', 'ALL', '--hostname', 'llmfe',
    '--ro-bind', '/usr/bin', '/usr/bin', '--ro-bind', '/usr/lib', '/usr/lib',
    '--ro-bind-try', '/usr/lib64', '/usr/lib64', '--ro-bind', '/usr/share', '/usr/share',
    '--ro-bind-try', '/usr/include', '/usr/include', '--ro-bind-try', '/usr/libexec', '/usr/libexec',
    '--ro-bind', '/bin', '/bin', '--ro-bind', '/lib', '/lib', '--ro-bind-try', '/lib64', '/lib64',
    '--proc', '/proc', '--dev', '/dev', '--size', '268435456', '--tmpfs', '/tmp',
    '--dir', '/tmp/work', '--dir', '/tmp/home', '--chdir', '/tmp/work', '--remount-ro', '/',
    '--setenv', 'PATH', '/usr/bin:/bin', '--setenv', 'HOME', '/tmp/home', '--setenv', 'LANG', 'C.UTF-8',
    '--', '/usr/bin/prlimit', '--cpu=' .. math.ceil(timeout / 1000), '--nproc=128',
    '--fsize=67108864', '--nofile=256', '--as=2147483648', '--core=0',
    '--', '/usr/bin/python3', '-I', '-S', '-c', bootstrap,
  }
  return vim.list_extend(cmd, argv)
end

local tools = { '/usr/bin/bwrap', '/usr/bin/prlimit', '/usr/bin/python3' }
function M.available(root)
  if uv.os_uname().sysname ~= 'Linux' or root == '/' or not root then return false end
  -- Never expose unfiltered project files through a host runtime mount.
  for _, prefix in ipairs({ '/usr', '/bin', '/lib', '/lib64' }) do
    if root == prefix or vim.startswith(root, prefix .. '/') then return false end
  end
  for _, path in ipairs(tools) do
    if vim.fn.executable(path) ~= 1 then return false end
  end
  return true
end

local function safe_message(message)
  if #message > 256 or message:find('[/\\%c]') or Project.sensitive(message) then return false end
  local normalized = message:lower():gsub('[_%-]', '')
  for _, key in ipairs({ 'token', 'password', 'apikey', 'secret', 'authorization', 'credential' }) do
    if normalized:find(key .. '%s*[:=]') then return false end
  end
  return true
end

local function diagnostics(output, allowed, failed)
  local entries, seen = {}, {}
  for line in output:gmatch('[^\r\n]+') do
    if #entries >= 12 then break end
    if #line <= 1024 and scope.is_text(line) then
      line = line:gsub('\27%[[%d;?]*%a', ''):gsub('^/tmp/work/', ''):gsub('^%./', '')
      local path, row, col, message = line:match('^(.-):(%d+):(%d+):%s*(.+)$')
      if not path then path, row, message = line:match('^(.-):(%d+):%s*(.+)$') end
      if not path and line:lower():match('^%a*error[: ]') then message = line end
      row, col = tonumber(row), tonumber(col)
      local location = not path or allowed[path] and row and row >= 1 and row <= 2147483647
        and (not col or col >= 1 and col <= 2147483647)
      if location and message and not seen[line] and safe_message(message) then
        seen[line] = true
        local severity = message:lower():match('^(%a+)')
        entries[#entries + 1] = {
          path = path, line = row, column = col, message = message,
          severity = severity == 'warning' and 'warning' or (failed and 'error' or 'info'),
        }
      end
    end
  end
  return entries
end

local cache, serial = {}, 0
function M.forget(root)
  for key, item in pairs(cache) do
    if not root or root == item.root then cache[key] = nil end
  end
end

-- Include transitive prerequisites in a check's identity. Keep the source
-- hash separate so a corrected proposal can still reuse its baseline.
function M.identity(root, spec, cases, timeout, prerequisites)
  if spec.mode == 'benchmark' or spec.cache == false or not prerequisites then return end
  local identities = {}
  local function stat(path)
    if not path:find('/', 1, true) then path = '/usr/bin/' .. path end
    local s = uv.fs_stat(path)
    if not s then return false end
    identities[#identities + 1] = { path, s.dev, s.ino, s.size, s.ctime.sec, s.ctime.nsec }
    return true
  end
  for _, path in ipairs(tools) do
    if not stat(path) then return end
  end
  if not stat('/usr/lib') or not stat('/usr/bin') then return end
  local exe = spec.command[1]
  if not vim.startswith(exe, './') and not stat(exe) then return end
  for _, tool in ipairs(spec.toolchain or {}) do
    if not stat(tool) then return end
  end
  return vim.fn.sha256(vim.json.encode({
    root, spec.command, spec.mode or 'check', timeout, cases, identities, prerequisites,
  }))
end

local function remember(key, root, result)
  serial = serial + 1
  cache[key] = { result = vim.deepcopy(result), root = root, age = serial }
  if vim.tbl_count(cache) <= 128 then return end
  local oldest
  for k, item in pairs(cache) do
    if not oldest or item.age < cache[oldest].age then oldest = k end
  end
  cache[oldest] = nil
end

-- Direct argv only. No execution fallback when the namespace or limits fail.
function M.run(root, spec, snapshot, side, cases, timeout, identity, done)
  local source = snapshot[side]
  local key = identity and identity .. source.fingerprint
  if key and cache[key] then
    local cancelled
    local result = vim.deepcopy(cache[key].result)
    result.cached = true
    vim.schedule(function() if not cancelled then done(result) end end)
    return function() cancelled = true end
  end
  local ready = 'LLMFE_READY\n'
  local out, err, size, started, stopped, failure, job = {}, {}, 0
  local timer = assert(uv.new_timer())
  local function stop(reason)
    if stopped or failure then return end
    failure = reason
    if job and not job:is_closing() then pcall(job.kill, job, 9) end
  end
  local function consume(data)
    return function(problem, chunk)
      if problem then return stop('read') end
      if not chunk or stopped or failure then return end
      if data == out and not started then started = uv.hrtime() end
      size = size + #chunk
      if size > 65536 + #ready then return stop('output_limit') end
      data[#data + 1] = chunk
    end
  end
  local function complete(exit)
    if not timer:is_closing() then timer:close() end
    local duration = started and (uv.hrtime() - started) / 1e6
    vim.schedule(function()
      if stopped then return end
      stopped = true
      local stdout, marker = table.concat(out):gsub('^' .. ready, '')
      local result = { code = exit.code, signal = exit.signal, duration_ms = duration, diagnostics = {} }
      -- Bubblewrap forwards a killed child's status as 128 + signal.
      -- A crashed or resource-limited baseline is no test reproduction.
      if exit.signal == 0 and exit.code > 128 and exit.code <= 192 then result.signal = exit.code - 128 end
      if failure == 'timed_out' or not failure and (exit.code == 124 or result.signal == uv.constants.SIGXCPU) then
        result.status = 'timed_out'
      elseif failure or marker == 0 or exit.code == 126 or exit.code == 127 then
        result.status = 'unavailable'
        result.reason = failure or (marker == 0 and 'sandbox' or 'command')
      elseif result.signal ~= 0 then
        result.status, result.reason = 'unavailable', 'signal'
      else
        local passed = exit.code == 0 and exit.signal == 0
        result.status = passed and 'passed' or 'failed'
        local stderr = table.concat(err)
        result.diagnostics = diagnostics(stderr .. '\n' .. stdout, snapshot.allowed, not passed)
        result.output = vim.fn.sha256(stdout)
        if not passed then result.stderr = vim.fn.sha256(stderr) end
        local allocations = tonumber(('\n' .. stdout .. '\n'):match('\nLLMFE_ALLOCATIONS=(%d+)%s'))
        if allocations and allocations <= 9007199254740991 then result.allocations = allocations end
        if key and passed then remember(key, root, result) end
      end
      done(result)
    end)
  end
  local ok, proc = pcall(vim.system, command(spec.command, timeout), {
    cwd = '/',
    env = { PATH = '/usr/bin:/bin', LANG = 'C.UTF-8' },
    clear_env = true,
    stdin = { source.payload, cases },
    stdout = consume(out),
    stderr = consume(err),
  }, complete)
  if ok then
    job = proc
    timer:start(timeout, 0, function() stop('timed_out') end)
  else
    complete({})
  end
  return function()
    stop('cancelled')
    stopped = true
    if not timer:is_closing() then timer:close() end
  end
end

return M
