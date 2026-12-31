-- This is the only query surface exposed to a provider. All paths are
-- relative to an existing, filtered inventory. No paths are command arguments.
local scope = require('ai_fe.scope')
local M = {}
local operations = { list = true, find = true, read = true, expand = true, search = true, references = true }
local fields = { op = true, path = true, query = true, line = true, count = true, offset = true }

local function parse(raw)
  if type(raw) ~= 'table' or not operations[raw.op] then return end
  for key in pairs(raw) do
    if not fields[key] then return end
  end
  local q = { op = raw.op }
  for _, key in ipairs({ 'path', 'query' }) do
    local s = raw[key]
    if s == nil then s = '' end
    if type(s) ~= 'string' or #s > 2048 or s:find('%c') or not scope.is_text(s) then return end
    q[key] = s
  end
  for _, key in ipairs({ 'line', 'count', 'offset' }) do
    local n = raw[key]
    if n == nil then n = 0 end
    if type(n) ~= 'number' or n < 0 or n % 1 ~= 0 or n > 2147483647 then return end
    q[key] = n
  end
  if q.path == '/' then return end
  if q.path == '.' or q.path == './' then q.path = '' end
  if q.path ~= '' then q.path = q.path:gsub('^%./', ''):gsub('/$', '') end
  if (q.op == 'read' or q.op == 'expand') and q.path == '' then return end
  if (q.op == 'search' or q.op == 'references' or q.op == 'find') and q.query == '' then return end
  return q
end

function M.decode(value, limit)
  if type(value) == 'string' then
    if #value > limit * 8 + 4096 then return nil, 'max_bytes' end
    local ok, result = pcall(vim.json.decode, value)
    if not ok then return nil, 'json' end
    value = result
  end
  if type(value) ~= 'table' then return nil, 'schema' end
  if value.queries == nil then return { proposal = value } end
  -- Unconstrained providers can omit the inactive array. A query-only
  -- response still has to pass every field, count and operation check.
  if vim.islist(value.queries) and #value.queries > 0 and vim.tbl_count(value) == 1 then
    value = { queries = value.queries, edits = {} }
  end
  if
    not vim.islist(value.queries)
    or #value.queries > 8
    or not vim.islist(value.edits)
    or vim.tbl_count(value) ~= 2
  then
    return nil, 'schema'
  end
  if #value.queries == 0 then return { proposal = { edits = value.edits } } end
  if #value.edits > 0 then return nil, 'schema' end
  local queries, seen = {}, {}
  for _, raw in ipairs(value.queries) do
    local q = parse(raw)
    if not q then return nil, 'schema' end
    local signature = table.concat({ q.op, q.path, q.query, q.line, q.count, q.offset }, '\0')
    if not seen[signature] then
      q.signature = signature
      queries[#queries + 1] = q
      seen[signature] = true
    end
  end
  return { queries = queries }
end

local function within(path, name) return path == '' or path == name or vim.startswith(name, path .. '/') end

local function matcher(query)
  local lower = query:lower()
  if not lower:find('[*?%[%]{}]') then
    return function(name) return name:lower():find(lower, 1, true) end
  end
  local ok, glob = pcall(vim.glob.to_lpeg, lower)
  if not ok then
    return function() return false end
  end
  return function(name)
    name = name:lower()
    return glob:match(name) or glob:match(vim.fs.basename(name))
  end
end

local function page(q, budget)
  local limit = q.count > 0 and math.min(64, q.count) or 20
  local size, items = 0, {}
  local result = { op = q.op, items = items }
  local function add(item)
    size = size + 1
    if size <= q.offset then return end
    if #items >= limit or budget <= 0 or (not item.text and #item.path > budget) then
      if #items > 0 then result.next_offset = q.offset + #items end
      return true
    end
    if item.text and #item.text > budget then
      if #items > 0 then
        result.next_offset = q.offset + #items
        return true
      end
      item.text = item.text:sub(1, budget)
      while #item.text > 0 and not scope.is_text(item.text) do
        item.text = item.text:sub(1, -2)
      end
      item.next_line = item.line
      item.next_offset = (item.offset or 0) + #item.text
    end
    budget = budget - #(item.text or item.path)
    items[#items + 1] = item
  end
  -- Large files are validated as they stream. Stage just this page and
  -- roll it back if later bytes invalidate an earlier match.
  local function begin_file()
    local start, saved, old = #items, size, budget
    return function()
      size, budget, result.next_offset = saved, old, nil
      for i = #items, start + 1, -1 do
        items[i] = nil
      end
    end
  end
  return result, add, begin_file
end

local function names(project, q, budget)
  local result, add = page(q, budget)
  local match = q.op == 'find' and matcher(q.query)
  local directories = {}
  for _, name in ipairs(project.files) do
    project:checkpoint()
    if within(q.path, name) and (not match or match(name)) then
      local dir
      if q.op == 'list' then
        local first = name:find('/', #q.path + (q.path == '' and 1 or 2), true)
        if first then dir = name:sub(1, first - 1) end
      end
      if not directories[dir] and project:lines(name, function() end) then
        if dir then directories[dir] = true end
        if add({ path = dir or name, directory = dir ~= nil }) then return result end
      end
    end
  end
  if q.op == 'list' then project:empty_dirs(q.path, directories, add) end
  return result
end

local function matching(line, word, exact)
  local lower = line:lower()
  local start = 1
  while true do
    local a, b = lower:find(word, start, true)
    if not a then return end
    if
      not exact
      or (
        (a == 1 or not lower:sub(a - 1, a - 1):match('[%w_\128-\255]'))
        and not lower:sub(b + 1, b + 1):match('[%w_\128-\255]')
      )
    then
      return a
    end
    start = b + 1
  end
end

local function search(project, q, budget)
  local result, add, begin_file = page(q, budget)
  local paths = project.files
  if project.has_rg then
    local output, code = project:rg({ '-l', '-i', '-F', '--file=-', '.' }, q.query .. '\n')
    if output and (code == 0 or code == 1) then
      local matches = {}
      for name in output:gmatch('[^%z]+') do
        name = name:gsub('^%./', '')
        if project.names[name] then matches[name] = true end
      end
      for name in pairs(project.live) do
        matches[name] = true
      end
      paths = vim.tbl_keys(matches)
    end
  end
  local word = q.query:lower()
  local folder = vim.fs.dirname(project.source or '')
  local scores, ranked = {}, {}
  for _, name in ipairs(paths) do
    if within(q.path, name) then
      local base = vim.fs.basename(name):lower()
      local buf = project.live[name]
      scores[name] = (base == word and 16 or base:find(word, 1, true) and 8 or 0)
        + (buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified and 4 or 0)
        + (vim.fs.dirname(name) == folder and 2 or 0)
        + (name == project.source and 1 or 0)
      ranked[#ranked + 1] = name
    end
    project:checkpoint()
  end
  table.sort(ranked, function(a, b)
    if scores[a] ~= scores[b] then return scores[a] > scores[b] end
    return a < b
  end)
  for _, name in ipairs(ranked) do
    project:checkpoint()
    local rollback, full = begin_file(), false
    local valid = project:lines(name, function(line, row)
      if full then return end
      local col = matching(line, word, q.op == 'references')
      if col then
        local from = math.max(1, col - 240)
        local to = math.min(#line, col + #word + 400)
        while from > 1 and line:byte(from) >= 128 and line:byte(from) < 192 do
          from = from - 1
        end
        while to < #line and line:byte(to + 1) >= 128 and line:byte(to + 1) < 192 do
          to = to + 1
        end
        full = add({ path = name, line = row, text = line:sub(from, to), offset = from - 1 })
      end
    end)
    if not valid then
      rollback()
    elseif full then
      return result
    end
  end
  return result
end

local function lookup(project, q, budget)
  if
    q.path ~= ''
    and (q.path:match('^[/~]') or q.path:match('^%a:') or scope.excluded(q.path, project.exclude))
  then
    return { op = q.op, items = {}, error = 'unavailable' }
  end
  if q.op == 'list' or q.op == 'find' then return names(project, q, budget) end
  if q.op == 'references' or q.op == 'search' then return search(project, q, budget) end
  local first, count = math.max(1, q.line), q.count > 0 and q.count or math.huge
  if q.op == 'expand' then
    local radius = q.count > 0 and q.count or 50
    local start = math.max(1, first - radius)
    count, first = first + radius - start + 1, start
  end
  local part = project:read(q.path, first, count, budget, q.offset)
  return { op = q.op, items = part and { part } or {} }
end

-- A missed exact reference may be an alias or a moved file. Only return
-- alternatives which pass the same project permissions as an initial read.
local function query(project, q, budget)
  local result = lookup(project, q, budget)
  if #result.items > 0 or result.error or q.offset > 0 then return result end
  local alternative
  if q.op == 'read' or q.op == 'expand' then
    alternative = { op = 'find', query = vim.fs.basename(q.path), path = '', count = 8, offset = 0 }
  elseif q.op == 'references' or q.op == 'search' then
    local word = q.query:match('([%w_\128-\255]+)[^%w_\128-\255]*$') or q.query
    alternative = { op = 'search', query = word, path = '', count = 8, offset = 0 }
    if q.op == 'search' and word == q.query and q.path == '' then alternative.op = 'find' end
  elseif q.op == 'find' and not q.query:find('[*?]') then
    alternative = { op = 'search', query = q.query, path = '', count = 8, offset = 0 }
  end
  if alternative then
    result = lookup(project, alternative, budget)
    result.alternative = true
  end
  return result
end

local function dispatch(project, queries, budget, cb)
  local share = math.floor(budget / #queries)
  if share < 1 then return cb(nil, 'context') end
  local pending, results = #queries, {}
  for index, q in ipairs(queries) do
    project:run(function() return query(project, q, share) end, function(result, err)
      if err then return cb(nil, err) end
      result.index = index
      results[index] = result
      pending = pending - 1
      if pending == 0 then cb(results) end
    end)
  end
end

function M.batch(project, queries, budget, cb)
  -- A provider turn may take minutes. Invalidate disappeared files, new
  -- ignore rules and stale buffer membership before any follow-up reads.
  project:run(function() return project:index() end, function(ok, err)
    if not ok then return cb(nil, err) end
    dispatch(project, queries, budget, cb)
  end)
end

return M
