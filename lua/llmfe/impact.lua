-- Compare declaration headers, never arbitrary words in a replacement. The
-- model can still request a deeper investigation of any part of the change.
local M = {}

local fields = { type = true, type_parameters = true, parameters = true, return_type = true,
  superclasses = true, size = true, receiver = true }
local modifiers = { storage_class_specifier = true, type_qualifier = true, visibility_modifier = true,
  modifiers = true, ['local'] = true }
local function symbol(name, text, visit, signature)
  -- Match callers by member name but include its owner in the signature.
  if name:named_child_count() > 0 then
    signature = signature .. '\0' .. vim.treesitter.get_node_text(name, text):gsub('%s+', '')
  end
  while name:named_child_count() > 0 do name = name:named_child(name:named_child_count() - 1) end
  local word = vim.treesitter.get_node_text(name, text)
  if not word:match('^[%a_\128-\255][%w_\128-\255]*$') then return end
  local row, col = name:start()
  visit(word, signature, row, col)
end

-- Sibling declarators inherit the same type and storage specifiers, but
-- their pointer levels and parameter lists belong to separate symbols.
local function header(node, text, visit, prefix)
  local kind = node:type()
  local parts, children = { prefix or '' }, {}
  if kind:find('declarator') and kind ~= 'init_declarator' then parts[#parts + 1] = kind end
  for child, field in node:iter_children() do
    if field == 'declarator' or (kind == 'parenthesized_declarator' and child:named()) then
      children[#children + 1] = child
    elseif fields[field] or modifiers[child:type()] then
      parts[#parts + 1] = vim.treesitter.get_node_text(child, text):gsub('%s+', '')
    end
  end
  local signature = table.concat(parts, '\0')
  for _, name in ipairs(node:field('name')) do symbol(name, text, visit, signature) end
  for _, child in ipairs(children) do
    if child:type():find('identifier') then symbol(child, text, visit, signature)
    else header(child, text, visit, signature) end
  end
end

local function declarations(root, text, visit, project, first, last)
  local stack = { root }
  while #stack > 0 do
    local node = table.remove(stack)
    local kind = node:type()
    local callable = kind:find('function') or kind:find('method') or kind:find('constructor')
    local container = kind:find('class') or kind:find('struct') or kind:find('interface')
      or kind:find('trait') or kind:find('enum')
    local declaration = kind:find('definition') or kind:find('declaration')
      or kind:find('_item$') or kind:find('specifier$')
    if declaration or (callable and node:field('parameters')[1]) then header(node, text, visit) end
    -- Walk namespace and type members, skipping executable bodies, local
    -- variables, initializers, and calls inside those bodies.
    if not callable and (not declaration or container or kind:find('list$') or kind:find('namespace'))
      and not kind:find('statement') and not kind:find('expression') then
      for child in node:iter_children() do
        local row, _, stop = child:range()
        if last and row > last then break end
        if child:named() and (not first or stop >= first) then stack[#stack + 1] = child end
      end
    end
    if project then project:checkpoint() end
  end
end

-- Reuse the line diff that produced the hunks. Include both neighbors for
-- zero-width insertions and deletions inside a multi-line declaration.
function M.regions(hunks)
  local regions = {}
  for _, h in ipairs(hunks or {}) do
    local t = h.target
    local row = h.offset + (t.span and t.span.row or 0)
    local range = regions[t.relative] or { first = row - 1, last = row, delta = 0, revision = t.source_revision }
    range.first = math.min(range.first, row - 1)
    range.last = math.max(range.last, row + #h.old)
    range.delta = range.delta + #h.variants[h.variant] - #h.old
    if range.revision ~= t.source_revision then range.revision = nil end
    regions[t.relative] = range
  end
  return regions
end

-- Without a grammar only use an explicit declaration introducer. Ordinary
-- identifiers in prose, comments and expressions never seed project scans.
local keywords = { ['function'] = true, def = true, fn = true, func = true, class = true,
  struct = true, interface = true, enum = true, trait = true }
local function lexical(text, visit, project)
  local row = 0
  for line in vim.gsplit(text, '\n', { plain = true }) do
    local kind, col, word, stop = line:match('^%s*([%a_]+)%s+()([%a_\128-\255][%w_\128-\255]*)()')
    if keywords[kind] then
      local args = line:match('^%s*(%b())', stop) or ''
      visit(word, args:gsub('%s+', ''), row, col - 1)
    end
    row = row + 1
    if project then project:checkpoint() end
  end
end

-- Count by signature so removing one overload still checks its callers.
function M.changes(file, roots, project, region)
  local names, remaining, changed = {}, {}, {}
  local function current(word, signature)
    local key = word .. '\0' .. signature
    remaining[key] = (remaining[key] or 0) + 1
    names[word] = true
  end
  local function previous(word, signature, row, col)
    local key = word .. '\0' .. signature
    if (remaining[key] or 0) > 0 then
      remaining[key] = remaining[key] - 1
      return
    end
    local entries = changed[word] or {}
    entries[#entries + 1] = { row = row, col = col,
      reason = names[word] and 'changed signature' or 'removed symbol' }
    changed[word] = entries
  end
  if roots then
    local first, old_last, new_last
    if region and region.revision and region.revision == file.revision then
      first, old_last, new_last = region.first, region.last, region.last + region.delta
    end
    declarations(roots.after, file.after, current, project, first, new_last)
    declarations(roots.before, file.before, previous, project, first, old_last)
  else
    lexical(file.after, current, project)
    lexical(file.before, previous, project)
  end
  return changed
end

return M
