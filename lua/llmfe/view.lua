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
  local item = active[self]
  active[self] = nil
  if item and item.release then item.release() end
  if timer and not next(active) then
    fn.timer_stop(timer)
    timer = nil
  end
end

local function line_width(buf, row, width)
  local bytes = api.nvim_buf_get_offset(buf, row + 1) - api.nvim_buf_get_offset(buf, row)
  return bytes > width * 4 and width or fn.strdisplaywidth(api.nvim_buf_get_lines(buf, row, row + 1, true)[1])
end

local function at_bottom(win, row)
  return win ~= -1 and row > 0 and fn.line('w$', win) == row + 1
end

-- Preserve source visibility. When the end of the code is off-screen,
-- put output in one virtual row next to it instead of hiding the stream.
local function progress_layout(self, item, row)
  local win = fn.bufwinid(self.buf)
  local width = win == -1 and vim.o.columns or api.nvim_win_get_width(win)
  local tick = api.nvim_buf_get_changedtick(self.buf)
  if item.row ~= row or item.tick ~= tick or item.width ~= width or item.win ~= win then
    item.win, item.width, item.row, item.tick = win, width, row, tick
    local info = win ~= -1 and fn.getwininfo(win)[1]
    local gutter = info and info.textoff or 0
    item.inline = win ~= -1 and vim.wo[win].signcolumn == 'no'
    local cells = line_width(self.buf, row, width)
    -- The first sign can open an automatic two-cell column on redraw.
    -- Neovim also inserts one space before end-of-line virtual text.
    local sign = win ~= -1 and vim.wo[win].signcolumn or ''
    if sign:match('^auto') and gutter < 2 then gutter = gutter + 2 end
    item.room = math.max(1, width - gutter - (item.inline and 5 or 3))
    item.free = item.room - cells
    item.last = nil
  end
  local seconds = math.floor((vim.uv.hrtime() - item.started) / 1e9)
  if item.last == item.message and item.seconds == seconds then return end
  item.last, item.seconds = item.message, seconds
  local stamp = seconds > 0 and ('  %ds'):format(seconds) or ''
  local hint = item.key and '  ' .. item.key .. ' output' or ''
  local needed = fn.strdisplaywidth(item.message .. stamp .. hint)
  item.below = needed > item.free and item.free < math.min(32, item.room)
  local space = item.below and item.room or item.free
  if item.key and space < fn.strdisplaywidth(hint) + 10 then hint = '  ' .. item.key end
  if space < fn.strdisplaywidth(hint) + 6 then hint = '' end
  space = space - fn.strdisplaywidth(hint)
  if space < #stamp + 8 then stamp = '' end
  item.stamp, item.hint = stamp, hint
  local available = math.max(1, space - #stamp)
  local head = item.action
  if head and vim.startswith(item.message, head) and available >= fn.strdisplaywidth(head) + 4 then
    item.label = head .. text.trailing(item.message:sub(#head + 1), available - fn.strdisplaywidth(head))
  else
    item.label = text.trailing(item.message, available)
  end
end

local function draw_progress(self, row)
  local item = active[self]
  local glyph = frames[frame]
  row = math.max(0, math.min(row, api.nvim_buf_line_count(self.buf) - 1))
  progress_layout(self, item, row)
  local prefix = item.inline and '  ' .. glyph .. ' ' or '  '
  local label = { { prefix .. item.label, item.color }, { item.stamp, 'Comment' } }
  if item.hint ~= '' then label[#label + 1] = { item.hint, 'Special' } end
  local opts = {
    id = 1, line_hl_group = 'LlmfeProgress', sign_text = glyph,
    sign_hl_group = 'DiagnosticInfo', hl_mode = 'combine', priority = 60,
  }
  if item.below then
    opts.virt_lines = { label }
    opts.virt_lines_above = at_bottom(item.win, row)
  else
    opts.virt_text, opts.virt_text_pos = label, 'eol'
  end
  api.nvim_buf_set_extmark(self.buf, self.ns, row, 0, opts)
end

function View:progress_row()
  if active[self] and api.nvim_buf_is_loaded(self.buf) then
    return api.nvim_buf_get_extmark_by_id(self.buf, self.ns, 1, {})[1]
  end
end

local function animate()
  frame = frame % #frames + 1
  for self in pairs(active) do
    local row = self:progress_row()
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

-- Extmarks move with buffer edits. When navigating within a file only
-- the previously expanded row and the new focus change their signs.
local function pending_signs(self, o, limit)
  local function place(i)
    local row, decision = o.pending(i)
    if not row then return end
    row = math.max(0, math.min(row, limit))
    local sign, color = text.decision(decision)
    api.nvim_buf_set_extmark(o.buf, self.signs, row, 0, {
      id = i, sign_text = sign, sign_hl_group = color, priority = 8,
    })
  end
  if not o.pending then return clear_signs(self) end
  if self.sign_buf == o.buf and self.sign_win == o.win then
    if self.sign_index ~= o.index then place(self.sign_index) end
    self.sign_index = o.index
    api.nvim_buf_del_extmark(o.buf, self.signs, o.index)
    return
  end
  clear_signs(self)
  self.sign_buf, self.sign_win, self.sign_index = o.buf, o.win, o.index
  api.nvim__ns_set(self.signs, { wins = { o.win } })
  for i = 1, o.total do
    if i ~= o.index then place(i) end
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

function View:progress(buf, row, message, workspace, action)
  if not api.nvim_buf_is_loaded(buf) then return self:clear() end
  if not active[self] or self.buf ~= buf then
    self:clear()
    self.buf = buf
    api.nvim__ns_set(self.ns, { wins = {} })
    line_color('LlmfeProgress', 'DiagnosticInfo', 0x539bf5, 236, 254)
    local key = workspace and workspace.config.key_hint
    active[self] = {
      started = vim.uv.hrtime(), key = key and key ~= ':LLMFE' and fn.keytrans(vim.keycode(key)) or nil,
      release = workspace and require('llmfe.goto_output').attach(workspace, buf),
    }
  end
  active[self].message, active[self].action = message, action
  active[self].color = message:match('^%+ ') and 'Added' or message:match('^− ') and 'Removed' or 'DiagnosticInfo'
  draw_progress(self, row)
  if not timer then timer = fn.timer_start(90, animate, { ['repeat'] = -1 }) end
end

local function point(location)
  if not location then return end
  local buf, row = location.buf, math.max(0, location.row)
  if not buf or not api.nvim_buf_is_loaded(buf) then return nil, row end
  return buf, math.min(row, api.nvim_buf_line_count(buf) - 1)
end

function View:ready(origin, target, count, key, issue, busy)
  self:clear()
  local source, start = point(origin)
  local dest, row = point(target)
  self.buf = source or dest
  if not self.buf then return end
  if source and source ~= dest then self.other_buf = dest end
  api.nvim__ns_set(self.ns, { wins = {} })
  line_color('LlmfeReady', 'DiagnosticOk', 0x55ce77, 22, 194)
  local function label(buf, line, message)
    if busy and busy.buf == buf and busy.row == line then return end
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
  local chunks = type(message) == 'string' and { { message, hl } } or message
  local opts = { virt_text = { { '  ' } }, virt_text_pos = 'eol_right_align' }
  vim.list_extend(opts.virt_text, chunks)
  -- Leave a glyph in the gutter when right alignment would clip the status.
  if buf == api.nvim_get_current_buf() and not vim.wo.wrap then
    local info = fn.getwininfo(api.nvim_get_current_win())[1]
    local used = fn.strdisplaywidth(fn.getline(row + 1))
    for _, chunk in ipairs(opts.virt_text) do used = used + fn.strdisplaywidth(chunk[1]) end
    if used > info.width - info.textoff then
      opts.sign_text, opts.sign_hl_group = fn.strcharpart(chunks[1][1], 0, 1), chunks[1][2]
    end
  end
  mark(self, row, 0, opts)
end

function View:failure(buf, row, label, key)
  self:clear()
  self.buf = buf
  api.nvim__ns_set(self.ns, { wins = {} })
  local win = fn.bufwinid(buf)
  local info = win ~= -1 and fn.getwininfo(win)[1]
  local width = info and info.width - info.textoff or vim.o.columns
  local hint = '  ' .. key
  if fn.strdisplaywidth(hint) + 15 <= width then hint = hint .. ' output' end
  local message = text.fit('! ' .. label, math.max(1, width - fn.strdisplaywidth(hint) - 2))
  local chunks = { { '  ' .. message, 'DiagnosticWarn' }, { hint, 'Special' } }
  local opts = {}
  if line_width(buf, row, width) + fn.strdisplaywidth(message .. hint) + 3 > width then
    opts.virt_lines = { chunks }
    opts.virt_lines_above = at_bottom(win, row)
  else
    opts.virt_text, opts.virt_text_pos = chunks, 'eol_right_align'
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

local function highlight(self, item)
  if self.opts.approval then
    return mark(self, item.row, 0, {
      sign_text = '▏', sign_hl_group = 'DiagnosticWarn', line_hl_group = 'LlmfeScope', priority = 150,
    })
  end
  local applied = self.opts.applied
  local style = applied and 'DiffAdd' or 'DiffDelete'
  local opts = { sign_text = applied and '+' or '−', sign_hl_group = applied and 'Added' or 'Removed', priority = 150 }
  if self.opts.linewise then
    opts.line_hl_group = style
  else
    opts.end_col = item.col + item.len
    opts.hl_group = style
  end
  mark(self, item.row, item.col, opts)
  for _, word in ipairs(item.words) do
    mark(self, item.row, item.col + word[1], {
      end_col = item.col + word[2],
      hl_group = { style, 'LlmfeWord' },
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
  for i = from, math.min(self.size, from + self.capacity - 1) do
    local item = self.rows(i)
    if item.row then
      first, last = first or item.row, item.row
      if fn.foldclosed(item.row + 1) ~= -1 then reveal(item.row, 0) end
      highlight(self, item)
    else
      lines[#lines + 1] = item
    end
  end
  local limit = api.nvim_buf_line_count(self.buf) - 1
  -- A revisited acceptance has the new lines in the real buffer. Show
  -- the old text above them and keep the controls beneath the change.
  local leading = 0
  local header = vim.list_extend({}, self.header)
  if first then
    if o.applied or o.approval then
      vim.list_extend(header, lines)
      lines = {}
    end
    if #header > 0 then
      mark(self, first, 0, { virt_lines = header, virt_lines_above = true, virt_lines_leftcol = true })
      leading = #header
    end
  elseif #header > 0 then
    lines = vim.list_extend(header, lines)
  end
  local virtual = o.applied and not first or #o.old == 0 and not o.applied
  local above = self.small or self.overflow or (virtual and o.row <= limit)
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
  local spare = self.height - #lines - leading - (anchor - focus + 1) - self.extra
  local context = math.max(0, math.floor(spare / 2))
  if not above then
    local current = focus + 1 - topline
    if current >= self.margin and current < spare then context = current end
    context = math.max(context, self.margin)
  end
  position(focus, context + leading + (above and #lines or 0))
end

local function controls(self)
  local o = self.opts
  bind(self, '<CR>', function()
    if not self.small and not o.stale then o.actions.accept() end
  end)
  bind(self, '<BS>', o.actions.reject)
  bind(self, '<Esc>', o.actions.pause)
  if o.actions.move and o.total > 1 then
    bind(self, '<M-Up>', function() o.actions.move(-1) end)
    bind(self, '<M-Down>', function() o.actions.move(1) end)
  end
  if o.actions.changes then bind(self, '<M-Left>', o.actions.changes) end
  if o.actions.history then bind(self, '<M-Right>', o.actions.history) end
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
  if o.approval then line_color('LlmfeScope', 'DiagnosticWarn', 0xe6b450, 58, 229) end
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
    self.header = text.explanation(o.explanation, self.width, self.height, self.gutter)
    self.capacity = math.max(1, self.height - self.margin - 3 - #self.header)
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
      if self.overflow and #o.old > 0 then self.extra = 0 end
      self.capacity = math.max(1, self.capacity - self.extra)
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
    self.size, self.rows = text.index(self.rows)
    self.pages = math.max(1, math.ceil(self.size / self.capacity))
    draw(self, 1)
    controls(self)
  end)
end

function View:restore_page(page)
  if not self:current() or not page or page <= 1 or page > self.pages then return end
  api.nvim_win_call(self.opts.win, function() draw(self, page) end)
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
    self:restore_page(page)
  end
end

return View
