local api, fn = vim.api, vim.fn
local changes = require('llmfe.changes')
local text = require('llmfe.view_text')
local M = {}
local ns = api.nvim_create_namespace('llmfe.inspector')

-- Clip only the one-line preview. Enter always opens the complete diff.
local clip = text.fit

local function preview(lines, cells)
  if not lines[1] then return '' end
  local line = lines[1]
  local start = line:match('^%s*()')
  local sample = line:sub(start, start + cells * 4)
  local s = fn.strtrans(vim.trim(fn.strcharpart(sample, 0, cells + 1, true)))
  if s == '' then s = '↵' end
  return s .. ((#lines > 1 or start + #sample <= #line) and ' …' or '')
end

local function owner_for(panel)
  local owner = panel.owner
  if owner and owner.serial == panel.serial then return owner end
end

local function request_for(row)
  if row.edit and row.edit.order == row.order then return row.edit end
end

function M.selected_request(panel)
  if panel and panel.kind == 'requests' and panel.buf == api.nvim_get_current_buf() then
    return request_for(panel.rows[api.nvim_win_get_cursor(0)[1]])
  end
end

local function request_rows(root, edits)
  local rows = {}
  local label = require('llmfe.transcript').label
  for _, edit in ipairs(edits) do
    local origin = edit.origin or edit.outcome
    local path = require('llmfe.scope').relative(root, origin.path) or '[buffer]'
    local pos = require('llmfe.range').position(origin.span)
    local line = pos and math.min(pos.row + 1, api.nvim_buf_line_count(pos.buf))
      or (origin.span and origin.span.row or origin.row) + 1
    local task = edit.instruction or edit.retry and edit.retry.instruction or ''
    rows[#rows + 1] = {
      edit = edit, order = edit.order, log = edit:output(),
      address = fn.strtrans(label(path)) .. ':' .. line,
      task = fn.strtrans(label(task)),
    }
  end
  rows[#rows + 1] = { new = true }
  return rows
end

local function request_lines(panel, width)
  local lines, styles = {}, {}
  for i, row in ipairs(panel.rows) do
    if row.new then
      lines[i] = ' +  New prompt'
      styles[i] = { { 'Added', 1, #lines[i] } }
    else
      local edit = request_for(row)
      local icon, color = '∅', 'Comment'
      if edit then
        if edit.issue then icon, color = '!', 'DiagnosticWarn'
        elseif edit.phase == 'paused' and not edit.run then icon, color = '◆', 'DiagnosticOk'
        else icon, color = '⠹', 'DiagnosticInfo' end
      end
      local lead = ' ' .. icon .. '  ' .. text.trailing(row.address, math.floor(width * 0.45))
      lines[i] = lead .. '  ' .. clip(row.task, width - fn.strdisplaywidth(lead) - 2)
      styles[i] = { { color, 1, 1 + #icon }, { 'Directory', #icon + 3, #lead } }
    end
  end
  return lines, styles, 1
end

local function output_action(owner)
  if not owner then return end
  if owner:failed_request() then return 'retry' end
  if owner.phase ~= 'paused' and not owner.run then return end
  if owner.approval or owner.confirm then return 'scope' end
  local index = owner:pending_index()
  if index then return 'review', index end
end

local function address(row) return fn.strtrans(row.path) .. ':' .. row.line end

local function disk_row(entry, first, width)
  local glyph, color = text.decision(entry.decision)
  local prefix = ' ' .. glyph .. '  '
  local op = entry.op
  local lead = first and 'Disk  │  ' or ''
  if entry.error then lead = lead .. '! ' .. entry.error .. '  ' end
  if entry.running or entry.waiting then lead = lead .. '… ' end
  local detail = require('llmfe.native.disk').label(op)
  local room = width - fn.strdisplaywidth(prefix .. lead .. op.kind .. '  ')
  if op.to and room >= 7 then
    local left = math.min(fn.strdisplaywidth(op.path), math.max(math.floor((room - 3) / 2),
      room - 3 - fn.strdisplaywidth(op.to)))
    detail = op.kind .. '  ' .. text.trailing(op.path, left) .. ' → ' .. text.trailing(op.to, room - left - 3)
  end
  local line = prefix .. clip(fn.strtrans(lead .. detail), width - fn.strdisplaywidth(prefix))
  return line, { { color, 1, #glyph + 1 }, { 'DiagnosticWarn', #prefix, #line } }
end

local function text_row(row, width)
  local h = row.hunk
  local glyph, hl = text.decision(h.decision)
  local prefix = ' ' .. glyph .. ' ' .. (h.conflict and '! ' or '') .. (h.extra and '+ ' or '')
  local space = width - fn.strdisplaywidth(prefix)
  local line = prefix .. text.trailing(address(row), space - math.min(14, math.floor(space / 3)))
  local room = width - fn.strdisplaywidth(line) - 2
  local ranges = { { hl, 1, #glyph + 1 }, { 'Directory', #glyph + 2, #line } }
  local function add(s, color)
    local pos = #line
    line = line .. s
    ranges[#ranges + 1] = { color, pos, #line }
  end
  local ev = h.evidence and h.evidence[h.variant]
  if h.conflict then ranges[#ranges + 1] = { 'DiagnosticWarn', #glyph + 2, #glyph + 3 } end
  if ev and ev.blank_file and room > 4 then
    add('  ' .. clip(ev.format.eol and '↵' or '0 B', room), 'Added')
  elseif ev and ev.format_detail and room > 4 then
    add('  ' .. clip(ev.format_detail, room), 'Comment')
  elseif ev and ev.note and room > 4 then
    add('  ' .. clip(fn.strtrans(ev.note), room), 'Comment')
  elseif room > 4 then
    local new = h.variants[h.committed or h.variant]
    local both = #new > 0 and #h.old > 0
    local before, after = preview(h.old, room), preview(new, room)
    local available = room - (both and fn.strdisplaywidth(' → ') or 0)
    local left = math.min(fn.strdisplaywidth(before),
      math.max(math.floor(available / 2), available - fn.strdisplaywidth(after)))
    line = line .. '  '
    if #h.old > 0 then add(clip(before, left), 'Removed') end
    if both then add(' → ', 'Comment') end
    if #new > 0 then add(clip(after, available - left), 'Added') end
  end
  return line, ranges
end

local function change_lines(panel, width)
  local lines, styles, selected = {}, {}, nil
  local rows = changes.list(panel.workspace, panel.root)
  local focused = owner_for(panel) or panel.review
  panel.rows, panel.disk = rows, false
  for i, row in ipairs(rows) do
    if row.operation then
      lines[i], styles[i] = disk_row(row.operation, not panel.disk, width)
      panel.disk = true
      if panel.pending_disk == row.group.order and not selected and not row.operation.decision then selected = i end
    else
      if not panel.pending_disk then
        if row.group == focused and row.index == row.group.index then
          selected = i
        elseif not selected and row.hunk.target.path == panel.file then
          selected = i
        end
      end
      lines[i], styles[i] = text_row(row, width)
    end
  end
  panel.pending_disk = nil
  return lines, styles, selected or 1
end

local history_hl = {
  ['- '] = 'Removed', ['+ '] = 'Added', ['❯'] = 'Title', ['›'] = 'DiagnosticInfo', ['! '] = 'DiagnosticWarn',
}
local function history_lines(panel, refresh)
  local lines, offset, snapshot = require('llmfe.transcript').lines(panel.workspace, panel.root,
    refresh and panel.snapshot, panel.focus)
  panel.snapshot = snapshot
  if panel.evidence then
    vim.list_extend(lines, require('llmfe.transcript').evidence(panel.evidence))
  end
  local styles = {}
  for i, line in ipairs(lines) do
    local hl = history_hl[line:sub(1, 2)] or history_hl[line:sub(1, 3)]
    if hl then styles[i] = { { hl, 0, #line } } end
  end
  return lines, styles, offset + #lines, offset
end

local function owns_window(panel)
  return api.nvim_win_is_valid(panel.win) and api.nvim_win_get_buf(panel.win) == panel.buf
end

local function reading_at(buf, cursor)
  if cursor[1] < api.nvim_buf_line_count(buf) then return cursor end
  local line = api.nvim_buf_get_lines(buf, -2, -1, true)[1]
  -- gk can move several screen rows up in one wrapped final line.
  if line and line:find('[^\128-\191]', cursor[2] + 2) then return cursor end
end

local function output_title(owner, width)
  local profile = owner.phase == 'error' and owner.outcome and owner.outcome.selection
    or owner.effective or owner.config
  local started = owner.activity and owner.activity.started
  local elapsed = started and (' %ds'):format((vim.uv.hrtime() - started) / 1e9) or ''
  return clip(' Output' .. elapsed .. ' · ' .. require('llmfe.model').label(profile) .. ' ', width)
end

local function render(panel, refresh)
  local buf, win = panel.buf, panel.win
  if win and not owns_window(panel) then return end
  local history, picker = panel.kind == 'history', panel.kind == 'requests'
  local cursor = refresh and api.nvim_win_get_cursor(win)
  local previous = not history and (cursor and panel.rows[cursor[1]] or panel.selected)
  local reading = history and (cursor and reading_at(buf, cursor) or not cursor and panel.reading)
  local width = math.max(1, math.min(vim.o.columns - 4, math.max(60, math.floor(vim.o.columns * 0.86))))
  local lines, styles, selected, offset
  if history then lines, styles, selected, offset = history_lines(panel, refresh)
  elseif picker then
    width = math.min(width, 72)
    lines, styles, selected = request_lines(panel, width)
  else lines, styles, selected = change_lines(panel, width) end
  offset = offset or 0
  if offset + #lines == 0 then lines[1] = ' ∅' end
  local total = offset + #lines
  local height = math.max(1, math.min(vim.o.lines - 4, math.floor(vim.o.lines * 0.7), total))
  local title = history and ' Output ' or ' Changes '
  local footer = history and ' ← list   i new   Esc ' or ' ↵ jump   → output   Esc '
  if picker then
    title, footer = ' Requests ', ' ↵ open   i new   Esc '
  elseif not history and panel.disk then
    local action = panel.rows[1].operation and ' ↵ confirm' or ' ↵ jump / confirm'
    footer = action .. '   ⌫ ✗' .. (width >= 40 and '   → output' or '') .. '   Esc '
  end
  local owner = history and owner_for(panel)
  if owner and owner.config.model then
    title = output_title(owner, width)
    if owner.activity and not panel.timer then
      panel.timer = fn.timer_start(1000, function(timer)
        if not owns_window(panel) or owner_for(panel) ~= owner or not owner.activity then
          fn.timer_stop(timer)
          panel.timer = nil
        elseif panel.kind == 'history' then
          local label = output_title(owner, api.nvim_win_get_width(panel.win))
          api.nvim_win_set_config(panel.win, { title = { { label, 'Title' } } })
        end
      end, { ['repeat'] = -1 })
    end
  end
  local action, index = output_action(owner)
  if action then
    local label = ' ↵ ' .. action
    local tail = width < (index and 40 or 30) and '   Esc ' or '  ' .. footer
    local room = width - fn.strdisplaywidth(label .. ' ' .. tail)
    if index and room >= 5 then
      local target = changes.row(owner, index)
      label = label .. ' ' .. text.trailing(address(target), room)
    end
    footer = label .. tail
  elseif owner and owner.activity then
    local activity = owner.activity
    if activity.stream and not activity.stream.message and not owner.config.model then
      title = ' Output · ' .. fn.strtrans(activity.provider) .. ' … '
    end
  end
  local config = {
    relative = 'editor', width = width, height = height,
    row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
    col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
    title = { { title, 'Title' } }, footer = { { footer, 'Comment' } }, footer_pos = 'left',
  }
  if win then
    api.nvim_win_set_config(win, config)
  else
    config.style, config.border, config.noautocmd = 'minimal', 'rounded', true
    win = api.nvim_open_win(buf, true, config)
    panel.win = win
    vim.wo[win].scrolloff, vim.wo[win].smoothscroll = 1, true
    vim.wo[win].foldenable, vim.wo[win].conceallevel = false, 0
  end
  if picker and cursor then
    selected = cursor[1]
  elseif previous then
    for i, entry in ipairs(panel.rows) do
      if entry.hunk and entry.hunk == previous.hunk or entry.operation and entry.operation == previous.operation then
        selected = i
        break
      end
    end
  elseif reading then
    selected = reading[1]
  end
  vim.wo[win].wrap, vim.wo[win].cursorline = history, not history
  if #lines > 0 or offset ~= api.nvim_buf_line_count(buf) then
    vim.bo[buf].modifiable = true
    api.nvim_buf_clear_namespace(buf, ns, offset, -1)
    api.nvim_buf_set_lines(buf, offset, -1, false, lines)
    vim.bo[buf].modifiable = false
  end
  for i, chunks in pairs(styles) do
    for _, chunk in ipairs(chunks) do
      api.nvim_buf_set_extmark(buf, ns, offset + i - 1, chunk[2], { end_col = chunk[3], hl_group = chunk[1] })
    end
  end
  local line = math.max(1, math.min(total, selected))
  local col = 0
  if reading then col = reading[2]
  elseif history then col = #(api.nvim_buf_get_lines(buf, line - 1, line, true)[1] or '') end
  api.nvim_win_set_cursor(win, { line, col })
end

function M.refresh(workspace, log)
  local panel = workspace.panel
  if not panel or panel.scheduled then return end
  if log and (panel.kind ~= 'history' or panel.focus and panel.focus ~= log) then return end
  panel.scheduled = true
  vim.defer_fn(function()
    panel.scheduled = false
    if panel == workspace.panel then render(panel, true) end
  end, 100)
end

function M.close(workspace, resume, destination)
  local panel = workspace.panel
  if not panel then return end
  workspace.panel = nil
  if panel.timer then fn.timer_stop(panel.timer) end
  -- A buffer picker can reuse the floating window before BufLeave runs.
  if owns_window(panel) then api.nvim_win_close(panel.win, true) end
  local edit = panel.review
  if resume and edit and edit.phase == 'paused' and api.nvim_get_current_win() == panel.parent
      and api.nvim_get_current_buf() == panel.source then
    edit:invoke()
    if edit.phase == 'review' then edit.view:restore_page(panel.page) end
  elseif edit and edit ~= destination and edit.reopened and edit.phase == 'paused' then
    edit:reset()
  end
end

function M.open(workspace, kind, owner, opts)
  if workspace.panel then
    local panel = workspace.panel
    if not owns_window(panel) then return M.close(workspace) end
    if kind == 'history' and panel.focus and not owner and not opts then
      -- An explicit :llfme history always restores the whole project.
      panel.focus, panel.owner, panel.serial, panel.reading, panel.evidence = nil, nil, nil, nil, nil
      if panel.kind == kind then return render(panel) end
    end
    if panel.kind == kind then return end
    local cursor = api.nvim_win_get_cursor(panel.win)
    if panel.kind == 'changes' then panel.selected = panel.rows[cursor[1]]
    elseif panel.kind == 'history' then panel.reading = reading_at(panel.buf, cursor) end
    panel.kind = kind
    return render(panel)
  end
  local front = workspace.front
  if front.phase == 'switching' or front.phase == 'prompt' then return end
  local source = api.nvim_get_current_buf()
  local root = require('llmfe.scope').root(source, workspace.config)
  if not root or owner and (owner.origin or owner.outcome).root ~= root then return end
  local panel = {
    kind = kind, workspace = workspace, root = root, parent = api.nvim_get_current_win(),
    source = source, file = api.nvim_buf_get_name(source),
  }
  if owner then
    panel.owner, panel.serial, panel.focus = owner, owner.serial, owner:output()
  elseif opts then
    panel.pending_disk = opts.pending_disk
    if opts.requests then panel.rows = request_rows(root, opts.requests) end
    panel.focus = opts.log
    if opts.hunk then
      panel.evidence = opts.hunk
      panel.focus = opts.hunk.evidence[opts.hunk.variant].log
    end
  end
  if front.phase == 'review' then
    panel.review, panel.page = front, front.view.page
    front:pending(front.issue)
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden, vim.bo[buf].modeline, vim.bo[buf].undofile = 'wipe', false, false
  vim.bo[buf].undolevels = -1
  panel.buf = buf
  render(panel)
  workspace.panel = panel
  require('llmfe.goto_output').attach(workspace, buf)
  local function bind(key, callback)
    vim.keymap.set('n', key, function()
      if workspace.panel == panel and api.nvim_get_current_win() == panel.win and api.nvim_get_current_buf() == buf then
        callback()
      end
    end, { buf = buf, nowait = true, silent = true })
  end
  local function close() M.close(workspace, true) end
  local function new_prompt()
    M.close(workspace)
    if api.nvim_get_current_win() == panel.parent and api.nvim_get_current_buf() == panel.source then
      workspace:new_prompt()
    end
  end
  local function switch(kind)
    if kind == panel.kind or panel.kind == 'requests' then return end
    -- A live request or retry stays pinned. Otherwise, show evidence for
    -- the row the user picked, even if they started on another edit.
    if kind == 'history' and not panel.owner then
      local row = panel.rows[api.nvim_win_get_cursor(panel.win)[1]]
      local h = row and row.hunk
      local log = h and h.evidence[h.variant].log
      local evidence = log and h
      if evidence ~= panel.evidence or log ~= panel.focus then
        panel.focus, panel.evidence, panel.reading = log, evidence, nil
      end
    end
    M.open(workspace, kind, panel.owner, panel.evidence)
  end
  bind('q', close)
  bind('i', function()
    if panel.kind == 'requests' or panel.kind == 'history' then new_prompt() end
  end)
  vim.keymap.set('n', 'G', function()
    return panel.kind == 'history' and vim.v.count == 0 and 'G$' or 'G'
  end, { buf = buf, expr = true, silent = true })
  bind('<Esc>', close)
  bind('<Tab>', function() switch(panel.kind == 'history' and 'changes' or 'history') end)
  bind('<Left>', function() switch('changes') end)
  bind('<Right>', function() switch('history') end)
  vim.keymap.set('n', '<Up>', 'gk', { buf = buf, nowait = true, silent = true })
  vim.keymap.set('n', '<Down>', 'gj', { buf = buf, nowait = true, silent = true })
  bind('<BS>', function()
    if panel.kind ~= 'changes' then return end
    local row = panel.rows[api.nvim_win_get_cursor(panel.win)[1]]
    if row and row.operation then require('llmfe.native.disk').choose(workspace, row, false) end
  end)
  bind('<CR>', function()
    if panel.kind == 'requests' then
      local row = panel.rows[api.nvim_win_get_cursor(panel.win)[1]]
      if row.new then return new_prompt() end
      M.close(workspace)
      local edit = request_for(row)
      if edit then return workspace:open_request(edit) end
      if row.log then M.open(workspace, 'history', nil, { log = row.log }) end
      return
    end
    if panel.kind == 'history' then
      local owner = owner_for(panel)
      local action = output_action(owner)
      if not action then return end
      M.close(workspace, false, owner)
      local current, index = output_action(owner_for(panel))
      if current ~= action then return end
      if action == 'retry' then return owner:retry_prompt() end
      if owner.phase == 'paused' then
        if index then owner.index = index end
        return workspace:jump(owner)
      end
      if index then changes.select(workspace, changes.row(owner, index)) end
      return
    end
    local row = panel.rows[api.nvim_win_get_cursor(panel.win)[1]]
    if not row then return end
    if row.operation then return require('llmfe.native.disk').choose(workspace, row, true) end
    M.close(workspace, false, row.group)
    local ok, err = changes.select(workspace, row)
    if not ok then api.nvim_echo({ { '! ' .. err, 'DiagnosticWarn' } }, false, {}) end
  end)
  api.nvim_create_autocmd({ 'WinLeave', 'BufLeave' }, {
    buffer = buf, once = true, callback = function()
      vim.schedule(function()
        if workspace.panel == panel then M.close(workspace) end
      end)
    end,
  })
end

return M
