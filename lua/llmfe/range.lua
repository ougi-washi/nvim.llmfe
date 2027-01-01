local M = {}
local api = vim.api
local default_ns = api.nvim_create_namespace('llmfe.anchor')
local marked = {}

function M.clear(ns)
  ns = ns or default_ns
  for buf in pairs(marked[ns] or {}) do
    if api.nvim_buf_is_loaded(buf) then api.nvim_buf_clear_namespace(buf, ns, 0, -1) end
  end
  marked[ns] = nil
end

function M.track(span, ns, guard_gap)
  ns = ns or span.ns or default_ns
  span.ns = ns
  local empty = span.row == span.end_row and span.col == span.end_col
  span.mark = api.nvim_buf_set_extmark(span.buf, ns, span.row, span.col, {
    end_row = span.end_row,
    end_col = span.end_col,
    -- Inserting text at a deletion point must invalidate the empty span
    -- even if both surrounding lines are identical.
    right_gravity = not (guard_gap and empty),
    end_right_gravity = empty,
  })
  marked[ns] = marked[ns] or {}
  marked[ns][span.buf] = true
  return span
end

function M.position(span)
  if not span or not api.nvim_buf_is_loaded(span.buf) then return nil, 'buffer' end
  local m = api.nvim_buf_get_extmark_by_id(span.buf, span.ns or default_ns, span.mark, { details = true })
  if #m == 0 then return nil, 'stale' end
  local row, col, er, ec = m[1], m[2], m[3].end_row, m[3].end_col
  -- A replacement can move the two endpoints past one another.
  if row > er or (row == er and col > ec) then
    row, col, er, ec = er, ec, row, col
  end
  return { buf = span.buf, ns = span.ns, row = row, col = col, end_row = er, end_col = ec, linewise = span.linewise }
end

function M.read(span)
  if span.linewise then return api.nvim_buf_get_lines(span.buf, span.row, span.end_row, true) end
  return api.nvim_buf_get_text(span.buf, span.row, span.col, span.end_row, span.end_col, {})
end

function M.apply(span, lines)
  -- Close any open undo block, including edits from a preceding Lua call.
  vim.go.undolevels = vim.go.undolevels
  if span.linewise then
    api.nvim_buf_set_lines(span.buf, span.row, span.end_row, true, lines)
  else
    api.nvim_buf_set_text(span.buf, span.row, span.col, span.end_row, span.end_col, lines)
  end
end

local function visual_chars(buf, a, b)
  local region = vim.fn.getregionpos(a, b, {
    type = 'v',
    exclusive = vim.o.selection == 'exclusive',
    eol = true,
  })
  if #region == 0 then return nil, 'selection' end
  local first, last = region[1][1], region[#region][2]
  if first[4] ~= 0 or last[4] ~= 0 then return nil, 'virtual' end
  local er = last[2] - 1
  local ec = math.min(last[3], #api.nvim_buf_get_lines(buf, er, er + 1, true)[1])
  -- getregionpos() clamps a selected line break to the previous byte.
  -- Keep the actual exclusive boundary, including at column one of a new line.
  local upper = (a[2] > b[2] or a[2] == b[2] and a[3] > b[3]) and a or b
  local same = a[2] == b[2] and a[3] == b[3]
  if vim.o.selection == 'exclusive' and not same then
    er, ec = upper[2] - 1, upper[3] - 1
  elseif
    vim.o.selection ~= 'old'
    and upper[2] < api.nvim_buf_line_count(buf)
    and upper[3] > #api.nvim_buf_get_lines(buf, upper[2] - 1, upper[2], true)[1]
  then
    er, ec = upper[2], 0
  end
  return {
    buf = buf,
    row = first[2] - 1,
    col = first[3] - 1,
    end_row = er,
    end_col = ec,
    linewise = false,
  }
end

function M.capture(explicit, ns)
  local buf, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
  if vim.bo[buf].buftype ~= '' then return nil, 'buffer' end
  local cursor = api.nvim_win_get_cursor(win)
  local row, col = cursor[1] - 1, cursor[2]
  local mode = vim.fn.mode()
  local span, err
  if explicit and explicit.visual == 'v' then
    span, err = visual_chars(buf, vim.fn.getpos("'<"), vim.fn.getpos("'>"))
    if not span then return nil, err end
  elseif not explicit and mode == 'v' then
    span, err = visual_chars(buf, vim.fn.getpos('v'), vim.fn.getpos('.'))
    if not span then return nil, err end
  else
    local start, finish = row, row + 1
    if explicit and explicit.visual == '\22' then
      return nil, 'block'
    elseif explicit then
      start, finish = explicit[1] - 1, explicit[2]
    elseif mode == 'V' then
      local other = vim.fn.line('v') - 1
      start, finish = math.min(row, other), math.max(row, other) + 1
    elseif mode == '\22' then
      return nil, 'block'
    end
    span = { buf = buf, row = start, col = 0, end_row = finish, end_col = 0, linewise = true }
  end
  return {
    buf = buf,
    win = win,
    path = api.nvim_buf_get_name(buf),
    row = row,
    col = col,
    text = table.concat(M.read(span), '\n'),
    span = M.track(span, ns),
    selected = explicit ~= nil or mode == 'v' or mode == 'V',
    tick = api.nvim_buf_get_changedtick(buf),
  }
end

return M
