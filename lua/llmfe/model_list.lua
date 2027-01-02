local api, fn = vim.api, vim.fn
local fit = require('llmfe.view_text').fit
local ns = api.nvim_create_namespace('llmfe.models')
local List = {}
List.__index = List

local function matches(items, query)
  query = fn.tolower(vim.trim(query))
  if query == '' then return items end
  local words = vim.split(query, '%s+')
  local exact, whole, partial = {}, {}, {}
  for _, item in ipairs(items) do
    local group = whole
    for _, word in ipairs(words) do
      if not item.search:find(word, 1, true) then
        group = nil
        break
      end
      if not item.words:find(' ' .. word .. ' ', 1, true) then group = partial end
    end
    if group then
      if item.id == query or item.name == query then group = exact end
      group[#group + 1] = item
    end
  end
  if #exact + #whole + #partial > 0 then
    return vim.list_extend(vim.list_extend(exact, whole), partial)
  end
  local candidates, fuzzy = {}, {}
  for i, item in ipairs(items) do candidates[i] = { index = i, search = item.search } end
  for _, match in ipairs(fn.matchfuzzy(candidates, query, { key = 'search' })) do
    fuzzy[#fuzzy + 1] = items[match.index]
  end
  return fuzzy
end

local function entry(item, selected, width, route_width)
  local line = {
    { selected and ' › ' or '   ', 'DiagnosticInfo' },
    { item.current and '✓ ' or '  ', 'DiagnosticOk' },
  }
  width = width - 5
  if route_width > 0 then
    local route = fit(item.route or '', route_width)
    local padding = (' '):rep(route_width - fn.strdisplaywidth(route) + 2)
    line[#line + 1] = { route .. padding, selected and 'DiagnosticInfo' or 'Comment' }
    width = width - route_width - 2
  end
  local group = selected and 'PmenuSel' or item.current and 'DiagnosticOk' or 'NormalFloat'
  line[#line + 1] = { fit(item.label, width), group }
  if item.note then
    line[#line + 1] = { fit('  ' .. item.note, width - fn.strdisplaywidth(item.label)), 'Comment' }
  end
  return line
end

function List:render()
  local rows, step = self.rows, self.step
  local width = math.max(1, math.min(self.width, vim.o.columns - 4, 96))
  local detail = self.details and vim.o.lines >= 8 and 1 or 0
  local room = math.max(1, math.floor(vim.o.lines * 0.6) - 1 - detail)
  self.page = math.min(room, math.max(1, #self.items))
  local first = math.max(1, math.min(self.first, self.index, math.max(1, #rows - self.page + 1)))
  self.first = math.max(first, self.index - self.page + 1)
  local lines = {}
  if self.message then
    local text = self.message
    while text ~= '' and #lines < room do
      local part = fit(text, width - 2)
      if part ~= text then part = part:gsub('…$', '') end
      if part == '' then break end
      lines[#lines + 1] = { { ' ' .. part, step == 'error' and 'DiagnosticWarn' or 'Comment' } }
      text = text:sub(#part + 1)
    end
  elseif #rows == 0 then
    lines[1] = { { '   No matches', 'Comment' } }
  else
    local route_width = math.min(self.route_width, math.max(12, math.floor(width / 3)), width - 10)
    for i = self.first, math.min(self.first + self.page - 1, #rows) do
      lines[#lines + 1] = entry(rows[i], i == self.index, width, route_width)
    end
    if detail > 0 then
      lines[#lines + 1] = { { fit('   ↳ ' .. rows[self.index].value.id, width), 'Comment' } }
    end
  end
  local height = #lines + 1
  local top = math.max(self.page + 1 + detail, height)
  api.nvim_win_set_config(self.win, {
    relative = 'editor', row = math.max(0, math.floor((vim.o.lines - top - 2) / 2)),
    col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
    width = width, height = height,
    title = { { fit(' ' .. self.title .. ' ', width), step == 'error' and 'DiagnosticWarn' or 'Title' } },
    footer = { { fit(self.footer, width), 'Comment' } }, footer_pos = 'left',
  })
  local buf = self.buf
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  api.nvim_buf_set_extmark(buf, ns, 0, 0, {
    virt_text = { { ' ❯ ', 'DiagnosticInfo' } }, virt_text_pos = 'inline', right_gravity = false,
    virt_lines = lines,
  })
  if self.query == '' then
    api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_text = { { ' Search…', 'Comment' } } })
  end
  if not self.message then
    local count = ('%d/%d '):format(#rows, #self.items)
    if width > math.max(14, fn.strdisplaywidth(self.query) + 4) + #count then
      api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_text = { { count, 'Comment' } }, virt_text_pos = 'right_align' })
    end
  end
end

function List:sync(restore)
  local lines = api.nvim_buf_get_lines(self.buf, 0, -1, false)
  local query = table.concat(lines, ' ')
  if #lines > 1 then
    api.nvim_buf_set_lines(self.buf, 0, -1, false, { query })
    api.nvim_win_set_cursor(self.win, { 1, #query })
  end
  if self.query == query then return end
  self.query = query
  self.rows = matches(self.items, query)
  self.first, self.index = 1, 1
  if restore or not query:find('%S') then
    for i, item in ipairs(self.rows) do
      if item.index == self.default then self.index = i break end
    end
  end
  self:render()
end

function List:move(delta)
  self:sync()
  local count = #self.rows
  if count < 2 then return end
  self.index = (self.index - 1 + delta) % count + 1
  self:render()
end

function List:selected()
  self:sync()
  return self.rows[self.index]
end

function List:show(step, title, footer, items, selected, query)
  self.step, self.title, self.footer = step, title, footer
  self.message = (step == 'loading' or step == 'error') and items[1].label or nil
  self.items, self.default = self.message and {} or items, selected or 1
  self.width = math.max(48, fn.strdisplaywidth(title) + 2, fn.strdisplaywidth(footer))
  self.route_width, self.details = 0, false
  local widest = 0
  for i, item in ipairs(self.items) do
    item.index, item.name = i, fn.tolower(item.label)
    if step == 'models' then
      item.id = fn.tolower(item.value.id)
      self.details = self.details or item.label ~= item.value.id
      self.width = math.max(self.width, fn.strdisplaywidth(item.value.id) + 6)
    end
    item.search = fn.tolower(item.route or '') .. ' ' .. item.name .. ' ' .. (item.id or '')
    item.words = ' ' .. item.search:gsub('[%s/_.%-]+', ' ') .. ' '
    self.route_width = math.max(self.route_width, fn.strdisplaywidth(item.route or ''))
    widest = math.max(widest, fn.strdisplaywidth(item.label))
  end
  self.width = math.max(self.width, self.route_width + widest + 8)
  if query ~= nil then
    api.nvim_buf_set_lines(self.buf, 0, -1, false, { query })
    api.nvim_win_set_cursor(self.win, { 1, #query })
  end
  self.query = nil
  self:sync(query ~= nil)
end

function List.new(win, buf)
  return setmetatable({ win = win, buf = buf }, List)
end

return List
