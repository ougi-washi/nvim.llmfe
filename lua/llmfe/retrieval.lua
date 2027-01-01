local syntax = require('llmfe.syntax')
local M = {}
local identifier = '[%w_\128-\255]+'

local function tokens(project, weights, text, boost, skip)
  local index = 0
  for word in text:gmatch(identifier) do
    index = index + 1
    if index % 1024 == 0 then project:checkpoint() end
    if (boost > 1 or not word:match('^%d+$')) and not (skip and skip[word]) then
      local score = boost * (1 + math.log(#word)) * (#word < 3 and 0.3 or 1)
      weights[word] = math.max(weights[word] or 0, score)
    end
  end
end

function M.terms(project, origin, plan)
  local terms = {}
  local text = origin.text or vim.api.nvim_buf_get_lines(origin.buf, origin.row, origin.row + 1, false)[1]
  tokens(project, terms, text or '', 1)
  for _, target in ipairs(plan.targets) do
    if target.text and target.text ~= text then tokens(project, terms, target.text, 1) end
    if target.relative and target.relative ~= '' then
      local base = vim.fs.basename(target.relative)
      tokens(project, terms, base:match('^(.+)%.[^.]+$') or base, 1.15)
    end
  end
  tokens(project, terms, plan.instruction, 1.6)
  for word in plan.instruction:gmatch('[`]([^`]+)[`]') do tokens(project, terms, word, 3) end
  return terms
end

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

local function occurrences(project, terms, covered)
  local words = vim.tbl_keys(terms)
  table.sort(words)
  local input = table.concat(words, '\n') .. '\n'
  local key, inventory = vim.fn.sha256(input), project.inventory
  if covered and next(covered) then
    local names = vim.tbl_keys(covered)
    table.sort(names)
    key = key .. vim.fn.sha256(table.concat(names, '\0'))
  end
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
  if not subset and project.has_rg then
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
          if project.names[path] and not project.live[path] and not (covered and covered[path]) then
            local line, word = field:match('^(%d+):(.*)$')
            if terms[word] then found(hits, word, path, tonumber(line)) end
          end
          path = nil
        end
        start = stop + 1
      end
    end
    local _, code = project:rg(
      { '-n', '-o', '-F', '-w', '--no-heading', '--with-filename', '--file=-', '.' }, input, parse
    )
    if code == 0 or code == 1 then subset = project.live else hits = {} end
  end
  local function scan(name)
    local staged, scanned = {}, 0
    local ok = project:lines(name, function(line, row)
      for word in line:gmatch(identifier) do
        if terms[word] then found(staged, word, name, row) end
        scanned = scanned + 1
        if scanned % 1024 == 0 then project:checkpoint() end
      end
    end)
    if ok then
      for word, rows in pairs(staged) do
        if hits[word] then vim.list_extend(hits[word], rows) else hits[word] = rows end
      end
    end
  end
  for name in pairs(subset or project.names) do
    if not (covered and covered[name]) then scan(name) end
    project:checkpoint()
  end
  local size = 0
  for _, rows in pairs(hits) do size = size + #rows end
  if size <= 8192 and inventory.revision == project.revision then
    if vim.tbl_count(inventory.postings) >= 8 then inventory.postings = {} end
    inventory.postings[key] = { revision = project.revision, versions = project.versions, hits = hits }
  end
  return hits
end

local function order(spots)
  table.sort(spots, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.path ~= b.path then return a.path < b.path end
    return a.row < b.row
  end)
end

-- Exact symbol identities and syntax receive the strongest ranking. In
-- their absence, prefer co-occurrence, rare terms, nearby definitions,
-- modified buffers, and shorter dependency paths. Frequency is per line.
function M.rank(project, terms, spots, scale, distance, covered)
  if not next(terms) then return end
  -- A full file already in the request needs no lexical excerpts.
  if covered and not vim.iter(project.files):any(function(name) return not covered[name] end) then return end
  for _, name in ipairs(project.files) do
    local base = vim.fs.basename(name)
    local stem = base:match('^(.+)%.[^.]+$')
    local symbol = terms[base] and base or stem
    local weight = symbol and terms[symbol]
    if weight and name ~= project.source then
      spots[#spots + 1] = {
        path = name, row = 1, score = scale * weight * 2, distance = distance, symbol = symbol,
        relation = 'filename',
      }
    end
    project:checkpoint()
  end
  local groups, folder = {}, vim.fs.dirname(project.source or '')
  for word, set in pairs(occurrences(project, terms, covered)) do
    local weight = scale * terms[word] / math.sqrt(#set)
    local lower = word:lower()
    for i, hit in ipairs(set) do
      local file = groups[hit.path] or {}
      groups[hit.path] = file
      local spot = file[hit.row]
      if not spot then
        local buf = project.live[hit.path]
        local edited = buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified
        spot = {
          path = hit.path, row = hit.row, score = 0, distance = distance, symbols = {},
          boost = (edited and 2 or 1) * (vim.fs.dirname(hit.path) == folder and 1.15 or 1),
        }
        file[hit.row] = spot
        spots[#spots + 1] = spot
      end
      local affinity = hit.path:lower():find(lower, 1, true) and 2 or 1
      local value = weight * affinity * spot.boost
      spot.score = spot.score + value
      spot.symbols[word] = value
      if value > (spot.strength or 0) or (value == spot.strength and word < spot.symbol) then
        spot.symbol, spot.strength = word, value
      end
      if i % 256 == 0 then project:checkpoint() end
    end
    project:checkpoint()
  end
end

function M.enrich(project, spots, focus)
  local readers = {}
  for _, hit in ipairs(spots) do
    if not hit.part and project.names[hit.path] then
      local inspect = readers[hit.path]
      if inspect == nil then
        inspect = syntax.reader(project, hit.path) or false
        readers[hit.path] = inspect
      end
      if not inspect then
        hit.score = 0
      elseif hit.symbols then
        local best = -1
        for word, strength in pairs(hit.symbols) do
          local info = inspect(hit.row, word)
          if not info or not info.skip then
            local bonus = info and info.relation and (info.relation == 'caller' and 4 or 10) or 0
            local score = strength + bonus / (hit.distance or 1)
            if score > best or score == best and word < hit.symbol then
              hit.symbol, hit.syntax, best = word, info, score
            end
          end
        end
        if best < 0 then
          hit.score = 0
        elseif hit.syntax and hit.syntax.relation then
          hit.relation, hit.method = hit.syntax.relation, 'tree-sitter'
          hit.score = hit.score + best - hit.symbols[hit.symbol]
        end
      else
        hit.syntax = inspect(hit.row, hit.symbol)
      end
      if focus and hit.score > 0 and (hit.relation == focus or focus == 'consumers' and hit.relation == 'caller') then
        hit.score = hit.score + 120
      end
      project:checkpoint()
    end
  end
  order(spots)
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
    list[index], indexes[id] = fact, index
  end
  if group then add(group) end
  if group == 'resolved_symbols' then add('dependencies') end
  if contract then add('contracts') end
end

function M.follow(project, pending, known, part, hit)
  local words = {}
  local row = part.line
  for line in vim.gsplit(part.text, '\n', { plain = true }) do
    local distance = math.abs(row - hit.row)
    tokens(project, words, line, 1 / (1 + math.log(1 + distance)), known)
    row = row + 1
    if row % 256 == 0 then project:checkpoint() end
  end
  local factor = 1 / (1 + math.log(1 + vim.tbl_count(words)) / 3)
  for word, weight in pairs(words) do
    pending[word] = math.max(pending[word] or 0, weight * factor)
  end
end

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
      local stem = base:lower():gsub('%.[%w]+$', '')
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
