-- Only show the excerpt checked by grounding.prepare. Loading a disk file
-- would run BufRead hooks and change its revision before consent.
local api = vim.api
local scope = require('llmfe.scope')
local targets = require('llmfe.targets')
local M = {}

function M.check(plan, source)
  local path = vim.fs.joinpath(plan.root, source.path)
  local buf = scope.loaded(path)
  if not scope.allowed(plan.root, path, plan.exclude, buf and not vim.uv.fs_lstat(path))
    or scope.ignored(plan.root, source.path, {}, false, true) then
    return nil, 'excluded'
  end
  if buf and (vim.bo[buf].buftype ~= '' or vim.bo[buf].binary) then return nil, 'buffer' end
  if targets.revision(path, buf) ~= source.revision then return nil, 'stale' end
  return buf
end

function M.preview(plan, source)
  local live, err = M.check(plan, source)
  if err then return nil, err end
  local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  -- Do not unload a source or discard a draft to show another buffer.
  if live and live ~= buf and vim.bo[buf].buftype == ''
    and not vim.tbl_contains({ 'delete', 'wipe', 'unload' }, vim.bo[buf].bufhidden) then
    local ok = pcall(vim.cmd, 'silent keepalt keepjumps hide buffer ' .. live)
    local current = api.nvim_get_current_buf()
    if win ~= api.nvim_get_current_win() or (current ~= buf and (not ok or current ~= live)) then
      return nil, 'buffer'
    end
    buf = current
    -- BufEnter hooks may have invalidated the snapshot.
    live, err = M.check(plan, source)
    if err then return nil, err end
  end
  local row = api.nvim_win_get_cursor(win)[1] - 1
  local lines = vim.split(source.text, '\n', { plain = true })
  return {
    win = win, buf = buf, col = 0, end_col = 0, linewise = true,
    row = live == buf and source.line - 1 or row,
    end_row = live == buf and source.last or row,
    old = live == buf and lines or {}, new = {}, variants = 1,
    approval = {
      label = ('%s:%d–%d'):format(vim.fn.strtrans(source.path), source.line, source.last),
      first = source.line, lines = lines,
    },
  }
end

return M
