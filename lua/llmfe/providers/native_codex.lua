-- One app-server per isolated agent workspace. Native tools own the work,
-- the editor owns approval UI and reconstructs edits from the workspace.
local process = require('llmfe.providers.process')
local models = require('llmfe.providers.codex_models')
local field = require('llmfe.providers.model_field')
local Adapter, Turn = {}, {}
Adapter.__index, Turn.__index = Adapter, Turn

local function str(s) return type(s) == 'string' and s ~= '' and s or nil end
local function list(t) return vim.islist(t) and t or {} end

local function relative(root, path)
  if not str(path) then return end
  if not vim.startswith(path, '/') then path = vim.fs.joinpath(root, path) end
  return vim.fs.relpath(root, vim.fs.normalize(path))
end

function Turn:emit(event)
  if self.adapter.job ~= self then return false end
  local ok, handled = pcall(self.notify, event)
  return ok and handled ~= false
end

function Turn:status(action, detail) self:emit({ kind = 'activity', action = action, detail = detail }) end

function Turn:finish(err, catalog)
  local a = self.adapter
  if a.job ~= self then return end
  a.job = nil
  if err or not self.request then a:disconnect() end
  if not self.request then return self.done(err, catalog) end
  self.done(err, { session_id = self.thread, text = self.final or '' })
end

function Turn:send(frame)
  if self.adapter.job ~= self then return end
  local ok, err = self.adapter.proc:send(frame)
  if not ok then self:finish(err) end
  return ok
end

function Turn:rpc(method, params, callback)
  local a = self.adapter
  a.seq = a.seq + 1
  self.pending[a.seq] = callback
  self:send({ id = a.seq, method = method, params = params })
end

local function activity(job, who, id, action, detail, path, status)
  if status == 'failed' or status == 'declined' then detail = detail .. ' · ' .. status end
  -- App-server repeats the same operation at start, completion and
  -- occasionally in the closing turn. Keep new details and failures.
  if id then
    local seen, key = who.shown[id] or {}, path or action
    if seen[key] == detail then return end
    seen[key], who.shown[id] = detail, seen
  end
  job:emit({
    kind = 'activity',
    action = action,
    detail = detail,
    path = path,
    actor = who.agent and 'agent' or nil,
    status = status,
  })
end

-- Only display public assistant messages. Arguments, shell output, raw
-- response items, tool payloads and private reasoning are separate channels.
local function message(job, who, id, text, phase, delta)
  if who.agent or not str(text) then return end
  if str(phase) and phase ~= 'commentary' and phase ~= 'partial_answer' and phase ~= 'final_answer' then
    return
  end
  local sent = who.bytes[id] or 0
  if not delta and (not str(phase) or phase == 'final_answer') then job.final = text end
  local next_text = delta and text or text:sub(sent + 1)
  if next_text ~= '' then
    who.bytes[id] = sent + #next_text
    job:emit({ kind = 'message', text = next_text })
  end
end

local function command(job, who, item)
  local actions = list(item.commandActions)
  local function show(action, detail, path) activity(job, who, item.id, action, detail, path, item.status) end
  for _, part in ipairs(actions) do
    if part.type == 'read' or part.type == 'listFiles' then
      local path = relative(job.adapter.config.root, part.path)
      show('reading', path or str(part.name) or 'files', path)
    elseif part.type == 'search' then
      show('searching', str(part.query) or 'files', relative(job.adapter.config.root, part.path))
    else
      show('running', str(part.command) or str(item.command) or 'command')
    end
  end
  if #actions == 0 then show('running', str(item.command) or 'command') end
end

function Turn:child(id, status, snapshot)
  if not str(id) or id == self.thread then return end
  local child = self.threads[id] or { agent = true }
  if snapshot and child.finished then return end
  self.threads[id] = child
  if status then
    child.active = status == 'pendingInit' or status == 'running' or status == 'started' or status == 'active'
    child.finished = not child.active
    if not child.active then child.turn = nil end
  end
end

-- The lead can answer before a delegated edit finishes. Child turn and
-- thread notifications remain authoritative even after the lead's answer.
function Turn:settled()
  if not self.answered then return end
  for _, who in pairs(self.threads) do
    if who.turn or who.active then return end
  end
  self:finish()
end

function Turn:changes(who, id, changes, status)
  local paths = {}
  for _, change in ipairs(list(changes)) do
    local path = relative(self.adapter.config.root, change.path)
    paths[#paths + 1] = change.path
    activity(self, who, id, 'editing', path or 'file', path, status)
  end
  if id and #paths > 0 then who.actions[id] = table.concat(paths, '\n') end
end

function Turn:item(who, item, complete, snapshot)
  local id, kind = item.id, item.type
  if not str(id) or who.completed[id] then return end
  if complete then who.completed[id] = true end
  if kind == 'agentMessage' then
    who.phases[id] = str(item.phase) or who.phases[id]
    if complete then message(self, who, id, item.text, who.phases[id]) end
    return
  elseif kind == 'commandExecution' then
    who.actions[id] = str(item.command)
    command(self, who, item)
  elseif kind == 'fileChange' then
    self:changes(who, id, item.changes, item.status)
  elseif kind == 'collabAgentToolCall' then
    for _, child in ipairs(list(item.receiverThreadIds)) do
      local state = type(item.agentsStates) == 'table' and item.agentsStates[child]
      self:child(child, state and state.status, snapshot)
    end
    activity(self, who, id, 'agent', str(item.tool) or 'agent', nil, item.status)
  elseif kind == 'subAgentActivity' then
    self:child(item.agentThreadId, item.kind ~= 'interacted' and item.kind or nil, snapshot)
    local detail = str(item.agentPath) or 'agent'
    if str(item.kind) then detail = detail .. ' · ' .. item.kind end
    activity(self, who, id, 'agent', detail)
  elseif kind == 'mcpToolCall' then
    activity(
      self,
      who,
      id,
      'running',
      (str(item.server) or 'mcp') .. '/' .. (str(item.tool) or 'tool'),
      nil,
      item.status
    )
  elseif kind == 'webSearch' then
    activity(self, who, id, 'searching', str(item.query) or 'web')
  elseif kind == 'contextCompaction' then
    activity(self, who, id, 'running', 'compacting')
  else
    return
  end
  if complete then self:emit({ kind = 'checkpoint' }) end
end

local function question(ask, questions, finish)
  local answers = vim.empty_dict()
  local function next_question(i)
    local q = questions[i]
    if not q then return finish({ answers = answers }) end
    if q.isSecret then return next_question(i + 1) end
    local choices, options = {}, list(q.options)
    for j, option in ipairs(options) do
      choices[j] = option.label .. (str(option.description) and ' · ' .. option.description or '')
    end
    local title = str(q.header) or 'Codex'
    if q.isOther and #choices > 0 then choices[#choices + 1] = 'Other…' end
    local function submit(answer)
      if type(answer) == 'number' and options[answer] then answer = options[answer].label end
      if str(answer) then answers[q.id] = { answers = { answer } } end
      next_question(i + 1)
    end
    ask('question', title, q.question, #choices > 0 and choices or nil, function(answer)
      if q.isOther and answer == #options + 1 then return ask('question', title, q.question, nil, submit) end
      submit(answer)
    end)
  end
  next_question(1)
end

-- Several requests can reference one item. Only the JSON-RPC request ID
-- identifies an outstanding prompt and its corresponding reply.
function Turn:server_request(id, method, p)
  local who, key = self.threads[p.threadId], {}
  local allowed = who and who.turn and (not str(p.turnId) or p.turnId == who.turn)
  self.prompts[id] = key
  local function finish(result, err)
    if self.prompts[id] ~= key then return end
    self.prompts[id] = nil
    self:send({ id = id, result = result, error = err })
  end
  local function ask(kind, title, detail, choices, accept)
    if not allowed or self.adapter.config.readonly then return accept(nil) end
    local answered = false
    local function reply(choice)
      if answered or self.prompts[id] ~= key or self.adapter.job ~= self then return end
      answered = true
      accept(choice)
    end
    local event = { kind = kind, title = title, detail = detail, choices = choices, reply = reply }
    if not self:emit(event) then return reply(nil) end
    key.dismiss = event.dismiss
  end
  if method == 'item/commandExecution/requestApproval' or method == 'item/fileChange/requestApproval' then
    local cmd = method == 'item/commandExecution/requestApproval'
    local options = list(p.availableDecisions)
    local deny = #options == 0 or vim.tbl_contains(options, 'decline')
    local function respond(choice)
      finish({ decision = choice == 1 and 'accept' or deny and 'decline' or 'cancel' })
    end
    if #options > 0 and not vim.tbl_contains(options, 'accept') then return respond(nil) end
    local details = {}
    local function add(s)
      if str(s) then details[#details + 1] = s end
    end
    add(p.reason)
    add(p.cwd)
    add(p.command)
    add(p.grantRoot)
    if type(p.networkApprovalContext) == 'table' then add(vim.json.encode(p.networkApprovalContext)) end
    if type(p.additionalPermissions) == 'table' then add(vim.json.encode(p.additionalPermissions)) end
    local item = who and who.actions and who.actions[p.itemId]
    if item and item ~= p.command then add(item) end
    if #details == 0 then return respond(nil) end
    ask(
      'permission',
      cmd and 'Codex command' or 'Codex file change',
      table.concat(details, '\n'),
      { 'Allow once', 'Decline' },
      respond
    )
  elseif method == 'item/permissions/requestApproval' then
    local permissions = p.permissions
    ask(
      'permission',
      'Codex permissions',
      (str(p.reason) or '') .. '\n' .. vim.json.encode(permissions),
      { 'Allow for turn', 'Decline' },
      function(choice)
        finish({ permissions = choice == 1 and permissions or vim.empty_dict(), scope = 'turn' })
      end
    )
  elseif method == 'item/tool/requestUserInput' then
    question(ask, list(p.questions), finish)
  elseif method == 'mcpServer/elicitation/request' then
    if p.mode ~= 'form' and p.mode ~= 'url' then return finish({ action = 'decline' }) end
    local detail = str(p.message) or 'Tool request'
    if p.mode == 'url' then detail = detail .. '\n' .. (str(p.url) or '') end
    local props = type(p.requestedSchema) == 'table' and p.requestedSchema.properties
    local form = p.mode == 'form' and type(props) == 'table' and next(props)
    if form then
      ask(
        'question',
        'Codex MCP · ' .. p.serverName,
        detail .. '\n' .. vim.json.encode(p.requestedSchema),
        nil,
        function(raw)
          local ok, answer = pcall(vim.json.decode, raw)
          if ok and type(answer) == 'table' and not vim.islist(answer) then
            return finish({ action = 'accept', content = answer })
          end
          finish({ action = 'decline' })
        end
      )
    else
      ask(
        'permission',
        'Codex MCP · ' .. p.serverName,
        detail,
        { 'Allow once', 'Decline' },
        function(choice)
          finish({ action = choice == 1 and 'accept' or 'decline', content = vim.empty_dict() })
        end
      )
    end
  else
    finish(nil, { code = -32601, message = 'Unsupported client request' })
  end
end

local function start_items(job, who, tid)
  who.finished = nil
  who.turn, who.completed, who.bytes, who.phases = tid, {}, {}, {}
  who.actions, who.shown = {}, {}
  if not who.agent then job:status('waiting', 'model response') end
end

-- Public app-server warnings can precede turn/started. A failed Code
-- Mode bootstrap leaves even a nominally completed turn without tools.
function Turn:warning(p)
  local message = str(p.message)
  if not message then return end
  local id, turn = str(p.threadId), str(p.turnId)
  if id and not self.thread and not turn then
    self.startup = self.startup or {}
    self.startup[#self.startup + 1] = p
    return
  end
  local who = self.threads[id or self.thread]
  if id and not who or turn and (not who or who.turn ~= turn) or who and who.finished then return end
  local lower = message:lower()
  if
    lower:find('failed to spawn code-mode host', 1, true)
    or lower:find('code mode is unavailable', 1, true) and lower:find('fail closed', 1, true)
  then
    return self:finish('codex-code-mode-host')
  end
  if
    message:find('%c')
    or not require('llmfe.scope').is_text(message)
    or require('llmfe.project').sensitive(message)
  then
    message = '[redacted]'
  end
  self:emit({ kind = 'warning', detail = message, actor = who and who.agent and 'agent' or nil })
end

function Turn:receive(msg)
  local method, p = msg.method, msg.params
  if msg.id ~= nil then
    if method then return self:server_request(msg.id, method, p or {}) end
    local callback = self.pending[msg.id]
    self.pending[msg.id] = nil
    if callback then callback(msg.result, msg.error) end
    return
  end
  if type(p) ~= 'table' then return end
  if method == 'warning' then
    return self:warning(p)
  elseif method == 'configWarning' then
    return self:warning({ message = p.summary })
  elseif method == 'serverRequest/resolved' then
    local ticket = self.prompts[p.requestId]
    if ticket and ticket.dismiss then ticket.dismiss() end
    self.prompts[p.requestId] = nil
    return
  elseif method == 'thread/started' then
    if self.threads[p.thread.parentThreadId] then self:child(p.thread.id) end
    return
  end
  local who = self.threads[p.threadId]
  if not who then return end
  if who.agent and (method == 'thread/status/changed' or method == 'thread/closed') then
    local status = method == 'thread/closed' and 'notLoaded' or p.status.type
    self:child(p.threadId, status)
    return self:settled()
  end
  if method == 'turn/started' then
    if not who.turn then start_items(self, who, p.turn.id) end
    return
  elseif method == 'turn/completed' then
    local turn = p.turn
    if not who.turn or turn.id ~= who.turn then return end
    for _, item in ipairs(list(turn.items)) do
      self:item(who, item, true, true)
    end
    who.turn = nil
    if who.agent then
      who.active, who.finished = false, true
      self:emit({ kind = 'checkpoint' })
      return self:settled()
    end
    if turn.status == 'interrupted' then return self:finish('cancelled') end
    if turn.status ~= 'completed' then
      return self:finish(models.category(turn.error) or self.failure or 'turn')
    end
    self.answered = true
    return self:settled()
  end
  if not who.turn or p.turnId ~= who.turn then return end
  if method == 'model/rerouted' and not who.agent and field(p.toModel) then
    self:emit(vim.tbl_extend('force', self.adapter.route, { model = p.toModel }))
    if self.adapter.config.model and self.adapter.config.model ~= p.toModel then self:finish('rerouted') end
  elseif method == 'item/started' or method == 'item/completed' then
    self:item(who, p.item, method == 'item/completed')
  elseif method == 'item/agentMessage/delta' and p.itemId and not who.completed[p.itemId] then
    message(self, who, p.itemId, p.delta, who.phases[p.itemId], true)
  elseif method == 'item/fileChange/patchUpdated' then
    self:changes(who, p.itemId, p.changes, 'inProgress')
  elseif method == 'turn/diff/updated' then
    self:emit({ kind = 'checkpoint' })
  elseif method == 'error' then
    local reason = models.category(p.error)
    if not p.willRetry and not who.agent then self.failure = reason end
    activity(self, who, nil, p.willRetry and 'retrying' or 'failed', reason or 'Codex')
  end
end

function Turn:submit()
  local a = self.adapter
  local c = a.config
  self.thread = a.thread
  local who = {}
  self.threads[self.thread] = who
  for _, warning in ipairs(self.startup or {}) do
    self:warning(warning)
    if a.job ~= self then return end
  end
  self.startup = nil
  self:emit(a.route)
  self:status('sending', a.route.model)
  self:rpc('turn/start', {
    threadId = self.thread,
    input = { { type = 'text', text = self.request.prompt } },
    model = c.model,
    effort = c.effort,
    serviceTier = a.tier,
    serviceTierForTurn = c.fast == false and 'default' or nil,
    sandboxPolicy = c.readonly and { type = 'readOnly', networkAccess = false } or nil,
    approvalPolicy = c.readonly and 'never' or nil,
  }, function(result, err)
    if err then return self:finish(models.category(err.data) or 'turn') end
    local id = result.turn.id
    if not str(id) or who.turn and id ~= who.turn then return self:finish('protocol') end
    if not who.turn then start_items(self, who, id) end
  end)
end

function Turn:open()
  local a = self.adapter
  local id = not a.config.readonly and self.request.session_id or nil
  if id and id == a.thread then return self:submit() end
  local c = a.config
  self:status(id and 'resuming' or 'starting', 'thread')
  self:rpc(id and 'thread/resume' or 'thread/start', {
    cwd = c.root,
    threadId = id,
    excludeTurns = id and true or nil,
    model = c.model,
    serviceTier = a.tier,
    sandbox = c.readonly and 'read-only' or nil,
    approvalPolicy = c.readonly and 'never' or nil,
  }, function(result, err)
    if err then
      local reason = tostring(err.message):lower()
      if id and (reason:find('not found', 1, true) or reason:find('no rollout', 1, true)) then
        self.request.session_id = nil
        return self:open()
      end
      return self:finish(models.category(err.data) or 'session')
    end
    local thread = result.thread.id
    if not str(thread) or id and id ~= thread or result.cwd ~= c.root then return self:finish('workspace') end
    if
      c.readonly
      and (
        result.sandbox.type ~= 'readOnly'
        or result.approvalPolicy ~= 'never'
        or result.sandbox.networkAccess == true
      )
    then
      return self:finish('isolation')
    end
    if c.model and result.model ~= c.model then return self:finish('model') end
    if a.tier and result.serviceTier ~= a.tier then return self:finish('fast') end
    if (c.source or str(result.modelProvider)) and result.modelProvider ~= a.provider then
      return self:finish('route')
    end
    a.route = {
      kind = 'model',
      model = field(result.model) or a.model.id,
      source = a.model.source,
      effort = c.effort or field(result.reasoningEffort) or a.model.default_effort,
    }
    if a.model.fast then a.route.fast = c.fast ~= false and result.serviceTier == a.model.tier end
    a.thread = thread
    self:submit()
  end)
end

function Turn:discover()
  models.read(self, function(err, catalog, provider)
    if err or not self.request then return self:finish(err, catalog) end
    local a = self.adapter
    local c = a.config
    local id = c.model or catalog.default
    local model = vim.iter(catalog.models):find(function(item) return item.id == id end)
    if not model then return self:finish('model') end
    if c.effort and not vim.tbl_contains(model.efforts, c.effort) then return self:finish('effort') end
    if c.fast and not model.fast then return self:finish('fast') end
    a.provider = provider or 'openai'
    a.model, a.tier = model, c.fast and model.tier or nil
    self:open()
  end)
end

function Adapter:disconnect()
  if self.proc then self.proc:stop() end
  self.proc, self.thread, self.model, self.tier, self.route = nil, nil, nil, nil, nil
end

function Adapter:start(job)
  if self.job ~= job then return end
  if self.proc and self.proc:alive() then
    if job.request and self.model then return job:open() end
    return job:discover()
  end
  self:disconnect()
  local c = self.config
  if not c.wrap then return job:finish('isolation') end
  local args = require('llmfe.providers.command')('codex')
  args[#args + 1] = '--stdio'
  local argv, problem = c.wrap(args)
  if not argv then return job:finish(problem or 'isolation') end
  job:status('connecting', 'app-server')
  if self.job ~= job then return end
  local proc, err
  local function stop(reason)
    if proc ~= self.proc then return end
    if self.job then
      self.job:finish(reason)
    else
      self:disconnect()
    end
  end
  proc, err = process.spawn(argv, {
    cwd = c.root,
    group = true,
    on_message = function(msg)
      if self.proc ~= proc then return end
      local active = self.job
      if active then
        if not pcall(active.receive, active, msg) then active:finish('protocol') end
      elseif msg.id and msg.method then
        proc:send({ id = msg.id, error = { code = -32601, message = 'No active task' } })
      end
    end,
    on_error = stop,
    on_exit = function() stop('exit') end,
  })
  if not proc then return job:finish(err) end
  self.proc = proc
  job:rpc(
    'initialize',
    { clientInfo = { name = 'llmfe', title = 'llmfe', version = '0.1.0' } },
    function(_, init_error)
      if init_error then return job:finish('initialize') end
      if job:send({ method = 'initialized', params = vim.empty_dict() }) then job:discover() end
    end
  )
end

function Adapter:catalog(done, notify) return self:run(nil, notify or function() end, done) end

function Adapter:run(request, notify, done)
  if self.closed or self.job then
    local err = self.closed and 'closed' or 'busy'
    vim.schedule(function() done(err, request and { text = '' }) end)
    return function() end
  end
  local job = setmetatable({
    adapter = self,
    request = request and vim.tbl_extend('force', {}, request),
    notify = notify,
    done = done,
    pending = {},
    threads = {},
    prompts = {},
  }, Turn)
  self.job = job
  vim.schedule(function()
    if not pcall(self.start, self, job) then job:finish('provider') end
  end)
  return function() self:cancel(job) end
end

function Adapter:cancel(job)
  if self.job ~= job then return end
  for id, who in pairs(job.threads) do
    if who.turn and self.proc then
      self.seq = self.seq + 1
      self.proc:send({
        id = self.seq,
        method = 'turn/interrupt',
        params = { threadId = id, turnId = who.turn },
      })
    end
  end
  job:finish('cancelled')
end

function Adapter:close()
  self.closed = true
  if self.job then self:cancel(self.job) end
  self:disconnect()
end

local M = {}

function M.new(config) return setmetatable({ config = config, seq = 0 }, Adapter) end

return M
