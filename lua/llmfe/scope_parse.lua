local function token(input)
  local quote = input:sub(1, 1)
  if quote == '"' or quote == "'" then
    return input:match('^' .. quote .. '([^' .. quote .. ']+)' .. quote .. '%s*(.*)$')
  end
  return input:match('^(%S+)%s*(.*)$')
end

local function quote(name)
  if not name:find('%s') then return name end
  local delimiter = name:find('"') and "'" or '"'
  return delimiter .. name .. delimiter
end

local function literal(path)
  if path:find('[*?{}%[%]\\%c]') or path:match('^%a:') or path:match('^~') then return false end
  local parts = '/' .. path .. '/'
  return not (parts:find('//', 1, true) or parts:find('/./', 1, true) or parts:find('/../', 1, true))
end

local function creation(input)
  local explicit = input:match('^%+%s+')
  local lead = explicit
    or input:match('^[Cc]reate%s+[Aa]%s+new%s+file%s+')
    or input:match('^[Cc]reate%s+file%s+')
    or input:match('^[Cc]reate%s+')
  if not lead then return end
  local path, rest = token(input:sub(#lead + 1))
  if not path then return nil, 'path' end
  if not explicit then path = path:gsub('[,;]$', '') end
  if not explicit and not path:find('/') and not path:match('%.[%w_%-]+$') then return end
  path = path:gsub('^%./', '')
  if not literal(path) then return nil, 'path' end
  return { path = path, rest = rest, inferred = not explicit }
end

local extensions = {
  cpp = '{cc,cpp,cxx}',
  ['c++'] = '{cc,cpp,cxx}',
  ['c#'] = 'cs',
  python = 'py',
  rust = 'rs',
  javascript = '{js,jsx}',
  typescript = '{ts,tsx}',
  kotlin = 'kt',
  ruby = 'rb',
  markdown = 'md',
  shell = 'sh',
  yaml = '{yaml,yml}',
}
for ext in
  ('c h lua go zig swift java php js ts tsx jsx py rs md css html json sql sh rb hpp cc cs yml'):gmatch('%w+')
do
  extensions[ext] = ext
end

local function clean(s) return vim.trim(s:gsub('[,;.%s]+$', '')) end

local function globs(input, negative)
  local list = {}
  local words = clean(input):gsub('%s+[Ff]iles?$', ''):gsub(',%s+', ' and ')
  local separator = true
  for word in words:gmatch('%S+') do
    local lower = word:lower()
    if lower == 'and' or lower == 'or' then
      separator = true
    elseif lower ~= 'all' and lower ~= 'only' then
      if not separator then return nil end
      separator = false
      local ext = extensions[lower] or lower:match('^%.([%w_]+)$')
      if ext then
        table.insert(list, '**/*.' .. ext)
      elseif word:find('[*.?]') then
        table.insert(list, word:find('/') and word or '**/' .. word)
      elseif negative and word:match('^[%w_/%-]+$') then
        local name = word:gsub('/$', '')
        table.insert(list, (name:find('/') and '' or '**/') .. name .. '/**')
      else
        return nil
      end
    end
  end
  if #list > 0 and not separator then return list end
end

local function filters(spec)
  local parts = {}
  if spec.kind == 'new' then table.insert(parts, '+ ' .. quote(spec.path)) end
  for _, pattern in ipairs(spec.include) do
    table.insert(parts, '@' .. quote(pattern))
  end
  for _, pattern in ipairs(spec.exclude) do
    table.insert(parts, '!' .. quote(pattern))
  end
  for _, name in ipairs(spec.references) do
    table.insert(parts, '#' .. quote(name))
  end
  return table.concat(parts, ' ')
end

local function exclusions(input)
  local lower = input:lower()
  for _, marker in ipairs({
    'do not touch',
    "don't touch",
    'not touch',
    'without touching',
    'do not edit',
    "don't edit",
    'excluding',
    'except',
    'skip',
    'exclude',
    'but not',
    'ignore',
  }) do
    local first, last = lower:find('%f[%a]' .. marker .. '%s+')
    if first and first > 1 then
      local before = clean(input:sub(1, first - 1)):gsub('%s+but$', ''):gsub('%s+and$', '')
      local rest = clean(input:sub(last + 1))
      local exclude = globs(rest, true)
      if exclude then return before, exclude, rest:find('[./*?]') or marker:find(' ') end
    end
  end
  return input
end

-- Promote only recognizable file-type clauses. Prose such as "write in C"
-- remains a selection edit, and inferred project scopes always need review.
local function natural(spec, input)
  local body, deny, path_hint = exclusions(input)
  if spec.kind == 'new' then
    if deny then vim.list_extend(spec.exclude, deny) end
    if spec.inferred then spec.confirm = filters(spec) end
    return body
  end
  local lower = body:lower()
  if #spec.include == 0 then
    local first = lower:find('%f[%a]in this file[.%s]*$') or lower:find('%f[%a]in the current file[.%s]*$')
    if first then
      spec.kind = 'file'
      body = clean(body:sub(1, first - 1))
    else
      for pos, marker, after in lower:gmatch('()%f[%a](%a+)%s+()') do
        local hint = lower:sub(after)
        if
          marker == 'only'
          or (
            vim.tbl_contains({ 'in', 'across', 'for', 'all' }, marker)
            and (hint:match('%sfiles?[.%s]*$') or hint:find('*', 1, true) or hint:match('^%.[%w_]+$'))
          )
        then
          local include = globs(body:sub(after), false)
          if include then
            spec.include = include
            body = clean(body:sub(1, pos - 1))
            break
          end
        end
      end
    end
  elseif not deny then
    return input
  end
  if #spec.include > 0 then
    if deny then vim.list_extend(spec.exclude, deny) end
    spec.confirm = filters(spec)
  elseif deny then
    -- Avoid treating "skip allocations in the loop" as path syntax.
    if not input:find('[,;]') and not path_hint then return input end
    vim.list_extend(spec.exclude, deny)
  end
  return body ~= '' and body or input
end

-- A pasted heading, annotation or diff line can start with a scope sigil.
-- Quotes or "--" disambiguate a bare path on a line of its own.
local function literal_header(line)
  local marker, value = line:match('^([@#!+])(.*)$')
  if not marker then return false end
  if marker == '+' then value = value:match('^%s+(.+)$') or '' end
  if value:match('^["\']') then return false end
  local name, rest = token(value)
  if not name or name:match('^[#!+]') or name:find('[()<>]') then return true end
  if marker == '!' or name:find('[./*?%[%]{}]') then return false end
  if rest == '--' or rest:match('^%-%-%s') then return false end
  return marker == '+' or rest == '' or rest:match('^[<"\']') ~= nil
end

return function(input, revision)
  local spec = { include = {}, exclude = {}, references = {}, kind = 'selection' }
  local original = input
  local first, body = input:match('^([^\n]*)\n(.*)$')
  input = vim.trim(first or input)
  if body and literal_header(input) then
    spec.instruction = original
    return spec
  end
  local header = input
  while true do
    local new, err
    if not revision then
      new, err = creation(input)
    end
    if err then return nil, err end
    if new then
      if spec.kind == 'new' or #spec.include > 0 then return nil, 'scope' end
      spec.kind, spec.path, spec.inferred = 'new', new.path, new.inferred
      input = new.rest
    elseif input:match('^#') then
      local name, rest = token(input:sub(2))
      if not name then return nil, 'path' end
      name = name:gsub('^%./', '')
      if not literal(name) then return nil, 'path' end
      if not vim.tbl_contains(spec.references, name) then table.insert(spec.references, name) end
      input = rest
    elseif revision and (input:match('^[@!]') or input:match('^%+%s+')) then
      return nil, 'scope'
    elseif input:match('^[@!]') then
      local glob, rest = token(input:sub(2))
      if not glob then return nil, 'scope' end
      local include = input:sub(1, 1) == '@'
      if include and spec.kind == 'new' then return nil, 'scope' end
      local list = include and spec.include or spec.exclude
      glob = glob:gsub('^%./', '')
      list[#list + 1] = glob:sub(-1) == '/' and glob .. '**' or glob
      input = rest
    else
      break
    end
  end
  if spec.path and vim.tbl_contains(spec.references, spec.path) then return nil, 'scope' end
  if #spec.include + #spec.exclude + #spec.references > 0 or spec.path then
    input = body and input == '--' and '' or input:gsub('^%-%-%s+', '')
  end
  if spec.inferred then input = vim.trim('create the file ' .. input) end
  if input == '' and not (body and body:find('%S')) then return nil, 'empty' end
  spec.instruction = revision and input or natural(spec, input)
  if body then
    if spec.instruction == header then
      spec.instruction = original
    elseif spec.instruction == '' then
      spec.instruction = body
    else
      spec.instruction = spec.instruction .. '\n' .. body
    end
  end
  return spec
end
