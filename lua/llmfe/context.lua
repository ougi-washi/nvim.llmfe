local api = vim.api
local scope = require('llmfe.scope')
local range = require('llmfe.range')
local Project = require('llmfe.project')
local retrieval = require('llmfe.retrieval')
local syntax = require('llmfe.syntax')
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
      if Project.sensitive(part.text, project) then return nil, 'excluded' end
      part.relation = 'requested'
      parts[#parts + 1] = part
      seen[name] = true
      project:checkpoint()
    end
  end
  return { parts = parts, seen = seen }
end

-- A complete target already supplies its own context. For a selection,
-- include the enclosing declaration if available. The model can ask for
-- more of a file without changing the range it is allowed to edit.
local function nearby(project, origin, path, explicit, target)
  if explicit.seen[path] then return end
  local span = origin.span
  if span and span.mark then span = range.position(span) end
  local region
  if path then
    local row, col = origin.row, origin.col
    if span then
      row = span.row
      col = not span.linewise and span.col or nil
    end
    local inspect, doc, src = syntax.reader(project, path)
    local info = inspect and inspect(row + 1, nil, col)
    region = info and info.range
    if not region and doc and (target.revision or not span) then
      local part = syntax.extract(project, { path = path, row = row + 1 }, doc, src)
      if part then region = { part.line, part.last } end
    end
  end
  if not region and not span then return end
  local first = region and region[1] - 1 or span.row
  local last = region and region[2] or first
  if span then
    first = math.min(first, span.row)
    last = math.max(last, span.end_row + (span.linewise and 0 or 1))
  end
  local key = 'b:' .. origin.buf .. ':' .. api.nvim_buf_get_changedtick(origin.buf)
  local text = table.concat(api.nvim_buf_get_lines(origin.buf, first, last, false), '\n')
  if target.path == origin.path and target.text == text then return end
  if text ~= '' and scope.is_text(text) and not Project.sensitive(text, project) then
    local part = { path = path or '', line = first + 1, text = text }
    table.insert(explicit.parts, project:describe(part, 'surrounding', { key = key }))
  end
end

-- Keep non-overlapping ranges sorted within a file.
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

-- A later lookup can start in an existing excerpt and extend past it.
-- Preserve every uncovered range, even across multiple earlier excerpts.
local function append(project, result, prior, part, hit)
  local first, lines = part.line, nil
  while first <= part.last do
    local index, old = position(prior, first)
    if old then
      first = old.last + 1
    else
      local last = prior[index] and math.min(part.last, prior[index].line - 1) or part.last
      local excerpt = part
      if first > part.line or last < part.last then
        lines = lines or vim.split(part.text, '\n', { plain = true })
        excerpt = project:describe({
          path = part.path, line = first, revision = part.revision,
          text = table.concat(lines, '\n', first - part.line + 1, last - part.line + 1),
        })
      end
      if excerpt.text ~= '' then
        excerpt.relation = hit.relation
        retrieval.observe(project, excerpt, hit)
        result[#result + 1] = excerpt
        table.insert(prior, index, excerpt)
      end
      first = last + 1
    end
    project:checkpoint()
  end
end

-- Only the active proposal carries lookup ranges into a refinement.
-- Refresh those ranges under the current policy, without replaying the
-- vocabulary of prior edits or automatically searching their dependencies.
local function excerpts(project, plan, explicit)
  local spots, by_path = {}, {}
  for _, part in ipairs(explicit.parts) do by_path[part.path] = { part } end
  for _, hint in ipairs(plan.hints or {}) do
    if hint.explicit and not hint.snapshot and project.names[hint.path] and not explicit.seen[hint.path] then
      spots[#spots + 1] = {
        path = hint.path, row = hint.line, first = hint.line, last = hint.last,
        score = 80, relation = 'previous lookup',
      }
    end
    project:checkpoint()
  end
  retrieval.guides(project, plan, spots)
  table.sort(spots, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.path ~= b.path then return a.path < b.path end
    return a.row < b.row
  end)
  for _, hit in ipairs(spots) do
    local path = hit.path
    if not explicit.seen[path] then
      local prior = by_path[path] or {}
      local _, old = position(prior, hit.row)
      if not old or hit.relation == 'instructions' or hit.last and hit.last > old.last then
        local part
        if hit.relation == 'instructions' then
          part = project:read(path, 1)
        else
          if not hit.first then hit.syntax = syntax.at(project, path, hit.row) end
          part = syntax.extract(project, hit)
        end
        if part then
          append(project, explicit.parts, prior, part, hit)
          by_path[path] = prior
        end
      end
    end
    project:checkpoint()
  end
  return explicit.parts
end

local function build(project, origin, plan, explicit)
  local source = scope.relative(plan.root, origin.path)
  local local_context = origin.selected or plan.targets[1].kind == 'new'
  for _, target in ipairs(plan.targets) do
    if target.kind == 'file' and not target.revision then
      explicit.seen[target.relative or ''] = true
    elseif target.kind == 'selection' or target.revision then
      local_context = true
    end
  end
  if permit(origin, plan) and (not source or project.names[source]) then
    project.origin = origin
    if local_context and (not source or project:validate(source)) then
      nearby(project, origin, source, explicit, plan.targets[1])
    end
  end
  return excerpts(project, plan, explicit)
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
