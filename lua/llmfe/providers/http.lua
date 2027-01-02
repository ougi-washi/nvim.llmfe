-- Local JSON HTTP/1.1 only. Connect directly to a numeric loopback address,
-- never via DNS, redirects, proxies, or a command carrying prompts/secrets.
local uv = vim.uv
local M = {}

function M.loopback(url)
  if type(url) ~= 'string' or url:find('[%c%s#]') then return nil, 'url' end
  local authority, path = url:match('^http://([^/]+)(.*)$')
  if not authority then return nil, 'url' end
  local host, port = authority:match('^(.-):(%d+)$')
  host, port = host or authority, tonumber(port) or 80
  if host == 'localhost' then host = '127.0.0.1' end
  if host == '[::1]' then host = '::1' end
  if (host ~= '127.0.0.1' and host ~= '::1') or port < 1 or port > 65535 then return nil, 'url' end
  return { host = host, port = port, authority = authority, path = path }
end

local function prepare(opts)
  local endpoint, err = M.loopback(opts.url)
  if not endpoint then return nil, err end
  local host, port, authority, path = endpoint.host, endpoint.port, endpoint.authority, endpoint.path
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

-- Event boundaries are independent of TCP reads, HTTP chunks and UTF-8.
-- Ignore heartbeats and metadata. Retain only the unfinished event.
local function events(emit)
  local parts, fields, cr = {}, {}
  local function line()
    local text = table.concat(parts)
    parts = {}
    if text == '' and #fields > 0 then
      local data = table.concat(fields, '\n')
      fields = {}
      if data == '[DONE]' then return true end
      if data ~= '' then emit(data) end
    elseif text:sub(1, 5) == 'data:' then
      fields[#fields + 1] = text:sub(text:byte(6) == 32 and 7 or 6)
    end
  end
  return function(chunk)
    local pos = 1
    while pos <= #chunk do
      if cr and chunk:byte(pos) == 10 then pos = pos + 1 end
      local nl = chunk:find('[\r\n]', pos)
      parts[#parts + 1] = chunk:sub(pos, nl and nl - 1 or -1)
      cr = nl and chunk:byte(nl) == 13
      if not nl then return end
      if line() then return true end
      pos = nl + 1
    end
  end
end

-- Handle framing separately from decoding. Both Bun and local model servers
-- may keep the socket open after sending the last chunk.
local function parser(finish, emit)
  local status, size, chunked, remaining
  local header, fragments, body, bytes = {}, {}, {}, 0
  local stream
  local function done() finish(nil, not stream and table.concat(body) or nil, status) end
  local function append(part)
    if stream then return stream(part) end
    body[#body + 1] = part
  end

  -- Only buffer incomplete framing lines. Payload fragments go straight to
  -- the body, even when one large HTTP chunk spans many socket reads.
  return function(err, data)
    if err then return finish('read') end
    if not data then
      if not status or chunked or (size and size ~= bytes) then return finish('truncated') end
      return done()
    end
    local pos = 1
    while pos <= #data do
      if status and not chunked then
        local part = data:sub(pos)
        bytes = bytes + #part
        if size and bytes > size then return finish('http') end
        if append(part) or size == bytes then return done() end
        return
      elseif remaining and remaining > 0 then
        local n = math.min(remaining, #data - pos + 1)
        if append(data:sub(pos, pos + n - 1)) then return done() end
        remaining, pos = remaining - n, pos + n
      else
        local nl = data:find('\n', pos, true)
        fragments[#fragments + 1] = data:sub(pos, nl and nl - 1 or #data)
        if not nl then return end
        local line = table.concat(fragments)
        fragments, pos = {}, nl + 1
        if line:sub(-1) ~= '\r' then return finish('http') end
        line = line:sub(1, -2)
        if not status then
          if line ~= '' then
            header[#header + 1] = line
          else
            local head = table.concat(header, '\r\n'):lower()
            header = nil
            status = tonumber(head:match('^http/1%.[01] (%d%d%d)'))
            if not status then return finish('http') end
            if status < 200 or status >= 300 then return finish('http_' .. status, nil, status) end
            if emit and head:find('\r\ncontent%-type:%s*text/event%-stream') then stream = events(emit) end
            size = tonumber(head:match('\r\ncontent%-length:%s*(%d+)'))
            chunked = head:find('\r\ntransfer%-encoding:%s*chunked') ~= nil
            if status == 204 or status == 205 or (size == 0 and not chunked) then return done() end
          end
        elseif remaining == 0 then
          if line ~= '' then return finish('http') end
          remaining = nil
        else
          remaining = tonumber(line:match('^(%x+)') or '', 16)
          if not remaining or remaining < 0 then return finish('http') end
          if remaining == 0 then return done() end
        end
      end
    end
  end
end

function M.request(opts, cb)
  local tcp, finished, cancelled, stream_error
  local function finish(err, body, status)
    if finished then return end
    finished = true
    if tcp then tcp:close() end
    vim.schedule(function()
      err = err or stream_error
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
  local function cancel()
    cancelled = true
    finish('cancelled')
  end
  local emit = opts.on_event and vim.schedule_wrap(function(data)
    if cancelled or stream_error then return end
    local ok, event = pcall(vim.json.decode, data)
    if ok then
      ok, stream_error = pcall(opts.on_event, event)
      if not ok then stream_error = 'protocol' end
    else
      stream_error = 'json'
    end
    if stream_error then finish(stream_error) end
  end)
  local request, err = prepare(opts)
  if not request then
    finish(err)
    return cancel
  end
  tcp = uv.new_tcp()
  if not tcp then
    finish('socket')
    return cancel
  end
  local pending = tcp:connect(request.host, request.port, function(connect_err)
    if finished then return end
    if connect_err then return finish('connect') end
    if not tcp:read_start(parser(finish, emit)) then return finish('read') end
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
