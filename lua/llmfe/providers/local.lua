local http = require('llmfe.providers.http')
local M = {}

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

  local function api(path, body, cb)
    local owner = job
    owner.cancel = http.request({
      method = body and 'POST' or 'GET',
      url = url .. path,
      body = body,
      timeout = cfg.timeout,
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
      -- Local constrained decoders can spend most of a small model's
      -- output budget filling every optional field on every lookup.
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
    api('/chat/completions', {
      model = model,
      stream = false,
      temperature = 0,
      reasoning_effort = cfg.effort,
      messages = messages,
      response_format = {
        type = 'json_schema',
        json_schema = { name = 'editor_proposals', strict = schema == req.schema, schema = schema },
      },
    }, function(result)
      local choice = result.choices[1]
      if choice.finish_reason ~= 'stop' or type(choice.message.content) ~= 'string' then
        return finish('turn')
      end
      if type(choice.message.tool_calls) == 'table' and #choice.message.tool_calls > 0 then
        return finish('permission')
      end
      finish(nil, choice.message.content)
    end)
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
