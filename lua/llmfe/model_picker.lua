local api, fn = vim.api, vim.fn
local model = require('llmfe.model')
local catalog = require('llmfe.catalog')
local fit = require('llmfe.view_text').fit
local ns = api.nvim_create_namespace('llmfe.models')
local Picker = {}
Picker.__index = Picker

function Picker:active()
  return self.workspace.picker == self and api.nvim_win_is_valid(self.win)
    and api.nvim_win_get_buf(self.win) == self.buf
end

function Picker:stop()
  local loading = self.loading
  self.loading = nil
  if not loading then return end
  if loading.timer then fn.timer_stop(loading.timer) end
  if loading.cancel then loading.cancel() end
end

function Picker:close()
  if self.workspace.picker ~= self then return end
  local visible = self:active()
  self.workspace.picker = nil
  self:stop()
  if visible then api.nvim_win_close(self.win, true) end
  if api.nvim_get_current_win() == self.parent then self.resume() end
end

local function row(label, value, current, note)
  return { label = label, value = value, current = current, note = note }
end

function Picker:show(step, title, rows, selected)
  if not self:active() then return end
  self.step, self.title, self.rows = step, title, rows
  local buf, win = self.buf, self.win
  local footer = ' ↵ select   ← back   Esc '
  if step == 'providers' then footer = ' ↵ select   Esc '
  elseif step == 'loading' then footer = ' ← back   Esc '
  elseif step == 'error' then footer = ' ↵ retry   ← back   Esc '
  elseif step == 'models' then footer = ' ↵ select   / search   ← back   Esc ' end
  if self.provider == 'local' and (step == 'models' or step == 'error' or step == 'loading') then
    footer = ' u URL  ' .. footer
  end
  local lines, width, height = {}, math.max(44, fn.strdisplaywidth(title) + 2), #rows
  for i, item in ipairs(rows) do
    local line = (item.current and ' ✓ ' or '   ') .. item.label
    item.ending = #line
    lines[i] = line .. (item.note and '  ' .. item.note or '')
    width = math.max(width, fn.strdisplaywidth(lines[i]) + 1)
  end
  width = math.max(1, math.min(width, vim.o.columns - 4, 100))
  vim.wo[win].wrap = step == 'error'
  if step == 'error' then height = math.ceil(fn.strdisplaywidth(lines[1]) / width) end
  height = math.max(1, math.min(height, math.floor(vim.o.lines * 0.65)))
  api.nvim_win_set_config(win, {
    relative = 'editor', row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
    col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
    width = width, height = height,
    title = { { fit(' ' .. title .. ' ', width), step == 'error' and 'DiagnosticWarn' or 'Title' } },
    footer = { { fit(footer, width), 'Comment' } }, footer_pos = 'left',
  })
  vim.bo[buf].modifiable = true
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  for i, item in ipairs(rows) do
    local function hl(from, to, group)
      api.nvim_buf_set_extmark(buf, ns, i - 1, from, { end_col = to, hl_group = group })
    end
    if item.current then hl(1, item.ending, 'DiagnosticOk') end
    if item.note then hl(item.ending, #lines[i], 'Comment') end
    if step == 'error' then hl(0, #lines[i], 'DiagnosticWarn') end
  end
  vim.wo[win].cursorline = step ~= 'loading' and step ~= 'error'
  api.nvim_win_set_cursor(win, { selected or 1, 0 })
end

function Picker:providers()
  self:stop()
  local active = self.workspace.config
  local rows, selected = {}, 1
  for _, id in ipairs(vim.list_extend(vim.list_slice(model.order), model.custom())) do
    local current = active.provider == id
    local label = current and model.label(active) or model.names[id] or id
    local exe = id == 'acp' and 'gemini' or id
    local missing = model.names[id] and id ~= 'local' and fn.executable(exe) == 0
    rows[#rows + 1] = row(label, id, current, missing and '· missing CLI' or nil)
    if id == (self.provider or active.provider) then selected = #rows end
  end
  local warning = self.workspace.model_warning
  self:show('providers', warning and 'Provider · ! ' .. warning or 'Provider', rows, selected)
end

function Picker:current(id, source)
  local active = self.workspace.config
  return active.provider == self.provider and active.model == id
    and active.source == source and active.url == self.choice.url
end

function Picker:models()
  local active, listing = self.workspace.config, self.listing
  local current = active.provider == self.provider and active.model
  local wanted = self.choice.model or current or listing.default
  local selected, rows, found = 1, {}, false
  local name = model.names[self.provider]
  for i, item in ipairs(listing.models) do
    local route = item.source or listing.source
    local source = model.source(self.provider, route)
    local label = item.name or item.id
    if source and source ~= name then label = source .. '  ' .. label end
    local hint = item.name and item.name ~= item.id and item.id or nil
    rows[i] = row(label, item, self:current(item.id, route), hint)
    if item.id == wanted then selected = i end
    if item.id == current then found = rows[i].current end
  end
  local warning = listing.warning
  if current and active.url == self.choice.url and not found then warning = 'Saved route unavailable' end
  local heading = self.provider == 'local' and self.choice.url or name
  if warning then heading = heading .. ' · ! ' .. warning end
  self:show('models', heading, rows, selected)
end

function Picker:failure(reason)
  local title = self.choice.url or model.names[self.provider] or self.provider
  self:show('error', title, {
    row('! ' .. model.problem(self.provider, reason)),
  })
end

function Picker:connect(provider, url)
  self:stop()
  self.provider, self.choice = provider, { provider = provider }
  if not model.names[provider] then return self:save() end
  if provider == 'local' then
    self.choice.url = url or self.workspace.config.url or require('llmfe.providers.local').endpoint
  end
  local loading = { started = vim.uv.hrtime(), action = 'connecting' }
  self.loading = loading
  local function update()
    if self.loading ~= loading then return end
    local elapsed = math.floor((vim.uv.hrtime() - loading.started) / 1e9)
    local title = self.choice.url or model.names[provider]
    self:show('loading', title, { row(('… %s  %ds'):format(loading.action, elapsed)) })
  end
  update()
  loading.timer = fn.timer_start(1000, update, { ['repeat'] = -1 })
  local function ready(err, result)
    if self.loading ~= loading or not self:active() then return end
    self:stop()
    if err then return self:failure(err) end
    if not result or not vim.islist(result.models) or #result.models == 0 then
      return self:failure('models')
    end
    self.listing = result
    self:models()
  end
  loading.cancel = catalog.read({
    provider = provider, root = self.root, url = self.choice.url, discovery = self.workspace.config.discovery,
  }, ready, function(event)
    if self.loading ~= loading or event.kind ~= 'activity' then return end
    loading.action = vim.trim(event.action .. ' ' .. (event.detail or ''))
    update()
  end)
end

function Picker:location()
  if self.input or self.provider ~= 'local' then return end
  if self.step == 'providers' or self.step == 'effort' then return end
  local reconnect = self.loading ~= nil
  self:stop()
  self.input = true
  vim.ui.input({ prompt = 'Local server › ', default = self.choice.url }, function(url)
    self.input = nil
    if not self:active() then return end
    if api.nvim_get_current_win() ~= self.win then api.nvim_set_current_win(self.win) end
    if not url then
      if reconnect then self:connect('local', self.choice.url) end
      return
    end
    if not model.endpoint(url) then return self:failure('url') end
    self:connect('local', url:gsub('/+$', ''))
  end)
end

function Picker:speed()
  local active = self.workspace.config
  local current = self:current(self.choice.model, self.choice.source)
  local fast = self.choice.fast
  if fast == nil and current then fast = active.fast end
  if fast == nil and self.choice.model == self.listing.default then fast = self.listing.fast end
  self:show('speed', 'Speed · ' .. self.choice.model, {
    row('Standard', false, current and active.fast == false),
    row('Fast', true, current and active.fast == true),
  }, fast and 2 or 1)
end

function Picker:reasoning()
  local levels = self.item.efforts
  if not levels or #levels == 0 then return self:save() end
  local active = self.workspace.config
  local current = self:current(self.choice.model, self.choice.source) and active.effort
  local wanted = current or self.choice.model == self.listing.default and self.listing.effort
    or self.item.default_effort
  local rows, selected = {}, 1
  for i, level in ipairs(levels) do
    rows[i] = row(level, level, level == current)
    if level == wanted then selected = i end
  end
  self:show('effort', 'Reasoning · ' .. model.label(self.choice), rows, selected)
end

function Picker:save()
  local ok, err = model.save(self.choice)
  if not ok then return self:failure(err) end
  self.workspace.model_warning = nil
  self.workspace:select(self.choice)
  self:close()
  local confirmation = fit('✓ ' .. model.label(self.choice), math.max(1, vim.o.columns - 2))
  api.nvim_echo({ { confirmation, 'DiagnosticOk' } }, false, {})
end

function Picker:choose()
  local value = self.rows[api.nvim_win_get_cursor(self.win)[1]].value
  if self.step == 'providers' then return self:connect(value) end
  if self.step == 'error' then return self:connect(self.provider, self.choice.url) end
  if self.step == 'models' then
    self.item = value
    self.choice.model, self.choice.source = value.id, value.source or self.listing.source
    self.choice.effort, self.choice.fast = nil, nil
    if self.provider == 'codex' and value.fast then return self:speed() end
    return self:reasoning()
  elseif self.step == 'speed' then
    self.choice.fast = value
    return self:reasoning()
  elseif self.step == 'effort' then
    self.choice.effort = value
    self:save()
  end
end

function Picker:back()
  if self.step == 'providers' then return self:close() end
  if self.step == 'effort' and self.choice.fast ~= nil then return self:speed() end
  if self.step == 'effort' or self.step == 'speed' then return self:models() end
  self:providers()
end

function Picker.open(workspace, root, resume)
  local buf = api.nvim_create_buf(false, true)
  local self = setmetatable({
    buf = buf, workspace = workspace, root = root, parent = api.nvim_get_current_win(), resume = resume,
  }, Picker)
  workspace.picker = self
  vim.cmd('stopinsert')
  vim.bo[buf].bufhidden, vim.bo[buf].modeline, vim.bo[buf].undofile = 'wipe', false, false
  vim.bo[buf].undolevels = -1
  self.win = api.nvim_open_win(buf, true, {
    relative = 'editor', row = 0, col = 0, width = 1, height = 1,
    border = 'rounded', style = 'minimal', zindex = 70, noautocmd = true,
  })
  vim.wo[self.win].wrap = false
  local function map(keys, action)
    for _, key in ipairs(keys) do
      vim.keymap.set('n', key, function()
        if self:active() then action(self) end
      end, { buffer = buf, silent = true, nowait = true })
    end
  end
  map({ '<CR>', '<Right>' }, Picker.choose)
  map({ '<Left>', '<BS>' }, Picker.back)
  map({ '<Esc>', 'q', '<C-C>' }, Picker.close)
  map({ 'u' }, Picker.location)
  vim.keymap.set('n', '<Up>', 'k', { buffer = buf, silent = true })
  vim.keymap.set('n', '<Down>', 'j', { buffer = buf, silent = true })
  api.nvim_create_autocmd('VimResized', {
    buffer = buf,
    callback = function()
      if not self:active() then return end
      self:show(self.step, self.title, self.rows, api.nvim_win_get_cursor(self.win)[1])
    end,
  })
  api.nvim_create_autocmd({ 'BufWipeout', 'WinLeave' }, {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        if not self:active() or not self.input and api.nvim_get_current_win() ~= self.win then
          self:close()
        end
      end)
    end,
  })
  self:providers()
end

return Picker
