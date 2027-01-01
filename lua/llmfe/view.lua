local api, fn = vim.api, vim.fn
local text = require('llmfe.view_text')
local View = {}
View.__index = View

-- All pending edits share one clock. Each extmark follows its own source.
local active = {}
local timer
local frames = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' }
local frame = 1

local function line_color(group, hl, fallback, dark_bg, light_bg)
  if next(api.nvim_get_hl(0, { name = group, create = false })) then return end
  local dark = vim.o.background == 'dark'
  local base = api.nvim_get_hl(0, { name = 'Normal', link = false }).bg or (dark and 0x14161b or 0xf5f5f5)
  local tint = api.nvim_get_hl(0, { name = hl, link = false }).fg or fallback
  local bg = 0
  for _, unit in ipairs({ 1, 256, 65536 }) do
    local a, b = math.floor(base / unit) % 256, math.floor(tint / unit) % 256
    bg = bg + math.floor((5 * a + b) / 6) * unit
  end
  api.nvim_set_hl(0, group, { default = true, bg = bg, ctermbg = dark and dark_bg or light_bg })
end

local function stop_progress(self)
  active[self] = nil
  if timer and not next(active) then
    fn.timer_stop(timer)
    timer = nil
  end
end

local function draw_progress(self, row)
  local item = active[self]
  local glyph = frames[frame]
  local prefix = item.inline and '  ' .. glyph .. ' ' or '  '
  row = math.max(0, math.min(row, api.nvim_buf_line_count(self.buf) - 1))
  api.nvim_buf_set_extmark(self.buf, self.ns, row, 0, {
    id = 1,
    line_hl_group = 'LlmfeProgress',
    sign_text = glyph,
    sign_hl_group = 'DiagnosticInfo',
    virt_text = { { prefix .. item.message, 'DiagnosticInfo' } },
    virt_text_pos = 'eol',
    hl_mode = 'combine',
    priority = 60,
  })
end

local function animate()
  frame = frame % #frames + 1
  for self in pairs(active) do
    local buf = self.buf
    local row = api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_extmark_by_id(buf, self.ns, 1, {})[1]
    if row then
      draw_progress(self, row)
    else
      stop_progress(self)
    end
  end
end

function View.new()
  return setmetatable({
    ns = api.nvim_create_namespace(''),
    signs = api.nvim_create_namespace(''),
    maps = {},
    options = {},
  }, View)
end

local function other_modes(key)
  return {
    fn.maparg(key, 'x', false, true),
    fn.maparg(key, 's', false, true),
    fn.maparg(key, 'o', false, true),
  }
end

local function bind(self, key, callback)
  local previous = fn.maparg(key, 'n', false, true)
  vim.keymap.set('n', key, callback, { buf = self.buf, nowait = true, silent = true })
  local saved = { callback = callback }
  if previous.buffer == 1 then
    saved.previous = previous
    if previous.mode ~= 'n' then saved.others = other_modes(key) end
  end
  self.maps[key] = saved
end

local function temporarily(self, name, value)
  local scope = { win = self.opts.win, scope = 'local' }
  self.options[name] = { previous = api.nvim_get_option_value(name, scope), value = value }
  api.nvim_set_option_value(name, value, scope)
end

local function clear_signs(self)
  if self.sign_buf and api.nvim_buf_is_loaded(self.sign_buf) then
    api.nvim_buf_clear_namespace(self.sign_buf, self.signs, 0, -1)
  end
  self.sign_buf, self.sign_win = nil, nil
end

-- The pending extmarks follow edits. Only the sign for the newly expanded
-- change needs removing, even in a file with thousands of proposals.
local function pending_signs(self, o, limit)
  if self.sign_buf == o.buf and self.sign_win == o.win then
    api.nvim_buf_del_extmark(o.buf, self.signs, o.index)
    return
  end
  clear_signs(self)
  if not o.pending then return end
  self.sign_buf, self.sign_win = o.buf, o.win
  api.nvim__ns_set(self.signs, { wins = { o.win } })
  for i = o.index + 1, o.total do
    local row = o.pending(i)
    if not row then break end
    row = math.max(0, math.min(row, limit))
    if row < self.first or row > self.last then
      api.nvim_buf_set_extmark(o.buf, self.signs, row, 0, {
        id = i,
        sign_text = '●',
        sign_hl_group = 'DiagnosticInfo',
        priority = 8,
      })
    end
  end
end

-- Neovim remembers window-local settings separately for each buffer.
-- Restore overrides before the review window starts showing another file.
function View:restore_options()
  local win = self.opts and self.opts.win
  if win and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == self.buf then
    local scope = { win = win, scope = 'local' }
    for name, option in pairs(self.options) do
      if api.nvim_get_option_value(name, scope) == option.value then
        api.nvim_set_option_value(name, option.previous, scope)
      end
    end
  end
  self.options = {}
end

function View:clear(keep_signs)
  stop_progress(self)
  if not keep_signs then clear_signs(self) end
  if self.other_buf and api.nvim_buf_is_loaded(self.other_buf) then
    api.nvim_buf_clear_namespace(self.other_buf, self.ns, 0, -1)
  end
  self.other_buf = nil
  local buf, maps = self.buf, self.maps
  self:restore_options()
  self.buf, self.opts, self.maps, self.rows, self.tick = nil, nil, {}, nil, nil
  if not buf or not api.nvim_buf_is_loaded(buf) then return end
  api.nvim_buf_clear_namespace(buf, self.ns, 0, -1)
  if next(maps) then
    api.nvim_buf_call(buf, function()
      for key, map in pairs(maps) do
        -- Another plugin may have taken the key in the meantime.
        if fn.maparg(key, 'n', false, true).callback == map.callback then
          vim.keymap.del('n', key, { buf = buf })
          if map.others and not vim.deep_equal(map.others, other_modes(key)) then
            fn.mapset('n', false, map.previous)
          elseif map.previous then
            fn.mapset(map.previous)
          end
        end
      end
    end)
  end
end

local function mark(self, row, col, opts) api.nvim_buf_set_extmark(self.buf, self.ns, row, col, opts) end

function View:progress(buf, row, message)
  if not api.nvim_buf_is_loaded(buf) then return self:clear() end
  if not active[self] or self.buf ~= buf then
    self:clear()
    self.buf = buf
    api.nvim__ns_set(self.ns, { wins = {} })
    line_color('LlmfeProgress', 'DiagnosticInfo', 0x539bf5, 236, 254)
    active[self] = { inline = vim.wo.signcolumn == 'no' }
  end
  active[self].message = message
  draw_progress(self, row)
  if not timer then timer = fn.timer_start(90, animate, { ['repeat'] = -1 }) end
end

local function point(location)
  if not location then return end
  local buf, row = location.buf, math.max(0, location.row)
  if not buf or not api.nvim_buf_is_loaded(buf) then return nil, row end
  return buf, math.min(row, api.nvim_buf_line_count(buf) - 1)
end

function View:ready(origin, target, count, key, issue)
  self:clear()
  local source, start = point(origin)
  local dest, row = point(target)
  self.buf = source or dest
  if not self.buf then return end
  if source and source ~= dest then self.other_buf = dest end
  api.nvim__ns_set(self.ns, { wins = {} })
  line_color('LlmfeReady', 'DiagnosticOk', 0x55ce77, 22, 194)
  local function label(buf, line, message)
    local chunks = { { '  ' .. message, 'DiagnosticOk' } }
    if issue then chunks[#chunks + 1] = { '   ! ' .. issue, 'DiagnosticWarn' } end
    chunks[#chunks + 1] = { '   ' .. (key or ':LLMFE'), 'DiagnosticOk' }
    api.nvim_buf_set_extmark(buf, self.ns, line, 0, {
      line_hl_group = 'LlmfeReady',
      sign_text = '◆',
      sign_hl_group = 'DiagnosticOk',
      virt_text = chunks,
      virt_text_pos = 'eol',
      hl_mode = 'combine',
      priority = 50,
    })
  end
  if source and target and (source ~= dest or start ~= row) then
    local path = source ~= dest and target.path and fn.strtrans(target.path) .. ':' or ''
    label(source, start, '→ ' .. path .. (row + 1))
  end
  if dest or not target then label(dest or source, row or start, '◆ ' .. count) end
end

function View:status(buf, row, message, hl)
  self:clear()
  if not api.nvim_buf_is_loaded(buf) then return end
  self.buf = buf
  api.nvim__ns_set(self.ns, { wins = {} })
  row = math.max(0, math.min(row, api.nvim_buf_line_count(buf) - 1))
  hl = hl or 'DiagnosticInfo'
  local opts = { virt_text = { { '  ' .. message, hl } }, virt_text_pos = 'eol_right_align' }
  -- Leave a glyph in the gutter when right alignment would clip the status.
  if buf == api.nvim_get_current_buf() and not vim.wo.wrap then
    local info = fn.getwininfo(api.nvim_get_current_win())[1]
    if fn.strdisplaywidth(fn.getline(row + 1) .. '  ' .. message) > info.width - info.textoff then
      opts.sign_text, opts.sign_hl_group = fn.strcharpart(message, 0, 1), hl
    end
  end
  mark(self, row, 0, opts)
end

function View:current()
  return self.opts
    and api.nvim_buf_is_loaded(self.buf)
    and api.nvim_buf_get_changedtick(self.buf) == self.tick
end

function View:contains(win, buf, row, col)
  local o = self.opts
  if not self:current() or win ~= o.win or buf ~= self.buf or row < self.first or row > self.last then
    return false
  end
  if o.linewise or o.stale or (row == self.focus and col == self.focus_col) then return true end
  return (row > self.first or col >= o.col) and (row < self.last or col < o.end_col)
end

local function removed(self, item)
  local opts = { sign_text = '−', sign_hl_group = 'Removed', priority = 150 }
  if self.opts.linewise then
    opts.line_hl_group = 'DiffDelete'
  else
    opts.end_col = item.col + item.len
    opts.hl_group = 'DiffDelete'
  end
  mark(self, item.row, item.col, opts)
  for _, word in ipairs(item.words) do
    mark(self, item.row, item.col + word[1], {
      end_col = item.col + word[2],
      hl_group = { 'DiffDelete', 'LlmfeWord' },
      priority = 160,
    })
  end
end

local function reveal(row, col)
  api.nvim_win_set_cursor(0, { row + 1, col })
  if fn.foldclosed(row + 1) ~= -1 then vim.cmd('keepjumps normal! zv') end
end

-- Count screen rows, including code lenses and other plugins' virtual lines.
-- A viewport can start partway through the filler above its first source row.
local function position(focus, room)
  local function height(row)
    return api.nvim_win_text_height(0, {
      start_row = row,
      start_vcol = 0,
      end_row = focus,
      end_vcol = 0,
    }).all
  end
  local top, bottom = math.max(0, focus - room), focus
  while top < bottom do
    local mid = math.floor((top + bottom) / 2)
    if height(mid) > room then
      top = mid + 1
    else
      bottom = mid
    end
  end
  local fill = api.nvim_win_text_height(0, { start_row = top, end_row = top, end_vcol = 0 }).fill
  fn.winrestview({
    topline = top + 1,
    topfill = math.min(fill, room - height(top)),
    leftcol = 0,
    skipcol = 0,
  })
end

local function draw(self, page)
  local o = self.opts
  local topline = fn.winsaveview().topline
  self.page = page
  api.nvim_buf_clear_namespace(self.buf, self.ns, 0, -1)
  local first, last, lines = nil, nil, {}
  local from = (page - 1) * self.capacity + 1
  for i = from, math.min(#self.rows, from + self.capacity - 1) do
    local item = self.rows[i]
    if item.row then
      first, last = first or item.row, item.row
      if fn.foldclosed(item.row + 1) ~= -1 then reveal(item.row, 0) end
      removed(self, item)
    else
      lines[#lines + 1] = item
    end
  end
  local limit = api.nvim_buf_line_count(self.buf) - 1
  local above = self.small or (#o.old > 0 and self.overflow) or (#o.old == 0 and o.row <= limit)
  local anchor = last or ((above or o.stale) and self.first or self.last)
  if not first and vim.wo.signcolumn:match('^auto') then
    mark(self, anchor, 0, { sign_text = ' ', priority = 1 })
  end
  local focus = first or anchor
  local col = (focus == self.first and not o.stale) and o.col or 0
  reveal(focus, col)
  self.focus, self.focus_col = focus, api.nvim_win_get_cursor(0)[2]
  lines[#lines + 1] = self.small and { { '! resize', 'DiagnosticWarn' } }
    or text.hint(o, page, self.pages, self.gutter, self.width)
  mark(self, anchor, 0, { virt_lines = lines, virt_lines_above = above, virt_lines_leftcol = true })

  -- Reserve room for the whole page including the last action row.
  local spare = self.height - #lines - (anchor - focus + 1) - self.extra
  local context = math.max(0, math.floor(spare / 2))
  if not above then
    local current = focus + 1 - topline
    if current >= self.margin and current < spare then context = current end
    context = math.max(context, self.margin)
  end
  position(focus, context + (above and #lines or 0))
end

local function controls(self)
  local o = self.opts
  bind(self, '<CR>', function()
    if not self.small and not o.stale then o.actions.accept() end
  end)
  bind(self, '<BS>', o.actions.reject)
  bind(self, '<Esc>', o.actions.pause)
  if o.variants > 1 and not o.stale then bind(self, '<Tab>', o.actions.cycle) end
  if self.pages > 1 then
    local function move(delta)
      if not self:current() then return o.actions.pause() end
      local page = self.page + delta
      if page >= 1 and page <= self.pages then draw(self, page) end
    end
    bind(self, '<PageDown>', function() move(1) end)
    bind(self, '<PageUp>', function() move(-1) end)
  end
end

function View:show(o)
  self:clear(true)
  if not api.nvim_win_is_valid(o.win) or api.nvim_win_get_buf(o.win) ~= o.buf then
    return clear_signs(self)
  end
  self.buf, self.opts = o.buf, o
  self.tick = api.nvim_buf_get_changedtick(o.buf)
  local limit = api.nvim_buf_line_count(o.buf) - 1
  self.first = math.max(0, math.min(o.row, limit))
  self.last = math.max(self.first, math.min(o.end_row - (o.linewise and 1 or 0), limit))
  pending_signs(self, o, limit)
  api.nvim__ns_set(self.ns, { wins = { o.win } })
  api.nvim_set_hl(0, 'LlmfeWord', { default = true, bold = true, underline = true })
  api.nvim_win_call(o.win, function()
    self.width, self.height = api.nvim_win_get_width(0), api.nvim_win_get_height(0)
    self.gutter = math.max(2, fn.getwininfo(o.win)[1].textoff)
    -- The first sign widens an auto gutter on the *next* redraw.
    if vim.wo.signcolumn:match('^auto') then
      local numbers = (vim.wo.number or vim.wo.relativenumber)
          and math.max(vim.wo.numberwidth, #tostring(limit + 1) + 1)
        or 0
      self.gutter = math.max(self.gutter, 2 + numbers + (tonumber(vim.wo.foldcolumn) or 0))
    end
    -- A large 'scrolloff' can push virtual rows past BOF/EOF entirely.
    if vim.wo.scrolloff > math.floor((self.height - 3) / 2) then temporarily(self, 'scrolloff', 2) end
    self.margin = math.max(2, vim.wo.scrolloff)
    self.capacity = math.max(1, self.height - self.margin - 3)
    self.rows, self.overflow, self.extra = {}, false, 0
    local columns = self.width - self.gutter
    self.small = self.height < 5 or self.width < 8 or columns < 2
    if #o.old > 0 or o.row > limit then
      local region = { start_row = self.first, start_vcol = 0 }
      if self.last < limit then
        region.end_row, region.end_vcol = self.last + 1, 0
      end
      self.extra = api.nvim_win_text_height(0, region).fill
      if #o.old == 0 and self.extra >= self.capacity then self.small = true end
    end
    if not o.stale and not self.small then
      self.rows, self.overflow =
        text.layout(o, self.first, self.last, columns, self.gutter, self.extra >= self.capacity)
      if o.approval and #self.rows > self.capacity - self.extra then self.small = true end
      if self.overflow and #o.old > 0 then self.extra = 0 end
      self.capacity = self.capacity - self.extra
    end
    -- Wrapped context above the anchor can consume the entire viewport.
    if vim.wo.wrap then
      for row = math.max(0, self.first - self.height), self.first do
        if self.overflow or fn.strdisplaywidth(fn.getline(row + 1)) > columns then
          temporarily(self, 'wrap', false)
          break
        end
      end
    end
    self.pages = math.max(1, math.ceil(#self.rows / self.capacity))
    draw(self, 1)
    controls(self)
  end)
end

function View:resize()
  if not self.opts then return end
  if not self:current() then return self.opts.actions.pause() end
  local win = self.opts.win
  if not api.nvim_win_is_valid(win) then return self:clear() end
  if api.nvim_win_get_width(win) == self.width and api.nvim_win_get_height(win) == self.height then return end
  local columns, offset = self.width - self.gutter, (self.page - 1) * self.capacity
  self:show(self.opts)
  -- Height-only resizes keep the first visible change in view. A width
  -- change can rewrap any line, so review the new pages from the beginning.
  if self.opts and self.width - self.gutter == columns and offset >= self.capacity then
    local page = math.min(self.pages, math.floor(offset / self.capacity) + 1)
    api.nvim_win_call(win, function() draw(self, page) end)
  end
end

return View
