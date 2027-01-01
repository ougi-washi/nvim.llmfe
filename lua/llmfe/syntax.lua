-- Parse immutable, authorized text. Never load a project file or change a
-- user's buffer merely to expand a node in a different file.
local M = {}

local function parse(project, doc, src)
  local ft = src.buf and vim.bo[src.buf].filetype or ''
  if doc.filetype == ft then return doc.tree end
  doc.filetype, doc.tree = ft, nil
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

-- Use common structural roles and named fields rather than requiring
-- grammar-specific queries. Preserve the enclosing declaration and adjacent
-- documentation, even when the symbol itself spans just one token.
local function scope_node(tree, row, col)
  local root = tree:root()
  local leaf = root:descendant_for_range(row - 1, col, row - 1, col + 1)
  local skip = leaf and (not leaf:named() or leaf:type():find('primitive') ~= nil
    or leaf:type():find('string') ~= nil or leaf:type():find('number') ~= nil)
  local node = root:named_descendant_for_range(row - 1, col, row - 1, col + 1)
  local region, role, declaration, contract
  while node and node:parent() do
    local first, last = bounds(node)
    local kind = node:type():lower()
    local definition = kind:find('definition') or kind:find('declaration')
      or kind:find('assignment') or kind:find('binding') or kind:find('alias')
    if definition then
      local name = node:field('name')[1] or node:field('declarator')[1] or node:field('left')[1]
      if name and vim.treesitter.is_in_node_range(name, row - 1, col) then
        role = kind:find('declaration') and 'declaration' or 'definition'
      end
      if not declaration or first == region[1] or first + 1 == region[1] or region[1] == region[2] then
        declaration, region = node, { first, last }
      end
      if last > first then break end
    elseif not role and (kind:find('call') or kind:find('invocation')) then
      local callee = node:field('name')[1] or node:field('function')[1] or node:named_child(0)
      if callee and vim.treesitter.is_in_node_range(callee, row - 1, col) then role = 'caller' end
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
  if region or role or skip then return { range = region, relation = role, contract = contract, skip = skip } end
end

local function no_syntax() end

-- Parse a verified source once per ranking pass, even when many symbols
-- match the same document.
function M.reader(project, path)
  local doc, src = project:document(path)
  if not doc then return end
  local ok, tree = pcall(parse, project, doc, src)
  if not ok or not tree then return no_syntax end
  doc.lines = doc.lines or vim.split(doc.text, '\n', { plain = true })
  return function(row, symbol, col)
    local line = doc.lines[row]
    if not line then return end
    if not col then
      local match = symbol and line:find(symbol, 1, true) or line:find('%S')
      col = (match or 1) - 1
    end
    local valid, result = pcall(scope_node, tree, row, col)
    if valid then return result end
  end
end

function M.at(project, path, row, symbol, col)
  local inspect = M.reader(project, path)
  if inspect then return inspect(row, symbol, col) end
end

-- A full LSP range is stronger than a token location. When only a token
-- is known, use its enclosing syntax, then a paragraph around the exact hit.
function M.extract(project, hit)
  local doc, src = project:document(hit.path)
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

return M
