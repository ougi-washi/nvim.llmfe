local http = require('llmfe.providers.http')
local process = require('llmfe.providers.process')
local models = require('llmfe.providers.opencode_models')
local M = {}

local deny = { action = '*', resource = '*', effect = 'deny' }

function M.environment(password)
  return {
    OPENCODE_PASSWORD = password,
    OPENCODE_DISABLE_PROJECT_CONFIG = '1',
    OPENCODE_DISABLE_CLAUDE_CODE = '1',
    OPENCODE_DISABLE_AUTOUPDATE = '1',
    OPENCODE_CONFIG_CONTENT = vim.json.encode({ permissions = { deny } }),
  }
end

local function valid_id(id) return type(id) == 'string' and id:match('^[%w_-]+$') ~= nil end

local function select_model(config, entries)
  local match
  for _, m in ipairs(entries) do
    local id = models.id(m)
    if id and (not config.model or config.model == id) then
      match = m
      break
    end
  end
  if not match then return nil, 'missing' end
  local ref = { providerID = match.providerID, id = match.id, variant = config.effort }
  if not config.effort then return ref end
  for _, variant in ipairs(match.variants or {}) do
    if variant.id == config.effort then return ref end
  end
  return nil, 'effort'
end

-- Results arrive newest first. Require the acknowledged user message underneath
-- the assistant reply, otherwise an interrupted turn could replay an old patch.
local function proposal(messages, id, failure)
  local answer
  for _, msg in ipairs(messages) do
    if msg.type == 'idle' and not answer and msg.outcome ~= 'succeeded' then
      failure = models.category(msg.error) or failure or 'turn'
    end
    if msg.type == 'assistant' and not answer then answer = msg end
    if msg.type == 'user' then
      if msg.id ~= id then return 'stale' end
      if answer and answer.error and answer.error ~= vim.NIL then
        return models.category(answer.error) or failure or 'turn'
      end
      if failure then return failure end
      if not answer then return 'stale' end
      local text = {}
      for _, part in ipairs(answer.content) do
        if part.type == 'tool' then return 'permission' end
        if part.type == 'text' then text[#text + 1] = part.text end
      end
      if #text == 0 then return 'empty' end
      return nil, table.concat(text), answer.model
    end
  end
  return 'stale'
end

-- Forks share the authenticated server and its startup handshake. Each owns
-- its HTTP requests, workspace, model, cancellation and conversation.
local function new_server()
  local server = { clients = {}, sessions = {} }

  local function shutdown(reason)
    local child = server.proc
    if not child then return end
    if server.cancel then server.cancel() end
    if server.events then server.events() end
    server.events = nil
    server.proc, server.url, server.headers, server.cancel = nil, nil, nil, nil
    child:stop()
    -- Callbacks can immediately retry against a replacement server.
    for _, client in ipairs(vim.tbl_keys(server.clients)) do
      if client.proc == child then client.disconnect(reason) end
    end
  end

  -- One read-only event stream for the private server, shared by all
  -- forks. Its availability never gates submission or final validation.
  function server.subscribe()
    if server.events then return end
    local child = server.proc
    server.events = http.request({
      url = server.url .. '/api/event',
      headers = server.headers,
      method = 'GET',
      on_event = function(event)
        if server.proc ~= child or type(event.data) ~= 'table' then return end
        local owner = server.sessions[event.data.sessionID]
        if owner then owner.event(event.type, event.data) end
      end,
    }, function()
      if server.proc ~= child then return end
      server.events = nil
      for _, client in pairs(server.sessions) do
        client.progress('waiting', 'response · stream interrupted')
      end
    end)
  end

  function server.release(client)
    server.clients[client] = nil
    if not next(server.clients) then shutdown('stopped') end
  end

  function server.release_startup(reason)
    if not server.proc or server.url then return end
    -- A sibling awaiting the URL or /info still needs this handshake.
    for other in pairs(server.clients) do
      if other.proc == server.proc then return end
    end
    shutdown(reason)
  end

  function server.check()
    if server.proc and not server.proc:alive() then shutdown('exit') end
  end

  function server.abandon(client, reason)
    -- Replace an unresponsive child only when it is ours alone.
    if server.proc and vim.tbl_count(server.clients) == 1 then
      return shutdown(reason)
    end
    client.disconnect(reason)
  end

  function server.connect(client, cwd)
    if server.proc then
      client.proc = server.proc
      if server.url then return client.ready() end
      client.progress('waiting', 'OpenCode server')
      return
    end
    client.progress('starting', 'OpenCode server')
    local argv = require('llmfe.providers.command')('opencode')
    vim.list_extend(argv, { '--stdio', '--hostname', '127.0.0.1', '--port', '0' })
    local password = vim.base64.encode(vim.uv.random(32))
    local headers = { Authorization = 'Basic ' .. vim.base64.encode('opencode:' .. password) }
    local child, err
    local function ready(msg)
      if child ~= server.proc then return end
      if
        server.cancel
        or server.url
        or type(msg.url) ~= 'string'
        or not msg.url:match('^http://127%.0%.0%.1:%d+$')
      then
        return shutdown('url')
      end
      for waiting in pairs(server.clients) do
        if waiting.proc == child then waiting.progress('connecting', 'OpenCode server') end
      end
      server.cancel = http.request({
        url = msg.url .. '/api/info',
        headers = headers,
        method = 'GET',
      }, function(problem, info)
        if child ~= server.proc then return end
        server.cancel = nil
        if problem then return shutdown(problem) end
        if type(info) ~= 'table' or type(info.version) ~= 'string' or not info.version:match('^2%.') then
          return shutdown('version')
        end
        server.url, server.headers = msg.url, headers
        for _, waiting in ipairs(vim.tbl_keys(server.clients)) do
          if waiting.proc == child then waiting.ready() end
        end
      end)
    end
    child, err = process.spawn(argv, {
      cwd = cwd,
      env = M.environment(password),
      on_message = ready,
      -- Once the URL arrives, replies use HTTP exclusively.
      stdout_done = function() return server.cancel or server.url end,
      on_error = function(reason)
        if child == server.proc then shutdown(reason) end
      end,
      on_exit = function()
        if child == server.proc then shutdown('exit') end
      end,
    })
    if not child then return client.disconnect(err) end
    server.proc, client.proc = child, child
  end

  return server
end

local function adapter(server)
  local a, client = {}, {}
  server.clients[client] = true
  local config, cwd, desired, session, model
  local job, queued, cancel_http
  local serial = 0

  function client.progress(action, detail)
    if not job or job.cancelled or job.compact then return end
    if job.action == action and job.detail == detail and action ~= 'retrying' then return end
    job.action, job.detail = action, detail
    process.activity(job.request, action, detail)
  end

  local function output(owner, text)
    if type(text) ~= 'string' then return end
    owner.bytes = (owner.bytes or 0) + #text
    process.output(owner.request, text)
  end

  local function finish(err, value)
    local old, id = job, session
    if not old then return end
    process.settled(old)
    job = nil
    if old.cancelled then
      err, value = 'cancelled', nil
    elseif not err and value and old.request.on_output and (old.bytes or 0) < #value then
      -- The message endpoint may win the race with the final SSE chunk.
      output(old, value:sub((old.bytes or 0) + 1))
    end
    if queued then
      local next_job = queued
      queued = nil
      next_job.run()
    end
    old.cb(err, value, id)
  end

  local function release_session()
    if session then server.sessions[session] = nil end
    session = nil
  end

  local function disconnect(reason)
    serial = serial + 1
    if cancel_http then
      if server.url and job and job.interrupting and reason == 'stopped' then
        -- Let an in-flight interrupt reach the server when a fork stops.
        vim.defer_fn(cancel_http, 2500)
      else
        cancel_http()
      end
    end
    if server.url and session and job and job.submitted and not job.interrupting then
      -- Stopping one fork must interrupt its own turn without killing siblings.
      local cancel = http.request({
        url = server.url .. '/api/session/' .. session .. '/interrupt',
        headers = server.headers,
        method = 'POST',
      }, function() end)
      vim.defer_fn(cancel, 2500)
    end
    if job and job.submitted then desired = nil end
    release_session()
    client.proc, model, cancel_http = nil, nil, nil
    server.release_startup(reason)
    finish(reason)
  end
  client.disconnect = disconnect

  local function api(method, path, body, callback)
    serial = serial + 1
    local seq, old = serial, job
    cancel_http = http.request({
      url = server.url .. '/api/' .. path,
      headers = server.headers,
      method = method,
      body = body,
    }, function(err, result, status)
      if seq ~= serial or old ~= job then return end
      cancel_http = nil
      if not pcall(callback, result, err, status) then disconnect('protocol') end
    end)
  end

  local function interrupt()
    if job.interrupting then return end
    job.interrupting = true
    if cancel_http then cancel_http() end
    api('POST', 'session/' .. session .. '/interrupt', nil, function(_, err)
      if err then return disconnect('interrupt') end
      finish('cancelled')
    end)
  end

  local function status(action, reason)
    if action == 'failed' then job.failure = reason end
    client.progress(action, reason)
  end

  local function mismatch(actual)
    if not model or type(actual) ~= 'table' then return end
    local id, effort, err = models.route(model, actual)
    if not err then return end
    local detail = err == 'effort' and effort and (id .. ' · ' .. effort) or id
    return { reason = err, detail = detail or 'model' }
  end

  local function reject(route)
    client.progress('rerouted', route.detail)
    disconnect(route.reason)
  end

  -- The event stream can run ahead of the HTTP acknowledgement. Keep
  -- deltas private until the exact user message and assistant step match.
  function client.event(kind, data)
    if not job or not job.submitted or job.compact or job.cancelled then return end
    if kind == 'session.inbox.delivered' then
      job.delivery, job.message, job.early, job.pending = data.inboxID, nil, nil, nil
    elseif job.delivery and (kind == 'session.retry.scheduled' or kind == 'session.execution.failed') then
      local action = kind == 'session.retry.scheduled' and 'retrying' or 'failed'
      local reason = models.category(data.error) or 'turn'
      if not job.admitted then
        job.pending = { action, reason }
      elseif job.delivery == job.admitted then
        status(action, reason)
      end
    elseif kind == 'session.step.started' and job.delivery then
      job.message = data.assistantMessageID
      local issue = mismatch(data.model)
      if issue and not job.admitted then
        job.mismatches = job.mismatches or {}
        job.mismatches[job.delivery] = issue
      elseif issue and job.delivery == job.admitted then
        return reject(issue)
      end
    elseif kind == 'session.text.delta' and job.request.on_output
        and job.message and job.message == data.assistantMessageID
        and type(data.delta) == 'string' then
      if not job.admitted then
        job.early = job.early or {}
        job.early[#job.early + 1] = data.delta
      elseif job.delivery == job.admitted then
        output(job, data.delta)
      end
    end
  end

  local function wait(result, err)
    if err then return finish(err) end
    local id = result.data.id
    if not valid_id(id) then return disconnect('protocol') end
    job.admitted = id
    if job.cancelled then return interrupt() end
    if job.mismatches and job.mismatches[id] then return reject(job.mismatches[id]) end
    job.mismatches = nil
    client.progress('waiting', 'model response')
    if job.pending and job.delivery == id then status(unpack(job.pending)) end
    if job.early and job.delivery == id then
      local owner = job
      output(job, table.concat(job.early))
      if job ~= owner or owner.cancelled then return end
    end
    job.early = nil
    api('POST', 'experimental/session/' .. session .. '/wait', nil, function(_, wait_err)
      if wait_err then return disconnect(wait_err) end
      local path = 'session/' .. session .. '/message'
      if job.compact then
        api('GET', path .. '/' .. id, nil, function(reply, read_err)
          if read_err then return finish(read_err) end
          if reply.data.type ~= 'compaction' or reply.data.status ~= 'completed' then
            return finish('compact')
          end
          -- V2 prioritizes compaction over its inbox. Enqueue decisions only
          -- *after* compaction, or the agent starts another paid generation.
          api(
            'POST',
            'session/' .. session .. '/synthetic',
            { text = job.decisions, resume = false },
            function(_, record_err) finish(record_err) end
          )
        end)
      else
        api('GET', path .. '?order=desc', nil, function(reply, read_err)
          if read_err then return finish(read_err) end
          local reason, value, reported = proposal(reply.data, id, job.failure)
          local issue = mismatch(reported)
          if issue then return reject(issue) end
          finish(reason, value)
        end)
      end
    end)
  end

  local function submit()
    if job.cancelled then return finish('cancelled') end
    local req = job.request
    if model or req.on_output or req.on_activity then server.subscribe() end
    local text = table.concat({ req.system, vim.json.encode({ schema = req.schema }), req.prompt }, '\n')
    job.submitted = true
    client.progress('sending', models.id(model) or 'prompt')
    api('POST', 'session/' .. session .. '/prompt', { text = text }, wait)
  end

  local function open_session(switched)
    if job.cancelled then return finish('cancelled') end
    if desired and not valid_id(desired) then return finish('session') end
    local path = desired and 'session/' .. desired or 'session'
    client.progress(desired and 'resuming' or 'opening', 'session')
    local body
    if not desired then
      body = { permissions = { deny }, model = model, title = 'llmfe', location = { directory = cwd } }
    end
    api(desired and 'GET' or 'POST', path, body, function(reply, err, status)
      if desired and status == 404 then
        desired = nil
        return open_session()
      end
      if err then return finish(err) end
      local data = reply.data
      local rules = data.permissions or {}
      if
        not valid_id(data.id)
        or (desired and desired ~= data.id)
        or not vim.deep_equal(rules[#rules], deny)
        or not data.location
        or data.location.directory ~= cwd
      then
        return disconnect('isolation')
      end
      if
        model and (not data.model or model.id ~= data.model.id or model.providerID ~= data.model.providerID)
      then
        return disconnect('model')
      end
      local owner = server.sessions[data.id]
      if owner and owner ~= client then
        if not desired then return disconnect('isolation') end
        desired = nil
        return open_session()
      end
      session, desired, server.sessions[data.id] = data.id, data.id, client
      if model and model.variant and model.variant ~= data.model.variant then
        if switched then return disconnect('effort') end
        return api('POST', 'session/' .. session .. '/model', { model = model }, function(_, model_err)
          if model_err then return disconnect('effort') end
          open_session(true)
        end)
      end
      submit()
    end)
  end

  -- /model can return the same partial snapshot for as long as plugins
  -- are loading. For a location-scoped catalog, OpenCode publishes plugin
  -- results after activation. Re-read the catalog once they are available.
  local function discover(settled, pages, cursor)
    local path = config.model and 'model' or 'model/default'
    if cursor then path = path .. '?cursor=' .. vim.uri_encode(cursor) end
    api('GET', path, nil, function(result, err)
      if err then return disconnect(err) end
      local entries = result.data
      if not config.model then entries = type(entries) == 'table' and { entries } or {} end
      if not vim.islist(entries) then return disconnect('protocol') end
      local selected, reason = select_model(config, entries)
      if selected then
        model = selected
        return open_session()
      end
      if reason ~= 'missing' then return disconnect(reason) end
      local more = result.cursor and result.cursor.next
      if type(more) == 'string' and more ~= '' then
        pages = pages or {}
        if pages[more] then return disconnect('protocol') end
        pages[more] = true
        return discover(settled, pages, more)
      end
      if settled or not result.location then return disconnect('model') end
      local old = job
      api('GET', 'plugin', nil, function(plugins, issue)
        if issue then return disconnect(issue) end
        if not vim.islist(plugins.data) then return disconnect('protocol') end
        if #plugins.data == 0 and plugins.location and plugins.location.directory == cwd then
          client.progress('waiting', 'OpenCode plugins')
          return vim.defer_fn(function()
            if job == old then discover() end
          end, 250)
        end
        discover(true)
      end)
    end)
  end

  function client.ready()
    if job.cancelled then return finish('cancelled') end
    if config.model or job.request.on_output or job.request.on_activity then server.subscribe() end
    if model or (not config.model and not config.effort) then return open_session() end
    client.progress('checking', config.model or 'default model')
    discover()
  end

  function a.fork() return adapter(server) end
  function a.start(opts)
    server.clients[client] = true
    config = opts
  end

  function a.resume(id) desired = id end
  function a.switch_project(root, id)
    if job then return false, 'busy' end
    local dir, err = process.workspace(root)
    if not dir then return false, err end
    release_session()
    cwd, desired = dir, id
    return true
  end
  function a.capabilities() return { model = true, effort = true, compact = true, history = true } end

  function a.request(request, cb)
    if not server.clients[client] then return cb('stopped') end
    if job then
      queued = process.queue(job, queued, function() a.request(request, cb) end, cb, request.id)
      return
    end
    server.check()
    job = { request = request, cb = cb }
    if session then return submit() end
    cwd = cwd or process.workspace(config.root)
    if not cwd then return finish('workspace') end
    server.connect(client, cwd)
  end

  function a.cancel(id)
    if queued and queued.id == id then
      local cb = queued.cb
      queued = nil
      return cb('cancelled')
    end
    if not job or not job.request or job.request.id ~= id then return end
    if not job.submitted then return disconnect('cancelled') end
    if process.interrupt(job, function(reason) server.abandon(client, reason) end) and job.admitted then
      interrupt()
    end
  end

  function a.compact(decisions, cb)
    if job then
      queued = process.queue(job, queued, function() a.compact(decisions, cb) end, cb)
      return
    end
    server.check()
    if not session then return cb('session') end
    job = { compact = true, cb = cb, decisions = decisions, submitted = true }
    api('POST', 'session/' .. session .. '/compact', vim.empty_dict(), wait)
  end

  function a.stop()
    local next_job = queued
    queued, desired, cwd = nil, nil, nil
    server.release(client)
    disconnect('stopped')
    if next_job then next_job.cb('stopped') end
  end

  return a
end

function M.new() return adapter(new_server()) end

return M
