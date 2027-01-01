local http = require('llmfe.providers.http')
local process = require('llmfe.providers.process')
local M = {}

local function calls_tool(message)
  return type(message.tool_calls) == 'table' and next(message.tool_calls) ~= nil
    or type(message.function_call) == 'table'
end

function M.new()
  local a, cfg, url, model, job = { fork = M.new }
  function a.start(config)
    cfg = config
    url = (config.url or 'http://127.0.0.1:8012/v1'):gsub('/+$', '')
  end
  function a.capabilities() return { model = true, effort = true, compact = false, structured = true } end

  local function finish(err, proposal)
    local old = job
    job = nil
    old.cb(err, proposal)
  end

  local function api(path, body, cb, on_event)
    local owner = job
    owner.cancel = http.request({
      method = body and 'POST' or 'GET',
      url = url .. path,
      body = body,
      on_event = on_event,
    }, function(err, response)
      if job ~= owner then return end
      if err then return finish(err) end
      if not pcall(cb, response) and job == owner then finish('protocol') end
    end)
  end

  local function submit()
    local req = job.request
    local schema = req.schema
    local system = req.system
    if schema and schema.properties and schema.properties.findings then
      -- Let constrained decoders omit unused metadata on lookups.
      schema = vim.tbl_extend('force', schema, {
        required = schema.properties.queries and { 'edits', 'queries' } or { 'edits' },
      })
      system = system .. '\nOnly edits and (when enabled) queries are required. Omit unused fields.'
      if req.stage == 'self_review' or req.stage == 'independent_review' then
        schema.properties = vim.tbl_extend('force', schema.properties, {
          edits = { type = 'array', const = {} },
        })
        system = system .. '\nReview only. Report concrete defects or missing dependencies. If sound, return '
          .. (schema.properties.queries and '{"edits":[],"queries":[]}.' or '{"edits":[]}.')
      else
        system = system .. '\nApply instruction to the editable text. The reference material in context is already read.'
          .. '\nTake before only from targets[].text. The current stage is ' .. req.stage .. '.'
      end
    end
    local messages = { { role = 'system', content = system }, { role = 'user', content = req.prompt } }
    if req.lookup then
      local body = vim.json.decode(req.prompt)
      local results = body.results
      body.results = nil
      messages[2].content = vim.json.encode(body)
      messages[3] = { role = 'assistant', content = req.lookup }
      messages[4] = { role = 'user', content = vim.json.encode({ results = results }) }
    end
    local parts, stopped = {}
    local function event(result)
      if result.error and result.error ~= vim.NIL then return 'turn' end
      local choice = result.choices[1]
      if not choice then return end -- Some servers include a final usage record.
      if stopped or choice.index and choice.index ~= 0 then return 'turn' end
      local delta = choice.delta or {}
      if calls_tool(delta) then return 'permission' end
      if choice.finish_reason and choice.finish_reason ~= vim.NIL then
        if choice.finish_reason ~= 'stop' then return 'turn' end
        stopped = true
      end
      if type(delta.content) == 'string' then
        parts[#parts + 1] = delta.content
        process.output(req, delta.content)
      end
    end
    api('/chat/completions', {
      model = model,
      stream = type(req.on_output) == 'function',
      temperature = 0,
      reasoning_effort = cfg.effort,
      messages = messages,
      response_format = {
        type = 'json_schema',
        json_schema = { name = 'editor_proposals', strict = schema == req.schema, schema = schema },
      },
    }, function(result)
      if not result then
        if not stopped or #parts == 0 then return finish('turn') end
        return finish(nil, table.concat(parts))
      end
      -- A server can still choose a single JSON response instead of SSE.
      local choice = result.choices[1]
      if choice.finish_reason ~= 'stop' or type(choice.message.content) ~= 'string' then
        return finish('turn')
      end
      if calls_tool(choice.message) then return finish('permission') end
      finish(nil, choice.message.content)
    end, req.on_output and event)
  end

  function a.request(req, cb)
    if job then return cb('busy') end
    job = { request = req, cb = cb }
    if model then return submit() end
    api('/models', nil, function(result)
      for _, candidate in ipairs(result.data) do
        if type(candidate.id) == 'string' and (not cfg.model or candidate.id == cfg.model) then
          if cfg.effort and not vim.tbl_contains(candidate.supported_reasoning_efforts or {}, cfg.effort) then
            return finish('effort')
          end
          model = candidate.id
          return submit()
        end
      end
      finish('model')
    end)
  end

  function a.cancel(id)
    if job and job.request.id == id then
      job.cancel()
      finish('cancelled')
    end
  end
  function a.stop()
    if job then a.cancel(job.request.id) end
    model = nil
  end
  return a
end
return M
