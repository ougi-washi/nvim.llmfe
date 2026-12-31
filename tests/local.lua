local adapter = require('ai_fe.providers.local').new()
adapter.start({ url = 'http://example.com/v1', timeout = 500 })
local problem
adapter.request({ id = 1 }, function(err) problem = err end)
assert(vim.wait(500, function() return problem ~= nil end, 5))
assert(problem == 'url', tostring(problem))
adapter.stop()
print('ok - refuse non-loopback model endpoints')
