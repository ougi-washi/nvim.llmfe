local http = require('ai_fe.providers.http')
local process = require('ai_fe.providers.process')
local M = {}

local deny = { action = '*', resource = '*', effect = 'deny' }

local function valid_id(id) return type(id) == 'string' and id:match('^[%w_-]+$') ~= nil end

local function select_model(config, models)
  local match
  for _, m in ipairs(models) do
    if
      m.enabled ~= false
      and (not config.model or config.model == m.providerID .. '/' .. m.id or config.model == m.id)
    then
      if match then return nil, 'model' end -- Ambiguous bare ID.
      match = m
    end
  end
  if not match then return nil, 'model' end
  local ref = { providerID = match.providerID, id = match.id, variant = config.effort }
  if not config.effort then return ref end
  for _, variant in ipairs(match.variants or {}) do
    if variant.id == config.effort then return ref end
  end
  return nil, 'effort'
end

-- Results arrive newest first. Require the acknowledged user message underneath
-- the assistant reply, otherwise an interrupted turn could replay an old patch.
local function proposal(messages, id)
  local answer
  for _, msg in ipairs(messages) do
    if msg.type == 'assistant' and not answer then answer = msg end
    if msg.type == 'user' then
      if msg.id ~= id or not answer then return 'stale' end
      if answer.error and answer.error ~= vim.NIL then return 'turn' end
      local text = {}
      for _, part in ipairs(answer.content) do
        if part.type == 'tool' then return 'permission' end
        if part.type == 'text' then text[#text + 1] = part.text end
      end
      if #text == 0 then return 'empty' end
      return nil, table.concat(text)
    end
  end
  return 'stale'
end

function M.new()
  local a = {}
  local config, cwd, proc, url, headers, desired, session, model
  local job, queued, cancel_http
  local serial = 0

  local function finish(err, value)
    local old, id = job, session
    if not old then return end
    process.settled(old)
    job = nil
    if old.cancelled then
      err, value = 'cancelled', nil
    end
    if queued then
      local next_job = queued
      queued = nil
      next_job.run()
    end
    old.cb(err, value, id)
  end

  local function disconnect(reason)
    if proc then proc:stop() end
    if cancel_http then cancel_http() end
    proc, session, url, headers, model, cancel_http = nil, nil, nil, nil, nil, nil
    finish(reason)
  end

  local function api(method, path, body, callback)
    serial = serial + 1
    local seq, old = serial, job
    cancel_http = http.request({
      url = url .. '/api/' .. path,
      headers = headers,
      timeout = config.timeout,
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

  local function wait(result, err)
    if err then return finish(err) end
    local id = result.data.id
    if not valid_id(id) then return disconnect('protocol') end
    job.admitted = true
    if job.cancelled then return interrupt() end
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
        api('GET', path .. '?order=desc&limit=16', nil, function(reply, read_err)
          if read_err then return finish(read_err) end
          finish(proposal(reply.data, id))
        end)
      end
    end)
  end

  local function submit()
    if job.cancelled then return finish('cancelled') end
    local req = job.request
    local text = table.concat({ req.system, vim.json.encode({ schema = req.schema }), req.prompt }, '\n')
    api('POST', 'session/' .. session .. '/prompt', { text = text }, wait)
  end

  local function open_session(switched)
    if job.cancelled then return finish('cancelled') end
    if desired and not valid_id(desired) then return finish('session') end
    local path = desired and 'session/' .. desired or 'session'
    local body
    if not desired then
      body = { permissions = { deny }, model = model, title = 'ai-fe', location = { directory = cwd } }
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
      session, desired = data.id, data.id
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

  -- /model is a snapshot and may initially contain only built-in providers.
  -- Retry discovery only. Never replay a user prompt.
  local function discover(delay)
    api('GET', config.model and 'model' or 'model/default', nil, function(result, err)
      if err then return disconnect(err) end
      local models = result.data
      if not config.model then models = type(models) == 'table' and { models } or {} end
      local selected, reason = select_model(config, models)
      if selected then
        model = selected
        return open_session()
      end
      if reason ~= 'model' or delay > math.min(1000, (config.timeout or 120000) / 3) then
        return disconnect(reason)
      end
      local old = job
      vim.defer_fn(function()
        if job ~= old then return end
        if job.cancelled then return disconnect('cancelled') end
        discover(delay * 2)
      end, delay)
    end)
  end

  local function ready(msg)
    if url or type(msg.url) ~= 'string' or not msg.url:match('^http://127%.0%.0%.1:%d+$') then
      return disconnect('url')
    end
    url = msg.url
    api('GET', 'info', nil, function(info, err)
      if err then return disconnect(err) end
      if not info.version:match('^2%.') then return disconnect('version') end
      if not config.model and not config.effort then return open_session() end
      discover(60)
    end)
  end

  local function connect()
    cwd = process.workspace(config.root)
    if not cwd then return finish('workspace') end
    local argv = vim.deepcopy(config.command or { 'opencode', 'serve' })
    vim.list_extend(argv, { '--stdio', '--hostname', '127.0.0.1', '--port', '0' })
    local password = vim.base64.encode(vim.uv.random(32))
    headers = { Authorization = 'Basic ' .. vim.base64.encode('opencode:' .. password) }
    local child, err
    child, err = process.spawn(argv, {
      cwd = cwd,
      env = {
        OPENCODE_PASSWORD = password,
        OPENCODE_DISABLE_PROJECT_CONFIG = '1',
        OPENCODE_DISABLE_CLAUDE_CODE = '1',
        OPENCODE_DISABLE_AUTOUPDATE = '1',
        OPENCODE_CONFIG_CONTENT = vim.json.encode({ permissions = { deny } }),
      },
      on_message = function(msg)
        if child == proc then ready(msg) end
      end,
      on_error = function(reason)
        if child == proc then disconnect(reason) end
      end,
      on_exit = function()
        if child == proc then disconnect('exit') end
      end,
    })
    if not child then return finish(err) end
    proc = child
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
  function a.capabilities() return { model = true, effort = true, compact = true, history = true } end

  function a.request(request, cb)
    if job then
      queued = process.queue(job, queued, function() a.request(request, cb) end, cb, request.id)
      return
    end
    job = { request = request, cb = cb }
    if session and proc:alive() then return submit() end
    if proc and proc:alive() and url then return open_session() end
    connect()
  end

  function a.cancel(id)
    if queued and queued.id == id then
      local cb = queued.cb
      queued = nil
      return cb('cancelled')
    end
    if not job or not job.request or job.request.id ~= id then return end
    if process.interrupt(job, config.timeout, disconnect) and job.admitted then interrupt() end
  end

  function a.compact(decisions, cb)
    if job then
      queued = process.queue(job, queued, function() a.compact(decisions, cb) end, cb)
      return
    end
    if not session or not proc:alive() then return cb('session') end
    job = { compact = true, cb = cb, decisions = decisions }
    api('POST', 'session/' .. session .. '/compact', vim.empty_dict(), wait)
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
