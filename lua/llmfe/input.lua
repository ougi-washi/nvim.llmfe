local api, fn = vim.api, vim.fn
local M = {}

local function size(parent)
  local rows = api.nvim_win_get_height(parent)
  local width = math.max(1, api.nvim_win_get_width(parent) - 2)
  local limit = math.min(10, math.max(3, math.floor(rows / 2)), math.max(1, rows - 2))
  return rows, width, limit
end

local function hint(width)
  if width >= 40 then return ' ↵ send   ⇧↵ / ^J ↲   ^V paste   Esc × ' end
  if width >= 22 then return ' ↵ send   ^J ↲   Esc × ' end
  return ' ↵   ^J ↲ '
end

-- Keep instruction text in a real buffer. Terminal bracketed paste and
-- register insertion then bypass the Enter mapping, including across chunks.
function M.open(opts, callback)
  local parent = api.nvim_get_current_win()
  local rows, width, limit = size(parent)
  local buf = api.nvim_create_buf(false, true)
  local bo = vim.bo[buf]
  bo.bufhidden, bo.undofile, bo.modeline = 'wipe', false, false
  bo.autoindent, bo.smartindent, bo.cindent, bo.indentexpr = false, false, false, ''
  bo.textwidth, bo.wrapmargin, bo.formatoptions = 0, 0, ''
  local lines = vim.split(opts.default or '', '\n', { plain = true })
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local win = api.nvim_open_win(buf, true, {
    relative = 'win',
    win = parent,
    anchor = 'SW',
    row = rows,
    col = 0,
    width = width,
    height = math.min(3, limit),
    style = 'minimal',
    border = 'rounded',
    title = { { ' ' .. (opts.label or '❯') .. ' ', 'DiagnosticInfo' } },
    footer = hint(width),
    footer_pos = 'right',
    noautocmd = true,
  })
  local wo = vim.wo[win]
  wo.wrap, wo.linebreak, wo.scrolloff, wo.signcolumn = true, true, 0, 'no'
  wo.statuscolumn = width >= 6 and ' ' or ''
  wo.foldenable, wo.smoothscroll = false, true
  vim.b[buf].completion, vim.b[buf].blink_cmp_enabled, vim.b[buf].minicompletion_disable = false, false, true
  local cmp = package.loaded.cmp
  if type(cmp) == 'table' and type(cmp.setup) == 'table' and cmp.setup.buffer then
    cmp.setup.buffer({ enabled = false })
  end

  local closed, warning = false, false
  local function resize()
    if closed or not api.nvim_win_is_valid(parent) or not api.nvim_win_is_valid(win) then return end
    local r, w, max = size(parent)
    if w ~= width or r ~= rows or warning then
      rows, width, warning = r, w, false
      wo.statuscolumn = w >= 6 and ' ' or ''
      api.nvim_win_set_config(win, {
        relative = 'win', win = parent, row = r, col = 0, width = w, footer = hint(w),
      })
    end
    local used = api.nvim_win_text_height(win, { max_height = max + 1 }).all
    local height = math.min(max, math.max(3, used))
    if api.nvim_win_get_height(win) ~= height then
      api.nvim_win_set_height(win, height)
      -- A large paste can scroll the old, shorter window before it grows.
      if used <= height and api.nvim_get_current_win() == win then
        fn.winrestview({ topline = 1, skipcol = 0 })
      end
    end
  end

  local function finish(send)
    if closed then return end
    closed = true
    local answer
    if send and api.nvim_buf_is_loaded(buf) then
      local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      if text:find('%S') then answer = text end
    end
    if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
      if api.nvim_get_current_win() == win then vim.cmd('stopinsert') end
      api.nvim_win_close(win, true)
    end
    callback(answer)
  end
  local function cancel()
    if closed then return end
    if api.nvim_get_current_win() == win and fn.mode():match('^[iR]') then
      api.nvim_create_autocmd('InsertLeave', {
        buffer = buf,
        once = true,
        callback = function() vim.schedule(function() finish(false) end) end,
      })
      vim.cmd('stopinsert')
    else
      finish(false)
    end
  end
  local function submit() finish(true) end
  local function paste()
    local ok, text = false, ''
    if fn.has('clipboard') == 1 then ok, text = pcall(fn.getreg, '+') end
    if ok and text ~= '' and api.nvim_paste(text, true, -1) then return end
    warning = true
    api.nvim_win_set_config(win, { footer = { { ' ! clipboard · Ctrl-Shift-V ', 'DiagnosticWarn' } } })
  end

  local function map(mode, key, action)
    vim.keymap.set(mode, key, action, { buffer = buf, silent = true, nowait = true })
  end
  -- Exit Insert mode *inside* the prompt before closing it. Closing first
  -- would move the source cursor back a character during InsertLeave.
  map('n', '<Plug>(llmfe-send)', submit)
  map('n', '<Plug>(llmfe-cancel)', cancel)
  map('i', '<CR>', '<Esc><Plug>(llmfe-send)')
  map('i', '<Esc>', '<Esc><Plug>(llmfe-cancel)')
  map('i', '<C-C>', '<Esc><Plug>(llmfe-cancel)')
  map('n', '<CR>', submit)
  map('n', '<Esc>', cancel)
  map('i', '<S-CR>', '<CR>')
  map('i', '<C-J>', '<CR>')
  map('i', '<C-V>', paste)
  api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP', 'WinResized', 'VimResized' }, {
    buffer = buf,
    callback = resize,
  })
  api.nvim_create_autocmd({ 'WinLeave', 'BufLeave', 'BufWipeout' }, {
    buffer = buf,
    callback = function()
      if not closed then vim.schedule(cancel) end
    end,
  })
  resize()
  api.nvim_win_set_cursor(win, { #lines, 0 })
  vim.cmd('startinsert!')
  return cancel
end

return M
