-- Optional language services. Only issue read-only methods on already
-- attached clients. Locations are hints until the project validates the
-- complete source. Never ask Neovim to jump to or load an LSP location.
local api = vim.api
local scope = require('llmfe.scope')
local syntax = require('llmfe.syntax')
local M = {}

local methods = {
  definition = { 'definition' },
  declaration = { 'declaration' },
  implementation = { 'implementation' },
  consumers = { 'references' },
  dependencies = { 'typeDefinition' },
  impact = { 'definition', 'references' },
}
local hierarchy = {
  consumers = {
    prepareCallHierarchy = { 'callHierarchy/incomingCalls', 'caller' },
    prepareTypeHierarchy = { 'typeHierarchy/subtypes', 'subtype' },
  },
  dependencies = {
    prepareCallHierarchy = { 'callHierarchy/outgoingCalls', 'callee' },
    prepareTypeHierarchy = { 'typeHierarchy/supertypes', 'inherited' },
  },
}

-- Resolve only requested identifiers, with one source pass for a whole
-- batch. No implicit language server startup, cursor moves or buffer loads.
function M.positions(project, words)
  local origin, lsp = project.origin, package.loaded['vim.lsp']
  local points = {}
  if not origin or not lsp or not api.nvim_buf_is_loaded(origin.buf)
    or api.nvim_buf_get_name(origin.buf) ~= origin.path
    or #lsp.get_clients({ bufnr = origin.buf }) == 0 then return points end
  local name = scope.relative(project.root, origin.path)
  if not name or not project.names[name] then return points end
  local remaining, inspect = vim.tbl_count(words), nil
  local function locate(row, line, focus)
    for index, word in line:gmatch('()([%w_\128-\255]+)') do
      local col = index - 1
      if words[word] and not points[word] and (not focus or col <= focus and col + #word >= focus) then
        if inspect == nil then inspect = syntax.reader(project, name) or false end
        local info = inspect and inspect(row + 1, word, col)
        if inspect and not (info and info.skip) then
          points[word] = { { buf = origin.buf, row = row, col = col } }
          remaining = remaining - 1
          if remaining == 0 then return true end
        end
      end
    end
  end
  -- Prefer the symbol at the cursor to an unrelated earlier use.
  if origin.row and origin.col then
    local line = api.nvim_buf_get_lines(origin.buf, origin.row, origin.row + 1, false)[1]
    if line and locate(origin.row, line, origin.col) then return points end
  end
  local size = api.nvim_buf_line_count(origin.buf)
  for start = 0, size - 1, 256 do
    local lines = api.nvim_buf_get_lines(origin.buf, start, math.min(size, start + 256), false)
    for i, line in ipairs(lines) do
      if locate(start + i - 1, line) then return points end
    end
    project:checkpoint()
  end
  return points
end

local function location(project, prefix, raw, relation, score, symbol, spots, distance)
  if type(raw) ~= 'table' then return end
  local item = raw.from or raw.to or raw.location or raw
  if type(item) ~= 'table' then return end
  local uri = item.uri or item.targetUri
  if type(uri) ~= 'string' or not vim.startswith(uri, 'file:') then return end
  local ok, path = pcall(vim.uri_to_fname, uri)
  local name = ok and scope.relative(project.root, path)
  if not name or not project.names[name] then return end
  if not project:locate(name) then return end
  if not scope.within(prefix, name) then
    -- A hierarchy may start at the origin outside the requested subtree.
    -- Never emit that location as a result.
    if relation == 'definition' then return item end
    return
  end
  local range = item.range or item.targetRange or item.targetSelectionRange
  local selected = raw.from and raw.fromRanges and raw.fromRanges[1] or item.selectionRange
    or item.targetSelectionRange or range
  local row = selected and selected.start and selected.start.line
  if type(row) ~= 'number' or row < 0 or row % 1 ~= 0 then return end
  local first = range and range.start and range.start.line
  local last = range and range['end'] and range['end'].line
  if type(first) ~= 'number' or type(last) ~= 'number' or first >= last then
    first, last = nil, nil
  else
    first, last = first + 1, last + (range['end'].character == 0 and 0 or 1)
  end
  spots[#spots + 1] = {
    path = name, row = row + 1, first = first, last = last, score = score, relation = relation,
    symbol = symbol, method = 'lsp', distance = distance,
  }
  return item
end

local function run(project, buf, clients, points, symbol, op, prefix, done)
  local queue, requests, spots, seen, detached = {}, {}, {}, {}, {}
  local active, head, closed = 0, 1, false
  local interrupt, listener
  local function finish(cancelled)
    if closed then return end
    closed = true
    if listener then pcall(api.nvim_del_autocmd, listener) end
    project.cancel[interrupt] = nil
    for call in pairs(requests) do
      pcall(call.client.cancel_request, call.client, call.id)
    end
    if not cancelled then done(spots, not next(detached)) end
  end
  interrupt = function() finish(true) end
  project.cancel[interrupt] = true
  local function ask(client, method, params, receive, prepared)
    if not prepared and not client:supports_method(method, buf) then return end
    queue[#queue + 1] = { client = client, method = method, params = params, receive = receive }
  end
  local function hierarchy_calls(client, kind, item, word, depth)
    if type(item) ~= 'table' or not item.uri or not item.range then return end
    local start = item.range.start
    local key = table.concat({ client.id, kind, item.uri, start.line, start.character or 0, item.name or '' }, '\0')
    if seen[key] then return end
    seen[key] = true
    local method = hierarchy[op][kind]
    ask(client, method[1], { item = item }, function(raw)
      local child = location(project, prefix, raw, method[2], 86 / depth, word, spots, depth)
      if child then hierarchy_calls(client, kind, child, child.name or word, depth + 1) end
    end, true)
  end
  local doc = { uri = vim.uri_from_bufnr(buf) }
  for _, client in ipairs(clients) do
    if op == 'definition' and (#points == 0 or not client:supports_method('textDocument/definition', buf)) then
      ask(client, 'workspace/symbol', { query = symbol }, function(raw)
        if raw.name == symbol then location(project, prefix, raw, 'definition', 100, symbol, spots, 1) end
      end)
    end
    for _, pt in ipairs(points) do
      project:checkpoint()
      local line = api.nvim_buf_get_lines(buf, pt.row, pt.row + 1, false)[1] or ''
      if line:sub(pt.col + 1, pt.col + #symbol) == symbol then
        local char = vim.str_utfindex(line, client.offset_encoding or 'utf-16', pt.col, false)
        local params = { textDocument = doc, position = { line = pt.row, character = char } }
        for _, method in ipairs(methods[op]) do
          local args = method == 'references'
            and vim.tbl_extend('force', params, { context = { includeDeclaration = false } }) or params
          ask(client, 'textDocument/' .. method, args, function(raw)
            local relation = method == 'references' and 'reference' or method
            location(project, prefix, raw, relation, 105, symbol, spots, 1)
          end)
        end
        for kind in pairs(hierarchy[op] or {}) do
          ask(client, 'textDocument/' .. kind, params, function(raw)
            local item = location(project, prefix, raw, 'definition', 90, symbol, spots, 1)
            if item then hierarchy_calls(client, kind, item, symbol, 1) end
          end)
        end
      end
    end
  end
  local function drain()
    if closed then return end
    while active < 6 and head <= #queue do
      local call = queue[head]
      queue[head], head = false, head + 1
      local function reply(err, result)
        if closed or not requests[call] then return end
        requests[call] = nil
        local function complete()
          active = active - 1
          drain()
        end
        if err or type(result) ~= 'table' then return complete() end
        if result.uri or result.targetUri then result = { result } end
        project:run(function()
          for _, raw in ipairs(result) do
            pcall(call.receive, raw)
            project:checkpoint()
          end
        end, complete)
      end
      if not detached[call.client.id] then
        local ok, sent, id = pcall(call.client.request, call.client, call.method, call.params,
          vim.schedule_wrap(reply), buf)
        if ok and sent then
          call.id, requests[call], active = id, true, active + 1
        end
      end
    end
    if active == 0 then finish() end
  end
  -- Neovim does not deliver response callbacks for an exited server. Retire
  -- only that client's outstanding work and let the remaining clients finish.
  listener = api.nvim_create_autocmd({ 'LspDetach', 'BufUnload' }, {
    buffer = buf,
    callback = function(event)
      if event.event == 'BufUnload' then
        for _, client in ipairs(clients) do detached[client.id] = true end
      else
        detached[event.data.client_id] = true
      end
      for call in pairs(requests) do
        if detached[call.client.id] then
          requests[call], active = nil, active - 1
          pcall(call.client.cancel_request, call.client, call.id)
        end
      end
      vim.schedule(drain)
    end,
  })
  -- Queue construction can yield before the listener is installed.
  for _, client in ipairs(clients) do
    if not vim.lsp.buf_is_attached(buf, client.id) then detached[client.id] = true end
  end
  drain()
end

-- A changed consumer, even outside the source, invalidates the relationship.
-- A definition lookup never starts either hierarchy.
local function resolve_buffer(project, buf, points, symbol, op, prefix)
  if not api.nvim_buf_is_loaded(buf) then return {} end
  local name = scope.relative(project.root, api.nvim_buf_get_name(buf))
  if not name or not project.names[name] or not project:validate(name) then return {} end
  local clients = vim.lsp.get_clients({ bufnr = buf })
  if #clients == 0 then return {} end
  local key = { project.revision, buf, symbol, op, prefix }
  for _, client in ipairs(clients) do key[#key + 1] = client.id end
  for _, pt in ipairs(points) do key[#key + 1] = { pt.row, pt.col } end
  key = vim.fn.sha256(vim.json.encode(key))
  local cache = project.inventory.semantic
  if cache[key] then
    project.stats.lsp_hits = project.stats.lsp_hits + 1
    return vim.deepcopy(cache[key])
  end
  project.resolving = project.resolving or {}
  return coroutine.yield(function(resume)
    if project.resolving[key] then
      table.insert(project.resolving[key], resume)
      return
    end
    project.resolving[key] = { resume }
    local function done(spots, complete)
      if complete and vim.tbl_count(cache) < 24 then cache[key] = vim.deepcopy(spots) end
      local pending = project.resolving[key]
      project.resolving[key] = nil
      for _, wake in ipairs(pending) do wake(vim.deepcopy(spots)) end
    end
    project:run(function()
      run(project, buf, clients, points, symbol, op, prefix, done)
      return true
    end, function(ok)
      if not ok then done({}, false) end
    end)
  end)
end

function M.resolve(project, symbol, op, prefix, positions)
  if not package.loaded['vim.lsp'] then return {} end
  local by_buffer, hits = {}, {}
  for _, pt in ipairs(positions or {}) do
    if pt.buf then
      local list = by_buffer[pt.buf] or {}
      list[#list + 1] = pt
      by_buffer[pt.buf] = list
    end
  end
  if not next(by_buffer) and op == 'definition' and project.origin then
    by_buffer[project.origin.buf] = {}
  end
  for buf, points in pairs(by_buffer) do
    vim.list_extend(hits, resolve_buffer(project, buf, points, symbol, op, prefix))
  end
  return hits
end

return M
