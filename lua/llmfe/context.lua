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

local function references(enabled, plan, project)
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
  for _, name in ipairs(plan.references or {}) do
    if not enabled then return nil, 'context' end
    if type(name) ~= 'string' or name:find('[*?{}%[%]]') or name:match('^[/~]') or name:match('^%a:') then
      return nil, 'path'
    end
    local path = vim.fs.joinpath(plan.root, name)
    if not seen[name] then
      local allowed, reason = scope.allowed(plan.root, path, plan.exclude)
      local absent = reason == 'missing'
      if absent then
        allowed, reason = scope.allowed(plan.root, path, plan.exclude, true)
      end
      if not allowed then return nil, reason end
      if not project.names[name] then return nil, absent and 'missing' or 'excluded' end
      local part, err = project:read(name, 1)
      if not part then return nil, err end
      if Project.sensitive(part.text) then return nil, 'excluded' end
      part.relation = 'requested'
      parts[#parts + 1] = part
      seen[name] = true
      project:checkpoint()
    end
  end
  return { parts = parts, seen = seen }
end

local function nearby(project, origin, plan, path, explicit)
  local source = origin.span
  for _, target in ipairs(plan.targets) do
    if target.kind == 'file' and target.relative and not target.revision then explicit.seen[target.relative] = true end
    if target.kind == 'selection' or target.revision then source = nil end
  end
  if explicit.seen[path] then return end
  local info = path and syntax.at(project, path, origin.row + 1, nil, origin.col)
  local region = info and info.range
  local first, last = 0, -1
  if region then
    first, last = region[1] - 1, region[2]
    if source then
      first = math.min(first, source.row)
      last = math.max(last, source.end_row + (source.linewise and 0 or 1))
    end
  end
  local text = table.concat(api.nvim_buf_get_lines(origin.buf, first, last, false), '\n')
  if text ~= '' and scope.is_text(text) and not Project.sensitive(text) then
    local key = 'b:' .. origin.buf .. ':' .. api.nvim_buf_get_changedtick(origin.buf)
    local part = { path = path or '', line = first + 1, text = text }
    if path and not region then explicit.seen[path] = true end
    table.insert(explicit.parts, project:describe(part, 'surrounding', { key = key }))
  end
end

-- Keep non-overlapping ranges sorted within a file. Only the nearest
-- neighbors can constrain the excerpt containing a new match.
local function position(parts, row)
  local first, last = 1, #parts
  while first <= last do
    local i = math.floor((first + last) / 2)
    local part = parts[i]
    if row < part.line then last = i - 1
    elseif row > part.last then first = i + 1
    else return i, part end
  end
  return first
end

local function unique(project, parts, index, part)
  if not part or part.text == '' then return end
  local left, right = parts[index - 1], parts[index]
  local first = left and math.max(part.line, left.last + 1) or part.line
  local last = right and math.min(part.last, right.line - 1) or part.last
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

local function historical(project, plan, spots, known)
  if not project.git then return end
  local paths, selected, seen = {}, {}, {}
  for _, t in ipairs(plan.targets) do
    if t.relative and t.relative ~= '' and t.kind ~= 'new' then
      paths[#paths + 1] = t.relative
      selected[t.relative], seen[t.relative] = t, true
    end
  end
  for _, hit in ipairs(spots) do
    if not seen[hit.path] then
      paths[#paths + 1], seen[hit.path] = hit.path, true
    end
    project:checkpoint()
  end
  local requested = {}
  for word in plan.instruction:gmatch('[%w_\128-\255]+') do
    requested[word] = true
  end
  local previous = history.collect(project, paths, function(path, text, _, row, count)
    local target = selected[path]
    if target and target.span and row + count > target.span.row and row <= target.span.end_row + 1 then
      return 32
    end
    for word in text:gmatch('[%w_\128-\255]+') do
      if requested[word] then return 12 + (known[word] or 0) end
    end
    if target then return 6 end
  end)
  for _, item in ipairs(previous) do
    spots[#spots + 1] = { path = item.part.path, row = item.part.line, score = item.score, part = item.part }
  end
end

local function explore(project, spots, known, explicit)
  local parts, seen = explicit.parts, explicit.seen
  local distance, by_path = 1, {}
  for _, part in ipairs(parts) do by_path[part.path] = { part } end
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
    return hit.part or not seen[hit.path] or hit.method == 'lsp'
  end
  while #spots > 0 do
    spots = vim.tbl_filter(eligible, spots)
    retrieval.enrich(project, spots)
    local pending = {}
    for _, hit in ipairs(spots) do
      if hit.score <= 0 then break end
      local path = hit.path
      local prior = by_path[path] or {}
      local index, old = position(prior, hit.row)
      if old or delivered[path] then witness(hit, old) end
      if hit.part then
        parts[#parts + 1] = hit.part
      elseif not old and project.names[path] and not seen[path] then
        local part
        if hit.relation == 'instructions' then
          part = project:read(path, 1)
        else
          part = syntax.extract(project, hit)
        end
        part = unique(project, prior, index, part)
        if part then
          part.relation = hit.relation or 'identifier'
          part.method = hit.method or (hit.symbol and 'lexical' or nil)
          part.symbol, part.distance = hit.symbol, hit.distance
          retrieval.observe(project, part, hit)
          parts[#parts + 1] = part
          table.insert(prior, index, part)
          by_path[path] = prior
          if hit.symbol then retrieval.follow(project, pending, known, part, hit) end
        end
      end
      project:checkpoint()
    end
    -- Each newly discovered symbol enters the frontier only once.
    if not next(pending) then break end
    for word, weight in pairs(pending) do known[word] = weight end
    distance, spots = distance + 1, {}
    retrieval.rank(project, pending, spots, 1 / distance, distance, seen)
  end
  project.preview = project:catalog(known)
  return parts
end

local function build(project, origin, plan, explicit)
  local source = scope.relative(plan.root, origin.path)
  if not permit(origin, plan) or (source and not project:validate(source)) then return explicit.parts end
  project.origin, project.plan = origin, plan
  nearby(project, origin, plan, source, explicit)
  -- Start semantic resolution independently of discovery and history.
  local resolved, wake
  project:run(function() return semantic.resolve(project) end, function(hits)
    resolved = hits or {}
    if wake then wake() end
  end)
  local spots, known = {}, retrieval.terms(project, origin, plan)
  seed(project, origin, plan, spots)
  retrieval.rank(project, known, spots, 1, 1, explicit.seen)
  historical(project, plan, spots, known)
  if not resolved then coroutine.yield(function(resume) wake = resume end) end
  vim.list_extend(spots, resolved)
  return explore(project, spots, known, explicit)
end

function M.collect(config, origin, plan, cb)
  local project = Project.new(plan)
  local enabled = config.discovery ~= false
  project:run(function()
    local deny = scope.exclusions(config.exclude, plan.exclude)
    if not deny then return nil, 'scope' end
    plan.exclude, project.exclude = deny, deny
    for _, target in ipairs(plan.targets) do
      if target.text and Project.sensitive(target.text, project) then return nil, 'excluded' end
    end
    if enabled then
      local ok, problem = project:index()
      if not ok then return nil, problem end
    end
    local authorized, reason = project:authorize(plan.targets, enabled)
    if not authorized then return nil, reason end
    local explicit, err = references(enabled, plan, project)
    if not explicit then return nil, err end
    if not enabled then return {} end
    return build(project, origin, plan, explicit)
  end, function(parts, err)
    if err then project:stop() end
    cb(parts or {}, err, project)
  end)
  return function()
    project:stop()
  end
end

return M
