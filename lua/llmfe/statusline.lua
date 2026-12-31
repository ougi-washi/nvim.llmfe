local api, fn = vim.api, vim.fn
local Status = {}
Status.__index = Status
local active

-- A plain %{} item keeps filenames (including literal %) out of the format.
function Status.label()
  if not active then return '' end
  local text = active.text
  local width = vim.o.columns
  if vim.o.laststatus ~= 3 then width = math.min(width, api.nvim_win_get_width(0)) end
  local budget = math.max(1, math.floor(width * 0.55))
  if fn.strdisplaywidth(text) <= budget then return text end
  if active.clickable then
    text = text:match('◆ %d.*') or text
    if fn.strdisplaywidth(text) <= budget then return text end
  end
  local head = text:match('^◆ %d+') or fn.strcharpart(text, 0, math.min(5, math.floor(budget / 2)))
  if budget <= fn.strdisplaywidth(head) + 2 then return fn.strcharpart(head, 0, budget) end
  if budget < 12 then text = text:gsub(' ↗$', '') end
  local count = fn.strchars(text)
  local tail = ''
  for i = count - 1, 0, -1 do
    local next_tail = fn.strcharpart(text, i)
    if fn.strdisplaywidth(head .. '…' .. next_tail) > budget then break end
    tail = next_tail
  end
  return head .. '…' .. tail
end

function Status.click(_, _, button)
  local bar = active
  if bar and bar.clickable and button == 'l' then
    vim.schedule(function()
      if active == bar and bar.clickable then bar.on_click() end
    end)
  end
end

local function decorate(format, clickable)
  local label = "%{v:lua.require'llmfe.statusline'.label()}"
  if clickable then
    label = "%$DiagnosticOk$%@v:lua.require'llmfe.statusline'.click@" .. label .. '%T'
  else
    label = '%$DiagnosticInfo$' .. label
  end
  local prefix = label .. '%*  %<'
  if format:sub(1, 2) == '%!' then
    return '%!' .. fn.string(prefix) .. ' . (' .. format:sub(3) .. ')'
  end
  return prefix .. format
end

local function raw(win) return api.nvim_get_option_value('statusline', { scope = 'local', win = win }) end

local function restore(owner)
  if owner and api.nvim_win_is_valid(owner.win) and raw(owner.win) == owner.value then
    vim.wo[owner.win].statusline = owner.original
  end
end

-- Only the focused window gets an override. Splits can inherit the previous
-- window's local value before WinEnter fires.
local function attach(self)
  if self.writing then return end
  local win = api.nvim_get_current_win()
  -- Setting a local statusline would add a row to floating windows.
  if vim.o.laststatus ~= 3 and api.nvim_win_get_config(win).relative ~= '' then return end
  local owner, original = self.owner, raw(win)
  if owner and owner.value == original then original = owner.original end
  local value = decorate(original == '' and vim.go.statusline or original, self.clickable)
  self.writing = true
  if owner and owner.win ~= win then restore(owner) end
  self.owner = { win = win, original = original, value = value }
  if raw(win) ~= value then vim.wo[win].statusline = value end
  self.writing = false
end

function Status.new(on_click) return setmetatable({ on_click = on_click }, Status) end

function Status:update(text, clickable)
  if text == '' then return self:close() end
  text = text:gsub('%c', ' ')
  if active == self and self.text == text and self.clickable == clickable then return end
  self.text, self.clickable = text, clickable
  if active ~= self then
    if active then active:close() end
    active = self
    self.group = api.nvim_create_augroup('LlmfeStatusline', { clear = true })
    local function refresh() attach(self) end
    api.nvim_create_autocmd({ 'WinEnter', 'BufWinEnter' }, { group = self.group, callback = refresh })
    api.nvim_create_autocmd('OptionSet', {
      group = self.group,
      pattern = { 'statusline', 'laststatus' },
      callback = refresh,
    })
  end
  attach(self)
  api.nvim__redraw({ statusline = true })
end

function Status:close()
  if active ~= self then return end
  active = nil
  api.nvim_del_augroup_by_id(self.group)
  restore(self.owner)
  self.owner = nil
end

return Status
