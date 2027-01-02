local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.env.XDG_STATE_HOME = root
assert(vim.uv.fs_symlink(vim.fn.exepath('python3'), root .. '/python3'))
vim.env.PATH = root
for _, kind in ipairs({ 'pi', 'claude', 'acp' }) do
  vim.env.LLMFE_CATALOG = '1'
  local cmd = root .. '/' .. (kind == 'acp' and 'gemini' or kind)
  assert(vim.uv.fs_copyfile('tests/stream_fixture.py', cmd))
  assert(vim.uv.fs_chmod(cmd, 448))
  local config = {
    root = root,
    memory = { persist = false },
  }
  local a = require('llmfe.providers.' .. kind).new()
  a.start(config)
  local calls, issue, catalog = 0
  local function done(err, result)
    calls, issue, catalog = calls + 1, err, result
  end
  local startup = {}
  local cancel = a.catalog(done, function(event) startup[event.action] = event.kind end)
  assert(vim.wait(2000, function() return calls > 0 end, 5), kind)
  cancel()
  assert(calls == 1 and not issue and catalog and #catalog.models > 0, tostring(issue))
  assert(startup.starting == 'activity' and startup.checking == 'activity' and not startup.waiting)
  assert(not vim.inspect(catalog):find('hidden', 1, true))
  local first = catalog.models[1]
  if kind == 'pi' then
    assert(catalog.default == 'example/test' and catalog.effort == 'low')
    assert(first.id == 'example/test' and first.source == 'example' and first.name == 'Model')
    assert(vim.deep_equal(first.efforts, { 'low', 'high' }))
    assert(catalog.models[2].id == 'other/test' and #catalog.models[2].efforts == 0)
    local gateway = catalog.models[3]
    assert(gateway.id == 'gateway/example/test' and gateway.source == 'gateway')
    assert(vim.deep_equal(gateway.efforts, { 'off', 'minimal', 'low', 'high', 'xhigh', 'max' }))
  elseif kind == 'claude' then
    assert(first.id == 'claude-sonnet-4-6' and vim.deep_equal(first.efforts, { 'low', 'high' }) and not first.source)
  else
    assert(catalog.default == 'gemini' and first.id == 'gemini' and #first.efforts == 0 and not first.source)
  end
  a.stop()
  a.start(config)
  a.catalog(done)()
  a.stop()
  vim.wait(10)
  assert(calls == 2 and issue == 'cancelled' and not catalog, kind)
  vim.env.LLMFE_FAILURE = 'auth'
  a.start(config)
  a.catalog(done)
  assert(vim.wait(2000, function() return calls == 3 end, 5), kind)
  assert(issue == (kind == 'pi' and 'http_401' or 'auth') and not catalog, tostring(issue))
  a.stop()
  if kind == 'pi' then
    vim.env.LLMFE_FAILURE = 'empty'
    a.start(config)
    a.catalog(done)
    assert(vim.wait(2000, function() return calls == 4 end, 5))
    assert(issue == 'auth' and not catalog, tostring(issue))
    a.stop()
  end
  vim.env.LLMFE_CATALOG = nil
  config.model, config.source = first.id, first.source
  local failures = {
    auth = kind == 'claude' and 'auth' or 'http_401',
    other = ({ pi = 'connect', acp = 'http_429', claude = 'model' })[kind],
  }
  if kind == 'pi' then
    config.effort = 'low'
    failures.route, failures['signed-out'] = 'route', 'auth'
    failures.removed, failures.effort = 'model', 'effort'
  elseif kind == 'claude' then
    failures.changed, failures.rerouted = 'model', 'rerouted'
  end
  for failure, expected in pairs(failures) do
    vim.env.LLMFE_FAILURE = failure
    a.start(config)
    local status, error_code = {}
    a.request({
      id = 1,
      system = 'edits',
      schema = { type = 'object' },
      prompt = 'never run',
      on_activity = function(action, detail)
        status[action] = detail
      end,
    }, function(err) error_code = err end)
    assert(vim.wait(2000, function() return error_code end, 5), kind)
    assert(error_code == expected, kind .. ' ' .. failure .. ' ' .. error_code)
    assert(status.starting and status.checking, vim.inspect(status))
    local submitted = failure == 'auth' or failure == 'other' or failure == 'rerouted'
    assert((status.waiting ~= nil) == submitted, vim.inspect(status))
    assert(not vim.inspect(status):find('hidden', 1, true))
    a.stop()
  end
  vim.env.LLMFE_FAILURE = nil
end
vim.fn.delete(root, 'rf')
print('ok - isolated model metadata, source, effort and cancellation without prompts')
