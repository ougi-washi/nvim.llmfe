-- One child, one open stdin. A read can split a UTF-8 byte sequence or
-- contain several newline-delimited JSON messages.
local M = {}

function M.activity(req, action, detail)
  if req and req.on_activity then pcall(req.on_activity, action, detail) end
end

function M.catalog(client, adapter, cb, notify)
  if client.job or client.proc or client.id then
    cb('busy')
    return function() end
  end
  local req = { catalog = true }
  if notify then
    req.on_activity = function(action, detail)
      notify({ kind = 'activity', action = action, detail = detail })
    end
  end
  adapter.request(req, function(err, result)
    adapter.stop()
    cb(err, result)
  end)
  return function()
    if client.job and client.job.req == req then client:disconnect('cancelled') end
  end
end

-- Live text is advisory. Renderer failures must never abort a provider turn
-- or disconnect other sessions sharing its transport.
function M.output(req, text, kind)
  if req and req.on_output and type(text) == 'string' and text ~= '' then
    pcall(req.on_output, text, kind)
  end
end

-- Give an interrupt a short chance to preserve the live session. A stuck
-- initializer or a missing terminal event must not block the next request.
function M.interrupt(job, disconnect)
  if job.cancelled then return false end
  job.cancelled = true
  job.cancel_timer = vim.defer_fn(function() disconnect('cancelled') end, 2500)
  return true
end

-- A cancelled refinement can still be draining the final response when
-- :LLMFE! finishes a partially accepted review and requests compaction.
function M.queue(job, queued, run, cb, id)
  if job.cancelled and not queued then return { run = run, cb = cb, id = id } end
  cb('busy')
  return queued
end

function M.settled(job)
  local timer = job.cancel_timer
  if timer and not timer:is_closing() then timer:close() end
end

-- Never run provider discovery in a project checkout. Stable across restarts
-- so a resumed session can be checked against its original workspace.
function M.workspace(root)
  local path = vim.fn.stdpath('state') .. '/llmfe/work/' .. vim.fn.sha256(root)
  local ok = pcall(vim.fn.mkdir, path, 'p', 448)
  if not ok or (vim.uv.fs_lstat(path) or {}).type ~= 'directory' then return nil, 'workspace' end
  return vim.uv.fs_realpath(path)
end

function M.spawn(argv, opts)
  opts = opts or {}
  if type(argv) ~= 'table' or type(argv[1]) ~= 'string' then return nil, 'command' end
  local child, stopped, failed, exited
  -- Native agent tools can leave subprocesses holding pipes or writing
  -- files after their parent exits. Give each such agent its own group.
  local group = opts.group and vim.fn.has('unix') == 1
  local pieces = {}
  local proc = {}

  local function signal(sig)
    if group and child and child.pid and child.pid > 1 then
      local ok, sent = pcall(vim.uv.kill, -child.pid, sig)
      if ok and sent then return end
    end
    if child and not child:is_closing() then pcall(child.kill, child, sig) end
  end

  function proc:alive() return not stopped and child ~= nil and not child:is_closing() end

  function proc:stop()
    if stopped then return end
    stopped = true
    if child and (group or not child:is_closing()) then
      signal(15)
      vim.defer_fn(function()
        if not exited and (group or not child:is_closing()) then signal(9) end
      end, 750)
    end
  end

  function proc:send(message)
    if not self:alive() then return nil, 'closed' end
    local ok, frame = pcall(vim.json.encode, message)
    if not ok then return nil, 'json' end
    if not pcall(child.write, child, frame .. '\n') then return nil, 'write' end
    return true
  end

  local function fail(reason)
    if failed or stopped then return end
    failed = true
    proc:stop()
    if opts.on_error then opts.on_error(reason) end
  end

  local function read(err, chunk)
    if stopped then return end
    if err then return fail('read') end
    if not chunk then
      if #pieces > 0 then return fail('truncated') end
      -- A child can close stdout while still waiting for stdin. There can
      -- be no more RPC replies, even if the last frame was complete.
      if opts.stdout_done and opts.stdout_done() then return end
      return fail('exit')
    end
    local start = 1
    while start <= #chunk and not stopped do
      local nl = chunk:find('\n', start, true)
      local piece = chunk:sub(start, nl and nl - 1 or #chunk)
      pieces[#pieces + 1] = piece
      if not nl then break end
      local line = table.concat(pieces)
      pieces = {}
      if line:find('%S') then
        local ok, msg = pcall(vim.json.decode, line)
        if not ok or type(msg) ~= 'table' then return fail('json') end
        if opts.on_message then opts.on_message(msg) end
      end
      start = nl + 1
    end
  end

  -- Avoid passing the editor's RPC endpoint to subprocesses. Discard stderr
  -- instead of accumulating an entire server's diagnostics in memory.
  local env = opts.clear_env and {} or vim.fn.environ()
  env.NVIM, env.NVIM_LISTEN_ADDRESS = nil, nil
  local ok, job = pcall(
    vim.system,
    argv,
    {
      cwd = opts.cwd,
      detach = group,
      env = vim.tbl_extend('force', env, opts.env or {}),
      clear_env = true,
      stdin = true,
      stdout = vim.schedule_wrap(read),
      stderr = false,
    },
    vim.schedule_wrap(function(result)
      if group then signal(9) end
      stopped, exited = true, true
      if opts.on_exit then opts.on_exit(result.code) end
    end)
  )
  if not ok then return nil, 'spawn' end
  child = job
  proc.pid = job.pid
  return proc
end

return M
