-- ACP has no protocol-wide switch for tools executed inside an agent.
-- Only start an agent for which a deny-all launch policy is available.
local process = require('llmfe.providers.process')
local field = require('llmfe.providers.model_field')
local fault = require('llmfe.providers.request_error')
local Client, Server = {}, {}
Client.__index, Server.__index = Client, Server

local function workspace(c)
  local project = c.cwd .. '/gemini-' .. vim.fs.basename(c.cwd):sub(1, 16)
  local dir = project .. '/.gemini'
  vim.fn.mkdir(dir, 'p', 448)
  if vim.uv.fs_realpath(dir) ~= dir then return nil end
  local path = dir .. '/settings.json'
  local settings = '{"tools":{"core":[]},"hooksConfig":{"enabled":false},"mcp":{"allowed":[]}}'
  if not vim.uv.fs_lstat(path) then
    local fd = vim.uv.fs_open(path, 'wx', 384)
    if not fd then return nil end
    local size = vim.uv.fs_write(fd, settings, 0)
    vim.uv.fs_close(fd)
    if size ~= #settings then return nil end
  end
  if (vim.uv.fs_lstat(path) or {}).type ~= 'file' or vim.fn.readfile(path)[1] ~= settings then return nil end
  return project
end

local function command(c)
  local args = require('llmfe.providers.command')('acp')
  if vim.fs.basename(args[1]) ~= 'gemini' or #args ~= 2 or args[2] ~= '--acp' then return nil, 'isolation' end
  local policy = vim.api.nvim_get_runtime_file('lua/llmfe/providers/gemini.toml', false)[1]
  if not policy or policy:find(',', 1, true) then return nil, 'policy' end
  c.cwd = process.workspace(c.config.root)
  if c.cwd then c.cwd = workspace(c) end
  if not c.cwd then return nil, 'workspace' end
  vim.list_extend(args, {
    '--admin-policy',
    vim.fn.fnamemodify(policy, ':p'),
    '--extensions',
    'none',
    '--allowed-mcp-server-names',
    '__llmfe_none__',
  })
  return args
end

-- ACP replies carry a global RPC id. Streaming notifications only carry
-- a session id, which must have exactly one owner on this process.
function Server:close(reason)
  local proc = self.proc
  self.proc, self.ready, self.pending, self.sessions = nil, false, {}, {}
  if proc then proc:stop() end
  local jobs = {}
  for c in pairs(self.clients) do
    jobs[c] = c.job
  end
  for c, job in pairs(jobs) do
    if c.job == job then c:done(reason) end
  end
end

function Server:send(msg)
  local ok, err = self.proc:send(msg)
  if not ok then self:close(err) end
end

function Server:rpc(c, method, params, cb)
  self.seq = self.seq + 1
  local id = tostring(self.seq)
  self.pending[id] = cb
  if c then c.job.rpc = id end
  self:send({ jsonrpc = '2.0', id = id, method = method, params = params })
end

function Client:done(err, output)
  local job = self.job
  if not job then return end
  if job.rpc then self.server.pending[job.rpc] = nil end
  local queued, id = self.queued, self.id
  self.job, self.queued = nil, nil
  process.settled(job)
  -- Only active waiters own an unfinished initialization. Idle adapters
  -- survive cancellation and must be able to start a fresh process.
  if job.waiting and self.server.proc and not self.server.ready then
    local waiting = false
    for client in pairs(self.server.clients) do
      if client.job and client.job.waiting then waiting = true break end
    end
    if not waiting then self.server:close(err) end
  end
  if job.cancelled then err, output = 'cancelled', nil end
  job.cb(err, output, id)
  if queued then queued.run() end
end

function Client:interrupt()
  local job = self.job
  if not job or not job.pieces or job.interrupted then return end
  job.interrupted = true
  self.server:send({ jsonrpc = '2.0', method = 'session/cancel', params = { sessionId = self.id } })
end

function Client:disconnect(reason)
  -- A cancelled turn can still emit chunks. Never reuse its session while
  -- the same process is serving other clients.
  local slot = self.server.sessions[self.id]
  if slot and slot.owner == self then
    self.server.sessions[self.id] = false
    self:interrupt()
  end
  self.id = nil
  self:done(reason)
end

-- Gemini can replay a different conversation when two session filenames
-- share an eight-character prefix. Bind the replay to the entire ID and
-- project, and check the first user message before sending the next edit.
local function tag(c, id)
  return '\n[llmfe ' .. vim.fn.sha256(c.config.root .. '\n' .. id):sub(1, 32) .. ']\n'
end

function Client:submit()
  local job = self.job
  if job.cancelled then return self:done('cancelled') end
  local req = job.req
  local schema = req.schema and ('\n' .. vim.json.encode({ schema = req.schema })) or ''
  local text = req.system .. schema .. tag(self, self.id) .. req.prompt
  job.pieces = {}
  process.activity(req, 'waiting', self.model or self.config.model or 'model response')
  self.server:rpc(
    self,
    'session/prompt',
    { sessionId = self.id, prompt = { { type = 'text', text = text } } },
    function(result, err)
      if err or result.stopReason ~= 'end_turn' then return self:done(fault(err) or 'turn') end
      self:done(nil, table.concat(job.pieces))
    end
  )
end

local function choose(c, info, resumed)
  local models = info.models
  if c.job.req.catalog then
    if type(models) ~= 'table' then return c:disconnect('models') end
    local result = { models = {}, default = field(models.currentModelId) }
    local known = false
    for _, model in ipairs(models.availableModels or {}) do
      local id = field(model.modelId)
      if id then
        if id == result.default then known = true end
        result.models[#result.models + 1] = { id = id, name = field(model.name) or id, efforts = {} }
      end
    end
    if result.default and not known then
      table.insert(result.models, 1, { id = result.default, name = result.default, efforts = {} })
    end
    if #result.models == 0 then return c:disconnect('models') end
    return c:done(nil, result)
  end
  local wanted = c.config.model
  c.model = wanted or models and field(models.currentModelId)
  if not resumed and (not wanted or models and models.currentModelId == wanted) then return c:submit() end
  if not models then return c:disconnect('model') end
  -- Gemini streams old assistant messages beyond the session/load reply.
  -- A model acknowledgement separates that replay from fresh prompt chunks,
  -- including when keeping the provider-selected model.
  wanted = wanted or models.currentModelId
  local known = wanted == models.currentModelId
  for _, candidate in ipairs(models.availableModels or {}) do
    if candidate.modelId == wanted then known = true end
  end
  if not known or type(wanted) ~= 'string' then return c:disconnect('model') end
  c.server:rpc(c, 'session/set_model', { sessionId = c.id, modelId = wanted }, function(_, err)
    if err then return c:disconnect(fault(err) or 'model') end
    c:submit()
  end)
end

local function missing(err)
  local details = type(err.data) == 'table' and err.data.details or ''
  local text = (tostring(err.message) .. ' ' .. tostring(details)):lower()
  return text:find('not found', 1, true)
    or text:find('invalid session identifier', 1, true)
    or text:find('no sessions found', 1, true)
end

local function open(c, resume)
  local sessions = c.server.sessions
  if resume and sessions[resume] ~= nil then
    local slot = sessions[resume]
    if slot and slot.cwd == c.cwd and slot.owner == c then return c:submit() end
    -- No branch can load a sibling's active session, even with a stale
    -- or duplicated memory record. Cleanly released sessions can replay.
    if not slot or slot.owner or slot.cwd ~= c.cwd then resume = nil end
  end
  if not c.server.can_load then resume = nil end
  c.id = resume
  if resume then sessions[resume] = { owner = c, cwd = c.cwd } end
  c.job.loading, c.job.verified = resume, nil
  local params = { cwd = c.cwd, mcpServers = {}, sessionId = resume }
  c.server:rpc(c, resume and 'session/load' or 'session/new', params, function(info, err)
    c.job.loading = nil
    if err and err.code == -32000 then return c:disconnect('auth') end
    if resume and ((err and missing(err)) or (not err and not c.job.verified)) then
      sessions[resume] = false
      return open(c)
    end
    if err then return c:disconnect(fault(err) or 'session') end
    local id = info.sessionId or resume
    if
      type(id) ~= 'string'
      or id == ''
      or (resume and resume ~= id)
      or (not resume and sessions[id] ~= nil)
    then
      return c:disconnect('session')
    end
    c.id, sessions[id] = id, { owner = c, cwd = c.cwd }
    choose(c, info, resume ~= nil)
  end)
end

function Client:activate()
  if not self.job then return end
  self.job.waiting = nil
  process.activity(self.job.req, 'checking', self.config.model or 'model')
  open(self, self.id)
end

function Server:receive(msg)
  if msg.id and not msg.method then
    local cb = self.pending[msg.id]
    self.pending[msg.id] = nil
    if cb then cb(msg.result, msg.error) end
    return
  end
  local id = msg.params and msg.params.sessionId
  local slot = self.sessions[id]
  local c = slot and slot.owner
  if msg.method and msg.id then
    if msg.method == 'session/request_permission' then
      self:send({ jsonrpc = '2.0', id = msg.id, result = { outcome = { outcome = 'cancelled' } } })
    else
      self:send({ jsonrpc = '2.0', id = msg.id, error = { code = -32601, message = 'denied' } })
    end
    if not id then return self:close('permission') end
    if c and c.id == id then c:disconnect('permission') end
    return
  end
  if msg.method ~= 'session/update' or not c or c.id ~= id or not c.job then return end
  local update, job = msg.params.update, c.job
  if update.sessionUpdate == 'tool_call' then return c:disconnect('permission') end
  if job.loading and job.verified == nil and update.sessionUpdate == 'user_message_chunk' then
    job.verified = update.content.type == 'text' and update.content.text:find(tag(c, id), 1, true) ~= nil
  end
  if not job.pieces or job.cancelled then return end
  if update.sessionUpdate == 'agent_message_chunk' and update.content.type == 'text' then
    table.insert(job.pieces, update.content.text)
    process.output(job.req, update.content.text)
  end
end

function Server:connect(c, argv)
  local proc, err
  proc, err = process.spawn(argv, {
    cwd = c.cwd,
    on_message = function(msg)
      if self.proc == proc and not pcall(self.receive, self, msg) then self:close('protocol') end
    end,
    on_error = function(reason)
      if self.proc == proc then self:close(reason) end
    end,
    on_exit = function()
      if self.proc == proc then self:close('exit') end
    end,
  })
  if not proc then return c:done(err) end
  self.proc, self.argv = proc, argv
  self:rpc(nil, 'initialize', {
    protocolVersion = 1,
    clientInfo = { name = 'llmfe', version = '0.1.0' },
    clientCapabilities = vim.empty_dict(),
  }, function(info, failure)
    if failure or info.protocolVersion ~= 1 or not info.agentInfo or info.agentInfo.name ~= 'gemini-cli' then
      return self:close(fault(failure) or 'isolation')
    end
    self.can_load, self.ready = (info.agentCapabilities or {}).loadSession == true, true
    for _, client in ipairs(vim.tbl_keys(self.clients)) do
      if self.proc ~= proc then break end
      if client.job and client.job.waiting then client:activate() end
    end
  end)
end

function Client:request(req, cb)
  local server = self.server
  if not server.clients[self] then return cb('stopped') end
  if self.job then
    self.queued = process.queue(self.job, self.queued, function() self:request(req, cb) end, cb, req.id)
    return
  end
  if server.proc and not server.proc:alive() then server:close('exit') end
  self.job = { req = req, cb = cb, waiting = true }
  local slot = server.sessions[self.id]
  if slot and slot.owner == self and self.cwd == slot.cwd then return self:activate() end
  local argv, err = command(self)
  if not argv then return self:done(err) end
  if not server.ready then process.activity(req, 'starting', 'Gemini ACP') end
  if not server.proc then return server:connect(self, argv) end
  if not vim.deep_equal(server.argv, argv) then return self:done('isolation') end
  if server.ready then self:activate() end
end

local function adapter(server)
  local c = setmetatable({ server = server }, Client)
  local a = {}
  function a.fork() return adapter(server) end
  function a.start(config)
    server.clients[c] = true
    c.config = vim.tbl_extend('force', {}, config)
  end
  function a.resume(id) c.id = id end
  function a.switch_project(root, id)
    if c.job then return false, 'busy' end
    c.config.root, c.id, c.cwd = root, id, nil
    return true
  end
  function a.capabilities() return { model = true, effort = false, compact = false, history = true } end
  function a.request(req, cb)
    if not pcall(c.request, c, req, cb) then c:disconnect('protocol') end
  end
  function a.catalog(cb, notify) return process.catalog(c, a, cb, notify) end
  function a.cancel(id)
    if c.queued and c.queued.id == id then
      local next_job = c.queued
      c.queued = nil
      return next_job.cb('cancelled')
    end
    if not c.job or c.job.req.id ~= id or c.job.cancelled then return end
    if not c.job.pieces then return c:disconnect('cancelled') end
    process.interrupt(c.job, function(reason) c:disconnect(reason) end)
    c:interrupt()
  end
  function a.stop()
    if not server.clients[c] then return end
    server.clients[c] = nil
    local queued = c.queued
    c.queued = nil
    if c.job then c:disconnect('stopped') end
    for _, slot in pairs(server.sessions) do
      if slot and slot.owner == c then slot.owner = nil end
    end
    c.id, c.cwd = nil, nil
    if not next(server.clients) then server:close('stopped') end
    if queued then queued.cb('stopped') end
  end
  return a
end

return {
  new = function()
    return adapter(setmetatable({ clients = {}, sessions = {}, pending = {}, seq = 0 }, Server))
  end,
}
