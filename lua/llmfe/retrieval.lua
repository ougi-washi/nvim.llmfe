local M = {}
local identifier = '[%w_\128-\255]+'

-- A symbol's usefulness is measured across the project, independent of
-- spelling conventions or language. Repeated terms are counted only once.
local function tokens(weights, text, boost, skip)
  for word in text:gmatch(identifier) do
    if #word <= 512 and not (skip and skip[word]) then
      local score = boost * (1 + math.log(#word)) * (#word < 3 and 0.2 or 1)
      weights[word] = math.max(weights[word] or 0, score)
    end
  end
end

function M.terms(origin, plan)
  local terms = {}
  tokens(
    terms,
    origin.text or vim.api.nvim_buf_get_lines(origin.buf, origin.row, origin.row + 1, false)[1] or '',
    1
  )
  for _, target in ipairs(plan.targets) do
    if target.text and target.kind ~= 'selection' then tokens(terms, target.text, 1) end
  end
  tokens(terms, plan.instruction, 1.6)
  for word in plan.instruction:gmatch('[`]([^`]+)[`]') do
    tokens(terms, word, 3)
  end
  return terms
end

-- Rank *all* candidate symbols before limiting the size of model input.
-- A ubiquitous term cannot consume the slots of a rare dependency.
function M.rank(project, terms, spots, scale)
  if not next(terms) then return end
  -- A filename is itself a reference even when its contents never repeat
  -- that name. This also handles extensionless files and unfamiliar layouts.
  for _, name in ipairs(project.files) do
    local base = vim.fs.basename(name)
    local stem = base:match('^(.+)%.[^.]+$')
    local weight = terms[base] or (stem and terms[stem])
    if weight then spots[#spots + 1] = { path = name, row = 1, score = scale * weight * 2 } end
    project:checkpoint()
  end
  -- Give each term independent space. Count distinct lines so one
  -- repetitive line cannot suppress a rare match in another file.
  -- These limits apply to automatic seeds only, never explicit queries.
  local max_rows = math.max(8, math.min(4096, math.floor(65536 / vim.tbl_count(terms))))
  local hits = {}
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
  local fallback = true
  if project.has_rg then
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
      { '-n', '-o', '-F', '-w', '--no-heading', '--with-filename', '--file=-', '.' },
      table.concat(vim.tbl_keys(terms), '\n') .. '\n',
      parse
    )
    fallback = code ~= 0 and code ~= 1
    if fallback then hits = {} end
  end
  for name in pairs(fallback and project.names or project.live) do
    -- Stage bounded results until the full source has passed validation.
    local local_hits, scanned = {}, 0
    local ok = project:lines(name, function(line, row)
      for word in line:gmatch(identifier) do
        if terms[word] then found(local_hits, word, name, row) end
        scanned = scanned + 1
        if scanned % 1024 == 0 then project:checkpoint() end
      end
    end)
    if ok then
      for word, rows in pairs(local_hits) do
        if rows and hits[word] then
          vim.list_extend(hits[word], rows)
        else
          hits[word] = rows
        end
        project:checkpoint()
      end
    end
    project:checkpoint()
  end

  local groups = {}
  for word, set in pairs(hits) do
    local weight = set and scale * terms[word] / math.sqrt(#set)
    for i, hit in ipairs(set or {}) do
      local file = groups[hit.path] or {}
      groups[hit.path] = file
      local spot = file[hit.row]
      if not spot then
        local buf = project.live[hit.path]
        spot = {
          path = hit.path,
          row = hit.row,
          score = buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified and 2 or 0,
        }
        file[hit.row] = spot
        spots[#spots + 1] = spot
      end
      local matched = hit.path:lower():find(word:lower(), 1, true)
      spot.score = spot.score + weight * (matched and 2 or 1)
      if i % 256 == 0 then project:checkpoint() end
    end
    project:checkpoint()
  end
end

function M.order(spots)
  table.sort(spots, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.path ~= b.path then return a.path < b.path end
    return a.row < b.row
  end)
end

function M.follow(terms, known, line) tokens(terms, line, 1, known) end

return M
