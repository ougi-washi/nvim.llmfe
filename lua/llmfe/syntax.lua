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

function M.at(project, path, row, symbol, col)
  local doc, src = project:document(path)
  if not doc then return end
  local ok, tree = pcall(parse, project, doc, src)
  if not ok or not tree then return end
  doc.lines = doc.lines or vim.split(doc.text, '\n', { plain = true })
  local line = doc.lines[row]
  if not line then return end
  if not col then
    local match = symbol and line:find(symbol, 1, true) or line:find('%S')
    col = (match or 1) - 1
  end
  local valid, result = pcall(scope_node, tree, row, col)
  if valid then return result end
end

-- A full LSP range is stronger than a token location. When only a token
-- is known, use its enclosing syntax, then a paragraph around the exact hit.
function M.extract(project, hit, allowance, budget)
  local first, last = hit.first, hit.last
  if hit.syntax and hit.syntax.range then
    local a, b = unpack(hit.syntax.range)
    if not first or not last or b - a >= last - first then first, last = a, b end
  end
  local row = hit.row
  if first and last and first <= row and last >= row then
    local part = project:read(hit.path, first, last - first + 1, budget)
    if part and part.last >= last and not part.next_offset then return part end
  end
  local radius = math.max(1, math.min(96, math.floor(allowance / 128)))
  local start = math.max(1, row - radius)
  local part = project:read(hit.path, start, row + radius - start + 1, allowance)
  if not part or part.last < row then return project:read(hit.path, row, radius + 1, allowance) end
  if start == row or part.next_offset then return part end
  local lines = vim.split(part.text, '\n', { plain = true })
  local left, right = row - start + 1, row - start + 1
  while left > 1 and lines[left - 1]:find('%S') do left = left - 1 end
  while right < #lines and lines[right + 1]:find('%S') do right = right + 1 end
  if left > 1 or right < #lines then
    part.line, part.text = start + left - 1, table.concat(lines, '\n', left, right)
    if right < #lines then part.next_line = start + right end
    project:describe(part)
  end
  return part
end

return M
