local api = vim.api
local scope = require('llmfe.scope')
local Project = require('llmfe.project')
local retrieval = require('llmfe.retrieval')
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

local function enclosing(tree, origin)
  local row, col = origin.row, origin.col
  local node = tree:root():named_descendant_for_range(row, col, row, col)
  local region
  -- Use the surrounding named subtree, including its header when the
  -- parent spans the same block. No grammar-specific node names.
  while node and node:parent() do
    local first, _, last, endcol = node:range()
    if endcol > 0 then last = last + 1 end
    if last - first > 160 then break end
    if region and region[2] - region[1] >= 16 and (region[1] - first > 3 or last - region[2] > 1) then
      break
    end
    if last - first > 1 then region = { first, last } end
    node = node:parent()
  end
  return region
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
      table.insert(parts, { path = name, line = 1, text = text, relation = 'requested' })
      seen[path], budget = true, budget - #text
    end
  end
  return { parts = parts, seen = seen, budget = budget }
end

local function nearby(config, origin, plan, region, explicit)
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
    local text, number =
      excerpt(lines, origin.row - start + 1, start, source and budget or math.min(budget, 8192))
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
      table.insert(parts, { path = path, line = number, text = text, relation = 'surrounding' })
      explicit.budget = budget - #text
    end
  end
end

local function covered(parts, path, row, margin)
  for _, part in ipairs(parts) do
    if
      part.path == path
      and row >= part.line - margin
      and row <= part.line + select(2, part.text:gsub('\n', '')) + margin
    then
      return true
    end
  end
  return false
end

local function build(project, config, origin, plan, spots, region, explicit)
  local parts, seen = explicit.parts, explicit.seen
  local limit = config.max_files or 50
  local source = scope.relative(plan.root, origin.path)
  if not permit(origin, plan) or (source and not project:lines(source, function() end)) then return parts end
  nearby(config, origin, plan, region, explicit)
  local budget = explicit.budget
  if budget <= 0 or #parts >= limit then return parts end
  local known = retrieval.terms(origin, plan)
  local dependencies = {}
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
  retrieval.rank(project, known, spots, 1)
  local function fill(candidates, max_chunks, follow)
    retrieval.order(candidates)
    local used = 0
    for _, hit in ipairs(candidates) do
      if budget <= 0 or #parts >= limit or used >= max_chunks then break end
      local name = hit.path
      if
        name
        and project.names[name]
        and not seen[vim.fs.joinpath(plan.root, name)]
        and not covered(parts, name, hit.row, hit.score >= 10 and 0 or 2)
      then
        local first = math.max(1, hit.row - 16)
        local part = project:read(name, first, 56, math.min(budget, 6144))
        if part and part.next_line and part.next_line <= hit.row then
          part = project:read(name, hit.row, 36, math.min(budget, 6144))
        end
        if part and #part.text > 0 then
          part.relation = hit.relation or 'match'
          if follow then
            for row, line in ipairs(vim.split(part.text, '\n', { plain = true })) do
              if math.abs(row + part.line - 1 - hit.row) <= 1 then
                retrieval.follow(dependencies, known, line)
              end
            end
          end
          parts[#parts + 1] = part
          budget = budget - #part.text
          used = used + 1
        end
      end
      project:checkpoint()
    end
  end
  -- Reserve space for dependencies of the strongest primary results.
  fill(spots, 4, true)
  if next(dependencies) and budget > 0 and #parts < limit then
    local indirect = {}
    retrieval.rank(project, dependencies, indirect, 0.75)
    for _, spot in ipairs(indirect) do
      spot.relation = 'indirect'
      spots[#spots + 1] = spot
    end
  end
  fill(spots, limit, false)
  if budget > 0 then project.preview = project:catalog(known, math.min(2048, budget)) end
  return parts
end

local function locations(result, rank, spots, root)
  if type(result) ~= 'table' then return end
  if result.uri or result.targetUri then result = { result } end
  for _, item in ipairs(result) do
    if type(item) == 'table' then
      local uri = item.uri or item.targetUri
      local range = item.range or item.targetSelectionRange or item.targetRange
      local row = type(range) == 'table' and type(range.start) == 'table' and range.start.line
      if
        type(uri) == 'string'
        and vim.startswith(uri, 'file:')
        and type(row) == 'number'
        and row >= 0
        and row % 1 == 0
      then
        local ok, path = pcall(vim.uri_to_fname, uri)
        if ok and scope.relative(root, path) then
          table.insert(spots, {
            path = scope.relative(root, path),
            row = row + 1,
            score = rank,
            relation = rank == 100 and 'definition' or 'reference',
          })
        end
      end
    end
  end
end

-- LSP and parsers add evidence concurrently. Discovery and project reads
-- do not depend on the availability or responsiveness of either one.
local function accelerate(origin, root, spots, callback)
  local pending, closed, requests, region, timer = 1, false, {}
  local function finish(cancelled)
    if closed then return end
    closed = true
    if timer and not timer:is_closing() then timer:close() end
    for _, r in ipairs(requests) do
      if r.id then pcall(r.client.cancel_request, r.client, r.id) end
    end
    if not cancelled then callback(region) end
  end
  local function done()
    pending = pending - 1
    if pending == 0 then finish() end
  end
  local function ask(client, method, rank, params)
    if not client:supports_method(method, origin.buf) then return end
    local entry = { client = client }
    local ok, sent, id = pcall(
      client.request,
      client,
      method,
      params,
      vim.schedule_wrap(function(err, result)
        if closed then return end
        entry.id = nil
        if not err then locations(result, rank, spots, root) end
        done()
      end),
      origin.buf
    )
    if ok and sent then
      pending = pending + 1
      entry.id = id
      requests[#requests + 1] = entry
    end
  end
  local has, parser = pcall(vim.treesitter.get_parser, origin.buf)
  if has and parser then
    pending = pending + 1
    local ok = pcall(parser.parse, parser, false, function(err, trees)
      if closed then return end
      if not err and trees and trees[1] then region = enclosing(trees[1], origin) end
      done()
    end)
    if not ok then done() end
  end
  local lsp = package.loaded['vim.lsp']
  local clients = lsp and lsp.get_clients({ bufnr = origin.buf }) or {}
  if #clients > 0 then
    local doc = { uri = vim.uri_from_bufnr(origin.buf) }
    local positions = {}
    local function before(a, b)
      if a.score == b.score then return a.distance < b.distance end
      return a.score > b.score
    end
    local function consider(row, line, mincol, maxcol)
      for index, word in line:gmatch('()([%w_\128-\255]+)') do
        local col = index - 1
        if col + #word > mincol and col < maxcol then
          local distance = math.abs(row - origin.row) * 1024 + math.min(math.abs(col - origin.col), 1023)
          local score = math.min(48, #word)
          if row == origin.row and col <= origin.col and col + #word >= origin.col then
            score = score + 100
          end
          local pos = { word = word, row = row, line = line, col = col, score = score, distance = distance }
          if #positions < 8 or before(pos, positions[8]) then
            local replace
            for i, old in ipairs(positions) do
              if old.word == word then
                replace = i
                break
              end
            end
            if not replace or before(pos, positions[replace]) then
              positions[replace or math.min(#positions + 1, 8)] = pos
              table.sort(positions, before)
            end
          end
        end
      end
    end
    local span = origin.span
    local first = span and span.row or origin.row
    local stop = span and span.end_row + (span.linewise and 0 or 1) or origin.row + 1
    for i, line in ipairs(api.nvim_buf_get_lines(origin.buf, first, math.max(stop, first + 1), false)) do
      local row = first + i - 1
      consider(
        row,
        line,
        span and row == first and (span.col or 0) or 0,
        span and not span.linewise and row == span.end_row and span.end_col or math.huge
      )
    end
    for _, client in ipairs(clients) do
      for i, pos in ipairs(positions) do
        local char = vim.str_utfindex(pos.line, client.offset_encoding or 'utf-16', pos.col, false)
        local params = { textDocument = doc, position = { line = pos.row, character = char } }
        ask(client, 'textDocument/definition', 100, params)
        if i <= 2 then
          ask(
            client,
            'textDocument/references',
            10,
            vim.tbl_extend('force', params, { context = { includeDeclaration = false } })
          )
        end
      end
    end
  end
  timer = vim.defer_fn(finish, 900)
  done()
  return function() finish(true) end
end

function M.collect(config, origin, plan, cb)
  local project = Project.new(plan)
  local cancel_semantic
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
    local spots, region, ready, wake = {}, nil, false
    if permit(origin, plan) then
      cancel_semantic = accelerate(origin, plan.root, spots, function(value)
        ready, region = true, value
        if wake then wake() end
      end)
    else
      ready = true
    end
    local ok, problem = project:index()
    if not ok then return nil, problem end
    local authorized, reason = project:authorize(plan.targets, true)
    if not authorized then return nil, reason end
    local explicit, err = references(config, plan, project)
    if not explicit then return nil, err end
    if not ready then coroutine.yield(function(resume) wake = resume end) end
    return build(project, config, origin, plan, spots, region, explicit)
  end, function(parts, err)
    if cancel_semantic then cancel_semantic() end
    if err then project:stop() end
    cb(parts or {}, err, project)
  end)
  return function()
    project:stop()
    if cancel_semantic then cancel_semantic() end
  end
end

return M
