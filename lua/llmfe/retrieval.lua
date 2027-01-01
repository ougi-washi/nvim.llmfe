local syntax = require('llmfe.syntax')
local scope = require('llmfe.scope')
local M = {}
local identifier = '[%w_\128-\255]+'

-- Keep postings, including empty sets, for recent symbol batches. If only
-- a few documents changed, refresh just those postings with the live text.
local function reuse(project, saved)
  if not saved then return end
  if saved.revision == project.revision then return saved.hits, {} end
  local changed = {}
  for name, version in pairs(project.versions) do
    if saved.versions[name] ~= version then changed[name] = true end
    project:checkpoint()
  end
  if vim.tbl_count(changed) > 16 then return end
  local hits = {}
  for word, rows in pairs(saved.hits) do
    local keep = {}
    for _, hit in ipairs(rows) do
      if project.names[hit.path] and not changed[hit.path] then keep[#keep + 1] = hit end
    end
    if #keep > 0 then hits[word] = keep end
    project:checkpoint()
  end
  project.stats.incremental = (project.stats.incremental or 0) + 1
  return hits, changed
end

-- Without rg, keep a transient directory for the duration of a dependency
-- traversal. Record a file once per identifier, with no source or row data.
-- Most names occur in just one file, so only allocate a list on the second.
local function remember(directory, name, words)
  for word in pairs(words) do
    local files = directory[word]
    if not files then
      directory[word] = name
    elseif type(files) == 'string' then
      directory[word] = { files, name }
    else
      files[#files + 1] = name
    end
  end
end

local function candidates(directory, words)
  local files = {}
  for _, word in ipairs(words) do
    local matches = directory[word]
    if type(matches) == 'string' then
      files[matches] = true
    elseif matches then
      for _, name in ipairs(matches) do files[name] = true end
    end
  end
  return files
end

local function occurrences(project, terms, group)
  local prefix = group.path
  local words = vim.tbl_keys(terms)
  table.sort(words)
  local input = table.concat(words, '\n') .. '\n'
  local key, inventory = vim.fn.sha256(prefix .. '\0' .. input), project.inventory
  inventory.postings = inventory.postings or {}
  local hits, subset = reuse(project, inventory.postings[key])
  if hits and not next(subset) then
    project.stats.cache_hits = project.stats.cache_hits + 1
    return hits
  end
  hits = hits or {}
  local function found(index, word, path, row)
    local set = index[word]
    if not set then
      set = {}
      index[word] = set
    end
    local prev = set[#set]
    if prev and prev.row == row and prev.path == path then return end
    set[#set + 1] = { path = path, row = row }
  end
  if not subset and project.names[prefix] then
    subset = { [prefix] = true }
  elseif not subset and group.directory then
    subset = candidates(group.directory, words)
  elseif not subset and project.has_rg then
    local dir = project:search_directory(prefix)
    if not dir then return {} end
    -- Paths end in NUL and matches end in LF. Join a spanning field only
    -- when complete, even for identifiers larger than a pipe read.
    local fragments, path = {}
    local function parse(_, chunk)
      if not chunk then return end
      local start = 1
      while start <= #chunk do
        local stop = chunk:find(path and '\n' or '\0', start, true)
        if not stop then
          fragments[#fragments + 1] = chunk:sub(start)
          break
        end
        local field = chunk:sub(start, stop - 1)
        if #fragments > 0 then
          fragments[#fragments + 1] = field
          field, fragments = table.concat(fragments), {}
        end
        if not path then
          path = field:gsub('^%./', '')
        else
          if project.names[path] and not project.live[path] and scope.within(prefix, path) then
            local line, word = field:match('^(%d+):(.*)$')
            if terms[word] then found(hits, word, path, tonumber(line)) end
          end
          path = nil
        end
        start = stop + 1
      end
    end
    local _, code = project:rg(
      { '-n', '-o', '-F', '-w', '--no-heading', '--with-filename', '--file=-', '--', dir }, input, parse
    )
    if code == 0 or code == 1 then subset = project.live else hits = {} end
  end
  local directory = not subset and group.follow and {}
  local function scan(name)
    local staged, scanned, unique = {}, 0, directory and {}
    local ok = project:lines(name, function(line, row)
      for word in line:gmatch(identifier) do
        if terms[word] then found(staged, word, name, row) end
        if unique then unique[word] = true end
        scanned = scanned + 1
        if scanned % 1024 == 0 then project:checkpoint() end
      end
    end)
    if ok then
      if unique then remember(directory, name, unique) end
      for word, rows in pairs(staged) do
        if hits[word] then vim.list_extend(hits[word], rows) else hits[word] = rows end
      end
    end
  end
  for name in pairs(subset or project.names) do
    if scope.within(prefix, name) then scan(name) end
    project:checkpoint()
  end
  if directory then group.directory = directory end
  local size = 0
  for _, rows in pairs(hits) do size = size + #rows end
  if size <= 8192 and inventory.revision == project.revision then
    if vim.tbl_count(inventory.postings) >= 8 then inventory.postings = {} end
    inventory.postings[key] = { revision = project.revision, versions = project.versions, hits = hits }
  end
  return hits
end

-- Visit one document at a time. Keep only the verified excerpts and
-- edges needed by the queries, never a project-sized table of parse trees.
local function inspect_files(project, files, visit)
  for name, hits in pairs(files) do
    local inspect, doc, src = syntax.reader(project, name)
    if inspect then
      local function emit(hit, info)
        hit.syntax = info
        hit.part = syntax.extract(project, hit, doc, src)
        if hit.part then visit(hit, doc) end
        hit.syntax = nil
      end
      for _, hit in ipairs(hits) do
        local info, others = inspect(hit.row, hit.symbol)
        if others and hit.method ~= 'lsp' then
          for _, other in ipairs(others) do emit(vim.tbl_extend('force', {}, hit), other) end
        end
        if hit.method == 'lsp' or not (info and info.skip) then emit(hit, info) end
        project:checkpoint()
      end
    end
  end
end

-- Search once for a set of exact symbols. Several of them may share a
-- line or an enclosing declaration. Keep the results distinct per symbol.
function M.match(project, terms, group)
  local found, files = {}, {}
  local folder = vim.fs.dirname(project.source or '')
  for word, rows in pairs(occurrences(project, terms, group)) do
    local weight, lower = 8 / math.sqrt(#rows), word:lower()
    found[word] = {}
    for _, row in ipairs(rows) do
      local name = row.path
      local hits = files[name] or {}
      files[name] = hits
      local buf = project.live[name]
      local edited = buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified
      local boost = (edited and 2 or 1) * (vim.fs.dirname(name) == folder and 1.15 or 1)
      local affinity = name:lower():find(lower, 1, true) and 2 or 1
      hits[#hits + 1] = { path = name, row = row.row, score = weight * boost * affinity, symbol = word }
      project:checkpoint()
    end
  end
  inspect_files(project, files, function(hit, doc)
    local role = hit.syntax and hit.syntax.relation
    if role then
      hit.relation, hit.method = role, doc.tree and 'tree-sitter' or 'lexical'
      hit.score = hit.score + (role == 'caller' and 4 or 10)
    elseif doc.tree and hit.syntax then
      hit.relation, hit.method = 'reference', 'tree-sitter'
    end
    if terms[hit.symbol] == 'dependencies' and (not hit.relation or role == 'definition' or role == 'declaration') then
      hit.children = syntax.dependencies(project, doc, hit)
    end
    local matches = found[hit.symbol]
    matches[#matches + 1] = hit
  end)
  return found
end

function M.locations(project, locations)
  local files, verified = {}, {}
  for _, hit in ipairs(locations) do
    local hits = files[hit.path] or {}
    hits[#hits + 1] = hit
    files[hit.path] = hits
  end
  inspect_files(project, files, function(hit) verified[#verified + 1] = hit end)
  return verified
end

function M.order(spots, focus)
  local function score(hit)
    return hit.score + ((hit.relation == focus or focus == 'consumers' and hit.relation == 'caller') and 120 or 0)
  end
  table.sort(spots, function(a, b)
    if (a.method == 'lsp') ~= (b.method == 'lsp') then return a.method == 'lsp' end
    local av, bv = score(a), score(b)
    if av ~= bv then return av > bv end
    if a.path ~= b.path then return a.path < b.path end
    if a.row ~= b.row then return a.row < b.row end
    return a.symbol < b.symbol
  end)
end

local definitions = {
  definition = true, declaration = true, implementation = true, inherited = true,
  subtype = true, typeDefinition = true, callee = true,
}
local callers = { reference = true, references = true, caller = true, consumers = true }

-- Keep independently witnessed edges, never raw source or model assertions.
function M.observe(project, part, hit)
  local role = part.relation
  local group = definitions[role] and 'resolved_symbols' or callers[role] and 'inspected_callers'
  if not group and part.symbol and part.path ~= project.source then group = 'dependencies' end
  local contract = role == 'instructions' or role == 'conventions' or role == 'constraints'
    or role == 'validation' or hit and hit.syntax and hit.syntax.contract
  if not group and not contract then return end
  local fact = {
    path = part.path, line = part.line, last = part.last, symbol = part.symbol,
    relation = role, revision = part.revision, fingerprint = part.fingerprint,
    distance = part.distance, method = part.method,
  }
  if part.symbol then
    fact.matched = false
    for word in part.text:gmatch(identifier) do
      if word == part.symbol then
        fact.matched = true
        break
      end
    end
  end
  local function add(key)
    local list = project.evidence[key]
    local indexes = project.observed[key] or {}
    project.observed[key] = indexes
    local id = table.concat({ part.path, part.line, part.symbol or '' }, '\0')
    local index = indexes[id] or #list + 1
    if list[index] and list[index].method == 'lsp' and fact.method ~= 'lsp' then return end
    list[index], indexes[id] = fact, index
  end
  if group then add(group) end
  if group == 'resolved_symbols' then add('dependencies') end
  if contract then add('contracts') end
end

-- A source file such as style.lua is not a project guide.
local documents = {
  md = true, mdx = true, markdown = true, rst = true, org = true, txt = true,
  text = true, adoc = true, asciidoc = true, rdoc = true, wiki = true,
}

-- Project instructions are always data. They may suggest constraints or
-- validation commands, but cannot change permissions or authorize execution.
function M.guides(project, plan, spots)
  local dirs = { [''] = 0 }
  for _, target in ipairs(plan.targets) do
    local dir, depth = '', 0
    for segment in (target.relative or ''):gmatch('([^/]+)/') do
      depth, dir = depth + 1, dir .. segment .. '/'
      dirs[dir] = depth
    end
  end
  for _, name in ipairs(project.files) do
    local dir, base = name:match('^(.-)([^/]+)$')
    local depth = dirs[dir]
    if depth or dir:lower() == 'docs/' then
      local stem, ext = base:lower():match('^([^.]+)%.([^.]+)$')
      if not documents[ext] then stem = base:lower() end
      local relation, score
      if depth and (base == 'AGENTS.md' or base == 'AGENTS.override.md') then
        relation, score = 'instructions', 116 + depth + (base == 'AGENTS.override.md' and 1 or 0)
      elseif base == '.editorconfig' or stem == 'contributing' or stem == 'conventions' or stem == 'style' then
        relation, score = 'conventions', 8
      elseif stem == 'architecture' or stem == 'constraints' or stem == 'design' then
        relation, score = 'constraints', 7
      elseif stem == 'testing' or stem == 'development' or stem == 'readme' then
        local doc = project:document(name)
        if doc then
          local row = 0
          for line in vim.gsplit(doc.text, '\n', { plain = true }) do
            row = row + 1
            if row % 256 == 0 then project:checkpoint() end
            local lower = line:lower()
            if lower:find('%f[%a]test') or lower:find('%f[%a]build') or lower:find('%f[%a]lint') then
              spots[#spots + 1] = { path = name, row = row, score = 6, relation = 'validation' }
            end
          end
        end
      end
      if relation then spots[#spots + 1] = { path = name, row = 1, score = score, relation = relation } end
    end
    project:checkpoint()
  end
end

return M
