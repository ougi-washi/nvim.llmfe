-- Pi's new_session inherits the process working directory. Keep it neutral
-- and stable, with a distinct session ID for each real project.
local driver = { effort = true, workspace_key = 'pi' }
local process = require('llmfe.providers.process')

function driver.command(c, req)
  local cfg = c.config
  local argv = vim.deepcopy(cfg.command or { 'pi' })
  local system = req.system .. (req.session_schema and '\n' .. vim.json.encode({ schema = req.session_schema }) or '')
  local path = c:prompt_file(system)
  if not path then return nil, 'workspace' end
  vim.list_extend(argv, {
    '--mode',
    'rpc',
    '--no-tools',
    '--no-extensions',
    '--no-mcp',
    '--no-skills',
    '--no-prompt-templates',
    '--no-context-files',
    '--no-themes',
    '--system-prompt',
    path,
  })
  if not cfg.memory or cfg.memory.persist then
    local dir = c.cwd .. '/sessions'
    vim.fn.mkdir(dir, 'p', 448)
    if vim.uv.fs_realpath(dir) ~= dir then return nil, 'workspace' end
    vim.list_extend(argv, { '--session-dir', dir })
    if c.id and c.id:match('^[%w_-]+$') then vim.list_extend(argv, { '--session-id', c.id }) end
  else
    table.insert(argv, '--no-session')
  end
  if cfg.model then vim.list_extend(argv, { '--model', cfg.model }) end
  if cfg.effort then vim.list_extend(argv, { '--thinking', cfg.effort }) end
  return argv
end

local function rpc(c, command, fields, callback)
  local id = c:next_id()
  c.state.pending[id] = callback
  local msg = fields or {}
  msg.id, msg.type = id, command
  c:send(msg)
end

function driver.initialize(c)
  c.state.pending = {}
  rpc(c, 'get_state', nil, function(state)
    local model, cfg = state.model, c.config
    if
      not model or (cfg.model and cfg.model ~= model.id and cfg.model ~= model.provider .. '/' .. model.id)
    then
      return c:disconnect('model')
    end
    if
      type(state.sessionId) ~= 'string'
      or (c.id and state.sessionId ~= c.id and (not cfg.memory or cfg.memory.persist))
    then
      return c:disconnect('session')
    end
    if c.state.active == state.sessionId then return c:disconnect('session') end
    c.id, c.state.active = state.sessionId, state.sessionId
    if cfg.effort then
      return rpc(c, 'get_available_thinking_levels', nil, function(data)
        if not vim.tbl_contains(data.levels, cfg.effort) or state.thinkingLevel ~= cfg.effort then
          return c:disconnect('effort')
        end
        c:submit()
      end)
    end
    c:submit()
  end)
end

local function session_path(c)
  if not c.id or not c.id:match('^[%w_-]+$') or (c.config.memory and not c.config.memory.persist) then
    return
  end
  local dir = c.cwd .. '/sessions'
  for name, kind in vim.fs.dir(dir) do
    if kind == 'file' and vim.endswith(name, '_' .. c.id .. '.jsonl') then
      local path = dir .. '/' .. name
      if vim.uv.fs_realpath(path) == path then return path end
    end
  end
end

function driver.activate(c)
  local path = session_path(c)
  if not path then c.id = nil end
  rpc(c, path and 'switch_session' or 'new_session', { sessionPath = path }, function(result)
    if result.cancelled ~= false then return c:disconnect('session') end
    driver.initialize(c)
  end)
end

function driver.submit(c, req)
  local job = c.job
  rpc(c, 'prompt', { message = req.prompt }, function(data)
    if job ~= c.job then return end
    if data.disposition ~= 'started' then return c:disconnect('turn') end
    job.started = true
  end)
end

function driver.message(c, msg)
  if msg.type == 'response' then
    local callback = c.state.pending[msg.id]
    c.state.pending[msg.id] = nil
    if not callback then return end
    -- Pi keeps recent messages verbatim until it has enough to summarize.
    if msg.command == 'compact' and c.job and c.job.compact and not msg.success then
      if msg.error == 'Nothing to compact (session too small)' then return c:done() end
      return c:done('compact')
    end
    if not msg.success then return c:disconnect(msg.command or 'rpc') end
    return callback(msg.data)
  end
  local job = c.job
  if not job or job.cancelled or job.compact then return end
  if msg.type == 'tool_execution_start' or msg.type == 'extension_ui_request' then
    return c:disconnect('permission')
  end
  -- Pi's message events have no request ID. Its prompt acknowledgement
  -- separates the new request from a draining abort or switched session.
  if not job.started then return end
  if msg.type == 'message_update' and (not msg.message or msg.message.role == 'assistant') then
    local event = msg.assistantMessageEvent
    if event and event.type == 'text_delta' then process.output(job.req, event.delta) end
  elseif msg.type == 'message_end' and msg.message.role == 'assistant' then
    local result = {}
    for _, part in ipairs(msg.message.content) do
      if part.type == 'toolCall' then return c:disconnect('permission') end
      if part.type == 'text' then result[#result + 1] = part.text end
    end
    job.text = msg.message.stopReason == 'stop' and table.concat(result) or nil
  elseif msg.type == 'agent_settled' then
    if not job.text or job.text == '' then return c:done('turn') end
    c:done(nil, job.text)
  end
end

function driver.cancel(c)
  rpc(c, 'abort', nil, function() c:done('cancelled') end)
end

function driver.compact(c, decisions)
  rpc(
    c,
    'compact',
    { customInstructions = 'Keep editing constraints and actual review decisions: ' .. decisions },
    function() c:done() end
  )
end

return { new = function() return require('llmfe.providers.stream')(driver) end }
