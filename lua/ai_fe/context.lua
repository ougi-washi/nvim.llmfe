local api = vim.api
local scope = require('ai_fe.scope')
local M = {}
local DEFINITION, MODIFIED, REFERENCE, SEARCH = 1, 2, 3, 4

local keywords = {}
for word in
  (
    'and bool break case class const else enum false float for function import int local nil '
    .. 'new not null public return static string struct then true type var void while'
  ):gmatch('%w+')
do
  keywords[word] = true
end

local function identifiers(origin, instruction)
  local line = api.nvim_buf_get_lines(origin.buf, origin.row, origin.row + 1, false)[1] or ''
  local names, positions = {}, {}
  local offset = math.max(0, origin.col - 1024)
  for start, word in line:sub(offset + 1, origin.col + 1024):gmatch('()([%a_][%w_]*)') do
    if #word > 1 and not keywords[word] then
      local col = offset + start - 1
      local distance = math.max(col - origin.col, origin.col - col - #word, 0)
      table.insert(positions, { word = word, col = col, distance = distance })
    end
  end
  table.sort(positions, function(a, b) return a.distance < b.distance end)
  local function add(word)
    if
      #names < 5
      and #word >= 3
      and #word <= 128
      and not keywords[word]
      and not vim.tbl_contains(names, word)
    then
      table.insert(names, word)
    end
  end
  for _, item in ipairs(positions) do
    add(item.word)
  end
  for word in instruction:gmatch('[\x60]([%a_][%w_]*)[\x60]') do
    add(word)
  end
  for word in (origin.text or ''):sub(1, 4096):gmatch('[%a_][%w_]*') do
    add(word)
  end
  return names, positions[1] and positions[1].col or origin.col, line
end

local function permit(origin, plan)
  if
    not api.nvim_buf_is_loaded(origin.buf)
    or api.nvim_buf_get_name(origin.buf) ~= origin.path
    or vim.bo[origin.buf].binary
  then
    return false
  end
  if origin.path == '' then return true end
  local allowed, err = scope.allowed(plan.root, origin.path, plan.exclude)
  return allowed or (err == 'missing' and scope.allowed(plan.root, origin.path, plan.exclude, true))
end

local function enclosing(tree, origin)
  local row, col = origin.row, origin.col
  local node = tree:root():named_descendant_for_range(row, col, row, col)
  while node do
    local kind = node:type()
    if
      kind:find('function')
      or kind:find('method')
      or kind:find('class')
      or kind == 'impl_item'
      or kind == 'struct_specifier'
    then
      local first, _, last, endcol = node:range()
      if endcol > 0 then last = last + 1 end
      if last - first > 1 and last - first <= 160 then return { first, last } end
    end
    node = node:parent()
  end
end

-- Drop outer lines, never a partial UTF-8 character or a line-number offset.
local function excerpt(lines, row, start, budget)
  local first, last = 1, #lines
  local size = last - 1
  for _, line in ipairs(lines) do
    size = size + #line
  end
  while size > budget and first < last do
    if row - first > last - row then
      size = size - #lines[first] - 1
      first = first + 1
    else
      size = size - #lines[last] - 1
      last = last - 1
    end
  end
  if size <= 0 or size > budget then return end
  local text = table.concat(lines, '\n', first, last)
  if scope.is_text(text) then return text, start + first end
end

local function around(data, row, budget)
  local start, lines = math.max(0, row - 6), {}
  local index = 0
  for line in vim.gsplit(data, '\n', { plain = true }) do
    if index >= start then lines[#lines + 1] = line end
    index = index + 1
    if index >= row + 12 then break end
  end
  if index > row then return excerpt(lines, row - start + 1, start, budget) end
end

local function matching_row(buf, names, skip, deadline)
  for i, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, true)) do
    if i % 64 == 0 and vim.uv.hrtime() >= deadline then break end
    if not skip or i - 1 < skip[1] or i - 1 >= skip[2] then
      for _, word in ipairs(names) do
        if line:find(word, 1, true) and line:find('%f[%w_]' .. word .. '%f[^%w_]') then return i - 1 end
      end
    end
  end
end

local function add_modified(origin, plan, names, spots, limit, region)
  local dirty, remaining, bytes = {}, 12, 384 * 1024
  local deadline = vim.uv.hrtime() + 6000000
  if #names == 0 then return dirty end
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified and vim.bo[buf].buftype == '' then
      local path = api.nvim_buf_get_name(buf)
      dirty[path] = true
      -- Retain all dirty names, even when further scanning would exceed
      -- the lookup budget. Otherwise stale on-disk matches could leak in.
      if
        remaining > 0
        and bytes > 0
        and vim.uv.hrtime() < deadline
        and not vim.bo[buf].binary
        and scope.allowed(plan.root, path, plan.exclude)
      then
        local size = api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf))
        if size <= math.min(limit, bytes) then
          remaining, bytes = remaining - 1, bytes - size
          local row = matching_row(buf, names, buf == origin.buf and region, deadline)
          if row then table.insert(spots, { path = path, row = row, rank = MODIFIED }) end
        end
      end
    end
  end
  return dirty
end

local function references(config, plan)
  local exclude = scope.exclusions(config.exclude, plan.exclude)
  if not exclude then return nil, 'scope' end
  plan.exclude = exclude
  if plan.instruction:match('^%s*#') then
    local spec, err = require('ai_fe.scope_parse')(plan.instruction, true)
    if not spec then return nil, err end
    plan.instruction = spec.instruction
    for _, name in ipairs(plan.references or {}) do
      if not vim.tbl_contains(spec.references, name) then table.insert(spec.references, name) end
    end
    plan.references = spec.references
  end
  local parts, seen = {}, {}
  local budget = config.context_bytes or 32768
  for _, name in ipairs(plan.references or {}) do
    if type(name) ~= 'string' or name:find('[*?{}%[%]]') or name:match('^[/~]') or name:match('^%a:') then
      return nil, 'path'
    end
    local path = vim.fs.joinpath(plan.root, name)
    if not seen[path] then
      if #parts >= (config.max_files or 50) then return nil, 'max_files' end
      if budget <= 0 then return nil, 'max_bytes' end
      local allowed, reason = scope.allowed(plan.root, path, plan.exclude)
      local absent = reason == 'missing'
      if absent then
        allowed, reason = scope.allowed(plan.root, path, plan.exclude, true)
      end
      if not allowed then return nil, reason end
      local text, err = scope.read(path, budget, absent)
      if not text then return nil, err end
      table.insert(parts, { path = name, line = 1, text = text })
      seen[path], budget = true, budget - #text
    end
  end
  return { parts = parts, seen = seen, budget = budget }
end

local function build(config, origin, plan, spots, names, region, explicit)
  local parts, seen, budget = explicit.parts, explicit.seen, explicit.budget
  local limit, max_files = config.max_bytes or 262144, config.max_files or 50
  if budget <= 0 or #parts >= max_files or not permit(origin, plan) then return parts end
  local source = origin.span
  for _, target in ipairs(plan.targets) do
    if target.kind == 'file' and target.path and not target.revision then seen[target.path] = true end
    if target.kind == 'selection' or target.revision then source = nil end
  end
  region = region or { math.max(0, origin.row - 20), origin.row + 21 }
  if not seen[origin.path] then
    -- A selection used as the source of a new file can be much larger than
    -- the nearby code at the cursor. Keep it intact when it fits.
    if source and origin.text and #origin.text <= budget then
      local stop = source.end_row + (source.linewise and 0 or 1)
      if source.row < region[1] or stop > region[2] then region = { source.row, stop } end
    end
    local start = region[1]
    local lines = api.nvim_buf_get_lines(origin.buf, start, region[2], false)
    local text, number = excerpt(lines, origin.row - start + 1, start, budget)
    if
      source
      and origin.text
      and #origin.text > 0
      and #origin.text <= budget
      and scope.is_text(origin.text)
      and (not text or not text:find(origin.text, 1, true))
    then
      text, number = origin.text, source.row + 1
    end
    if text then
      local path = scope.relative(plan.root, origin.path) or ''
      table.insert(parts, { path = path, line = number, text = text })
      budget = budget - #text
    end
  end
  if budget <= 0 or #parts >= max_files then return parts end
  local dirty = add_modified(origin, plan, names, spots, limit, region)
  table.sort(spots, function(a, b)
    if a.rank ~= b.rank then return a.rank < b.rank end
    if a.path ~= b.path then return a.path < b.path end
    return a.row < b.row
  end)
  for _, spot in ipairs(spots) do
    if budget <= 0 or #parts >= max_files then break end
    local path, row = spot.path, spot.row
    if
      not seen[path]
      and not (spot.rank == SEARCH and dirty[path])
      and (path ~= origin.path or row < region[1] or row >= region[2])
      and scope.allowed(plan.root, path, plan.exclude)
    then
      seen[path] = true
      local data = scope.read(path, limit)
      if data then
        local text, number = around(data, row, budget)
        if text then
          table.insert(parts, { path = scope.relative(plan.root, path), line = number, text = text })
          budget = budget - #text
        end
      end
    end
  end
  return parts
end

-- Search only literal identifiers, then re-read each permitted result from
-- its buffer. An unsaved change can both introduce and remove a reference.
local function search(plan, names, spots, done)
  if #names == 0 or vim.fn.executable('rg') == 0 then return done() end
  local cmd = {
    'rg',
    '--no-config',
    '--no-follow',
    '--null',
    '--line-number',
    '--with-filename',
    '--only-matching',
    '--no-heading',
    '--fixed-strings',
    '--word-regexp',
    '--max-count=2',
  }
  for _, glob in ipairs(plan.exclude) do
    table.insert(cmd, '--glob=!' .. glob)
  end
  for _, word in ipairs(names) do
    vim.list_extend(cmd, { '-e', word })
  end
  table.insert(cmd, '.')
  local proc, tail, hits = nil, '', 0
  local function consume(_, chunk)
    if not chunk or hits >= 64 then return end
    local output, pos = tail .. chunk, 1
    while true do
      local nul, stop, line = output:find('%z(%d+):[^\n]*\n', pos)
      if not nul then break end
      local name = output:sub(pos, nul - 1)
      local path = vim.fs.joinpath(plan.root, (name:gsub('^%./', '')))
      table.insert(spots, { path = path, row = tonumber(line) - 1, rank = SEARCH })
      hits, pos = hits + 1, stop + 1
      if hits == 64 then
        if proc and not proc:is_closing() then proc:kill(15) end
        return
      end
    end
    tail = output:sub(pos)
  end
  local ok, job = pcall(vim.system, cmd, {
    cwd = plan.root,
    stderr = false,
    stdout = consume,
  }, vim.schedule_wrap(done))
  if not ok then return done() end
  proc = job
  return proc
end

local function locations(result, rank, spots)
  if type(result) ~= 'table' then return end
  if result.uri or result.targetUri then result = { result } end
  for i, item in ipairs(result) do
    if i > 64 then break end
    if type(item) == 'table' then
      local uri = item.uri or item.targetUri
      local range = item.range or item.targetSelectionRange or item.targetRange
      local row = type(range) == 'table' and type(range.start) == 'table' and range.start.line
      if
        type(uri) == 'string'
        and vim.startswith(uri, 'file:')
        and type(row) == 'number'
        and row >= 0
        and row % 1 == 0
      then
        local ok, path = pcall(vim.uri_to_fname, uri)
        if ok then table.insert(spots, { path = path, row = row, rank = rank }) end
      end
    end
  end
end

function M.collect(config, origin, plan, cb)
  local finished, proc, timer, region, explicit
  local spots, names, requests = {}, {}, {}
  local pending = 1
  local function finish(cancelled)
    if finished then return end
    finished = true
    if timer and not timer:is_closing() then timer:close() end
    if proc and not proc:is_closing() then proc:kill(15) end
    for _, request in ipairs(requests) do
      if request.id then pcall(request.client.cancel_request, request.client, request.id) end
    end
    if not cancelled then cb(build(config, origin, plan, spots, names, region, explicit)) end
  end
  local function done()
    pending = pending - 1
    if pending == 0 then finish() end
  end
  local function request(client, method, rank, params)
    if not client:supports_method(method, origin.buf) then return end
    local entry = { client = client }
    local ok, sent, id = pcall(
      client.request,
      client,
      method,
      params,
      vim.schedule_wrap(function(err, result)
        if finished then return end
        entry.id = nil
        if not err then locations(result, rank, spots) end
        done()
      end),
      origin.buf
    )
    if ok and sent then
      pending = pending + 1
      entry.id = id
      table.insert(requests, entry)
    end
  end
  vim.schedule(function()
    if finished then return end
    local err
    explicit, err = references(config, plan)
    if not explicit then
      finished = true
      return cb({}, err)
    end
    if explicit.budget <= 0 or #explicit.parts >= (config.max_files or 50) or not permit(origin, plan) then
      return finish()
    end
    local col, line
    names, col, line = identifiers(origin, plan.instruction)
    timer = vim.defer_fn(finish, 200)
    local parser = vim.treesitter.get_parser(origin.buf)
    if parser then
      pending = pending + 1
      local ok = pcall(parser.parse, parser, false, function(err, trees)
        if finished then return end
        if not err and trees and trees[1] then region = enclosing(trees[1], origin) end
        done()
      end)
      if not ok then done() end
    end
    local lsp = package.loaded['vim.lsp']
    for _, client in ipairs(lsp and lsp.get_clients({ bufnr = origin.buf }) or {}) do
      local char = vim.str_utfindex(line, client.offset_encoding, col, false)
      local params = {
        textDocument = { uri = vim.uri_from_bufnr(origin.buf) },
        position = { line = origin.row, character = char },
      }
      request(client, 'textDocument/definition', DEFINITION, params)
      local refs = vim.tbl_extend('force', params, { context = { includeDeclaration = false } })
      request(client, 'textDocument/references', REFERENCE, refs)
    end
    proc = search(plan, names, spots, done)
  end)
  return function() finish(true) end
end

return M
