local M = {}

local is_text = require('llmfe.scope').is_text
local function valid_string(s) return type(s) == 'string' and not s:find('\r', 1, true) and is_text(s) end

local function decode(proposal, project)
  if type(proposal) == 'string' then
    local ok, data = pcall(vim.json.decode, proposal)
    if not ok then return nil, 'json' end
    proposal = data
  end
  if type(proposal) ~= 'table' or not vim.islist(proposal.edits) or vim.tbl_count(proposal) ~= 1 then
    return nil, 'schema'
  end
  for _, e in ipairs(proposal.edits) do
    if project then project:checkpoint() end
    if
      type(e) ~= 'table'
      or vim.tbl_count(e) ~= 3
      or type(e.target) ~= 'string'
      or not valid_string(e.before)
      or not valid_string(e.after)
    then
      return nil, 'schema'
    end
  end
  return proposal
end

local function lines(s) return vim.split(s, '\n', { plain = true }) end

local function hunk(target, offset, old, new)
  return { target = target, offset = offset, old = old, variants = { new }, variant = 1 }
end

-- Preserve the unselected prefix and suffix. A pure deletion at either
-- edge consumes exactly one *selected* newline; an insertion creates one.
local function character_edges(change, source)
  local offset, old, new = change.offset, change.old, change.variants[1]
  if offset > 0 and offset + #old < #source then return end
  change.byte = 0
  if #old == 0 then
    old[1] = ''
    if offset == 0 then
      new[#new + 1] = ''
    else
      change.offset, change.byte = offset - 1, #source[offset]
      table.insert(new, 1, '')
    end
  elseif #new == 0 then
    new[1] = ''
    if offset == 0 then
      old[#old + 1] = ''
    else
      change.offset, change.byte = offset - 1, #source[offset]
      table.insert(old, 1, '')
    end
  end
end

-- Diff the resulting region once. All source matches refer to the same snapshot.
local function split(target, result, hunks)
  local old, new = lines(target.text), lines(result)
  if target.linewise and result == '' then new = {} end
  -- Leaving only the two unselected edges is one character replacement.
  -- Splitting at a blank line would leave two indistinguishable gaps.
  if target.revision or not target.linewise and result == '' then
    local change = hunk(target, 0, old, new)
    if not target.linewise then change.byte = 0 end
    hunks[#hunks + 1] = change
    return
  end
  local changes = vim.text.diff(target.text .. '\n', #new == 0 and '' or result .. '\n', {
    result_type = 'indices',
    ctxlen = 0,
    algorithm = 'histogram',
  })
  local i = 1
  while i <= #changes do
    local a, n, b, m = unpack(changes[i])
    -- For a zero-size range the index points *between* lines.
    local offset, start = n == 0 and a or a - 1, m == 0 and b or b - 1
    i = i + 1
    -- Character selections own the newline at each outer edge. Two
    -- changes separated by a single empty row can therefore share a
    -- byte boundary. Keep that boundary in one reversible replacement.
    while not target.linewise and changes[i] do
      local x, removed, _, added = unpack(changes[i])
      local next_start = removed == 0 and x or x - 1
      if next_start ~= offset + n + 1 or old[next_start] ~= '' then break end
      n, m = n + 1 + removed, m + 1 + added
      i = i + 1
    end
    local change = hunk(
      target, offset,
      n == 0 and {} or vim.list_slice(old, offset + 1, offset + n),
      m == 0 and {} or vim.list_slice(new, start + 1, start + m)
    )
    if not target.linewise then character_edges(change, old) end
    hunks[#hunks + 1] = change
  end
end

local function replace(text, replacements)
  table.sort(replacements, function(a, b) return a.first < b.first end)
  local parts, cursor = {}, 1
  for _, replacement in ipairs(replacements) do
    if replacement.first < cursor then return nil, 'overlap' end
    parts[#parts + 1] = text:sub(cursor, replacement.first - 1)
    parts[#parts + 1] = replacement.after
    cursor = replacement.last + 1
  end
  parts[#parts + 1] = text:sub(cursor)
  return table.concat(parts)
end

function M.build(targets, proposal, project)
  local decoded, decode_err = decode(proposal, project)
  if not decoded then return nil, decode_err end
  local by_id, replacements = {}, {}
  for _, t in ipairs(targets) do
    by_id[t.id] = t
  end
  for _, edit in ipairs(decoded.edits) do
    if project then project:checkpoint() end
    local t = by_id[edit.target]
    if not t then return nil, 'scope' end
    local first, last = t.text:find(edit.before, 1, true)
    if not first then return nil, 'match' end
    if t.text ~= '' and (edit.before == '' or t.text:find(edit.before, first + 1, true)) then
      return nil, 'ambiguous'
    end
    local group = replacements[t] or {}
    if t.text == '' and #group > 0 then return nil, 'overlap' end
    group[#group + 1] = { first = first, last = last, after = edit.after }
    replacements[t] = group
  end
  local hunks, results = {}, {}
  for _, t in ipairs(targets) do
    if replacements[t] then
      local result, err = replace(t.text, replacements[t])
      if not result then return nil, err end
      if result ~= t.text then
        results[t] = result
        split(t, result, hunks)
        if project then project:checkpoint() end
      end
    end
  end
  return hunks, nil, results
end

return M
