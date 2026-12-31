-- Local JSON HTTP/1.1 only. Connect directly to a numeric loopback address,
-- never via DNS, redirects, proxies, or a command carrying prompts/secrets.
local uv = vim.uv
local M = {}
local max_head, max_body = 65536, 16 * 1024 * 1024

local function prepare(opts)
  local url = opts.url
  if type(url) ~= 'string' or url:find('[%c%s#]') then return nil, 'url' end
  local authority, path = url:match('^http://([^/]+)(.*)$')
  if not authority then return nil, 'url' end
  local host, port = authority:match('^(.-):(%d+)$')
  host, port = host or authority, tonumber(port) or 80
  if host == 'localhost' then host = '127.0.0.1' end
  if host == '[::1]' then host = '::1' end
  if (host ~= '127.0.0.1' and host ~= '::1') or port < 1 or port > 65535 then return nil, 'url' end
  local method = opts.method or 'POST'
  if not method:match('^[A-Z]+$') then return nil, 'method' end
  local body = ''
  if opts.body ~= nil then
    local ok, encoded = pcall(vim.json.encode, opts.body)
    if not ok then return nil, 'json' end
    body = encoded
  end
  local head = {
    method .. ' ' .. (path ~= '' and path or '/') .. ' HTTP/1.1',
    'Host: ' .. authority,
    'Connection: close',
    'Content-Length: ' .. #body,
  }
  local reserved = { host = true, connection = true, ['content-length'] = true, ['transfer-encoding'] = true }
  for k, v in pairs(opts.headers or {}) do
    if
      type(k) ~= 'string'
      or not k:match('^[%w_-]+$')
      or reserved[k:lower()]
      or type(v) ~= 'string'
      or v:find('%c')
    then
      return nil, 'headers'
    end
    reserved[k:lower()] = true
    head[#head + 1] = k .. ': ' .. v
  end
  if #body > 0 and not reserved['content-type'] then head[#head + 1] = 'Content-Type: application/json' end
  return { host = host, port = port, data = table.concat(head, '\r\n') .. '\r\n\r\n' .. body }
end

-- Handle framing separately from decoding. Both Bun and local model servers
-- may keep the socket open after sending the last chunk.
local function parser(finish)
  local status, size, chunked
  local buf, body, bytes = '', {}, 0
  local function done() finish(nil, table.concat(body), status) end
  return function(err, data)
    if err then return finish('read') end
    if not data then
      if not status or chunked or (size and size ~= bytes) then return finish('truncated') end
      return done()
    end
    if not status then
      buf = buf .. data
      local eoh = buf:find('\r\n\r\n', 1, true)
      if (eoh or #buf) > max_head then return finish('oversize') end
      if not eoh then return end
      local head = buf:sub(1, eoh - 1):lower()
      data, buf = buf:sub(eoh + 4), ''
      status = tonumber(head:match('^http/1%.[01] (%d%d%d)'))
      if not status then return finish('http') end
      if status < 200 or status >= 300 then return finish('http_' .. status, nil, status) end
      if status == 204 or status == 205 then return done() end
      size = tonumber(head:match('\r\ncontent%-length:%s*(%d+)'))
      if size and size > max_body then return finish('oversize') end
      chunked = head:find('\r\ntransfer%-encoding:%s*chunked') ~= nil
    end
    bytes = bytes + #data
    if bytes > max_body then return finish('oversize') end
    if not chunked then
      body[#body + 1] = data
      if size == bytes then return done() end
      if size and bytes > size then return finish('http') end
      return
    end
    buf = buf .. data
    while true do
      local eol = buf:find('\r\n', 1, true)
      if not eol then return end
      local n = tonumber(buf:sub(1, eol - 1):match('^([%da-fA-F]+)') or '', 16)
      if not n or n > max_body then return finish('http') end
      if n == 0 then return done() end
      if #buf < eol + n + 3 then return end
      if buf:sub(eol + n + 2, eol + n + 3) ~= '\r\n' then return finish('http') end
      body[#body + 1] = buf:sub(eol + 2, eol + n + 1)
      buf = buf:sub(eol + n + 4)
    end
  end
end

function M.request(opts, cb)
  local tcp, timer, finished
  local function finish(err, body, status)
    if finished then return end
    finished = true
    if timer then timer:close() end
    if tcp then tcp:close() end
    vim.schedule(function()
      local value
      if not err and body and body ~= '' then
        local ok, decoded = pcall(vim.json.decode, body)
        if not ok then
          err = 'json'
        else
          value = decoded
        end
      end
      cb(err, value, status)
    end)
  end
  local function cancel() finish('cancelled') end
  local request, err = prepare(opts)
  if not request then
    finish(err)
    return cancel
  end
  timer = uv.new_timer()
  tcp = uv.new_tcp()
  if not tcp or not timer then
    finish('socket')
    return cancel
  end
  timer:start(opts.timeout or 120000, 0, function() finish('timeout') end)
  local pending = tcp:connect(request.host, request.port, function(connect_err)
    if finished then return end
    if connect_err then return finish('connect') end
    if not tcp:read_start(parser(finish)) then return finish('read') end
    if
      not tcp:write(request.data, function(write_err)
        if write_err then finish('write') end
      end)
    then
      finish('write')
    end
  end)
  if not pending then finish('connect') end
  return cancel
end

return M
