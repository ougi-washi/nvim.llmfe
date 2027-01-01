local M = {}
local width = vim.fn.strdisplaywidth

function M.decision(choice)
  if choice == 'accepted' then return '✓', 'Added' end
  if choice == 'rejected' then return '✗', 'Removed' end
  return '●', 'DiagnosticInfo'
end

function M.trailing(text, cells)
  if cells < 1 then return '' end
  if width(text) <= cells then return text end
  local n = vim.fn.strchars(text, true)
  local lo, hi = math.max(0, n - cells), n
  local room = cells - width('…')
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    local suffix = vim.fn.strcharpart(text, mid, n - mid, true)
    if width(suffix) <= room then hi = mid else lo = mid + 1 end
  end
  return room >= 0 and '…' .. vim.fn.strcharpart(text, lo, n - lo, true) or ''
end

-- Token offsets are byte positions, just like extmark columns.
local function tokens(s)
  local words, offsets, pos = {}, { 0 }, 1
  while pos <= #s do
    local finish = s:match('^[%w_\128-\255]+()', pos) or s:match('^%s+()', pos) or pos + 1
    words[#words + 1] = s:sub(pos, finish - 1)
    offsets[#offsets + 1] = finish - 1
    pos = finish
  end
  return table.concat(words, '\n') .. '\n', offsets
end

local function changes(before, after)
  local old, new = {}, {}
  if not before or not after or before == after or before == '' or after == '' or #before + #after > 4096 then
    return old, new
  end
  local a, x = tokens(before)
  local b, y = tokens(after)
  for _, diff in ipairs(vim.text.diff(a, b, { result_type = 'indices' })) do
    local i, n, j, m = unpack(diff)
    if n > 0 then old[#old + 1] = { x[i], x[i + n] } end
    if m > 0 then new[#new + 1] = { y[j], y[j + m] } end
  end
  return old, new
end

local function segments(line, ranges, hl, prefix, suffix)
  local result, pos = {}, 0
  local function push(text, style)
    if text ~= '' then result[#result + 1] = { text, style } end
  end
  push(prefix, 'Normal')
  for _, range in ipairs(ranges) do
    push(line:sub(pos + 1, range[1]), hl)
    push(line:sub(range[1] + 1, range[2]), { hl, 'LlmfeWord' })
    pos = range[2]
  end
  push(line:sub(pos + 1), hl)
  push(suffix, 'Normal')
  return result
end

local function expand(text, offset)
  local start, parts = 1, {}
  while true do
    local tab = text:find('\t', start, true)
    if not tab then break end
    local part = text:sub(start, tab - 1)
    offset = offset + width(part)
    local spaces = width('\t', offset)
    parts[#parts + 1] = part .. (' '):rep(spaces)
    offset, start = offset + spaces, tab + 1
  end
  if start == 1 then return text end
  parts[#parts + 1] = text:sub(start)
  return table.concat(parts)
end

-- Virtual lines ignore 'wrap'. Split on display cells, keeping graphemes
-- intact and expanding tabs relative to the code, not the sign column.
local function wrap(rows, chunks, columns, gutter, sign, hl)
  -- A minified file can be one very long line. Its wrapped ASCII rows
  -- have constant width, so keep a single sliceable run until drawing.
  if #chunks == 1 and #chunks[1][1] > columns and not chunks[1][1]:find('[^ -~]') then
    local s, style = chunks[1][1], chunks[1][2]
    rows[#rows + 1] = {
      count = math.ceil(#s / columns),
      render = function(offset)
        local mark = offset == 0 and sign or '↳'
        local start = offset * columns
        return { { mark .. (' '):rep(gutter - width(mark)), hl }, { s:sub(start + 1, start + columns), style } }
      end,
    }
    return
  end
  local row, col, logical = nil, 0, 0
  local function start(marker)
    row = { { marker .. (' '):rep(gutter - width(marker)), hl } }
    rows[#rows + 1] = row
  end
  start(sign)
  for _, chunk in ipairs(chunks) do
    local text, style = expand(chunk[1], logical), chunk[2]
    local cells = width(text)
    logical = logical + cells
    if col + cells <= columns then
      row[#row + 1] = { text, style }
      col = col + cells
    elseif not text:find('[^ -~]') then
      local pos = 1
      while pos <= #text do
        if col >= columns then
          start('↳')
          col = 0
        end
        local slice = text:sub(pos, pos + columns - col - 1)
        row[#row + 1] = { slice, style }
        col, pos = col + #slice, pos + #slice
      end
    else
      local chars = {}
      for _, ch in ipairs(vim.fn.split(text, [[\zs]])) do
        local span = width(ch)
        if col > 0 and col + span > columns then
          if #chars > 0 then row[#row + 1] = { table.concat(chars), style } end
          start('↳')
          chars, col = {}, 0
        end
        chars[#chars + 1], col = ch, col + span
      end
      if #chars > 0 then row[#row + 1] = { table.concat(chars), style } end
    end
  end
end

-- Index logical screen rows without expanding long runs off-screen.
function M.index(rows)
  local total, ends = 0, {}
  for i, row in ipairs(rows) do
    total = total + (row.count or 1)
    if total ~= i then ends[i] = total end
  end
  if total == #rows then return total, function(i) return rows[i] end end
  return total, function(i)
    local left, right = 1, #rows
    while left < right do
      local mid = math.floor((left + right) / 2)
      if (ends[mid] or mid) >= i then right = mid else left = mid + 1 end
    end
    local row = rows[left]
    if not row.render then return row end
    return row.render(i - (ends[left - 1] or left - 1) - 1)
  end
end

function M.layout(o, first, last, columns, gutter, overflow)
  local rows, added = {}, {}
  if o.approval then
    local source = o.approval
    wrap(rows, { { 'scope  ' .. source.label, 'DiagnosticWarn' } }, columns, gutter, '?', 'DiagnosticWarn')
    for _, line in ipairs(o.old) do
      if width(line) > columns then overflow = true break end
    end
    for i, line in ipairs(source.lines) do
      if #o.old > 0 and not overflow then
        rows[#rows + 1] = { row = first + i - 1 }
      else
        local number = tostring(source.first + i - 1) .. '  '
        wrap(rows, { { number, 'LineNr' }, { line, 'LlmfeScope' } }, columns, gutter, '▏', 'DiagnosticWarn')
      end
    end
    return rows, overflow
  end
  local prefix, suffix, replacement = '', '', o.new
  if not o.linewise then
    prefix = vim.fn.getline(first + 1):sub(1, o.col)
    suffix = vim.fn.getline(last + 1):sub(o.end_col + 1)
    if #replacement == 0 then replacement = { '' } end
  end
  -- If a source row itself is wider than the viewport, the native row
  -- cannot be paged in full. Show both sides as wrapped rows at its anchor.
  for row = first, last do
    if overflow or width(vim.fn.getline(row + 1)) > columns then
      overflow = true
      break
    end
  end
  for i = 1, math.max(#o.old, #replacement) do
    local old, new = o.old[i], replacement[i]
    local left, right = changes(old, new)
    local head = i == 1 and prefix or ''
    if old then
      if overflow or o.applied then
        local parts = segments(old, left, 'DiffDelete', head, i == #o.old and suffix or '')
        wrap(rows, parts, columns, gutter, '−', 'Removed')
      else
        rows[#rows + 1] = { row = first + i - 1, col = #head, len = #old, words = left }
      end
    end
    if new then
      if o.applied and not overflow then
        added[#added + 1] = { row = first + i - 1, col = #head, len = #new, words = right }
      else
        local parts = segments(new, right, 'DiffAdd', head, i == #replacement and suffix or '')
        wrap(added, parts, columns, gutter, '+', 'Added')
      end
    end
  end
  return vim.list_extend(rows, added), overflow
end

local function fit(s, cells)
  if cells <= 0 then return '' end
  if width(s) <= cells then return s end
  local lo, hi = 0, cells
  while lo < hi do
    local mid = math.ceil((lo + hi) / 2)
    if width(vim.fn.strcharpart(s, 0, mid, true)) + width('…') <= cells then lo = mid
    else hi = mid - 1 end
  end
  return vim.fn.strcharpart(s, 0, lo, true) .. '…'
end
M.fit = fit

-- A noninteractive box made of virtual lines shares the diff's scroll
-- position, including BOF, folded code and two windows on the same buffer.
function M.explanation(info, columns, height, gutter)
  if not info or height < 8 or columns < 12 then return {} end
  local indent = columns >= 30 and math.min(gutter, math.floor(columns / 5)) or 0
  local prefix = (' '):rep(indent)
  local note = vim.fn.strtrans(info.note)
  local proof = vim.fn.strtrans(info.proof)
  local result = info.verified and '✓ verified' or info.pending and '…' or '?'
  local cells = math.min(columns - indent - 4, math.max(28, width(note), width(proof) + width(result) + 6))
  if cells < 16 and info.verified then result = '✓' end
  note = fit(note, cells)
  local evidence = proof == '?' and '' or '↳ ' .. M.trailing(proof, cells - width(result) - 3)
  local line = ('─'):rep(cells + 2)
  local function pad(text) return (' '):rep(math.max(0, cells - width(text))) end
  local rows = {
    { { prefix .. '│ ', 'FloatBorder' }, { note, 'Normal' }, { pad(note) .. ' │', 'FloatBorder' } },
    { { prefix .. '│ ', 'FloatBorder' }, { evidence, 'Comment' }, { pad(evidence .. result), 'Normal' },
      { result, info.verified and 'DiagnosticOk' or 'DiagnosticWarn' }, { ' │', 'FloatBorder' } },
  }
  if proof == '?' then
    note = fit(note, cells - width(result) - 1)
    rows = { { { prefix .. '│ ', 'FloatBorder' }, { note .. pad(note .. result), 'Normal' },
      { result, info.pending and 'Comment' or 'DiagnosticWarn' }, { ' │', 'FloatBorder' } } }
  end
  if height >= 11 then
    table.insert(rows, 1, { { prefix .. '╭' .. line .. '╮', 'FloatBorder' } })
    rows[#rows + 1] = { { prefix .. '╰' .. line .. '╯', 'FloatBorder' } }
  end
  return rows
end

local function circled(n) return n <= 20 and vim.fn.nr2char(0x245f + n) or tostring(n) end

function M.hint(o, page, pages, gutter, columns)
  local fields, used = {}, 0
  local navigation
  local function add(text, hl, position)
    local cells = width(text)
    if used + #fields + cells > columns then return false end
    table.insert(fields, position or #fields + 1, { text, hl })
    used = used + cells
    return true
  end
  if o.stale then
    add('! stale', 'DiagnosticWarn')
    if o.decision ~= 'accepted' then add(o.key .. ' ↻', 'DiagnosticInfo') end
    navigation = #fields + 1
  else
    -- Reserve the decision keys first, even in an eight-cell split.
    if not o.explanation and o.decision == 'accepted' and columns >= width('↵ keep  ⌫ undo') then
      add(o.applied and '↵ keep' or o.readonly and '↵ 🔒' or '↵ ✓', 'Added')
      add(o.readonly and '⌫ 🔒' or '⌫ undo', o.readonly and 'DiagnosticWarn' or 'Removed')
    elseif o.approval and columns >= width('Enter allow  ⌫ stop') then
      add('Enter allow', 'Added')
      add('⌫ stop', 'Removed')
    else
      add(o.readonly and '↵ 🔒' or '↵ ✓', o.readonly and 'DiagnosticWarn' or 'Added')
      add('⌫ ✗', 'Removed')
    end
    local choices = #fields
    if o.decision then
      local sign, hl = M.decision(o.decision)
      add(sign, hl, 1)
    end
    if o.extra then add('+', 'Special', 1) end
    if o.conflict then add('!', 'DiagnosticWarn', 1) end
    if o.issue then add(o.issue, 'DiagnosticWarn', 1) end
    add(o.index .. '/' .. o.total, 'Title', 1)
    navigation = #fields - choices + 1
    local before_page = #fields + 1
    if pages > 1 then
      local count = page .. '/' .. pages
      if not add('Pg↑↓ ' .. count, 'DiagnosticWarn') then add('p' .. count, 'DiagnosticWarn') end
    end
    if o.variants > 1 then
      add('Tab ' .. circled(o.variant) .. '/' .. circled(o.variants), 'Special', before_page)
    end
    if not o.approval and not o.running then add(o.key .. ' ↻', 'DiagnosticInfo', before_page) end
  end
  -- Put navigation next to the counter without crowding out decisions.
  if o.actions.move and o.total > 1 and add('↑↓', 'Special', navigation) then
    navigation = navigation + 1
  end
  if o.actions.history then
    local label = o.actions.changes and '← list  → output' or '→ output'
    if not add(label, 'Special', navigation) then add(o.actions.changes and '←→' or '→', 'Special', navigation) end
  end
  add('Esc ⏸', 'Comment')
  local space = o.actions.history and '  ' or '   '
  local gap = (used + #space * (#fields - 1) + gutter <= columns) and space or ' '
  local indent = math.min(gutter, columns - used - #gap * (#fields - 1))
  for i, f in ipairs(fields) do
    f[1] = (i == 1 and (' '):rep(indent) or gap) .. f[1]
  end
  return fields
end

return M
