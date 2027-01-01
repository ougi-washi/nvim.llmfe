-- Three-way merge of an incremental filesystem revision. All intervals are
-- zero-based and half open. The common base is the last *agent* revision,
-- which may differ from the buffer after typing, rejection or native undo.
local M = {}

local function differences(events, base, text, side)
  if text == base then return {} end
  local changes = vim.text.diff(base .. '\n', text .. '\n', {
    result_type = 'indices',
    algorithm = 'histogram',
    ctxlen = 0,
  })
  for _, d in ipairs(changes) do
    local start = d[2] == 0 and d[1] or d[1] - 1
    events[#events + 1] = { first = start, last = start + d[2], [side] = d[4] - d[2] }
  end
  return changes
end

local function slice(lines, first, last)
  if first == last then return {} end
  return vim.list_slice(lines, first + 1, last)
end

-- Independent edits to different parts of one line can be merged as well.
-- Back up to a codepoint boundary if two UTF-8 characters share bytes.
local function replacement(base, text)
  local first, common = 0, math.min(#base, #text)
  while first < common and base:byte(first + 1) == text:byte(first + 1) do
    first = first + 1
  end
  local function continuation(byte) return byte and byte >= 128 and byte < 192 end
  while first > 0 and continuation(base:byte(first + 1)) do
    first = first - 1
  end
  local n = 0
  while n < common - first and base:byte(#base - n) == text:byte(#text - n) do
    n = n + 1
  end
  while n > 0 and continuation(base:byte(#base - n + 1)) do
    n = n - 1
  end
  return { first = first, last = #base - n, text = text:sub(first + 1, #text - n) }
end

local function combine(base, ours, theirs)
  local a, b = replacement(base, ours), replacement(base, theirs)
  if b.first < a.first or b.first == a.first and b.last < a.last then
    a, b = b, a
  end
  if a.last > b.first or a.first == b.first and a.last == b.last then return end
  return base:sub(1, a.first) .. a.text .. base:sub(a.last + 1, b.first) .. b.text .. base:sub(b.last + 1)
end

-- Prior hunks participate as intervals so a second edit inside an earlier
-- replacement produces a new version of that change. Unrelated edits keep
-- their own extmarks and decisions. No search for a possibly duplicated line.
function M.plan(base, ours, theirs, prior)
  local events = {}
  differences(events, base, ours, 'local_delta')
  local revisions = differences(events, base, theirs, 'agent_delta')
  for _, h in ipairs(prior) do
    events[#events + 1] = { first = h.first, last = h.last, hunk = h }
  end
  table.sort(events, function(a, b)
    if a.first ~= b.first then return a.first < b.first end
    return a.last < b.last
  end)

  local live = vim.split(ours, '\n', { plain = true })
  local incoming = vim.split(theirs, '\n', { plain = true })
  local original
  local function lines()
    original = original or vim.split(base, '\n', { plain = true })
    return original
  end

  local updates, kept = {}, {}
  local i, local_shift, agent_shift = 1, 0, 0
  while i <= #events do
    local first, last = events[i].first, events[i].last
    local row, start = first + local_shift, first + agent_shift
    local typed, changed, previous = false, false, {}
    repeat
      local event = events[i]
      if event.hunk then
        previous[#previous + 1] = event.hunk
      elseif event.local_delta then
        typed, local_shift = true, local_shift + event.local_delta
      else
        changed, agent_shift = true, agent_shift + event.agent_delta
      end
      last, i = math.max(last, event.last), i + 1
    -- Insertions at a replacement boundary are independent. Two writers
    -- inserting at the same gap need an explicit choice.
    until not events[i]
      or events[i].first >= last
        and not (first == last and events[i].first == first and events[i].last == last)
    local stop, finish = last + local_shift, last + agent_shift
    if changed then
      local old, new = slice(live, row, stop), slice(incoming, start, finish)
      if typed and #old == 1 and #new == 1 and last == first + 1 then
        local merged = combine(lines()[first + 1], old[1], new[1])
        if merged then
          new, typed = { merged }, false
        end
      end
      updates[#updates + 1] = {
        row = row,
        stop = stop,
        first = start,
        last = finish,
        original = first,
        removed = last - first,
        old = old,
        new = new,
        conflict = typed,
        previous = previous,
      }
    else
      for _, h in ipairs(previous) do
        h.first, h.last = h.first + agent_shift, h.last + agent_shift
        kept[#kept + 1] = h
      end
    end
  end
  return updates, kept, revisions
end

-- Focus is specified in the original file, while successive tools use the
-- preceding private revision. Translate both boundaries through every diff.
function M.relocate(focus, revisions)
  local from, to = focus.row, focus.stop
  for _, change in ipairs(revisions) do
    local a, n, b, m = unpack(change)
    local first, start = n == 0 and a or a - 1, m == 0 and b or b - 1
    local last = first + n
    if last <= from then
      focus.row = focus.row + m - n
    elseif first < from then
      focus.row = start
    end
    if last <= to and first < to then
      focus.stop = focus.stop + m - n
    elseif first < to then
      focus.stop = start + m
    end
  end
end

return M
