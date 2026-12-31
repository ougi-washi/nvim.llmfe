-- ACP has no protocol-wide switch for tools executed inside an agent.
-- Only start an agent for which a deny-all launch policy is available.
local driver = { effort = false }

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

function driver.command(c)
  local args = vim.deepcopy(c.config.command or { 'gemini', '--acp' })
  if vim.fs.basename(args[1]) ~= 'gemini' or #args ~= 2 or args[2] ~= '--acp' then return nil, 'isolation' end
  local policy = vim.api.nvim_get_runtime_file('lua/llmfe/providers/gemini.toml', false)[1]
  if not policy or policy:find(',', 1, true) then return nil, 'policy' end
  c.cwd = workspace(c)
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

local function rpc(c, method, params, reply)
  local id = c:next_id()
  c.state.pending[id] = reply
  c:send({ jsonrpc = '2.0', id = id, method = method, params = params })
end

local function choose(c, info, resumed)
  local models = info.models
  local wanted = c.config.model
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
  rpc(c, 'session/set_model', { sessionId = c.id, modelId = wanted }, function(_, err)
    if err then return c:disconnect('model') end
    c:submit()
  end)
end

-- Gemini can replay a different conversation when two session filenames
-- share an eight-character prefix. Bind the replay to the entire ID and
-- project, and check the first user message before sending the next edit.
local function tag(c, id, name)
  return '\n[' .. (name or 'llmfe') .. ' ' .. vim.fn.sha256(c.config.root .. '\n' .. id):sub(1, 32) .. ']\n'
end

local function missing(err)
  local details = type(err.data) == 'table' and err.data.details or ''
  local text = (tostring(err.message) .. ' ' .. tostring(details)):lower()
  return text:find('not found', 1, true)
    or text:find('invalid session identifier', 1, true)
    or text:find('no sessions found', 1, true)
end

local function open(c, resume)
  c.state.loading, c.state.verified = resume, nil
  local params = { cwd = c.cwd, mcpServers = {}, sessionId = resume }
  rpc(c, resume and 'session/load' or 'session/new', params, function(info, err)
    c.state.loading = nil
    if err then
      if err.code == -32000 then return c:disconnect('auth') end
      if resume and missing(err) then
        c.id = nil
        return open(c)
      end
      return c:disconnect('session')
    end
    if resume and not c.state.verified then
      c.id = nil
      return open(c)
    end
    c.id = info.sessionId or resume
    if type(c.id) ~= 'string' or (resume and resume ~= c.id) then return c:disconnect('session') end
    choose(c, info, resume ~= nil)
  end)
end

function driver.initialize(c)
  c.state.pending, c.state.sessions = {}, {}
  rpc(c, 'initialize', {
    protocolVersion = 1,
    clientInfo = { name = 'llmfe', version = '0.1.0' },
    clientCapabilities = vim.empty_dict(),
  }, function(info, err)
    if err or info.protocolVersion ~= 1 or not info.agentInfo or info.agentInfo.name ~= 'gemini-cli' then
      return c:disconnect('isolation')
    end
    c.state.can_load = info.agentCapabilities.loadSession
    open(c, c.state.can_load and c.id or nil)
  end)
end

function driver.activate(c)
  c.cwd = require('llmfe.providers.process').workspace(c.config.root)
  if c.cwd then c.cwd = workspace(c) end
  if not c.cwd then return c:disconnect('workspace') end
  if c.id and c.state.sessions[c.cwd] == c.id then return c:submit() end
  open(c, c.state.can_load and c.id or nil)
end

function driver.message(c, msg)
  if msg.method and msg.id then
    if msg.method == 'session/request_permission' then
      c:send({ jsonrpc = '2.0', id = msg.id, result = { outcome = { outcome = 'cancelled' } } })
    else
      c:send({ jsonrpc = '2.0', id = msg.id, error = { code = -32601, message = 'denied' } })
    end
    return c:disconnect('permission')
  elseif msg.id then
    local cb = c.state.pending[msg.id]
    c.state.pending[msg.id] = nil
    if cb then cb(msg.result, msg.error) end
  elseif msg.method == 'session/update' and c.job and msg.params.sessionId == c.id then
    local update = msg.params.update
    if update.sessionUpdate == 'tool_call' then return c:disconnect('permission') end
    if c.state.loading and c.state.verified == nil and update.sessionUpdate == 'user_message_chunk' then
      local text = update.content.type == 'text' and update.content.text
      c.state.verified = type(text) == 'string'
        and (text:find(tag(c, c.state.loading), 1, true) ~= nil
          or text:find(tag(c, c.state.loading, require('llmfe.state').legacy), 1, true) ~= nil)
    end
    if not c.job.pieces then return end
    if update.sessionUpdate == 'agent_message_chunk' and update.content.type == 'text' then
      c.job.bytes = c.job.bytes + #update.content.text
      if c.job.bytes > c.config.max_bytes * 8 + 4096 then return c:disconnect('max_bytes') end
      table.insert(c.job.pieces, update.content.text)
    end
  end
end

function driver.submit(c, req)
  c.state.sessions[c.cwd] = c.id
  local text = req.system .. tag(c, c.id) .. req.prompt
  c.job.pieces, c.job.bytes = {}, 0
  rpc(
    c,
    'session/prompt',
    { sessionId = c.id, prompt = { { type = 'text', text = text } } },
    function(result, err)
      if err or result.stopReason ~= 'end_turn' then return c:done('turn') end
      c:done(nil, table.concat(c.job.pieces))
    end
  )
end

function driver.cancel(c)
  c:send({ jsonrpc = '2.0', method = 'session/cancel', params = { sessionId = c.id } })
end

return { new = function() return require('llmfe.providers.stream')(driver) end }
