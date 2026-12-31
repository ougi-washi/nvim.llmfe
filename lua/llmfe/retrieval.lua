local syntax = require('llmfe.syntax')
local M = {}
local identifier = '[%w_\128-\255]+'

local function tokens(weights, text, boost, skip)
  for word in text:gmatch(identifier) do
    if #word <= 512 and (boost > 1 or not word:match('^%d+$')) and not (skip and skip[word]) then
      local score = boost * (1 + math.log(#word)) * (#word < 3 and 0.3 or 1)
      weights[word] = math.max(weights[word] or 0, score)
    end
  end
end

function M.terms(origin, plan)
  local terms = {}
  tokens(terms, origin.text or vim.api.nvim_buf_get_lines(origin.buf, origin.row, origin.row + 1, false)[1] or '', 1)
  for _, target in ipairs(plan.targets) do
    if target.text then tokens(terms, target.text, 1) end
    if target.relative and target.relative ~= '' then
      local base = vim.fs.basename(target.relative)
      tokens(terms, base:match('^(.+)%.[^.]+$') or base, 1.15)
    end
  end
  tokens(terms, plan.instruction, 1.6)
  for word in plan.instruction:gmatch('[`]([^`]+)[`]') do tokens(terms, word, 3) end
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
    if not rows then return end -- A saturated set needs ranking from scratch.
    local keep = {}
    for _, hit in ipairs(rows) do
      if project.names[hit.path] and not changed[hit.path] then keep[#keep + 1] = hit end
    end
    hits[word] = keep
    project:checkpoint()
  end
  project.stats.incremental = (project.stats.incremental or 0) + 1
  return hits, changed
end

local function occurrences(project, terms)
  local words = vim.tbl_keys(terms)
  table.sort(words)
  local input = table.concat(words, '\n') .. '\n'
  local key, inventory = vim.fn.sha256(input), project.inventory
  inventory.postings = inventory.postings or {}
  local hits, subset = reuse(project, inventory.postings[key])
  if hits and not next(subset) then
    project.stats.cache_hits = project.stats.cache_hits + 1
    return hits
  end
  local max_rows = math.max(8, math.min(4096, math.floor(65536 / #words)))
  hits = hits or {}
  local function found(index, word, path, row)
    if hits[word] == false or index[word] == false then return end
    local set = index[word]
    if not set then
      set = {}
      index[word] = set
    end
    local prev = set[#set]
    if prev and prev.row == row and prev.path == path then return end
    local prior = index ~= hits and hits[word]
    if #set + (prior and #prior or 0) >= max_rows then
      index[word] = false
    else
      set[#set + 1] = { path = path, row = row }
    end
  end
  if not subset and project.has_rg then
    local tail = ''
    local function parse(_, chunk)
      if not chunk then return end
      local data, start = tail .. chunk, 1
      while true do
        local nul, stop, line, word = data:find('%z(%d+):([^\n]*)\n', start)
        if not nul then break end
        local path = data:sub(start, nul - 1):gsub('^%./', '')
        if terms[word] and project.names[path] and not project.live[path] then
          found(hits, word, path, tonumber(line))
        end
        start = stop + 1
      end
      tail = data:sub(start)
    end
    local _, code = project:rg(
      { '-n', '-o', '-F', '-w', '--no-heading', '--with-filename', '--file=-', '.' }, input, parse
    )
    if code == 0 or code == 1 then subset = project.live else hits = {} end
  end
  for name in pairs(subset or project.names) do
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
        if rows and hits[word] then vim.list_extend(hits[word], rows) else hits[word] = rows end
      end
    end
    project:checkpoint()
  end
  local size = 0
  for _, rows in pairs(hits) do size = size + (rows and #rows or 1) end
  if size <= 8192 and inventory.revision == project.revision then
    if vim.tbl_count(inventory.postings) >= 8 then inventory.postings = {} end
    inventory.postings[key] = { revision = project.revision, versions = project.versions, hits = hits }
  end
  return hits
end

function M.order(spots)
  table.sort(spots, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.path ~= b.path then return a.path < b.path end
    return a.row < b.row
  end)
end

-- Exact symbol identities and syntax receive the strongest ranking. In
-- their absence, prefer co-occurrence, rare terms, nearby definitions,
-- modified buffers, and shorter dependency paths. Frequency is per line.
function M.rank(project, terms, spots, scale, distance)
  if not next(terms) then return end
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
  for word, set in pairs(occurrences(project, terms)) do
    local weight = set and scale * terms[word] / math.sqrt(#set)
    for i, hit in ipairs(set or {}) do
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
      local affinity = hit.path:lower():find(word:lower(), 1, true) and 2 or 1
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

function M.enrich(project, spots, max, focus)
  M.order(spots)
  local checked = 0
  for _, hit in ipairs(spots) do
    if checked >= max then break end
    if not hit.part and not hit.checked and project.names[hit.path] then
      checked = checked + 1
      hit.checked = true
      if hit.symbols then
        local best = -1
        for word, strength in pairs(hit.symbols) do
          local info = syntax.at(project, hit.path, hit.row, word)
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
        hit.syntax = syntax.at(project, hit.path, hit.row, hit.symbol)
      end
      if focus and (hit.relation == focus or focus == 'consumers' and hit.relation == 'caller') then
        hit.score = hit.score + 120
      end
      project:checkpoint()
    end
  end
  M.order(spots)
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
    for i, old in ipairs(list) do
      if old.path == part.path and old.line == part.line and old.symbol == part.symbol then
        list[i] = fact
        return
      end
    end
    if #list < 128 then list[#list + 1] = fact end
  end
  if group then add(group) end
  if group == 'resolved_symbols' then add('dependencies') end
  if contract then add('contracts') end
end

function M.follow(pending, known, part, hit)
  local words = {}
  for i, line in ipairs(vim.split(part.text, '\n', { plain = true })) do
    local distance = math.abs(i + part.line - 1 - hit.row)
    if distance < 2 or hit.syntax and hit.syntax.range then
      tokens(words, line, 1 / (1 + math.log(1 + distance)), known)
    end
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
            local lower = line:lower()
            if lower:find('%f[%a]test') or lower:find('%f[%a]build') or lower:find('%f[%a]lint') then
              spots[#spots + 1] = { path = name, row = row, score = 6, relation = 'validation' }
              break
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
