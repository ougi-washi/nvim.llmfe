-- This is the only query surface exposed to a provider. All paths are
-- relative to an existing, filtered inventory.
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
    if type(s) ~= 'string' or s:find('%c') or not scope.is_text(s) then return end
    q[key] = s
  end
  for _, key in ipairs({ 'line', 'count', 'offset' }) do
    local n = raw[key]
    if n == nil then n = 0 end
    if type(n) ~= 'number' or n < 0 or n % 1 ~= 0 then return end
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
  elseif q.op ~= 'history' then
    q.line = 0
  end
  return q
end

local function signature(q)
  local term = (q.op == 'find' or q.op == 'search') and q.query:lower() or q.query
  return table.concat({ q.op, q.path, term, q.line, q.count, q.offset }, '\0')
end

function M.decode(value)
  if type(value) == 'string' then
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

-- A nonzero count is an explicit page requested by the provider.
local function page(q)
  local size, items = 0, {}
  local result = { op = q.op, items = items }
  local function add(item)
    size = size + 1
    if size <= q.offset then return end
    if q.count > 0 and #items >= q.count then
      result.next_offset = q.offset + #items
      return true
    end
    items[#items + 1] = item
  end
  -- Large files are validated as they stream. Stage just this page and
  -- roll it back if later bytes invalidate an earlier match.
  local function begin_file()
    local start, saved = #items, size
    return function()
      size, result.next_offset = saved, nil
      for i = #items, start + 1, -1 do
        items[i] = nil
      end
    end
  end
  return result, add, begin_file
end

local function names(project, q)
  local result, add = page(q)
  local match = q.op == 'find' and matcher(q.query)
  local directories = {}
  for _, name in ipairs(project.files) do
    project:checkpoint()
    if scope.within(q.path, name) and (not match or match(name)) then
      local dir
      if q.op == 'list' then
        local first = name:find('/', #q.path + (q.path == '' and 1 or 2), true)
        if first then dir = name:sub(1, first - 1) end
      end
      if not directories[dir] and project:validate(name) then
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

-- The first worker performs a shared scan. Other workers can read unrelated
-- files or wait for that scan without holding up the event loop.
local function shared(group, fn)
  if group.result then return group.result end
  if group.waiting then
    return coroutine.yield(function(resume) table.insert(group.waiting, resume) end)
  end
  group.waiting = {}
  group.result = fn()
  for _, wake in ipairs(group.waiting) do wake(group.result) end
  group.waiting = nil
  return group.result
end

local function paths_for(project, prefix, patterns)
  if project.names[prefix] then return { prefix } end
  local paths = project.files
  -- Compiling a very long case-folded literal in rg can take seconds.
  -- For those use the same complete literal matching as for live buffers.
  if project.has_rg and vim.iter(patterns):all(function(s) return #s <= 4096 end) then
    local dir = project:search_directory(prefix)
    if not dir then return {} end
    local input = table.concat(patterns, '\n') .. '\n'
    local output, code = project:rg({ '-l', '-i', '-F', '--file=-', '--', dir }, input)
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
  return paths
end

-- Tokenize each matching line once for an entire batch of exact identifier
-- lookups. Publish staged hits only after validating even the final byte.
local function references(project, group)
  local found = {}
  for word in pairs(group.terms) do found[word] = {} end
  for _, name in ipairs(paths_for(project, group.path, vim.tbl_keys(group.terms))) do
    if scope.within(group.path, name) then
      local staged = {}
      local ok = project:lines(name, function(line, row)
        for word in line:lower():gmatch('[%w_\128-\255]+') do
          if found[word] then
            local rows = staged[word] or {}
            if #rows == 0 or rows[#rows].line ~= row then
              rows[#rows + 1] = { path = name, line = row, text = line }
            end
            staged[word] = rows
          end
        end
      end)
      if ok then
        for word, rows in pairs(staged) do found[word][name] = rows end
      end
    end
    project:checkpoint()
  end
  return found
end

local function search(project, q, batch)
  local result, add, begin_file = page(q)
  local word = q.query:lower()
  local group = batch and batch.references[q.path]
  local files
  if group and group.terms[word] and q.op == 'references' and q.count == 0 and q.offset == 0 then
    files = shared(group, function() return references(project, group) end)[word]
  end
  local paths = files and vim.tbl_keys(files) or paths_for(project, q.path, { q.query })
  local folder = vim.fs.dirname(project.source or '')
  local scores, ranked = {}, {}
  for _, name in ipairs(paths) do
    if scope.within(q.path, name) then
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
    if files then
      for _, item in ipairs(files[name]) do add(vim.tbl_extend('force', {}, item)) end
    else
      local rollback, full = begin_file(), false
      local valid = project:lines(name, function(line, row)
        if not full and matching(line, word, q.op == 'references') then
          full = add({ path = name, line = row, text = line })
        end
      end)
      if not valid then rollback() elseif full then return result end
    end
  end
  return result
end

local definitions = { definition = true, declaration = true, implementation = true, typeDefinition = true,
  inherited = true, subtype = true }
local function last_word(text) return text:match('([%w_\128-\255]+)[^%w_\128-\255]*$') or text end

local function symbolic(project, q, batch)
  local word = last_word(q.query)
  local op = batch.impact and 'impact' or q.op
  local semantic_hits = semantic.resolve(project, word, op, q.path, batch.positions[word])
  local spots = retrieval.locations(project, semantic_hits)
  local known, seen = { [word] = true }, {}
  local result, add = page(q)
  local distance, terms = 1, { [word] = 'dependencies' }
  local group = batch.groups[q.path]
  local matches = shared(group, function() return retrieval.match(project, group.terms, group) end)
  local declarations = {}
  if batch.impact then
    for _, pt in ipairs(batch.positions[word] or {}) do
      if pt.path then declarations[pt.path .. '\0' .. (pt.row + 1)] = true end
    end
  end
  while true do
    for term in pairs(terms) do
      if matches[term] then vim.list_extend(spots, matches[term]) end
    end
    retrieval.order(spots, q.op)
    local pending = {}
    for _, hit in ipairs(spots) do
      local role = hit.relation
      local include
      if q.op == 'consumers' then
        include = role == 'caller' or role == 'reference' or role == 'subtype'
          or not role and not declarations[hit.path .. '\0' .. hit.row]
      elseif q.op == 'dependencies' then
        include = not role or role == 'callee' or role == 'inherited' or role == 'typeDefinition'
          or distance > 1 and definitions[role]
        -- Several tokens can be defined in the same excerpt. Expand the
        -- matching edges even if another hit already emitted this range.
        for name in pairs(hit.children or {}) do
          if not known[name] then
            pending[name], known[name] = 'dependencies', true
          end
        end
      else
        include = not role or definitions[role]
      end
      local item = hit.part
      local key = table.concat({ item.path, item.line, item.last }, '\0')
      local witness = hit.method == 'lsp' and role == 'definition'
      if witness or include and not seen[key] then
        local part = vim.tbl_extend('force', {}, item)
        part.symbol, part.distance = hit.symbol, hit.distance or distance
        part.relation = role or (q.op == 'consumers' and 'consumers' or 'identifier')
        part.method = hit.method or 'lexical'
        if witness then retrieval.observe(project, part) end
        if include and not seen[key] then
          seen[key] = true
          if add(part) then return result end
          if part.method == 'lexical' then result.inferred = true end
        end
      end
      project:checkpoint()
    end
    if not next(pending) then return result end
    spots, terms, distance = {}, pending, distance + 1
    matches = retrieval.match(project, terms, group)
  end
end

local function previous(project, q)
  local result, add = page(q)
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

local function denied(project, q)
  return q.path ~= ''
    and (q.path:match('^[/~]') or q.path:match('^%a:') or scope.excluded(q.path, project.exclude))
end

local function lookup(project, q, batch)
  if denied(project, q) then
    return { op = q.op, items = {}, error = 'unavailable' }
  end
  if q.op == 'list' or q.op == 'find' then return names(project, q) end
  if q.op == 'history' then return previous(project, q) end
  if symbols[q.op] then return symbolic(project, q, batch) end
  if q.op == 'references' or q.op == 'search' then return search(project, q, batch) end
  local first, count = q.line, q.count
  if q.op == 'expand' then
    if count > 0 then
      local start = math.max(1, first - count)
      count, first = first + count - start + 1, start
    else
      local info = syntax.at(project, q.path, first)
      if info and info.range then
        first, count = info.range[1], info.range[2] - info.range[1] + 1
      else
        first = 1
      end
    end
  end
  local part = project:read(q.path, first, count, q.offset)
  if part then part.relation = q.op end
  return { op = q.op, items = part and { part } or {} }
end

-- A missed exact reference may be an alias or a moved file. Only return
-- alternatives which pass the same project permissions as an initial read.
local function query(project, q, batch)
  local result = lookup(project, q, batch)
  if #result.items > 0 or result.error or q.offset > 0 then return result end
  local alternative
  if q.op == 'read' or q.op == 'expand' then
    alternative = { op = 'find', query = vim.fs.basename(q.path), path = '', count = 0, offset = 0 }
  elseif q.op == 'search' or q.op == 'references' and last_word(q.query) ~= q.query then
    local word = last_word(q.query)
    alternative = { op = 'search', query = word, path = q.path, count = q.count, offset = 0 }
    if q.op == 'search' and word == q.query then alternative.op = 'find' end
  elseif q.op == 'find' and not q.query:find('[*?]') then
    alternative = { op = 'search', query = q.query, path = q.path, count = q.count, offset = 0 }
  end
  if alternative then
    result = lookup(project, alternative)
    result.alternative = true
  end
  return result
end

local function saved(project, q)
  -- Language servers can attach or detach without a source change.
  -- Reuse lexical postings and client-specific semantic evidence separately.
  if symbols[q.op] then return end
  local key = signature(q)
  local inventory = project.inventory
  local previous = project.queries[key]
  if previous and previous.revision == project.revision then
    return previous.result
  end
  if inventory.revision == project.revision then return inventory.negative[key] end
end

local function cached(project, q, batch)
  local previous = batch.saved[q]
  if previous then
    local result = vim.deepcopy(previous)
    result.cached = true
    return result
  end
  local result = query(project, q, batch)
  result.revision = project.revision
  for _, item in ipairs(result.items) do
    project:checkpoint()
    if item.text then
      if not item.fingerprint then project:describe(item, item.relation or result.op) end
      if result.op == 'references' then item.symbol, item.method = q.query, 'lexical' end
    end
  end
  if symbols[q.op] then return result end
  local key, inventory = signature(q), project.inventory
  if #result.items == 0 and inventory.revision == project.revision then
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
    project:checkpoint()
    if old.relation == q.op and (read and old.path == q.path or not read and old.symbol == q.query) then return end
  end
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
    local after = j == #item.text
      or j < #item.text and not item.text:sub(j + 1, j + 1):match('[%w_\128-\255]')
    if before and after then return true end
    pos = j + 1
  end
end

local function observe(project, result)
  local unresolved = project.evidence.unresolved
  for _, item in ipairs(result.items) do
    project:checkpoint()
    if item.text and not item.snapshot then
      retrieval.observe(project, item)
      for i = #unresolved, 1, -1 do
        project:checkpoint()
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

-- Schedule independent queries concurrently and publish them in request order.
local function dispatch(project, queries, cb, batch)
  local results, pending, next_job, failed = {}, #queries, 1, false
  local function finish()
    project:run(function()
      for i, result in ipairs(results) do
        result.index = i
        if not batch.impact then record_miss(project, queries[i], result) end
      end
      for _, result in ipairs(results) do observe(project, result) end
      return results
    end, cb)
  end
  local function work()
    local index = next_job
    if index > #queries or failed then return end
    next_job = next_job + 1
    project:run(function() return cached(project, queries[index], batch) end, function(result, err)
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

-- All compatible symbol operations share one search per requested
-- subtree, independent of the number of symbols, methods or pages.
local function prepare(project, queries, options)
  local batch = { groups = {}, references = {}, saved = {}, impact = options and options.reader == 'impact' }
  if batch.impact then batch.positions = options.positions or {} end
  local words = {}
  for _, q in ipairs(queries) do
    local previous = saved(project, q)
    if previous then
      batch.saved[q] = previous
    elseif q.op == 'references' and q.count == 0 and q.offset == 0 and not denied(project, q)
      and q.query:match('^[%w_\128-\255]+$') then
      local group = batch.references[q.path] or { path = q.path, terms = {} }
      batch.references[q.path] = group
      group.terms[q.query:lower()] = true
    elseif symbols[q.op] and not denied(project, q) then
      local word = last_word(q.query)
      local group = batch.groups[q.path] or { path = q.path, terms = {} }
      batch.groups[q.path] = group
      words[word] = true
      if q.op == 'dependencies' then group.follow = true end
      if not group.terms[word] or q.op == 'dependencies' then group.terms[word] = q.op end
    end
    project:checkpoint()
  end
  if next(words) and not batch.impact then batch.positions = semantic.positions(project, words) end
  return batch
end

function M.batch(project, queries, cb, options)
  if #queries == 0 then return cb(nil, 'schema') end
  project:run(function()
    local ok, err = project:index()
    if not ok then return nil, err end
    return prepare(project, queries, options)
  end, function(batch, err)
    if not batch then return cb(nil, err) end
    dispatch(project, queries, cb, batch)
  end)
end

return M
