local field = require('llmfe.providers.model_field')
local M = {}

local reasons = {
  ['provider.transport'] = 'connect',
  ['provider.auth'] = 'auth',
  ['provider.configuration'] = 'config',
  ['provider.not_found'] = 'model',
  ['model.not_found'] = 'model',
}

function M.category(problem)
  if type(problem) ~= 'table' then return end
  local status = problem.status or problem.statusCode
  if type(status) == 'number' then return 'http_' .. status end
  local name = field(problem.type or problem._tag)
  return reasons[name] or name and name:match('^[%w_-]+$')
end

function M.id(model)
  if type(model) ~= 'table' or model.enabled == false or model.type and model.type ~= 'chat' then return end
  local provider, id = field(model.providerID), field(model.id)
  if provider and id and not provider:find('/', 1, true) then return provider .. '/' .. id end
end

function M.route(expected, actual)
  local id = M.id(actual)
  if not id then return nil, nil, 'model' end
  local effort = field(actual.variant)
  if id ~= M.id(expected) then return id, effort, 'model' end
  if actual.variant == nil or actual.variant == vim.NIL then effort = expected.variant end
  if expected.variant and effort ~= expected.variant then return id, effort, 'effort' end
  return id, effort
end

function M.source(id, name)
  if id == 'opencode-go' then return 'OpenCode Go' end
  if id == 'opencode' then return 'OpenCode API' end
  return field(name) or id
end

function M.catalog(providers, models, default)
  local result = { models = {} }
  local names, seen = {}, {}
  for _, provider in ipairs(providers) do
    if field(provider.id) then
      names[provider.id] = provider.activation ~= 'disabled' and M.source(provider.id, provider.name)
    end
  end
  local selected = M.id(default)
  for _, model in ipairs(models) do
    local id = M.id(model)
    if id and not seen[id] and names[model.providerID] ~= false then
      seen[id] = true
      local item = {
        id = id,
        name = field(model.name) or model.id,
        source = names[model.providerID] or M.source(model.providerID),
        efforts = {},
      }
      for _, variant in ipairs(model.variants or {}) do
        if field(variant.id) then item.efforts[#item.efforts + 1] = variant.id end
      end
      if id == selected then result.default, result.source = id, item.source end
      result.models[#result.models + 1] = item
    end
  end
  if #result.models == 0 then return nil, 'models' end
  if selected and not result.default then result.warning = 'Configured model unavailable' end
  return result
end

return M
