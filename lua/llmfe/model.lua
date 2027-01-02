local Journal = require('llmfe.journal')
local field = require('llmfe.providers.model_field')
local M = {}

M.order = { 'codex', 'opencode', 'claude', 'pi', 'acp', 'local' }
M.names = {
  codex = 'Codex', opencode = 'OpenCode', claude = 'Claude', pi = 'Pi', acp = 'Gemini', ['local'] = 'Local',
}
local adapters = {}
local fields = { provider = true, model = true, effort = true, fast = true, source = true, url = true }

function M.register(name, adapter)
  assert(field(name) and name:match('^[%w_-]+$') and not M.names[name:lower()], 'llmfe: adapter name')
  assert(type(adapter) == 'table' and type(adapter.request) == 'function', 'llmfe: adapter')
  adapters[name] = adapter
end

function M.custom() return vim.fn.sort(vim.tbl_keys(adapters)) end

local function valid(choice)
  if type(choice) ~= 'table' then return false end
  local code = choice.provider
  if not field(code) then return false end
  if adapters[code] then return vim.tbl_count(choice) == 1 end
  if not M.names[code] or not field(choice.model) then return false end
  if (code == 'codex' or code == 'pi') and not field(choice.source) then return false end
  if code == 'pi' and not vim.startswith(choice.model, choice.source .. '/') then return false end
  if code == 'opencode' and not choice.model:match('^[^/]+/.+') then return false end
  if choice.fast ~= nil and (code ~= 'codex' or type(choice.fast) ~= 'boolean') then return false end
  if choice.effort ~= nil and not field(choice.effort) then return false end
  if choice.source ~= nil and not field(choice.source) then return false end
  if code == 'local' and not M.endpoint(choice.url) then return false end
  if code ~= 'local' and choice.url ~= nil then return false end
  for k in pairs(choice) do if not fields[k] then return false end end
  return true
end

function M.endpoint(url)
  if not field(url) or url:find('[%s?#@]') then return end
  return require('llmfe.providers.http').loopback(url)
end

function M.save(choice)
  if not valid(choice) then return nil, 'model' end
  return Journal.selection():replace(choice)
end

function M.load()
  local choice
  local state = Journal.selection()
  if not vim.uv.fs_lstat(state.path) then return end
  local ok = state:read(function(item) choice = item end)
  if ok and valid(choice) then return choice end
  return nil, 'Saved model unavailable'
end

function M.config(options, choice)
  if not choice then return options end
  local config = vim.tbl_extend('force', options, choice)
  config.adapter = adapters[choice.provider]
  return config
end

function M.source(code, source)
  if code == 'pi' and source then return require('llmfe.providers.opencode_models').source(source) end
  return source
end

function M.label(choice, full)
  local code, id = choice.provider, choice.model
  if not code then return 'Choose model' end
  local name = M.names[code] or code
  local source = choice.source
  if code == 'opencode' and id then
    local provider, model = id:match('^([^/]+)/(.+)$')
    if provider then
      source = require('llmfe.providers.opencode_models').source(provider, source)
      if not full and (provider == 'opencode-go' or provider == 'opencode') then id = model end
    end
  elseif code == 'pi' then
    if not full and id and source and vim.startswith(id, source .. '/') then id = id:sub(#source + 2) end
    source = M.source(code, source)
  end
  local parts = { name }
  if source and source ~= name then
    if vim.startswith(source, name .. ' ') then parts[1] = source else parts[#parts + 1] = source end
  end
  if id then parts[#parts + 1] = id end
  if choice.url then parts[#parts + 1] = choice.url:gsub('^http://', '') end
  if choice.fast ~= nil then parts[#parts + 1] = choice.fast and 'Fast' or 'Standard' end
  if choice.effort then parts[#parts + 1] = choice.effort end
  return table.concat(parts, ' · ')
end

local failures = {
  model = 'model unavailable · :llfme model',
  models = 'no models available · :llfme model',
  route = 'account changed · :llfme model',
  rerouted = 'provider switched model · :llfme model',
  effort = 'unsupported reasoning · :llfme model',
  fast = 'Fast unavailable · :llfme model',
  account = 'account lookup failed',
  Bubblewrap = 'check /usr/bin/bwrap and user namespaces',
  connect = 'connection failed',
  url = 'use an HTTP loopback URL',
  server_error = 'provider unavailable',
  overloaded = 'provider overloaded',
  billing_error = 'check provider billing',
  account_on_hold = 'account on hold',
  offline = 'offline',
  stream = 'connection interrupted',
  truncated = 'connection interrupted',
  httpConnectionFailed = 'connection failed',
  responseStreamDisconnected = 'connection interrupted',
  responseStreamConnectionFailed = 'connection failed',
  http_403 = '403 · access denied',
  http_429 = '429 · rate limited',
  usageLimitExceeded = 'usage limit reached',
  version = 'OpenCode 2.x required',
  spawn = 'could not start process',
  exit = 'provider exited · check CLI configuration',
  review = 'review incomplete',
  ['codex-code-mode-host'] = 'codex  execution host unavailable',
  ['codex-exec-server'] = 'codex  execution server unavailable',
  ['workspace root'] = 'choose a project directory',
  state = 'cannot save model selection',
}

function M.problem(provider, reason)
  local exe = provider == 'acp' and 'gemini' or provider
  if reason == 'executable' or reason == 'spawn' and vim.fn.executable(exe) == 0 then
    return exe .. '  executable unavailable'
  end
  if reason == 'config' then
    return 'check ' .. (provider == 'codex' and '~/.codex/config.toml' or 'provider settings')
  end
  if reason == 'auth' or reason == 'http_401' or reason == 'unauthorized'
      or reason == 'authenticationFailed' then
    if provider == 'local' then return '401 · check local server access' end
    local login = ({
      codex = 'codex login', opencode = '/connect in OpenCode', claude = 'claude auth login',
      pi = '/login in Pi', acp = 'Gemini CLI',
    })[provider] or 'check login'
    return (reason == 'http_401' and '401 · ' or '') .. 'sign in · ' .. login
  end
  if failures[reason] then return failures[reason] end
  local status = reason:match('^http_(%d%d%d)$')
  if status then return 'HTTP ' .. status .. (status:sub(1, 1) == '5' and ' · provider unavailable' or '') end
  return reason
end

function M.explain(provider, reason)
  local label = M.problem(provider, reason)
  if label == reason or reason:find('^http_') or not reason:match('^[%w_.-]+$') then return label end
  return reason .. ' · ' .. label
end

return M
