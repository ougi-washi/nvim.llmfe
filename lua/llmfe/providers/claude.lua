local driver = { effort = true, structured = true }
local process = require('llmfe.providers.process')
local field = require('llmfe.providers.model_field')
local fault = require('llmfe.providers.request_error')
local levels = { low = true, medium = true, high = true, xhigh = true, max = true }

function driver.command(c, req)
  local cfg = c.config
  local argv = require('llmfe.providers.command')('claude')
  vim.list_extend(argv, {
    '-p',
    '--verbose',
    '--input-format',
    'stream-json',
    '--output-format',
    'stream-json',
    '--include-partial-messages',
    '--safe-mode',
    '--strict-mcp-config',
    '--permission-mode',
    'dontAsk',
    '--tools=',
    '--disallowedTools',
    'mcp__*',
  })
  if req.catalog then
    table.insert(argv, '--no-session-persistence')
    return argv
  end
  local path = c:prompt_file(req.system)
  if not path then return nil, 'workspace' end
  vim.list_extend(argv, {
    '--system-prompt-file', path, '--json-schema', vim.json.encode(req.session_schema or req.schema),
  })
  if cfg.effort then
    if not levels[cfg.effort] then return nil, 'effort' end
    vim.list_extend(argv, { '--effort', cfg.effort })
  end
  if cfg.memory and not cfg.memory.persist then
    table.insert(argv, '--no-session-persistence')
  elseif c.id and c.id:match('^[%x%-]+$') then
    vim.list_extend(argv, { '--resume', c.id })
  end
  return argv
end

local function control(c, subtype, model)
  local id = c:next_id()
  c.state[subtype] = id
  c:send({ type = 'control_request', request_id = id, request = { subtype = subtype, model = model } })
end

function driver.initialize(c) control(c, 'initialize') end

local function user(c, text)
  c:send({
    type = 'user',
    session_id = c.id or '',
    parent_tool_use_id = vim.NIL,
    message = { role = 'user', content = text },
  })
end

function driver.submit(c, req) user(c, req.prompt) end

local function catalog(c, config)
  local result = { models = {} }
  local seen = {}
  for _, info in ipairs(config.models or {}) do
    local id = field(info.resolvedModel) or field(info.value)
    if id and id ~= 'default' and info.value == 'default' then result.default = id end
    if id and id ~= 'default' and not seen[id] then
      seen[id] = true
      local item = { id = id, name = field(info.displayName) or field(info.resolvedModel) or id, efforts = {} }
      if info.supportsEffort then
        for _, level in ipairs(info.supportedEffortLevels or {}) do
          if levels[level] then item.efforts[#item.efforts + 1] = level end
        end
      end
      result.models[#result.models + 1] = item
    end
  end
  if #result.models == 0 then return c:disconnect('models') end
  c:done(nil, result)
end

local function initialized(c, config)
  if c.job.req.catalog then return catalog(c, config) end
  local model, effort = c.config.model, c.config.effort
  if not model and not effort then return c:submit() end
  local wanted = model or 'default'
  for _, info in ipairs(config.models or {}) do
    if info.value == wanted or info.resolvedModel == wanted then
      if
        effort
        and (
          not info.supportsEffort
          or not vim.islist(info.supportedEffortLevels)
          or not vim.tbl_contains(info.supportedEffortLevels, effort)
        )
      then
        return c:disconnect('effort')
      end
      c.state.model = field(info.resolvedModel)
      if model then return control(c, 'set_model', field(info.value) or model) end
      return c:submit()
    end
  end
  c:disconnect(model and 'model' or 'effort')
end

local function remember(c, msg)
  if type(msg.session_id) ~= 'string' or msg.session_id == '' then return true end
  if c.id and c.id ~= msg.session_id then return false end
  c.id = msg.session_id
  return true
end

local function matches(c, model)
  local wanted = c.state.model or c.config.model
  return not wanted or model == wanted or not c.state.model and model:find('-' .. wanted .. '-', 1, true)
end

-- Claude represents --json-schema output with a dedicated StructuredOutput
-- block. Never forward arbitrary tool inputs, thought blocks or child events.
local function partial(job, event)
  local index = event.index
  if event.type == 'message_start' then
    job.blocks = {}
  elseif event.type == 'content_block_start' then
    local block = event.content_block
    job.blocks[index] = block.type == 'text' and 'text'
      or block.type == 'tool_use' and block.name == 'StructuredOutput' and 'schema' or nil
  elseif event.type == 'content_block_stop' then
    job.blocks[index] = nil
  elseif event.type == 'content_block_delta' then
    local kind, delta = job.blocks[index], event.delta
    if kind == 'text' and delta.type == 'text_delta' then
      process.output(job.req, delta.text, 'commentary')
    elseif kind == 'schema' and delta.type == 'input_json_delta' then
      process.output(job.req, delta.partial_json)
    end
  end
end

function driver.message(c, msg)
  if msg.type == 'control_request' then
    c:send({
      type = 'control_response',
      response = {
        subtype = 'error',
        request_id = msg.request_id,
        error = 'denied',
      },
    })
    return c:disconnect('permission')
  end
  if msg.type == 'control_response' then
    local r = msg.response
    if r.request_id == c.state.initialize then
      c.state.initialize = nil
      if r.subtype ~= 'success' then return c:disconnect(fault(r.error) or 'initialize') end
      return initialized(c, r.response or {})
    elseif r.request_id == c.state.set_model then
      c.state.set_model = nil
      if r.subtype ~= 'success' then return c:disconnect(fault(r.error) or 'model') end
      local actual = field((r.response or {}).model)
      if not actual or not matches(c, actual) then return c:disconnect('model') end
      c.state.model = actual
      return c:submit()
    end
    return
  end
  local job = c.job
  if not job then return end
  if msg.type == 'system' and msg.subtype == 'init' then
    if not remember(c, msg) then return c:disconnect('session') end
    for _, tool in ipairs(msg.tools or {}) do
      if tool ~= 'StructuredOutput' and tool ~= 'EndConversation' then return c:disconnect('isolation') end
    end
    if msg.model and not matches(c, msg.model) then return c:disconnect('model') end
    if job.req and job.req.on_output then job.blocks = {} end
  elseif msg.type == 'assistant' and not msg.agent_id and msg.error then
    job.failure = fault(msg.error)
  elseif msg.type == 'assistant' and not msg.agent_id and msg.message and msg.message.model
      and not matches(c, msg.message.model) then
    return c:disconnect('rerouted')
  elseif msg.type == 'system' and msg.subtype == 'api_retry' and not job.cancelled then
    process.activity(job.req, 'retrying', fault(msg.error) or 'provider')
  elseif msg.type == 'stream_event' and job.blocks and not job.cancelled
      and msg.session_id == c.id and (not msg.parent_tool_use_id or msg.parent_tool_use_id == vim.NIL) then
    partial(job, msg.event)
  elseif msg.type == 'system' and msg.subtype == 'compact_boundary' then
    job.compacted = true
  elseif msg.type == 'result' then
    if msg.is_error or msg.subtype ~= 'success' then
      if c.id and not job.compact and vim.json.encode(msg):lower():find('no conversation found', 1, true) then
        return c:fresh()
      end
      return c:done(job.failure or fault(msg.result) or 'turn')
    end
    if not remember(c, msg) then return c:disconnect('session') end
    if job.compact then
      if job.compacted then return c:done() end
      return c:done('compact')
    end
    c:done(nil, msg.structured_output or msg.result)
  end
end

function driver.cancel(c) control(c, 'interrupt') end

function driver.compact(c, decisions)
  user(c, '/compact Keep edit constraints and actual decisions. ' .. decisions)
end

return { new = function() return require('llmfe.providers.stream')(driver) end }
