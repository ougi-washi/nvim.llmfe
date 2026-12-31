-- This is the only query surface exposed to a provider. All paths are
-- relative to an existing, filtered inventory. No paths are command arguments.
local scope = require('llmfe.scope')
local history = require('llmfe.history')
local retrieval = require('llmfe.retrieval')
local syntax = require('llmfe.syntax')
local semantic = require('llmfe.semantic')
local M = {}
local symbols = { definition = true, declaration = true, implementation = true, consumers = true, dependencies = true }
local operations = { list = true, find = true, read = true, expand = true, search = true, references = true }
local fields = { op = true, path = true, query = true, line = true, count = true, offset = true }

local function parse(raw)
  if type(raw) ~= 'table' or not (operations[raw.op] or symbols[raw.op] or raw.op == 'history') then return end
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
  while q.path:sub(1, 2) == './' do q.path = q.path:sub(3) end
  if q.path == '.' then q.path = '' end
  if not q.path:match('^/') then q.path = q.path:gsub('/%./', '/'):gsub('/+', '/'):gsub('/$', '') end
  local read = q.op == 'read' or q.op == 'expand'
  if (read or q.op == 'history') and q.path == '' then return end
  if symbols[q.op] or q.op == 'references' then q.query = vim.trim(q.query) end
  if (symbols[q.op] or q.op == 'search' or q.op == 'references' or q.op == 'find') and q.query == '' then
    return
  end
  if read or q.op == 'list' then q.query = '' end
  if read then
    q.line = math.max(q.line, 1)
    if q.op == 'expand' and q.count == 0 then q.count = 50 end
  elseif q.op ~= 'history' then
    q.line = 0
  end
  return q
end

local function signature(q)
  local term = (q.op == 'find' or q.op == 'search') and q.query:lower() or q.query
  return table.concat({ q.op, q.path, term, q.line, q.count, q.offset }, '\0')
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
    local signature = signature(q)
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
  -- Respect explicit page boundaries. For open-ended lookups continue
  -- through additional pages while the remaining context can hold them.
  local limit = q.count > 0 and math.min(64, q.count) or math.max(20, math.floor(budget / 96))
  local size, items = 0, {}
  local result = { op = q.op, items = items }
  local function add(item)
    size = size + 1
    if size <= q.offset then return end
    if #items >= limit or budget <= 0 or (not item.text and #item.path > budget) then
      if #items > 0 then result.next_offset = q.offset + #items else result.error = 'max_bytes' end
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
      if item.text == '' then result.error = 'max_bytes' return true end
      item.next_line = item.line
      item.next_offset = (item.offset or 0) + #item.text
    end
    budget = budget - #(item.text or item.path)
    items[#items + 1] = item
    if q.count == 0 and #items > 20 then result.pages = math.ceil(#items / 20) end
  end
  -- Large files are validated as they stream. Stage just this page and
  -- roll it back if later bytes invalidate an earlier match.
  local function begin_file()
    local start, saved, old, pages = #items, size, budget, result.pages
    return function()
      size, budget, result.next_offset, result.pages, result.error = saved, old, nil, pages, nil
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

local definitions = { definition = true, declaration = true, implementation = true, typeDefinition = true,
  inherited = true, subtype = true }
local function symbolic(project, q, budget)
  local word = q.query:match('([%w_\128-\255]+)[^%w_\128-\255]*$') or q.query
  local spots = semantic.resolve(project, word)
  local seed = { [word] = 8 }
  retrieval.rank(project, seed, spots, 1, 1)
  retrieval.enrich(project, spots, math.min(96, math.max(12, math.floor(budget / 256))), q.op)
  local result, add = page(q, budget)
  local remaining, pending, seen = budget, {}, {}
  local function collect(candidates, directed)
    for _, hit in ipairs(candidates) do
      local role = hit.relation
      local caller = role == 'caller' or role == 'reference'
      local lexical = not role and hit.score > 0
      local key = hit.path .. '\0' .. hit.row
      if within(q.path, hit.path) and not seen[key] and role ~= 'filename' then
        local include = q.op == 'consumers' and (caller or lexical)
          or q.op == 'dependencies' and (directed or role == 'callee' or role == 'inherited')
          or q.op ~= 'dependencies' and q.op ~= 'consumers' and (definitions[role] or lexical)
        if include or q.op == 'dependencies' and not directed and (definitions[role] or lexical) then
          local part = syntax.extract(project, hit, math.min(remaining, 4096), remaining)
          if part then
            seen[key] = true
            if q.op == 'dependencies' and not directed then retrieval.follow(pending, seed, part, hit) end
            if include then
              part.symbol, part.distance = hit.symbol, hit.distance
              part.relation = role or (q.op == 'consumers' and 'consumers' or 'identifier')
              part.method = hit.method or 'lexical'
              if add(part) then break end
              remaining = math.max(1, remaining - #part.text)
            end
          end
        end
      end
      project:checkpoint()
    end
  end
  collect(spots, false)
  if next(pending) and remaining > 1 then
    local candidates = {}
    retrieval.rank(project, pending, candidates, 0.8, 2)
    retrieval.enrich(project, candidates, 32)
    collect(candidates, true)
  end
  if #result.items > 0 and result.items[1].method == 'lexical' then result.inferred = true end
  return result
end

local function previous(project, q, budget)
  local result, add = page(q, budget)
  local found = history.collect(project, { q.path }, function(_, text, line, row, count)
    if q.query ~= '' and not text:find(q.query, 1, true) then return end
    if q.line > 0 and not (q.line == line or q.line >= row and q.line < row + math.max(1, count)) then return end
    return 1
  end)
  for _, item in ipairs(found) do
    if add(item.part) then break end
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
  if q.op == 'history' then return previous(project, q, budget) end
  if symbols[q.op] then return symbolic(project, q, budget) end
  if q.op == 'references' or q.op == 'search' then return search(project, q, budget) end
  local first, count = math.max(1, q.line), q.count > 0 and q.count or math.huge
  if q.op == 'expand' then
    local radius = q.count > 0 and q.count or 50
    local start = math.max(1, first - radius)
    local info = syntax.at(project, q.path, first)
    if info and info.range then
      first, count = info.range[1], info.range[2] - info.range[1] + 1
    else
      count, first = first + radius - start + 1, start
    end
  end
  local part, err = project:read(q.path, first, count, budget, q.offset)
  if err == 'max_bytes' then return { op = q.op, items = {}, error = err } end
  if part then part.relation = q.op end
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
  elseif q.op == 'references' or q.op == 'search' or symbols[q.op] then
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

local function size(result)
  local bytes = 0
  for _, part in ipairs(result.items) do bytes = bytes + #(part.text or part.path) end
  return bytes
end

local function cached(project, q, budget)
  local key, inventory = signature(q) .. '\0' .. budget, project.inventory
  local previous = project.queries[key]
  if previous and previous.revision == project.revision then
    local result = vim.deepcopy(previous.result)
    result.cached = true
    return result
  end
  if inventory.revision == project.revision and inventory.negative[key] then
    local result = vim.deepcopy(inventory.negative[key])
    result.cached = true
    return result
  end
  local result = query(project, q, budget)
  result.revision = project.revision
  for _, item in ipairs(result.items) do
    if item.text then
      project:describe(item, item.relation or result.op)
      if result.op == 'references' then item.symbol, item.method = q.query, 'lexical' end
    end
  end
  if #result.items == 0 and result.error ~= 'max_bytes' and inventory.revision == project.revision then
    if vim.tbl_count(inventory.negative) >= 256 then inventory.negative = {} end
    inventory.negative[key] = vim.deepcopy(result)
  elseif vim.tbl_count(project.queries) < 48 then
    project.queries[key] = { result = vim.deepcopy(result), revision = project.revision }
  end
  return result
end

local function record_miss(project, q, result)
  local read = q.op == 'read' or q.op == 'expand'
  if result.items[1] and not result.alternative or not (read or symbols[q.op] or q.op == 'references') then
    return
  end
  local unresolved = project.evidence.unresolved
  for _, old in ipairs(unresolved) do
    if old.relation == q.op and (read and old.path == q.path or not read and old.symbol == q.query) then return end
  end
  if #unresolved >= 128 then table.remove(unresolved, 1) end
  unresolved[#unresolved + 1] = {
    relation = q.op, path = read and q.path or nil, symbol = not read and q.query or nil,
    required = read or q.op == 'definition' or q.op == 'declaration' or q.op == 'implementation',
  }
end

-- A prefix, a clipped token, or a historical before-image is not evidence
-- that an unresolved symbol exists in the current implementation.
local function contains(item, word)
  if item.method == 'lsp' and item.symbol == word and definitions[item.relation] then return true end
  local pos = 1
  while true do
    local i, j = item.text:find(word, pos, true)
    if not i then return false end
    local before = i == 1 and (item.offset or 0) == 0
      or i > 1 and not item.text:sub(i - 1, i - 1):match('[%w_\128-\255]')
    local after = j == #item.text and not item.next_offset
      or j < #item.text and not item.text:sub(j + 1, j + 1):match('[%w_\128-\255]')
    if before and after then return true end
    pos = j + 1
  end
end

local function observe(project, result)
  local unresolved = project.evidence.unresolved
  for _, item in ipairs(result.items) do
    if item.text and not item.snapshot then
      retrieval.observe(project, item)
      for i = #unresolved, 1, -1 do
        local old = unresolved[i]
        if old.path and (result.op == 'read' or result.op == 'expand')
          and (old.path == item.path or vim.fs.basename(old.path) == vim.fs.basename(item.path))
          or old.symbol and contains(item, old.symbol) then
          table.remove(unresolved, i)
        end
      end
    end
  end
end

local function truncated(q, result)
  if result.error == 'max_bytes' or result.next_offset and q.count == 0 then return true end
  local first = result.items[1]
  if not first or not first.next_line or result.alternative then return false end
  if first.next_offset then return true end
  if q.op == 'read' then return q.count == 0 or first.next_line < q.line + q.count end
  return q.op == 'expand' and first.next_line <= q.line
end

-- Run independent requests concurrently. Reassign unused shares to
-- truncated ranges so a cheap directory lookup cannot starve a needed file.
local function dispatch(project, queries, budget, cb)
  local share = math.floor(budget / #queries)
  if share < 1 then return cb(nil, 'context') end
  local results, pending, next_job, failed = {}, #queries, 1, false
  local function finish()
    project:run(function()
      local left, hungry = budget, 0
      for i, result in ipairs(results) do
        left = left - size(result)
        if truncated(queries[i], result) then hungry = hungry + 1 end
      end
      for i, q in ipairs(queries) do
        local result = results[i]
        if left > 0 and truncated(q, result) then
          local old = size(result)
          local allowance = old + math.floor(left / hungry)
          if allowance > share then
            result = cached(project, q, allowance)
            results[i], left = result, left + old - size(result)
          end
          hungry = hungry - 1
        end
        result.index = i
        record_miss(project, q, result)
      end
      for _, result in ipairs(results) do observe(project, result) end
      return results
    end, cb)
  end
  local function work()
    local index = next_job
    if index > #queries or failed then return end
    next_job = next_job + 1
    project:run(function() return cached(project, queries[index], share) end, function(result, err)
      if failed then return end
      if err then
        failed = true
        return cb(nil, err)
      end
      results[index], pending = result, pending - 1
      if pending == 0 then finish() else work() end
    end)
  end
  for _ = 1, math.min(#queries, 4) do work() end
end

function M.batch(project, queries, budget, cb)
  if #queries == 0 or #queries > 8 then return cb(nil, 'schema') end
  project:run(function() return project:index() end, function(ok, err)
    if not ok then return cb(nil, err) end
    dispatch(project, queries, budget, cb)
  end)
end

return M
