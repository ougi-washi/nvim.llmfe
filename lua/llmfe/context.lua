local api = vim.api
local scope = require('llmfe.scope')
local Project = require('llmfe.project')
local retrieval = require('llmfe.retrieval')
local semantic = require('llmfe.semantic')
local syntax = require('llmfe.syntax')
local history = require('llmfe.history')
local M = {}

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

local function references(config, plan, project)
  local exclude = scope.exclusions(config.exclude, plan.exclude)
  if not exclude then return nil, 'scope' end
  plan.exclude = exclude
  -- Initial requests already consumed their scope. Re-parsing the remaining
  -- body here could mistake a pasted heading for a file reference.
  if plan.targets[1] and plan.targets[1].revision and plan.instruction:match('^%s*#') then
    local spec, err = require('llmfe.scope_parse')(plan.instruction, true)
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
      if not project.names[name] then return nil, absent and 'missing' or 'excluded' end
      if not project:locate(name) then return nil, 'excluded' end
      local text, err = scope.read(path, budget, absent)
      if text and Project.sensitive(text) then return nil, 'excluded' end
      if not text then return nil, err end
      table.insert(parts, project:describe({ path = name, line = 1, text = text }, 'requested'))
      seen[path], budget = true, budget - #text
    end
  end
  return { parts = parts, seen = seen, budget = budget }
end

local function nearby(project, config, origin, plan, region, explicit)
  local parts, seen, budget = explicit.parts, explicit.seen, explicit.budget
  local max_files = config.max_files or 50
  if budget <= 0 or #parts >= max_files or not permit(origin, plan) then return end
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
    if text and not Project.sensitive(text) then
      local path = scope.relative(plan.root, origin.path) or ''
      local key = 'b:' .. origin.buf .. ':' .. api.nvim_buf_get_changedtick(origin.buf)
      table.insert(parts, project:describe({ path = path, line = number, text = text }, 'surrounding', { key = key }))
      explicit.budget = budget - #text
    end
  end
end

local function overlap(parts, name, row)
  for _, part in ipairs(parts) do
    if not part.snapshot and part.path == name and row >= part.line and row <= part.last then return part end
  end
end

-- Clip only already delivered lines. The rank of a second match in one
-- file must not discard a disjoint declaration or duplicate the first.
local function unique(project, parts, part, row)
  if not part or part.text == '' then return end
  if part.snapshot then return part end
  local first, last = part.line, part.last
  for _, old in ipairs(parts) do
    if not old.snapshot and old.path == part.path then
      if old.line > row then last = math.min(last, old.line - 1)
      elseif old.last < row then first = math.max(first, old.last + 1)
      else return end
    end
  end
  if first > last then return end
  if first > part.line or last < part.last then
    local lines = vim.split(part.text, '\n', { plain = true })
    part.text = table.concat(lines, '\n', first - part.line + 1, last - part.line + 1)
    part.line = first
    project:describe(part)
  end
  if part.text ~= '' then return part end
end

local function seed(project, origin, plan, spots)
  local source = scope.relative(plan.root, origin.path)
  for _, hint in ipairs(plan.hints or {}) do
    if type(hint.path) == 'string' and type(hint.line) == 'number' and project.names[hint.path] then
      spots[#spots + 1] = {
        path = hint.path,
        row = hint.line,
        score = hint.explicit and 80 or 1,
        relation = hint.explicit and 'previous lookup' or 'previous',
      }
    end
  end
  for _, input in ipairs({ plan.instruction, origin.text or '' }) do
    local function mention(name)
      if project.names[name] and name ~= source then
        spots[#spots + 1] = { path = name, row = 1, score = 90, relation = 'direct path' }
      end
    end
    for name in input:gmatch('[%w_./%-%+\128-\255]+') do
      mention(name)
    end
    for name in input:gmatch([=[[`"']([^`"'\n]+)[`"']]=]) do
      mention(name)
    end
    for name in input:gmatch('[^\n]+') do
      mention(vim.trim(name))
    end
  end
  retrieval.guides(project, plan, spots)
end

local function historical(project, plan, spots, known, budget)
  if not project.git then return end
  local paths, selected = {}, {}
  for _, t in ipairs(plan.targets) do
    if t.relative and t.relative ~= '' and t.kind ~= 'new' then
      paths[#paths + 1] = t.relative
      selected[t.relative] = t
    end
  end
  retrieval.order(spots)
  for _, hit in ipairs(spots) do
    if #paths > math.min(24, budget / 1024) then break end
    if not vim.tbl_contains(paths, hit.path) then paths[#paths + 1] = hit.path end
  end
  local requested = {}
  for word in plan.instruction:gmatch('[%w_\128-\255]+') do
    if #word >= 3 then requested[word] = true end
  end
  local previous = history.collect(project, paths, function(path, text, _, row, count)
    if #text > math.floor(budget / 3) then return end
    local target = selected[path]
    if target and target.span and row + count > target.span.row and row <= target.span.end_row + 1 then
      return 32
    end
    for word in text:gmatch('[%w_\128-\255]+') do
      if requested[word] then return 12 + (known[word] or 0) end
    end
    if target then return 6 end
  end)
  -- A large refactor can produce hundreds of tiny hunks. Reserve most
  -- excerpt slots and bytes for current definitions and consumers.
  local slots = math.max(1, math.min(6, math.floor(project.limit / 5)))
  for i, item in ipairs(previous) do
    if i > slots then break end
    spots[#spots + 1] = { path = item.part.path, row = item.part.line, score = item.score, part = item.part }
  end
end

local function explore(project, spots, known, explicit, limit)
  local parts, seen, budget = explicit.parts, explicit.seen, explicit.budget
  local distance, confidence, history_bytes = 1, 1, 0
  local delivered, split = {}, {}
  for _, t in ipairs(project.plan.targets) do
    if t.kind == 'file' and not t.revision and t.text and t.relative then
      delivered[t.relative] = t.text
    end
  end
  local function witness(hit, part)
    local text = part and part.text or delivered[hit.path]
    if not text or hit.method ~= 'lsp' then return end
    local first = part and part.line or 1
    local row = hit.row - first + 1
    split[text] = split[text] or vim.split(text, '\n', { plain = true })
    local line = split[text][row]
    if not line then return end
    local sample = project:describe({
      path = hit.path, line = hit.row, text = line, symbol = hit.symbol,
      method = hit.method, distance = hit.distance,
    }, hit.relation)
    retrieval.observe(project, sample, hit)
  end
  local function eligible(hit)
    return hit.part or not delivered[hit.path] or hit.method == 'lsp'
  end
  while budget > 0 and #parts < limit and #spots > 0 do
    spots = vim.tbl_filter(eligible, spots)
    local width = math.max(2, math.ceil(math.sqrt(budget / 512)))
    retrieval.enrich(project, spots, math.min(80, width * 5))
    local visited, used, pending = 0, 0, {}
    for i, hit in ipairs(spots) do
      if budget <= 0 or #parts >= limit or used >= width then break end
      if hit.score < 0.24 then break end
      visited = i
      local path = hit.path
      local old = overlap(parts, path, hit.row)
      if old or delivered[path] then witness(hit, old) end
      if hit.part and #hit.part.text <= budget and history_bytes + #hit.part.text <= explicit.budget / 3 then
        parts[#parts + 1] = hit.part
        budget, history_bytes = budget - #hit.part.text, history_bytes + #hit.part.text
      elseif not hit.part and project.names[path] and not seen[vim.fs.joinpath(project.root, path)] then
        local part
        if old then
          part = old
        else
          local weight = math.min(1, 0.15 + math.log(1 + hit.score) / 10)
          local share = math.min(budget, math.max(256, math.floor(budget * weight)))
          if hit.relation == 'instructions' then
            part = project:read(path, 1, math.huge, share)
          else
            part = syntax.extract(project, hit, share, math.min(budget, share * 2))
          end
          part = unique(project, parts, part, hit.row)
          if part then
            part.relation = hit.relation or 'identifier'
            part.method = hit.method or (hit.symbol and 'lexical' or nil)
            part.symbol, part.distance = hit.symbol, hit.distance
            retrieval.observe(project, part, hit)
            parts[#parts + 1] = part
            budget, used = budget - #part.text, used + 1
          end
        end
        if part and hit.symbol and #part.text > 0 and not old then
          retrieval.follow(pending, known, part, hit)
        end
      end
      project:checkpoint()
    end
    if visited == 0 then break end
    spots = vim.list_slice(spots, visited + 1)
    if next(pending) and budget > 0 and #parts < limit then
      distance, confidence = distance + 1, confidence * 0.79
      local frontier = {}
      for word, weight in pairs(pending) do
        if not known[word] and confidence * weight >= 0.34 then
          frontier[word], known[word] = weight, weight
        end
      end
      retrieval.rank(project, frontier, spots, confidence, distance)
    end
  end
  if budget > 0 then project.preview = project:catalog(known, math.min(2048, budget)) end
  return parts
end

local function build(project, config, origin, plan, explicit)
  local limit = config.max_files or 50
  local source = scope.relative(plan.root, origin.path)
  if not permit(origin, plan) or (source and not project:lines(source, function() end)) then return explicit.parts end
  project.origin, project.plan = origin, plan
  local info = source and syntax.at(project, source, origin.row + 1, nil, origin.col)
  local region = info and info.range
  nearby(project, config, origin, plan, region and { region[1] - 1, region[2] }, explicit)
  if explicit.budget <= 0 or #explicit.parts >= limit then return explicit.parts end
  -- Start semantic resolution independently of discovery and history.
  local resolved, wake
  project:run(function() return semantic.resolve(project) end, function(hits)
    resolved = hits or {}
    if wake then wake() end
  end)
  local spots, known = {}, retrieval.terms(origin, plan)
  seed(project, origin, plan, spots)
  retrieval.rank(project, known, spots, 1, 1)
  historical(project, plan, spots, known, explicit.budget)
  if not resolved then coroutine.yield(function(resume) wake = resume end) end
  vim.list_extend(spots, resolved)
  return explore(project, spots, known, explicit, limit)
end

function M.collect(config, origin, plan, cb)
  local project = Project.new(plan)
  project.budget, project.limit = config.context_bytes or 32768, config.max_files or 50
  project:run(function()
    local deny = scope.exclusions(config.exclude, plan.exclude)
    if not deny then return nil, 'scope' end
    plan.exclude, project.exclude = deny, deny
    for _, target in ipairs(plan.targets) do
      if target.text and Project.sensitive(target.text) then return nil, 'excluded' end
    end
    if config.context_bytes == 0 then
      local authorized, problem = project:authorize(plan.targets, false)
      if not authorized then return nil, problem end
      local refs, err = references(config, plan, project)
      if not refs then return nil, err end
      return {}
    end
    local ok, problem = project:index()
    if not ok then return nil, problem end
    local authorized, reason = project:authorize(plan.targets, true)
    if not authorized then return nil, reason end
    local explicit, err = references(config, plan, project)
    if not explicit then return nil, err end
    return build(project, config, origin, plan, explicit)
  end, function(parts, err)
    if err then project:stop() end
    cb(parts or {}, err, project)
  end)
  return function()
    project:stop()
  end
end

return M
