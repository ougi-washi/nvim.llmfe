local text = require('llmfe.providers.model_field')
local M = {}

function M.category(err)
  local info = type(err) == 'table' and err.codexErrorInfo
  if type(info) == 'table' then
    local name, data = next(info)
    local status = type(data) == 'table' and data.httpStatusCode
    if type(status) == 'number' and status >= 400 and status < 600 then return 'http_' .. status end
    info = name
  end
  if info == 'modelNotFound' then return 'model' end
  if info == 'unauthorized' then return 'auth' end
  return text(info) and info:match('^%a%w*$')
end

function M.source(provider, result)
  local account = type(result.account) == 'table' and result.account
  if not account and result.requiresOpenaiAuth then return nil end
  if provider and provider ~= 'openai' then return provider end
  if not account then return 'unknown' end
  if account.type == 'chatgpt' then
    local plan = text(account.planType)
    if not plan or plan == 'unknown' then return 'ChatGPT' end
    return 'ChatGPT ' .. plan:gsub('_', ' '):gsub('%f[%a]%a', string.upper)
  end
  local names = { apiKey = 'API', amazonBedrock = 'Bedrock', gcp = 'GCP' }
  return names[account.type] or 'unknown'
end

function M.fast_tier(entry)
  local tiers = entry.serviceTiers or {}
  for _, tier in ipairs(tiers) do
    if tier.id == 'priority' or tier.id == 'fast' then return tier.id end
    if text(tier.id) and (tier.name or ''):lower() == 'fast' then return tier.id end
  end
  if #tiers == 0 and vim.tbl_contains(entry.additionalSpeedTiers or {}, 'fast') then return 'priority' end
end

local function list(job, catalog, provider, tier, done)
  local seen, pages = {}, {}
  job:status('reading', 'models')
  local function page(cursor)
    local params = { modelProvider = provider, cursor = cursor, includeHidden = true }
    job:rpc('model/list', params, function(result, err)
      if err then return done('models') end
      if not vim.islist(result.data) then return done('protocol') end
      for _, item in ipairs(result.data) do
        local id = text(item.model)
        if not id then return done('protocol') end
        if not catalog.default and item.isDefault then catalog.default = id end
        if not seen[id] and (not item.hidden or id == catalog.default or id == job.adapter.config.model) then
          local fast = M.fast_tier(item)
          local row = {
            id = id,
            name = text(item.displayName) or id,
            source = catalog.source,
            efforts = {},
            default_effort = text(item.defaultReasoningEffort),
            fast = fast ~= nil,
            tier = fast,
          }
          for _, option in ipairs(item.supportedReasoningEfforts or {}) do
            local effort = text(option.reasoningEffort)
            if effort then row.efforts[#row.efforts + 1] = effort end
          end
          if id == catalog.default then
            local current = tier or item.defaultServiceTier
            catalog.fast = current == 'fast' or current == 'priority' or fast ~= nil and current == fast
            catalog.effort = catalog.effort or row.default_effort
          end
          seen[id] = true
          catalog.models[#catalog.models + 1] = row
        end
      end
      local next_page = result.nextCursor
      if type(next_page) == 'string' and next_page ~= '' then
        if pages[next_page] then return done('protocol') end
        pages[next_page] = true
        return page(next_page)
      end
      if #catalog.models == 0 then return done('models') end
      if catalog.default and not seen[catalog.default] then
        catalog.warning = 'Configured model unavailable'
      end
      done(nil, catalog, provider)
    end)
  end
  page()
end

function M.read(job, done)
  local opts = { cwd = job.adapter.config.root, excludeOrigins = true }
  job:status('checking', 'configuration')
  job:rpc('config/read', opts, function(result, err)
    if err or type(result.config) ~= 'table' then return done('config') end
    local config = result.config
    local provider, tier = text(config.model_provider), text(config.service_tier)
    local catalog = {
      models = {},
      default = text(config.model),
      effort = text(config.model_reasoning_effort),
    }
    job:status('checking', 'account')
    job:rpc('account/read', { refreshToken = false }, function(account, problem)
      if problem then return done('account') end
      catalog.source = M.source(provider, account)
      if not catalog.source then return done('auth') end
      local expected = job.request and job.adapter.config.source
      if expected and catalog.source ~= expected then return done('route') end
      list(job, catalog, provider, tier, done)
    end)
  end)
end

return M
