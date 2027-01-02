local kinds = {
  authentication_failed = 'auth',
  cloud_credential_error = 'auth',
  oauth_org_not_allowed = 'auth',
  rate_limit = 'http_429',
  billing_error = 'billing_error',
  overloaded = 'overloaded',
  model_not_found = 'model',
  server_error = 'server_error',
  account_on_hold = 'account_on_hold',
}

return function(problem)
  local code, message
  if type(problem) == 'table' then
    code, message = problem.code, problem.message
  else
    message = problem
  end
  if code == -32000 then return 'auth' end
  if type(code) == 'number' and code >= 400 and code < 600 then return 'http_' .. code end
  if type(message) ~= 'string' then return end
  if kinds[message] then return kinds[message] end
  local status = message:match('^([45]%d%d)%f[%D]') or message:match('^HTTP ([45]%d%d)%f[%D]')
  if status then return 'http_' .. status end
  if message:find('^No API key') or message:find('^Not authenticated') then return 'auth' end
  if message:find('^Connection error') or message:find('^fetch failed')
      or message:find('ECONNREFUSED', 1, true) or message:find('ENOTFOUND', 1, true) then
    return 'connect'
  end
end
