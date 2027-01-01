-- Parse immutable, authorized text. Never load a project file or change a
-- user's buffer merely to expand a node in a different file.
local M = {}

local function parse(project, doc, src)
  local ft = src.buf and vim.bo[src.buf].filetype or ''
  if doc.filetype == ft then return doc.tree end
  doc.filetype, doc.tree, doc.dependencies = ft, nil, nil
  if ft == '' then ft = vim.filetype.match({ filename = src.path }) end
  local lang = ft and vim.treesitter.language.get_lang(ft)
  if not lang or lang == '' then return end
  local parser = vim.treesitter.get_string_parser(doc.text, lang)
  if not parser then return end
  doc.tree = parser:parse(false)[1]
  project.stats.parsed = project.stats.parsed + 1
  return doc.tree
end

local function bounds(node)
  local first, _, last, col = node:range()
  return first + 1, last + (col == 0 and 0 or 1)
end

-- In a qualified name only the member is being declared or called.
local function member(name)
  return name:field('field')[1] or name:field('method')[1] or name
end

-- A declaration may bind several names. Descend through a C-style
-- declarator so an initializer or parameter is not mistaken for the name.
local function bindings(node, visit)
  for _, field in ipairs({ 'name', 'declarator', 'left' }) do
    for _, name in ipairs(node:field(field)) do
      while name:field('declarator')[1] do name = name:field('declarator')[1] end
      visit(member(name), name)
    end
  end
end

-- Use common structural roles and named fields rather than requiring
-- grammar-specific queries. Preserve the enclosing declaration and adjacent
-- documentation, even when the symbol itself spans just one token.
local function scope_node(tree, row, col)
  local root = tree:root()
  local leaf = root:descendant_for_range(row - 1, col, row - 1, col + 1)
  local skip = leaf and (not leaf:named() or leaf:type():find('primitive') ~= nil
    or leaf:type():find('comment') ~= nil
    or leaf:type():find('string') ~= nil or leaf:type():find('number') ~= nil)
  local node = root:named_descendant_for_range(row - 1, col, row - 1, col + 1)
  local region, role, declaration, contract
  while node and node:parent() do
    local first, last = bounds(node)
    local kind = node:type():lower()
    local definition = kind:find('definition') or kind:find('declaration')
      or kind:find('assignment') or kind:find('binding') or kind:find('alias')
    if definition then
      bindings(node, function(name)
        if vim.treesitter.is_in_node_range(name, row - 1, col) then
          role = kind:find('declaration') and 'declaration' or 'definition'
        end
      end)
      if not declaration or first == region[1] or first + 1 == region[1] or region[1] == region[2] then
        declaration, region = node, { first, last }
      end
      if last > first then break end
    elseif not role and (kind:find('call') or kind:find('invocation')) then
      local callee = node:field('name')[1] or node:field('function')[1] or node:named_child(0)
      if callee and vim.treesitter.is_in_node_range(member(callee), row - 1, col) then role = 'caller' end
    elseif not declaration and last > first then
      region = { first, last }
    end
    node = node:parent()
  end
  if declaration then
    local prev = declaration:prev_named_sibling()
    while prev and (prev:type():find('comment') or prev:type():find('documentation')) do
      local first, last = bounds(prev)
      if last < region[1] - 1 then break end
      contract, region[1], prev = true, first, prev:prev_named_sibling()
    end
  end

  if region or role or skip then
    return { range = region, relation = role, contract = contract, skip = skip, declaration = declaration }
  end
end

local call = '%f[%w_\128-\255]([%a_\128-\255][%w_\128-\255]*)%s*()%('

-- In a parserless file, a brace-delimited function still gives us a
-- direction for calls. Keep ambiguous plain-text links as lexical matches.
local function infer(project, lines, row, symbol)
  local line = lines[row]
  if not symbol or not line or not line:find('(', 1, true) then return end
  for name, open in line:gmatch(call) do
    if name == symbol then
      local body = line:match('^%b()%s*()', open)
      if not body then return end
      local first = row
      if body > #line and lines[row + 1] and lines[row + 1]:match('^%s*{') then
        first, body = row + 1, lines[row + 1]:find('{', 1, true)
      end
      if lines[first]:sub(body, body) == '{' then
        local depth = 0
        for i = first, #lines do
          local text = i == first and lines[i]:sub(body) or lines[i]
          for brace in text:gmatch('[{}]') do
            depth = depth + (brace == '{' and 1 or -1)
            if depth == 0 then return { range = { row, i }, relation = 'definition' } end
          end
          project:checkpoint()
        end
      elseif line:sub(1, open):find('{', 1, true) or line:find('return%s+') then
        return { relation = 'caller' }
      end
    end
  end
end

-- Parse a verified source once per ranking pass, even when many symbols
-- match the same document.
function M.reader(project, path)
  local doc, src = project:document(path)
  if not doc then return end
  local ok, tree = pcall(parse, project, doc, src)
  doc.lines = doc.lines or vim.split(doc.text, '\n', { plain = true })
  if not ok or not tree then
    return function(row, symbol) return infer(project, doc.lines, row, symbol) end, doc, src
  end
  return function(row, symbol, col)
    local line = doc.lines[row]
    if not line then return end
    if col or not symbol then
      local valid, info = pcall(scope_node, tree, row, col or (line:find('%S') or 1) - 1)
      if valid then return info end
      return
    end
    -- Postings are unique by row, not syntax role. A comment or literal
    -- can precede the real token, and one row can both define and call it.
    local first, others, seen = nil, nil, {}
    for index, word in line:gmatch('()([%w_\128-\255]+)') do
      if word == symbol then
        local valid, info = pcall(scope_node, tree, row, index - 1)
        if valid and not (info and info.skip) then
          info = info or { relation = 'reference' }
          local key = (info.relation or 'reference') .. (info.declaration and info.declaration:id() or '')
          if not seen[key] then
            seen[key] = true
            if not first then
              first = info
            else
              others = others or {}
              others[#others + 1] = info
            end
          end
        end
        project:checkpoint()
      end
    end
    return first or { skip = true }, others
  end, doc, src
end

function M.at(project, path, row, symbol, col)
  local inspect = M.reader(project, path)
  if inspect then return inspect(row, symbol, col) end
end

-- A full LSP range is stronger than a token location. When only a token
-- is known, use its enclosing syntax, then a paragraph around the exact hit.
function M.extract(project, hit, doc, src)
  if not doc then doc, src = project:document(hit.path) end
  if not doc then return end
  doc.lines = doc.lines or vim.split(doc.text, '\n', { plain = true })
  local lines, row = doc.lines, hit.row
  if not lines[row] then return end
  local first, last = hit.first, hit.last
  if hit.syntax and hit.syntax.range then
    local a, b = unpack(hit.syntax.range)
    if not first or not last or b - a >= last - first then first, last = a, b end
  end
  local paragraph = not first or not last or first > row or last < row or first < 1 or last > #lines
  if paragraph then
    doc.paragraphs = doc.paragraphs or {}
    local previous = doc.paragraphs[row]
    if previous then return vim.deepcopy(previous) end
    first, last = row, row
    while first > 1 and lines[first - 1]:find('%S') do
      first = first - 1
      if first % 256 == 0 then project:checkpoint() end
    end
    while last < #lines and lines[last + 1]:find('%S') do
      last = last + 1
      if last % 256 == 0 then project:checkpoint() end
    end
  end
  -- A query can hit every line in one declaration. Hash and join it once.
  doc.excerpts = doc.excerpts or {}
  local key = first .. ':' .. last
  local part = doc.excerpts[key]
  if not part then
    part = project:describe({
      path = hit.path, line = first, text = table.concat(lines, '\n', first, last),
    }, 'read', src)
    doc.excerpts[key] = part
  end
  if paragraph then
    for i = first, last do doc.paragraphs[i] = part end
  end
  return vim.deepcopy(part)
end

-- Follow references from a definition, never every word in its text.
-- Only named identifiers can be dependencies. A binding within the
-- declaration (including parameters) shadows external names.
local function references(project, doc, declaration)
  local names, bound, stack = {}, {}, { declaration }
  while #stack > 0 do
    local node = table.remove(stack)
    local kind = node:type()
    if kind:find('identifier') or kind == 'name' then
      names[vim.treesitter.get_node_text(node, doc.text)] = true
    elseif not (kind:find('comment') or kind:find('string')) then
      if kind:find('declaration') or kind:find('definition') or kind:find('parameter')
        or kind:find('binding') or kind:find('assignment') or kind == 'variable_list' then
        bindings(node, function(name, qualified)
          bound[vim.treesitter.get_node_text(name, doc.text)] = true
          if qualified ~= name then
            local receiver = qualified:field('table')[1] or qualified:field('object')[1]
            if receiver then bound[vim.treesitter.get_node_text(receiver, doc.text)] = true end
            if qualified:field('method')[1] then bound.self = true end
          end
        end)
      end
      for i = 0, node:named_child_count() - 1 do stack[#stack + 1] = node:named_child(i) end
    end
    project:checkpoint()
  end
  for word in pairs(bound) do names[word] = nil end
  return names
end

function M.dependencies(project, doc, hit)
  local node = hit.syntax and hit.syntax.declaration
  if node then
    doc.dependencies = doc.dependencies or {}
    local key = node:id()
    if not doc.dependencies[key] then doc.dependencies[key] = references(project, doc, node) end
    return doc.dependencies[key]
  end
  if doc.tree then return {} end
  if hit.syntax and hit.syntax.relation == 'definition' then
    local names = {}
    for i = hit.syntax.range[1], hit.syntax.range[2] do
      for name in doc.lines[i]:gmatch(call) do names[name] = true end
      project:checkpoint()
    end
    return names
  end
  -- Parserless sources use co-occurrence on the matched line as a lead.
  -- Context can include an entire paragraph without making every adjacent
  -- sentence another search root.
  local names = {}
  for word in doc.lines[hit.row]:gmatch('[%w_\128-\255]+') do
    if not word:match('^%d+$') then names[word] = true end
  end
  return names
end

return M
