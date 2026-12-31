local process = require('ai_fe.providers.process')
local M = {}

-- These overrides apply even when the executable is supplied by the user.
local disabled = {
  'shell_tool',
  'unified_exec',
  'shell_snapshot',
  'hooks',
  'plugins',
  'apps',
  'code_mode',
  'multi_agent',
  'multi_agent_v2',
  'skill_mcp_dependency_install',
  'memories',
}

local function command(config)
  local args = vim.deepcopy(config.command or { 'codex', 'app-server' })
  vim.list_extend(args, {
    '--stdio',
    '-c',
    'sandbox_mode="read-only"',
    '-c',
    'approval_policy="never"',
    '-c',
    'web_search="disabled"',
    '-c',
    'project_doc_max_bytes=0',
    '-c',
    'notify=[]',
  })
  for _, feature in ipairs(disabled) do
    vim.list_extend(args, { '--disable', feature })
  end
  return args
end

local function overrides(cfg)
  if
    cfg.sandbox_mode ~= 'read-only'
    or cfg.approval_policy ~= 'never'
    or cfg.web_search ~= 'disabled'
    or cfg.project_doc_max_bytes ~= 0
    or type(cfg.features) ~= 'table'
  then
    return
  end
  for _, key in ipairs(disabled) do
    if cfg.features[key] ~= false then return end
  end
  local result = vim.empty_dict()
  for name in pairs(cfg.mcp_servers or {}) do
    if not name:match('^[%w_-]+$') then return end
    result['mcp_servers.' .. name .. '.enabled'] = false
  end
  return result
end

-- The current catalog calls the Fast service tier "priority". Older
-- servers advertise only the display slug in additionalSpeedTiers.
local function fast_tier(entry)
  local tiers = entry.serviceTiers or {}
  for _, tier in ipairs(tiers) do
    if tier.id == 'priority' or tier.id == 'fast' then return tier.id end
    if type(tier.id) == 'string' and tier.id ~= '' and (tier.name or ''):lower() == 'fast' then
      return tier.id
    end
  end
  if #tiers == 0 and vim.tbl_contains(entry.additionalSpeedTiers or {}, 'fast') then return 'priority' end
end

function M.new()
  local a = {}
  local config, cwd, proc, session, desired, model, settings
  local tier
  local job, queued
  local serial, pending = 0, {}

  local function finish(err, output)
    local old, id = job, session
    if not old then return end
    process.settled(old)
    job, pending = nil, {}
    if old.cancelled then
      err, output = 'cancelled', nil
    end
    if queued then
      local next_job = queued
      queued = nil
      next_job.run()
    end
    old.cb(err, output, id)
  end

  local function disconnect(reason)
    if proc then proc:stop() end
    proc, session, settings, model = nil, nil, nil, nil
    tier = nil
    finish(reason)
  end

  local function rpc(method, params, callback)
    serial = serial + 1
    pending[serial] = callback
    local ok, err = proc:send({ id = serial, method = method, params = params })
    if not ok then disconnect(err) end
  end

  local function interrupt()
    if job.turn and not job.interrupting then
      job.interrupting = true
      rpc('turn/interrupt', { threadId = session, turnId = job.turn }, function(_, err)
        if err then disconnect('interrupt') end
      end)
    end
  end

  local function item(value)
    if value.type == 'contextCompaction' then job.compacted = true end
    if
      value.type == 'agentMessage'
      and (value.phase == 'final_answer' or value.phase == nil or value.phase == vim.NIL)
    then
      job.output = value.text
    end
  end

  local function receive(msg)
    if msg.id ~= nil then
      if msg.method then
        -- Never approve an action, tool call or permissions upgrade.
        proc:send({ id = msg.id, error = { code = -32601, message = 'denied' } })
        return disconnect('permission')
      end
      local callback = pending[msg.id]
      pending[msg.id] = nil
      if callback then callback(msg.result, msg.error) end
      return
    end
    local p = msg.params
    if not job or not job.running or type(p) ~= 'table' or p.threadId ~= session then return end
    local turn = p.turn
    if msg.method == 'turn/started' and not job.turn then
      job.turn = turn.id
      if job.cancelled then interrupt() end
    elseif msg.method == 'item/completed' and p.turnId == job.turn then
      item(p.item)
    elseif msg.method == 'turn/completed' and turn.id == job.turn then
      if turn.status ~= 'completed' then return finish('turn') end
      for _, value in ipairs(turn.items or {}) do
        item(value)
      end
      if job.compact then
        if job.compacted then return finish() end
        return finish('compact')
      end
      if type(job.output) ~= 'string' then return finish('empty') end
      finish(nil, job.output)
    end
  end

  local function submit()
    if job.cancelled then return finish('cancelled') end
    local req = job.request
    job.running = true
    rpc('turn/start', {
      threadId = session,
      input = { { type = 'text', text = req.prompt } },
      outputSchema = req.schema,
      model = model,
      effort = config.effort,
      serviceTier = tier,
      serviceTierForTurn = config.fast == false and 'default' or nil,
      sandboxPolicy = { type = 'readOnly', networkAccess = false },
      approvalPolicy = 'never',
    }, function(result, err)
      if err then return finish('turn') end
      local id = result.turn.id
      if type(id) ~= 'string' or (job.turn and job.turn ~= id) then return disconnect('protocol') end
      job.turn = id
      if job.cancelled then interrupt() end
    end)
  end

  local function open_thread()
    if job.cancelled then return finish('cancelled') end
    local params = {
      cwd = cwd,
      sandbox = 'read-only',
      approvalPolicy = 'never',
      config = settings,
      model = model,
      serviceTier = tier,
      developerInstructions = job.request.system,
    }
    if desired then
      params.threadId, params.excludeTurns = desired, true
    end
    rpc(desired and 'thread/resume' or 'thread/start', params, function(result, err)
      if err then
        local reason = tostring(err.message):lower()
        if desired and (reason:find('not found', 1, true) or reason:find('no rollout', 1, true)) then
          desired = nil
          return open_thread()
        end
        return finish('session')
      end
      local id = result.thread.id
      if
        type(id) ~= 'string'
        or (desired and id ~= desired)
        or result.cwd ~= cwd
        or result.approvalPolicy ~= 'never'
        or result.sandbox.type ~= 'readOnly'
        or result.sandbox.networkAccess ~= false
      then
        return disconnect('isolation')
      end
      if model and result.model ~= model then return disconnect('model') end
      if tier and result.serviceTier ~= tier then return disconnect('fast') end
      session, desired = id, id
      submit()
    end)
  end

  local function choose_model(wanted, cursor)
    rpc('model/list', { includeHidden = true, cursor = cursor }, function(result, err)
      if err then return disconnect('models') end
      for _, entry in ipairs(result.data) do
        if (wanted and (entry.id == wanted or entry.model == wanted)) or (not wanted and entry.isDefault) then
          if config.effort then
            local match = false
            for _, opt in ipairs(entry.supportedReasoningEfforts or {}) do
              if opt.reasoningEffort == config.effort then match = true end
            end
            if not match then return disconnect('effort') end
          end
          if config.fast then
            tier = fast_tier(entry)
            if not tier then return disconnect('fast') end
          end
          model = entry.model
          return open_thread()
        end
      end
      if type(result.nextCursor) == 'string' and result.nextCursor ~= cursor then
        return choose_model(wanted, result.nextCursor)
      end
      disconnect('model')
    end)
  end

  local function connect()
    cwd = process.workspace(config.root)
    if not cwd then return finish('workspace') end
    local child, err
    child, err = process.spawn(command(config), {
      cwd = cwd,
      on_message = function(msg)
        if child == proc and not pcall(receive, msg) then disconnect('protocol') end
      end,
      on_exit = function()
        if child == proc then disconnect('exit') end
      end,
      on_error = function(reason)
        if child == proc then disconnect(reason) end
      end,
    })
    if not child then return finish(err) end
    proc = child
    rpc(
      'initialize',
      { clientInfo = { name = 'ai_fe', title = 'ai-fe', version = '0.1.0' } },
      function(_, init_err)
        if init_err then return disconnect('initialize') end
        if not proc:send({ method = 'initialized', params = vim.empty_dict() }) then
          return disconnect('write')
        end
        rpc('config/read', { cwd = cwd, excludeOrigins = true }, function(result, cfg_err)
          if cfg_err then return disconnect('isolation') end
          local cfg = result.config
          settings = overrides(cfg)
          if not settings then return disconnect('isolation') end
          if config.model or config.effort or config.fast then
            return choose_model(config.model or (type(cfg.model) == 'string' and cfg.model or nil))
          end
          open_thread()
        end)
      end
    )
  end

  function a.start(opts) config = opts end
  function a.resume(id) desired = id end
  function a.switch_project(root, id)
    if job then return false, 'busy' end
    local dir, err = process.workspace(root)
    if not dir then return false, err end
    config.root, cwd, session, desired = root, dir, nil, id
    return true
  end
  function a.capabilities()
    return { model = true, effort = true, compact = true, fast = true, history = true }
  end

  function a.request(request, cb)
    if job then
      queued = process.queue(job, queued, function() a.request(request, cb) end, cb, request.id)
      return
    end
    job = { request = request, cb = cb }
    if session and proc:alive() then return submit() end
    if proc and proc:alive() and settings then return open_thread() end
    connect()
  end

  function a.cancel(id)
    if queued and queued.id == id then
      local cb = queued.cb
      queued = nil
      return cb('cancelled')
    end
    if not job or not job.request or job.request.id ~= id then return end
    if process.interrupt(job, config.timeout, disconnect) then interrupt() end
  end

  function a.compact(decisions, cb)
    if job then
      queued = process.queue(job, queued, function() a.compact(decisions, cb) end, cb)
      return
    end
    if not session or not proc:alive() then return cb('session') end
    job = { compact = true, cb = cb }
    rpc('thread/inject_items', {
      threadId = session,
      items = { { type = 'message', role = 'user', content = { { type = 'input_text', text = decisions } } } },
    }, function(_, err)
      if err then return finish('context') end
      job.running = true
      rpc('thread/compact/start', { threadId = session }, function(_, compact_err)
        if compact_err then finish('compact') end
      end)
    end)
  end

  function a.stop()
    local next_job = queued
    queued, desired = nil, nil
    disconnect('stopped')
    if next_job then next_job.cb('stopped') end
  end

  return a
end

return M
