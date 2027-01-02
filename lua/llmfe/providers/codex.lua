local process = require('llmfe.providers.process')
local models = require('llmfe.providers.codex_models')
local field = require('llmfe.providers.model_field')
local M = {}

local disabled = {
  'shell_tool',
  'unified_exec',
  'shell_snapshot',
  'hooks',
  'plugins',
  'apps',
  'code_mode',
  'multi_agent_v2',
  'skill_mcp_dependency_install',
  'memories',
}

function M.command()
  local args = require('llmfe.providers.command')('codex')
  vim.list_extend(args, {
    '--stdio',
    '-c',
    'sandbox_mode="read-only"',
    '-c',
    'approval_policy="never"',
    '-c',
    'web_search="disabled"',
    '-c',
    'agents.enabled=false',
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
    or type(cfg.agents) ~= 'table'
    or cfg.agents.enabled ~= false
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

-- RPC IDs belong to the stdio connection. Notifications instead identify a
-- thread; turn IDs and the editor's request IDs need only be unique locally.
local function transport()
  local s = { clients = {}, threads = {} }
  local proc, waiting
  local serial, pending = 0, {}

  function s.starting(client) return waiting and waiting[client] end

  function s.clear(client, interrupt)
    if waiting then
      waiting[client] = nil
      if not next(waiting) then return s.disconnect('cancelled') end
    end
    for id, entry in pairs(pending) do
      if entry.owner == client then
        if interrupt then
          -- A stopped client can be waiting for turn/start to supply the
          -- turn ID. Interrupt that turn without retaining the client.
          entry.owner = nil
          entry.callback = function(result)
            local turn = result and result.turn
            if turn and type(turn.id) == 'string' then
              s.rpc(nil, 'turn/interrupt', { threadId = interrupt, turnId = turn.id })
            end
          end
        else
          pending[id] = nil
        end
      end
    end
  end

  function s.disconnect(reason)
    if proc then proc:stop() end
    proc, waiting, pending, s.threads = nil, nil, {}, {}
    local clients = vim.tbl_keys(s.clients)
    for _, client in ipairs(clients) do
      client.reset(reason)
    end
  end

  function s.rpc(client, method, params, callback)
    serial = serial + 1
    if callback then pending[serial] = { owner = client, callback = callback } end
    local ok, err = proc:send({ id = serial, method = method, params = params })
    if not ok then s.disconnect(err) end
  end

  local function receive(msg)
    if msg.id ~= nil then
      if msg.method then
        -- Never approve an action, tool call or permissions upgrade.
        proc:send({ id = msg.id, error = { code = -32601, message = 'denied' } })
        return s.disconnect('permission')
      end
      local entry = pending[msg.id]
      pending[msg.id] = nil
      if entry then entry.callback(msg.result, msg.error) end
      return
    end
    local p = msg.params
    local client = type(p) == 'table' and s.threads[p.threadId]
    if client then client.event(msg.method, p) end
  end

  function s.alive()
    if proc and not proc:alive() then s.disconnect('exit') end
    return proc ~= nil
  end

  function s.connect(client, cwd)
    if proc then
      if waiting then
        waiting[client] = true
        return
      end
      return client.connected()
    end
    local child, err
    child, err = process.spawn(M.command(), {
      cwd = cwd,
      on_message = function(msg)
        if child == proc and not pcall(receive, msg) then s.disconnect('protocol') end
      end,
      on_exit = function()
        if child == proc then s.disconnect('exit') end
      end,
      on_error = function(reason)
        if child == proc then s.disconnect(reason) end
      end,
    })
    if not child then return client.reset(err) end
    proc, waiting = child, { [client] = true }
    s.rpc(nil, 'initialize', {
      clientInfo = { name = 'llmfe', title = 'llmfe', version = '0.1.0' },
    }, function(_, init_err)
      if init_err then return s.disconnect('initialize') end
      if not proc:send({ method = 'initialized', params = vim.empty_dict() }) then
        return s.disconnect('write')
      end
      local ready = waiting
      waiting = nil
      for owner in pairs(ready) do
        if child ~= proc then return end
        owner.connected()
      end
    end)
  end

  return s
end

local function adapter(server)
  local a, client = {}, {}
  local config, cwd, session, desired, model, settings
  local tier, provider
  local job, queued

  local function finish(err, output)
    local old, id = job, session
    if not old then return end
    process.settled(old)
    job = nil
    server.clear(client)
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

  local function detach()
    if session and job and job.running and not job.turn and not job.compact then
      server.clear(client, session)
    end
    if session and server.threads[session] == client then server.threads[session] = nil end
    if desired and server.threads[desired] == client then server.threads[desired] = nil end
    session, settings, model, tier, provider = nil, nil, nil, nil, nil
  end

  function client.reset(reason)
    detach()
    finish(reason)
  end

  local function rpc(method, params, callback)
    server.rpc(client, method, params, callback)
  end

  local function abandon(reason)
    -- A stuck turn cannot safely be resumed. Never kill a sibling's process.
    if vim.tbl_count(server.clients) == 1 then return server.disconnect(reason) end
    detach()
    desired = nil
    finish(reason)
  end

  local function interrupt()
    if job.turn and not job.interrupting then
      job.interrupting = true
      rpc('turn/interrupt', { threadId = session, turnId = job.turn }, function(_, err)
        if err then abandon('interrupt') end
      end)
    end
  end

  local function commentary(phase)
    if phase == 'commentary' or phase == 'partial_answer' then return 'commentary' end
  end

  local function item(value)
    if value.type == 'contextCompaction' then job.compacted = true end
    if value.type ~= 'agentMessage' then return end
    if value.phase == 'final_answer' or value.phase == nil or value.phase == vim.NIL then
      job.output = value.text
    elseif not commentary(value.phase) then
      return
    end
    if not job.cancelled and job.streams then
      -- A completed item may also be included in turn/completed. Some
      -- models send whole messages instead of deltas.
      local key = value.id or value.text
      if key and not (job.streams[key] and job.streams[key].sent) then
        job.streams[key] = { sent = true }
        process.output(job.request, value.text, commentary(value.phase))
      end
    end
  end

  local function started(id)
    job.turn = id
    if job.cancelled then return interrupt() end
    process.activity(job.request, 'waiting', 'model response')
  end

  function client.event(method, p)
    if not job or not job.running or p.threadId ~= session then return end
    local turn = p.turn
    if method == 'turn/started' and not job.turn then
      started(turn.id)
    elseif method == 'error' and job.turn and p.turnId == job.turn and not job.cancelled then
      local reason = models.category(p.error)
      if not p.willRetry then job.failure = reason end
      process.activity(job.request, p.willRetry and 'retrying' or 'failed', reason or 'Codex')
    elseif method == 'model/rerouted' and job.turn and p.turnId == job.turn and not job.cancelled then
      process.activity(job.request, 'rerouted', field(p.toModel) or 'model')
      if config.model and p.toModel ~= model then
        interrupt()
        return abandon('rerouted')
      end
    elseif method == 'item/started' and job.turn and p.turnId == job.turn and job.streams then
      if p.item.type == 'agentMessage' and p.item.id then
        job.streams[p.item.id] = { kind = commentary(p.item.phase) }
      end
    elseif method == 'item/agentMessage/delta' and job.turn and p.turnId == job.turn
        and job.streams and not job.cancelled and p.itemId then
      local stream = job.streams[p.itemId] or {}
      job.streams[p.itemId], stream.sent = stream, true
      process.output(job.request, p.delta, stream.kind)
    elseif method == 'item/completed' and job.turn and p.turnId == job.turn then
      item(p.item)
    elseif method == 'turn/completed' and turn.id == job.turn then
      if turn.status ~= 'completed' then
        return finish(models.category(turn.error) or job.failure or 'turn')
      end
      local owner = job
      for _, value in ipairs(turn.items or {}) do
        item(value)
        if job ~= owner then return end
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
    process.activity(req, 'sending', model or 'prompt')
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
      if err then return finish(models.category(err.data) or 'turn') end
      local id = result.turn.id
      if type(id) ~= 'string' or (job.turn and job.turn ~= id) then return client.reset('protocol') end
      if not job.turn then started(id) end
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
    if desired and server.threads[desired] and server.threads[desired] ~= client then desired = nil end
    if desired then
      server.threads[desired] = client
      params.threadId, params.excludeTurns = desired, true
    end
    process.activity(job.request, desired and 'resuming' or 'starting', 'thread')
    rpc(desired and 'thread/resume' or 'thread/start', params, function(result, err)
      if err then
        local reason = tostring(err.message):lower()
        if desired and (reason:find('not found', 1, true) or reason:find('no rollout', 1, true)) then
          server.threads[desired] = nil
          desired = nil
          return open_thread()
        end
        return finish(models.category(err.data) or 'session')
      end
      local id = result.thread.id
      if
        type(id) ~= 'string'
        or (desired and id ~= desired)
        or (server.threads[id] and server.threads[id] ~= client)
        or result.cwd ~= cwd
        or result.approvalPolicy ~= 'never'
        or result.sandbox.type ~= 'readOnly'
        or result.sandbox.networkAccess ~= false
      then
        return client.reset('isolation')
      end
      if model and result.model ~= model then return client.reset('model') end
      if tier and result.serviceTier ~= tier then return client.reset('fast') end
      if config.source and result.modelProvider ~= provider then return client.reset('route') end
      server.threads[id] = client
      session, desired = id, id
      submit()
    end)
  end

  local function choose_model(wanted, cursor)
    if not cursor then process.activity(job.request, 'checking', field(wanted) or 'default model') end
    local params = { modelProvider = provider, includeHidden = true, cursor = cursor }
    rpc('model/list', params, function(result, err)
      if err then return client.reset('models') end
      for _, entry in ipairs(result.data) do
        if (wanted and (entry.id == wanted or entry.model == wanted)) or (not wanted and entry.isDefault) then
          if config.effort then
            local match = false
            for _, opt in ipairs(entry.supportedReasoningEfforts or {}) do
              if opt.reasoningEffort == config.effort then match = true end
            end
            if not match then return client.reset('effort') end
          end
          if config.fast then
            tier = models.fast_tier(entry)
            if not tier then return client.reset('fast') end
          end
          model = entry.model
          return open_thread()
        end
      end
      if type(result.nextCursor) == 'string' and result.nextCursor ~= '' then
        job.pages = job.pages or {}
        if job.pages[result.nextCursor] then return client.reset('protocol') end
        job.pages[result.nextCursor] = true
        return choose_model(wanted, result.nextCursor)
      end
      client.reset('model')
    end)
  end

  function client.connected()
    process.activity(job.request, 'checking', 'configuration')
    rpc('config/read', { cwd = cwd, excludeOrigins = true }, function(result, cfg_err)
      if cfg_err then return client.reset('isolation') end
      local cfg = result.config
      settings = overrides(cfg)
      if not settings then return client.reset('isolation') end
      local function ready()
        if config.model or config.effort or config.fast then
          return choose_model(config.model or (type(cfg.model) == 'string' and cfg.model or nil))
        end
        open_thread()
      end
      if not config.source then return ready() end
      provider = type(cfg.model_provider) == 'string' and cfg.model_provider or 'openai'
      process.activity(job.request, 'checking', 'account')
      rpc('account/read', { refreshToken = false }, function(account, problem)
        if problem then return client.reset('account') end
        local source = models.source(provider, account)
        if not source then return client.reset('auth') end
        if source ~= config.source then return client.reset('route') end
        ready()
      end)
    end)
  end

  function a.fork() return adapter(server) end
  function a.start(opts)
    config = vim.tbl_extend('force', {}, opts)
    server.clients[client] = true
  end
  function a.resume(id) desired = id end
  function a.switch_project(root, id)
    if job then return false, 'busy' end
    local dir, err = process.workspace(root)
    if not dir then return false, err end
    detach()
    config.root, cwd, desired = root, dir, id
    return true
  end
  function a.capabilities()
    return { model = true, effort = true, compact = true, fast = true, history = true,
      structured = true, incremental = true }
  end

  function a.request(request, cb)
    if job then
      queued = process.queue(job, queued, function() a.request(request, cb) end, cb, request.id)
      return
    end
    if not config then return cb('stopped') end
    server.alive()
    job = { request = request, cb = cb, streams = request.on_output and {} or nil }
    if session then return submit() end
    if settings then return open_thread() end
    cwd = cwd or process.workspace(config.root)
    if not cwd then return finish('workspace') end
    process.activity(request, 'connecting', 'app-server')
    server.connect(client, cwd)
  end

  function a.cancel(id)
    if queued and queued.id == id then
      local cb = queued.cb
      queued = nil
      return cb('cancelled')
    end
    if not job or not job.request or job.request.id ~= id then return end
    if server.starting(client) then return finish('cancelled') end
    if process.interrupt(job, abandon) then interrupt() end
  end

  function a.compact(decisions, cb)
    if job then
      queued = process.queue(job, queued, function() a.compact(decisions, cb) end, cb)
      return
    end
    if not session or not server.alive() then return cb('session') end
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
    queued = nil
    if job and job.turn and not job.interrupting then interrupt() end
    server.clients[client] = nil
    detach()
    config, cwd, desired = nil, nil, nil
    finish('stopped')
    if not next(server.clients) then server.disconnect('stopped') end
    if next_job then next_job.cb('stopped') end
  end

  return a
end

function M.new() return adapter(transport()) end

return M
