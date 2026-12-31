-- Optional language services. Only issue read-only methods on already
-- attached clients. Locations are hints until the project validates the
-- complete source. Never ask Neovim to jump to or load an LSP location.
local api = vim.api
local scope = require('llmfe.scope')
local M = {}

local methods = {
  { 'definition', 105 }, { 'declaration', 100 }, { 'typeDefinition', 97 },
  { 'implementation', 96 }, { 'references', 70 },
}
local hierarchy = {
  prepareCallHierarchy = { { 'callHierarchy/incomingCalls', 'caller' }, { 'callHierarchy/outgoingCalls', 'callee' } },
  prepareTypeHierarchy = { { 'typeHierarchy/supertypes', 'inherited' }, { 'typeHierarchy/subtypes', 'subtype' } },
}

local function positions(project, origin, plan, symbol, count)
  local span = origin.span
  if symbol or (plan.targets[1] and plan.targets[1].kind == 'file' and not plan.targets[1].revision) then
    span = nil
  end
  local first = span and span.row or 0
  local stop = span and span.end_row + (span.linewise and 0 or 1) or api.nvim_buf_line_count(origin.buf)
  local unique, out = {}, {}
  for row = first, math.max(stop - 1, first) do
    local line = api.nvim_buf_get_lines(origin.buf, row, row + 1, false)[1] or ''
    local from = span and row == first and (span.col or 0) or 0
    local to = span and not span.linewise and row == span.end_row and span.end_col or math.huge
    for index, word in line:gmatch('()([%w_\128-\255]+)') do
      local col = index - 1
      if (not symbol or word == symbol) and col + #word > from and col < to and #word <= 512 then
        local score = math.min(48, #word)
        if plan.instruction:find(word, 1, true) then score = score + 60 end
        if (span or not plan.targets[1] or not plan.targets[1].text) and row == origin.row
          and col <= origin.col and col + #word >= origin.col then
          score = score + 100
        end
        if not unique[word] or score > unique[word].score then
          unique[word] = { word = word, row = row, line = line, col = col, score = score }
        end
      end
    end
    project:checkpoint()
  end
  for _, item in pairs(unique) do out[#out + 1] = item end
  table.sort(out, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.row ~= b.row then return a.row < b.row end
    return a.col < b.col
  end)
  return vim.list_slice(out, 1, count)
end

local function location(project, raw, relation, score, symbol, spots, distance)
  if type(raw) ~= 'table' then return end
  local item = raw.from or raw.to or raw.location or raw
  if type(item) ~= 'table' then return end
  local uri = item.uri or item.targetUri
  if type(uri) ~= 'string' or not vim.startswith(uri, 'file:') then return end
  local ok, path = pcall(vim.uri_to_fname, uri)
  local name = ok and scope.relative(project.root, path)
  if not name or not project.names[name] or not project:locate(name) then return end
  local range = item.range or item.targetRange or item.targetSelectionRange
  local selected = raw.from and raw.fromRanges and raw.fromRanges[1] or item.selectionRange
    or item.targetSelectionRange or range
  local row = selected and selected.start and selected.start.line
  if type(row) ~= 'number' or row < 0 or row % 1 ~= 0 then return end
  local first = range.start and range.start.line
  local last = range['end'] and range['end'].line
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

local function run(project, buf, clients, points, symbol, done)
  local queue, requests, spots, seen = {}, {}, {}, {}
  local active, head, timer, closed = 0, 1, nil, false
  local interrupt
  local function finish(reason)
    if closed then return end
    closed = true
    project.cancel[interrupt] = nil
    if timer and not timer:is_closing() then timer:close() end
    for call in pairs(requests) do
      pcall(call.client.cancel_request, call.client, call.id)
    end
    if reason ~= 'cancel' then done(spots, not reason) end
  end
  interrupt = function() finish('cancel') end
  project.cancel[interrupt] = true
  local function ask(client, method, params, receive, prepared)
    if #queue >= 160 then return end
    if not prepared and not client:supports_method(method, buf) then return end
    queue[#queue + 1] = { client = client, method = method, params = params, receive = receive }
  end
  local function hierarchy_calls(client, kind, item, word, depth)
    if depth > 3 or type(item) ~= 'table' or not item.uri or not item.range then return end
    local key = table.concat({ client.id, kind, item.uri, item.range.start.line, item.name or '' }, '\0')
    if seen[key] then return end
    seen[key] = true
    for _, method in ipairs(hierarchy[kind]) do
      ask(client, method[1], { item = item }, function(raw)
        local child = location(project, raw, method[2], 86 / depth, word, spots, depth)
        if child and #spots < 32 then hierarchy_calls(client, kind, child, child.name or word, depth + 1) end
      end, true)
    end
  end
  local doc = { uri = vim.uri_from_bufnr(buf) }
  for _, client in ipairs(clients) do
    if symbol then
      ask(client, 'workspace/symbol', { query = symbol }, function(raw)
        if raw.name == symbol then location(project, raw, 'definition', 100, symbol, spots, 1) end
      end)
    end
    for _, pt in ipairs(points) do
      local char = vim.str_utfindex(pt.line, client.offset_encoding or 'utf-16', pt.col, false)
      local params = { textDocument = doc, position = { line = pt.row, character = char } }
      for _, method in ipairs(methods) do
        local m, score = method[1], method[2]
        local args = m == 'references'
          and vim.tbl_extend('force', params, { context = { includeDeclaration = false } }) or params
        ask(client, 'textDocument/' .. m, args, function(raw)
          location(project, raw, m == 'references' and 'reference' or m, score, pt.word, spots, 1)
        end)
      end
      for kind in pairs(hierarchy) do
        ask(client, 'textDocument/' .. kind, params, function(raw)
          local item = location(project, raw, 'definition', 90, pt.word, spots, 1)
          if item then hierarchy_calls(client, kind, item, pt.word, 1) end
        end)
      end
    end
  end
  local function drain()
    if closed then return end
    while active < 6 and head <= #queue do
      local call = queue[head]
      head = head + 1
      local function reply(err, result)
        if closed or not requests[call] then return end
        requests[call] = nil
        active = active - 1
        if not err and type(result) == 'table' then
          if result.uri or result.targetUri then result = { result } end
          for _, raw in ipairs(result) do
            if #spots >= 512 then break end
            pcall(call.receive, raw)
          end
        end
        drain()
      end
      local ok, sent, id = pcall(call.client.request, call.client, call.method, call.params,
        vim.schedule_wrap(reply), buf)
      if ok and sent then
        call.id, requests[call], active = id, true, active + 1
      end
    end
    if active == 0 then finish() end
  end
  timer = vim.defer_fn(function() finish('timeout') end, 900)
  drain()
end

-- Consecutive and parallel queries for one symbol share all modalities.
-- A changed consumer, even outside the source, invalidates the relationship.
function M.resolve(project, symbol)
  local origin, plan = project.origin, project.plan
  local lsp = package.loaded['vim.lsp']
  if not origin or not lsp or not api.nvim_buf_is_loaded(origin.buf)
    or api.nvim_buf_get_name(origin.buf) ~= origin.path then return {} end
  local clients = lsp.get_clients({ bufnr = origin.buf })
  if #clients == 0 then return {} end
  local count = math.max(2, math.min(18, math.floor(project.budget / 2048)))
  local points = positions(project, origin, plan, symbol, count)
  local key = { project.revision, origin.buf, symbol or '' }
  for _, client in ipairs(clients) do key[#key + 1] = client.id end
  for _, pt in ipairs(points) do key[#key + 1] = { pt.row, pt.col, pt.word } end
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
    local ok = pcall(run, project, origin.buf, clients, points, symbol, done)
    if not ok then done({}, false) end
  end)
end

return M
