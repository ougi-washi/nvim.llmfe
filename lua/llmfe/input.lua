local api, fn = vim.api, vim.fn
local M = {}

function M.disable_completion(buf)
  vim.b[buf].completion, vim.b[buf].blink_cmp_enabled, vim.b[buf].minicompletion_disable = false, false, true
  local cmp = package.loaded.cmp
  if type(cmp) == 'table' and type(cmp.setup) == 'table' and cmp.setup.buffer then
    cmp.setup.buffer({ enabled = false })
  end
end

local function size(parent)
  local rows = api.nvim_win_get_height(parent)
  local width = math.max(1, api.nvim_win_get_width(parent) - 2)
  local limit = math.min(10, math.max(3, math.floor(rows / 2)), math.max(1, rows - 2))
  return rows, width, limit
end

local function hint(width, choose)
  if choose then
    if width >= 60 then return ' ↵ send   Tab model   ↑↓ history   ^J ↲   ^V paste   Esc × ' end
    if width >= 40 then return ' ↵ send   Tab model   ↑↓ history   Esc × ' end
    if width >= 24 then return ' ↵ send   Tab model   Esc ' end
    return ' ↵   Tab model '
  end
  if width >= 52 then return ' ↵ send   ⇧↵ / ^J ↲   ↑↓ history   ^V paste   Esc × ' end
  if width >= 40 then return ' ↵ send   ⇧↵ / ^J ↲   ^V paste   Esc × ' end
  if width >= 22 then return ' ↵ send   ^J ↲   Esc × ' end
  return ' ↵   ^J ↲ '
end

function M.remember(history, text)
  if not text:find('%S') or text == history[#history] then return end
  history[#history + 1] = text
  if history.save then history.save(text) end
end

local function buffer_command(line)
  local ok, cmd = pcall(api.nvim_parse_cmd, line, {})
  return ok and vim.tbl_contains({ 'buffer', 'bnext', 'bprevious', 'bNext' }, cmd.cmd)
end

-- Keep instruction text in a real buffer. Terminal bracketed paste and
-- register insertion then bypass the Enter mapping, including across chunks.
function M.open(opts, callback)
  local source = api.nvim_get_current_buf()
  local parent, win, wo, rows, width
  local buf = api.nvim_create_buf(false, true)
  local bo = vim.bo[buf]
  bo.bufhidden, bo.undofile, bo.modeline = 'hide', false, false
  bo.autoindent, bo.smartindent, bo.cindent, bo.indentexpr = false, false, false, ''
  bo.textwidth, bo.wrapmargin, bo.formatoptions = 0, 0, ''
  local default, history = opts.default or '', opts.history
  local lines = vim.split(default, '\n', { plain = true })
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local cursor = { #lines, #lines[#lines] }
  local function title()
    local label = opts.label or '❯'
    if opts.selection then
      local selected = opts.selection()
      local name = require('llmfe.model').label(selected)
      if not opts.choose then label = label .. ' refine' end
      label = label .. ' ' .. name
    end
    return { { require('llmfe.view_text').fit(' ' .. label .. ' ', width), 'DiagnosticInfo' } }
  end
  local function update()
    if win and api.nvim_win_is_valid(win) then api.nvim_win_set_config(win, { title = title() }) end
  end
  local function open_window()
    parent = api.nvim_get_current_win()
    local limit
    rows, width, limit = size(parent)
    win = api.nvim_open_win(buf, true, {
      relative = 'win',
      win = parent,
      anchor = 'SW',
      row = rows,
      col = 0,
      width = width,
      height = math.min(3, limit),
      style = 'minimal',
      border = 'rounded',
      title = title(),
      footer = hint(width, opts.choose),
      footer_pos = 'left',
      noautocmd = true,
    })
    wo = vim.wo[win]
    wo.wrap, wo.linebreak, wo.scrolloff, wo.signcolumn = true, true, 0, 'no'
    wo.statuscolumn = width >= 6 and ' ' or ''
    wo.foldenable, wo.smoothscroll, wo.virtualedit = false, true, 'onemore'
  end
  open_window()
  M.disable_completion(buf)

  local closed, warning = false, false
  local function resize()
    if closed or not api.nvim_win_is_valid(parent) or not api.nvim_win_is_valid(win) then return end
    local r, w, max = size(parent)
    if w ~= width or r ~= rows or warning then
      rows, width, warning = r, w, false
      wo.statuscolumn = w >= 6 and ' ' or ''
      api.nvim_win_set_config(win, {
        relative = 'win', win = parent, row = r, col = 0, width = w, title = title(), footer = hint(w, opts.choose),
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

  -- Only a recalled entry has an index. A retry may already show the latest.
  local function opencode() return opts.selection and opts.selection().provider == 'opencode' end
  local newest, index, draft = #history, nil, default
  if history[newest] == default then index, draft = newest, '' end
  local function entry() return index and history[index] or draft end
  local function content() return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n') end
  local function capture(send)
    if not api.nvim_buf_is_loaded(buf) then return end
    local text = content()
    if send or text ~= entry() then M.remember(history, text) end
    return text
  end

  local preferred
  local function browse(step)
    if not index then
      if step > 0 or #history == 0 then return end
      -- Other prompts can extend project history while this one is hidden.
      -- Snapshot the range on departure and skip the draft's own saved copy.
      draft = capture(false)
      newest = #history
      if history[newest] == draft then newest = newest - 1 end
      if newest == 0 then return end
      index = newest
    else
      local to = index + step
      if to < 1 then return end
      index = to <= newest and to or nil
    end
    preferred = nil
    local recalled = vim.split(entry(), '\n', { plain = true })
    api.nvim_buf_set_lines(buf, 0, -1, false, recalled)
    local pos = opencode() and step < 0 and { 1, 0 } or { #recalled, #recalled[#recalled] }
    api.nvim_win_set_cursor(win, pos)
    resize()
    return true
  end

  local function arrow(step)
    local pos = api.nvim_win_get_cursor(win)
    local last = api.nvim_buf_line_count(buf)
    local at_start = pos[1] == 1 and pos[2] == 0
    local at_end = pos[1] == last and pos[2] == #api.nvim_get_current_line()
    if at_start or at_end then
      local boundary = step < 0 and at_start or step > 0 and at_end
      -- Codex accepts either edge of a recall. OpenCode uses only the edge
      -- facing the arrow and can leave a fresh draft to browse history.
      if boundary or not opencode() then
        local empty = at_start and at_end
        local eligible = empty or not index and opencode() or index and content() == entry()
        if eligible and browse(step) then return end
      end
      if boundary then return end
    end

    -- Native display-row motions account for word wrapping, tabs and wide
    -- characters. Retain the desired column across shorter intermediate rows.
    local tick = api.nvim_buf_get_changedtick(buf)
    if preferred and preferred.tick == tick and preferred.width == width
        and vim.deep_equal(preferred.pos, pos) then
      fn.winrestview({ curswant = preferred.col })
    end
    vim.cmd.normal({ args = { step < 0 and 'gk' or 'gj' }, bang = true, mods = { silent = true } })
    local moved = api.nvim_win_get_cursor(win)
    if vim.deep_equal(moved, pos) then
      preferred = nil
      api.nvim_win_set_cursor(win, step < 0 and { 1, 0 } or { last, #api.nvim_get_current_line() })
    else
      preferred = { tick = tick, pos = moved, width = width, col = fn.winsaveview().curswant }
    end
  end

  local function finish(send, saved)
    if closed then return end
    closed = true
    local text = saved or capture(send)
    local answer = send and text and text:find('%S') and text or nil
    if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
      if api.nvim_get_current_win() == win then vim.cmd('stopinsert') end
      api.nvim_win_close(win, true)
    end
    if api.nvim_buf_is_valid(buf) then api.nvim_buf_delete(buf, { force = true }) end
    callback(answer)
  end
  local function cancel()
    if closed then return end
    if api.nvim_get_current_buf() == buf and fn.mode():match('^[iR]') then
      -- VimLeavePre can close the editor before an InsertLeave runs.
      local saved = capture(false)
      api.nvim_create_autocmd('InsertLeave', {
        buffer = buf,
        once = true,
        callback = function() vim.schedule(function() finish(false, saved) end) end,
      })
      vim.cmd('stopinsert')
    else
      finish(false)
    end
  end
  local function choose()
    cursor = api.nvim_win_get_cursor(win)
    opts.choose()
  end
  local function submit()
    if opts.choose and not opts.selection().provider then return choose() end
    finish(true)
  end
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
  -- <Cmd> skips CmdlineLeave. Route plain buffer-switch mappings through
  -- the same command line as a typed switch, only inside this scratch buffer.
  for _, mapping in ipairs(api.nvim_get_keymap('i')) do
    local line = mapping.rhs and mapping.rhs:match('^<[Cc][Mm][Dd]>([^<>]+)<[Cc][Rr]>$')
    if line and buffer_command(line) then
      vim.keymap.set('i', mapping.lhs, '<C-O>:' .. line .. '<CR>', {
        buffer = buf, silent = true, nowait = mapping.nowait == 1,
      })
    end
  end
  -- Exit Insert mode *inside* the prompt before closing it. Closing first
  -- would move the source cursor back a character during InsertLeave.
  map('n', '<Plug>(llmfe-send)', submit)
  map('n', '<Plug>(llmfe-cancel)', cancel)
  vim.keymap.set('i', '<CR>', function()
    if opts.choose and not opts.selection().provider then return '<Plug>(llmfe-model)' end
    return '<Esc><Plug>(llmfe-send)'
  end, { buffer = buf, silent = true, nowait = true, expr = true })
  map('i', '<Esc>', '<Esc><Plug>(llmfe-cancel)')
  map('i', '<C-C>', '<Esc><Plug>(llmfe-cancel)')
  map('n', '<CR>', submit)
  map('n', '<Esc>', cancel)
  map('i', '<S-CR>', '<CR>')
  map('i', '<C-J>', '<CR>')
  map('i', '<C-V>', paste)
  map('i', '<Up>', function() arrow(-1) end)
  map('i', '<Down>', function() arrow(1) end)
  if opts.choose then
    map('i', '<Plug>(llmfe-model)', choose)
    map('n', '<Tab>', choose)
    map('i', '<Tab>', choose)
  end
  api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP', 'WinResized', 'VimResized' }, {
    buffer = buf,
    callback = resize,
  })
  api.nvim_create_autocmd('BufLeave', {
    buffer = buf,
    callback = function()
      if not closed and api.nvim_get_current_win() == win then cursor = api.nvim_win_get_cursor(win) end
    end,
  })

  local function focus()
    if api.nvim_get_current_win() ~= win then api.nvim_set_current_win(win) end
    resize()
    api.nvim_win_set_cursor(win, cursor)
    if not fn.mode():match('^[iR]') then
      vim.cmd(cursor[2] >= #api.nvim_get_current_line() and 'startinsert!' or 'startinsert')
    end
  end

  -- Execute once in the source window. Settle focus and mode before
  -- returning, since typeahead runs before scheduled callbacks.
  api.nvim_create_autocmd('CmdlineLeave', {
    buffer = buf,
    nested = true,
    callback = function()
      if closed or api.nvim_get_current_win() ~= win or fn.getcmdtype() ~= ':' or vim.v.event.abort then
        return
      end
      local line = fn.getcmdline()
      if not buffer_command(line) then return end
      if not api.nvim_win_is_valid(parent) or api.nvim_win_get_buf(parent) ~= source then return end
      vim.cmd('let v:event.abort = v:true')
      api.nvim_set_current_win(parent)
      local ok, err = pcall(vim.cmd, line)
      if not ok then api.nvim_echo({ { tostring(err), 'DiagnosticWarn' } }, false, {}) end
      if closed or api.nvim_get_current_win() ~= parent then return end
      if api.nvim_get_current_buf() ~= source then
        vim.cmd('stopinsert')
      elseif api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
        api.nvim_set_current_win(win)
        api.nvim_win_set_cursor(win, cursor)
      end
    end,
  })

  local function resume()
    if not api.nvim_win_is_valid(win) then open_window() end
    focus()
  end

  -- A buffer command issued inside the float can replace its scratch buffer.
  -- Show the destination in the source window before hiding the float.
  local function sync()
    if closed then return false end
    if not api.nvim_win_is_valid(win) or not api.nvim_buf_is_loaded(buf) then
      cancel()
      return false
    end
    local current = api.nvim_get_current_win()
    local target = api.nvim_win_get_buf(win)
    if api.nvim_win_is_valid(parent) and api.nvim_win_get_buf(parent) == source then
      if target == buf then
        if current == win or current == parent then return true end
        -- Temporary pickers need their own Insert mode and a live return window.
        if api.nvim_win_get_tabpage(parent) == api.nvim_get_current_tabpage()
            and api.nvim_win_get_config(current).relative ~= '' then return true end
      end
      if target ~= buf and not pcall(api.nvim_win_set_buf, parent, target) then
        api.nvim_echo({ { '! buffer', 'DiagnosticWarn' } }, false, {})
      end
    end
    if current == win and api.nvim_win_is_valid(parent) then api.nvim_set_current_win(parent) end
    api.nvim_win_hide(win)
    return false
  end

  focus()
  return { source = source, buf = buf, cancel = cancel, resume = resume, sync = sync, update = update }
end

return M
