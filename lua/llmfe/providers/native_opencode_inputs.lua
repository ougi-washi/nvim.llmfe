-- OpenCode v2 permissions and forms can originate in any descendant.
-- A reconnect can replay an open request while its editor prompt is visible.
local M = {}

local function visible(field, answers)
  if field.hidden then return false end
  for _, condition in ipairs(field.when or {}) do
    if (condition.op == 'eq') ~= (answers[condition.key] == condition.value) then return false end
  end
  return true
end

local function form(request, ask, send)
  local fields, answers, index = request.fields, vim.empty_dict(), 0
  local function cancel() send('DELETE', '', nil) end
  local function next_field()
    index = index + 1
    local field = fields[index]
    if not field then return send('POST', '/reply', { answer = answers }) end
    if not visible(field, answers) then return next_field() end
    if field.type == 'external' then return cancel() end
    local title, detail = field.title or request.title, field.description or field.key
    local function accept(value)
      if value == nil then return cancel() end
      answers[field.key] = value
      next_field()
    end
    local multiple = field.type == 'multiselect'
    local selected = {}
    local function choose(custom)
      local labels, values = {}, {}
      if field.type == 'boolean' then
        labels, values = { 'Yes', 'No' }, { true, false }
      elseif field.options and not custom then
        for _, option in ipairs(field.options) do
          local label = option.label or option.value
          if option.description then label = label .. ' · ' .. option.description end
          if multiple and vim.list_contains(selected, option.value) then label = '✓ ' .. label end
          labels[#labels + 1], values[#values + 1] = label, option.value
        end
        if field.custom then labels[#labels + 1] = 'Other…' end
        if multiple then labels[#labels + 1] = 'Done' end
      end
      ask('question', title, detail, #labels > 0 and labels or nil, function(choice)
        if choice == nil then return cancel() end
        if multiple and #labels > 0 and choice == #labels then return accept(selected) end
        if #labels > 0 and field.custom and choice == #values + 1 then return choose(true) end
        local value = choice
        if #labels > 0 then value = values[choice] end
        if field.type == 'integer' or field.type == 'number' then
          value = tonumber(value)
          if not value or (field.type == 'integer' and value % 1 ~= 0) then return choose() end
        end
        if not multiple or value == nil then return accept(value) end
        for i, entry in ipairs(selected) do
          if entry == value then
            table.remove(selected, i)
            return choose()
          end
        end
        selected[#selected + 1] = value
        if #labels == 0 and not field.options then return accept(selected) end
        choose()
      end)
    end
    choose()
  end
  next_field()
end

function M.open(job, kind, request)
  local id = request.id
  if type(id) ~= 'string' or not id:match('^[%w_-]+$') then return job:finish('protocol') end
  if job.prompts[id] then return end
  local path = 'session/' .. request.sessionID .. '/' .. kind .. '/' .. id
  local function send(method, suffix, body)
    job.prompts[id] = true
    job:api(method, path .. suffix, body, function(err, _, status)
      -- A user may have answered in OpenCode while this prompt was open.
      if err and status ~= 404 and status ~= 409 then job:finish(err) end
    end)
  end
  local function ask(which, title, detail, choices, reply)
    local ticket = {}
    job.prompts[id] = ticket
    local function answer(choice)
      if job.adapter.job ~= job or job.prompts[id] ~= ticket then return end
      job.prompts[id] = true
      reply(choice)
    end
    local event = { kind = which, title = title, detail = detail, choices = choices, reply = answer }
    if not job:emit(event) then return answer(nil) end
    ticket.dismiss = event.dismiss
  end
  if kind == 'form' then return form(request, ask, send) end
  local detail = table.concat(request.resources or {}, '\n')
  if request.message then detail = request.message .. '\n' .. detail end
  ask(
    'permission',
    request.action,
    detail,
    { 'Allow once', 'Reject' },
    function(choice) send('POST', '/reply', { decision = choice == 1 and 'once' or 'reject' }) end
  )
end

return M
