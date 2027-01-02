-- One private OpenCode v2 server per isolated workspace. The conversation can
-- survive a process restart. Only an explicit session ID resumes a turn.
local http = require('llmfe.providers.http')
local process = require('llmfe.providers.process')
local inputs = require('llmfe.providers.native_opencode_inputs')
local models = require('llmfe.providers.opencode_models')
local category = models.category
local Adapter, Turn = {}, {}
Adapter.__index, Turn.__index = Adapter, Turn

local function valid(id) return type(id) == 'string' and id:match('^[%w_-]+$') ~= nil end
local function str(s) return type(s) == 'string' and s ~= '' and s or nil end

-- Two first-time OpenCode processes can race the same SQLite migrations.
-- Gate just the first handshake. Every server and turn remains independent.
local booting, initialized, waiting = nil, false, {}
local function start(job)
  if not pcall(job.adapter.start, job.adapter, job) then job:finish('provider') end
end

local function release(job, ready)
  waiting[job] = nil
  if job ~= booting then return end
  booting, initialized = nil, ready
  local queue = waiting
  waiting = {}
  for other in pairs(queue) do
    vim.schedule(function() start(other) end)
  end
end

function Turn:emit(event)
  if self.adapter.job ~= self then return false end
  local ok, accepted = pcall(self.notify, event)
  return ok and accepted ~= false
end

function Turn:progress(action, detail)
  if self.action == action and self.detail == detail then return end
  self.action, self.detail = action, detail
  self:emit({ kind = 'activity', action = action, detail = detail })
end

function Turn:finish(err, text)
  local a = self.adapter
  if a.job ~= self then return end
  a.job = nil
  release(self, false)
  for _, cancel in pairs(self.pending) do
    cancel()
  end
  if err or not self.request then a:disconnect() end
  if not self.request then return self.done(err, text) end
  self.done(err, { text = text or '', session_id = self.session })
end

-- The stream, blocking wait, permission replies and recovery requests can
-- all be in flight at once. Late callbacks never belong to the next turn.
function Turn:api(method, path, body, callback, stream)
  local a, token = self.adapter, {}
  if a.job ~= self then return end
  self.pending[token] = http.request({
    method = method,
    url = a.url .. '/api/' .. path,
    body = body,
    headers = a.headers,
    on_event = stream and function(event)
      if a.job == self and self.pending[token] then stream(event) end
    end,
  }, function(err, result, status)
    self.pending[token] = nil
    if a.job ~= self then return end
    if not pcall(callback, err, result, status) then self:finish('protocol') end
  end)
end

local actions = {
  read = 'reading',
  edit = 'editing',
  write = 'editing',
  apply_patch = 'editing',
  grep = 'searching',
  glob = 'searching',
  websearch = 'searching',
  webfetch = 'reading',
  subagent = 'agent',
  task = 'agent',
  question = 'asking',
}

function Turn:tool(who, name, input)
  local root, path = self.adapter.config.root, str(input.path)
  if path then
    if not vim.startswith(path, '/') then path = vim.fs.joinpath(root, path) end
    path = vim.fs.relpath(root, vim.fs.normalize(path))
  end
  local action = actions[name] or 'running'
  local detail = path or (str(input.path) and vim.fs.basename(input.path))
  if action == 'agent' then
    detail = str(input.description) or str(input.agent)
  elseif action == 'searching' then
    detail = str(input.pattern) or str(input.query) or path
  elseif name == 'shell' or name == 'bash' then
    detail = str(input.description) or str(input.command)
  end
  self:emit({ kind = 'activity', action = action, detail = detail or name, path = path, actor = who.actor })
end

function Turn:child(id)
  if valid(id) and not self.sessions[id] then self.sessions[id] = { actor = 'agent' } end
end

function Turn:route(model)
  local id, effort, err = models.route(self.adapter.model, model)
  if not id then return self:finish(err) end
  if not err and self.current == id and (not effort or self.effort == effort) then return end
  self.current, self.effort = id, effort
  local config = self.adapter.config
  self:emit({
    kind = 'model',
    model = id,
    source = models.source(model.providerID, config.model == id and config.source or nil),
    effort = effort,
  })
  if err then self:finish(err) end
end

function Turn:event(kind, data)
  if kind == 'session.created' and self.sessions[data.parentID] then
    return self:child(data.sessionID)
  elseif kind == 'experimental.job.updated' then
    local info = data.info
    if info and self.sessions[info.sessionID] then self:child(info.childSessionID) end
    return
  elseif kind == 'form.created' then
    data = data.form
  end
  local who = self.sessions[data.sessionID]
  if not who then return end
  if kind == 'session.inbox.delivered' and not who.actor then
    if data.inboxID == self.admitted then self.entered = true end
    return
  end
  if not self.entered then return end
  if
    kind == 'session.inbox.enqueued'
    and not who.actor
    and data.item
    and data.item.type == 'user'
    and data.inboxID ~= self.admitted
  then
    return self:finish('stale')
  elseif kind == 'permission.asked' then
    inputs.open(self, 'permission', data)
  elseif kind == 'form.created' then
    inputs.open(self, 'form', data)
  elseif kind == 'permission.replied' or kind == 'form.replied' or kind == 'form.cancelled' then
    local id = data.requestID or data.id
    if not id then return end
    local ticket = self.prompts[id]
    if type(ticket) == 'table' and ticket.dismiss then ticket.dismiss() end
    self.prompts[id] = true
  elseif kind == 'session.step.started' then
    who.message, who.tools = data.assistantMessageID, {}
    if not who.actor and type(data.model) == 'table' then self:route(data.model) end
  elseif kind == 'session.retry.scheduled' or kind == 'session.execution.failed' then
    local action = kind == 'session.retry.scheduled' and 'retrying' or 'failed'
    local detail = category(data.error)
    if not who.actor and action == 'failed' then self.failure = detail end
    if detail == 'connect' then detail = 'connection failed' end
    if detail == 'auth' then detail = 'sign in · /connect' end
    self:emit({ kind = 'activity', action = action, detail = detail or 'OpenCode', actor = who.actor })
  elseif kind == 'session.compaction.started' then
    self:emit({ kind = 'activity', action = 'running', detail = 'compaction', actor = who.actor })
  elseif not who.message or data.assistantMessageID ~= who.message then
    return
  elseif kind == 'session.tool.input.started' then
    who.tools[data.id] = data.name
  elseif kind == 'session.tool.called' then
    self:tool(who, who.tools[data.id] or 'tool', data.input or {})
  elseif kind == 'session.tool.success' or kind == 'session.tool.failed' then
    if kind == 'session.tool.failed' then
      self:emit({
        kind = 'activity',
        action = 'failed',
        detail = who.tools[data.id] or 'tool',
        actor = who.actor,
      })
    end
    self:emit({ kind = 'checkpoint' })
  elseif not who.actor and (kind == 'session.text.delta' or kind == 'session.text.ended') then
    -- Only the primary assistant's public text is output. Tool payloads,
    -- reasoning and subagent reports never become part of the answer.
    local key = data.ordinal or 0
    local parts = self.sent[who.message] or {}
    self.sent[who.message] = parts
    local sent = parts[key] or 0
    local text = kind == 'session.text.delta' and data.delta or (data.text or ''):sub(sent + 1)
    if str(text) then
      parts[key] = sent + #text
      self:emit({ kind = 'message', text = text })
    end
  end
end

function Turn:jobs(callback)
  local query = 'experimental/job?sessionID=' .. self.session .. '&descendants=true&status=running'
  self:api('GET', query, nil, function(err, result)
    if err then return self:finish(err) end
    if not vim.islist(result.data) then return self:finish('protocol') end
    local child
    for _, item in ipairs(result.data) do
      if valid(item.childSessionID) then
        self:child(item.childSessionID)
        child = child or item.childSessionID
      end
    end
    callback(#result.data > 0, child)
  end)
end

-- A dropped SSE connection must not strand a permission or question asked
-- during the gap. Re-list pending interactions for this session tree only.
function Turn:recover()
  self.entered = true
  self:jobs(function()
    for id in pairs(self.sessions) do
      for _, kind in ipairs({ 'permission', 'form' }) do
        self:api('GET', 'session/' .. id .. '/' .. kind, nil, function(err, result, status)
          if err and status == 404 and id ~= self.session then return end
          if err then return self:finish(err) end
          for _, item in ipairs(result.data) do
            if item.sessionID == id then inputs.open(self, kind, item) end
          end
        end)
      end
    end
  end)
end

-- Require the matching user message under the final assistant turn. Native
-- tools can span any number of intermediate messages or paginated responses.
function Turn:result(cursor)
  local query = cursor and 'cursor=' .. vim.uri_encode(cursor) or 'order=desc'
  self:api('GET', 'session/' .. self.session .. '/message?' .. query, nil, function(err, reply)
    if err then return self:finish(err) end
    for _, msg in ipairs(reply.data) do
      if not self.answer and msg.type == 'idle' and msg.outcome ~= 'succeeded' then
        return self:finish(self.failure or category(msg.error) or 'turn')
      elseif not self.answer and msg.type == 'assistant' then
        if msg.error and msg.error ~= vim.NIL then return self:finish(category(msg.error) or 'turn') end
        local parts = {}
        for _, part in ipairs(msg.content) do
          if part.type == 'text' then parts[#parts + 1] = part.text end
        end
        self.answer = { id = msg.id, model = msg.model, text = table.concat(parts) }
      elseif msg.type == 'user' then
        local answer = self.answer
        if msg.id ~= self.admitted or not answer then return self:finish('stale') end
        if type(answer.model) == 'table' then
          self:route(answer.model)
          if self.adapter.job ~= self then return end
        end
        local sent = 0
        for _, size in pairs(self.sent[answer.id] or {}) do
          sent = sent + size
        end
        if sent < #answer.text then self:emit({ kind = 'message', text = answer.text:sub(sent + 1) }) end
        return self:finish(nil, answer.text)
      end
    end
    local next_page = reply.cursor and str(reply.cursor.next)
    if not next_page or #reply.data == 0 or self.pages[next_page] then return self:finish('stale') end
    self.pages[next_page] = true
    self:result(next_page)
  end)
end

-- A parent can reach idle before its subagents. A completed background job
-- wakes the parent with a synthetic message, so also check for its new turn.
function Turn:wait(child)
  self:api('POST', 'experimental/session/' .. (child or self.session) .. '/wait', nil, function(err)
    if err then return self:finish(err) end
    if child then return self:wait() end
    self:jobs(function(running, agent)
      -- Use the child session's own long poll for delegated work. Standalone
      -- background commands have no corresponding session to wait on.
      if agent then return self:wait(agent) end
      if running then
        return vim.defer_fn(function() self:wait() end, 250)
      end
      self:api('GET', 'session/active', nil, function(problem, result)
        if problem then return self:finish(problem) end
        if result.data[self.session] then return self:wait() end
        self:result()
      end)
    end)
  end)
end

function Turn:submit()
  self.early = {}
  self:progress('sending', models.id(self.adapter.model))
  self:api(
    'POST',
    'session/' .. self.session .. '/prompt',
    { text = self.request.prompt },
    function(err, reply)
      if err then return self:finish(err) end
      local msg = reply.data
      if not valid(msg.id) or msg.sessionID ~= self.session then return self:finish('protocol') end
      self.admitted = msg.id
      self:progress('waiting', 'model response')
      for _, event in ipairs(self.early) do
        self:event(event.type, event.data)
        if self.adapter.job ~= self then return end
      end
      self.early = nil
      if self.reconnect then self:recover() end
      self:wait()
    end
  )
end

function Turn:subscribe()
  local connected
  self:progress(self.admitted and 'reconnecting' or 'connecting', 'events')
  self:api('GET', 'event', nil, function(err, _, status)
    if not connected or err == 'protocol' or err == 'json' or status and status >= 400 then
      return self:finish(err or 'stream')
    end
    vim.defer_fn(function() self:subscribe() end, 100)
  end, function(event)
    if event.type == 'server.connected' then
      connected = true
      if self.admitted then
        self:progress('waiting', 'model response')
        return self:recover()
      end
      if self.early then
        self.reconnect = true
        return
      end
      return self:submit()
    end
    if not connected or type(event.data) ~= 'table' then return end
    if vim.startswith(event.type, 'session.reasoning.') then return end
    if self.early then
      self.early[#self.early + 1] = event
    elseif self.admitted then
      self:event(event.type, event.data)
    end
  end)
end

local function readonly_rules()
  local rules = {}
  for _, action in ipairs({ 'edit', 'write', 'shell', 'bash', 'execute', 'apply_patch' }) do
    rules[#rules + 1] = { action = action, resource = '*', effect = 'deny' }
  end
  return rules
end

function Turn:open(id, switched)
  local config, model = self.adapter.config, self.adapter.model
  if id and not valid(id) then return self:finish('session') end
  local path = id and 'session/' .. id or 'session'
  self:progress(id and 'resuming' or 'opening', 'session')
  local body
  if not id then
    body = {
      title = 'llmfe',
      location = { directory = config.root },
      model = model,
      permissions = config.readonly and readonly_rules() or nil,
      metadata = { llmfe = config.readonly and 'review' or 'native' },
    }
  end
  self:api(id and 'GET' or 'POST', path, body, function(err, reply, status)
    if id and not switched and status == 404 then return self:open() end
    if err then return self:finish(err) end
    local data = reply.data
    if
      not valid(data.id)
      or (id and id ~= data.id)
      or data.parentID
      or not data.location
      or data.location.directory ~= config.root
      or not data.metadata
      or data.metadata.llmfe ~= (config.readonly and 'review' or 'native')
      or (config.readonly and not vim.deep_equal(data.permissions, readonly_rules()))
    then
      return self:finish('isolation')
    end
    if
      model
      and (
        not data.model
        or data.model.id ~= model.id
        or data.model.providerID ~= model.providerID
        or (model.variant and model.variant ~= data.model.variant)
      )
    then
      if switched then return self:finish(model.variant and 'effort' or 'model') end
      return self:api('POST', 'session/' .. data.id .. '/model', { model = model }, function(problem)
        if problem then return self:finish(problem) end
        self:open(data.id, true)
      end)
    end
    self.session = data.id
    self.sessions[data.id] = {}
    self:route(data.model)
    self:subscribe()
  end)
end

-- The v2 server starts answering requests before it has activated the
-- location's built-in plugins. During startup even model/default can be
-- null. Wait on the small activation list, not the entire model catalog.
function Turn:activation()
  self:progress('waiting', 'OpenCode plugins')
  self:api('GET', 'plugin', nil, function(problem, plugins)
    if problem then return self:finish(problem) end
    if not vim.islist(plugins.data) then return self:finish('protocol') end
    if plugins.location and plugins.location.directory ~= self.adapter.config.root then
      return self:finish('workspace')
    end
    if #plugins.data == 0 and plugins.location then
      return vim.defer_fn(function() self:activation() end, 100)
    end
    self:discover(true)
  end)
end

function Turn:list(endpoint, done)
  local data, pages = {}, {}
  local function receive(err, result)
    if err then return self:finish(err) end
    if not vim.islist(result.data) then return self:finish('protocol') end
    vim.list_extend(data, result.data)
    local cursor = result.cursor and str(result.cursor.next)
    if not cursor then return done(data) end
    if pages[cursor] then return self:finish('protocol') end
    pages[cursor] = true
    self:api('GET', endpoint .. '?cursor=' .. vim.uri_encode(cursor), nil, receive)
  end
  self:api('GET', endpoint, nil, receive)
end

function Turn:catalog()
  self:progress('reading', 'models')
  self:list('provider', function(providers)
    self:list('model', function(items)
      self:api('GET', 'model/default', nil, function(err, result)
        if err then return self:finish(err) end
        local catalog, problem = models.catalog(providers, items, result.data)
        self:finish(problem, catalog)
      end)
    end)
  end)
end

function Turn:discover(settled)
  local a = self.adapter
  local config = a.config
  if not self.request then
    if not settled then return self:activation() end
    return self:catalog()
  end
  local desired = not config.readonly and self.request.session_id or nil
  if a.model then return self:open(desired) end
  if not config.model and not settled then return self:activation() end
  self:progress('checking', config.model or 'default model')
  local function select_model(items)
    local match
    for _, m in ipairs(items) do
      local id = models.id(m)
      if id and (not config.model or config.model == id) then
        match = m
        break
      end
    end
    if not match then
      if settled then return self:finish('model') end
      return self:activation()
    end
    if
      config.effort and not vim.iter(match.variants or {}):any(function(v) return v.id == config.effort end)
    then
      return self:finish('effort')
    end
    a.model = { providerID = match.providerID, id = match.id, variant = config.effort }
    self:open(desired)
  end
  if config.model then return self:list('model', select_model) end
  self:api('GET', 'model/default', nil, function(err, result)
    if err then return self:finish(err) end
    select_model({ result.data })
  end)
end

function Adapter:disconnect()
  local proc = self.proc
  self.proc, self.url, self.headers, self.model = nil, nil, nil, nil
  if proc then proc:stop() end
end

function Adapter:start(job)
  if self.job ~= job then return end
  local config = self.config
  if config.fast then return job:finish('fast') end
  if self.proc and self.proc:alive() then return job:discover() end
  if not config.wrap then return job:finish('isolation') end
  if not initialized then
    if booting then
      waiting[job] = true
      job:progress('waiting', 'OpenCode startup')
      return
    end
    booting = job
  end
  local args = require('llmfe.providers.command')('opencode')
  vim.list_extend(args, { '--stdio', '--hostname', '127.0.0.1', '--port', '0' })
  local argv, problem = config.wrap(args)
  if not argv then return job:finish(problem or 'isolation') end
  job:progress('starting', 'OpenCode server')
  if self.job ~= job then return end
  local password = vim.base64.encode(vim.uv.random(32))
  self.headers = { Authorization = 'Basic ' .. vim.base64.encode('opencode:' .. password) }
  local proc, err
  local function stop(reason)
    if self.proc ~= proc then return end
    if self.job then
      self.job:finish(reason)
    else
      self:disconnect()
    end
  end
  proc, err = process.spawn(argv, {
    cwd = config.root,
    group = true,
    env = config.environment and config.environment(password)
      or { OPENCODE_PASSWORD = password, OPENCODE_DISABLE_AUTOUPDATE = '1' },
    on_message = function(msg)
      if self.proc ~= proc then return end
      if self.url or not str(msg.url) or not msg.url:match('^http://127%.0%.0%.1:%d+$') then
        return stop('url')
      end
      self.url = msg.url
      local owner = self.job
      owner:progress('connecting', 'OpenCode server')
      owner:api('GET', 'info', nil, function(issue, info)
        if issue then return owner:finish(issue) end
        if not str(info.version) or not info.version:match('^2%.') then return owner:finish('version') end
        release(owner, true)
        owner:discover()
      end)
    end,
    stdout_done = function() return self.url end,
    on_exit = function() stop('exit') end,
    on_error = stop,
  })
  if not proc then return job:finish(err) end
  self.proc = proc
end

function Adapter:catalog(done, notify)
  return self:run(nil, notify or function() end, done)
end

function Adapter:run(request, notify, done)
  if self.closed or self.job then
    local err = self.closed and 'closed' or 'busy'
    vim.schedule(function() done(err) end)
    return function() end
  end
  local job = setmetatable({
    adapter = self,
    request = request,
    notify = notify,
    done = done,
    pending = {},
    sessions = {},
    prompts = {},
    sent = {},
    pages = {},
  }, Turn)
  self.job = job
  vim.schedule(function() start(job) end)
  -- Each adapter owns its entire server process group, including any
  -- native subagents. Cancellation never waits for an HTTP acknowledgement.
  return function() job:finish('cancelled') end
end

function Adapter:close()
  self.closed = true
  if self.job then self.job:finish('cancelled') end
  self:disconnect()
end

local M = {}
function M.new(config) return setmetatable({ config = config }, Adapter) end
return M
