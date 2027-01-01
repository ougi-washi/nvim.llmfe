-- Keep the list and output reachable after Esc and after the last decision.
-- The focused diff temporarily owns the same keys and restores these maps.
local api = vim.api
local M = {}
function M.attach(workspace, buf)
  if not workspace.config.key or not api.nvim_buf_is_loaded(buf) then return end
  workspace.native_keys = workspace.native_keys or {}
  if workspace.native_keys[buf] then return end
  local owned = {}
  workspace.native_keys[buf] = owned
  local function jump(step)
    local root = workspace:root()
    local changes = require('llmfe.changes')
    local rows = changes.list(workspace, root)
    local path, line = api.nvim_buf_get_name(buf), api.nvim_win_get_cursor(0)[1]
    local total, current, first, last = 0
    for i, row in ipairs(rows) do
      if not row.hunk then break end
      total = i
      if row.hunk.target.buf == buf and row.hunk.target.path == path then
        first, last = first or i, i
        if row.line == line and (not current or row.group == workspace.front) then current = i end
      end
    end
    if total == 0 then return workspace:inspect('changes') end
    if not current and first then
      current = step > 0 and first - 1 or last + 1
      for i = first, last do
        local h = rows[i]
        if h.hunk.target.buf == buf then
          if step > 0 and h.line < line then current = i end
          if step < 0 and h.line > line then
            current = i
            break
          end
        end
      end
    end
    current = current or (step > 0 and 0 or 1)
    changes.select(workspace, rows[(current - 1 + step) % total + 1])
  end
  local keys = {
    ['<M-Left>'] = function() workspace:inspect('changes') end,
    ['<M-Right>'] = function()
      if not workspace:output_at_cursor() then workspace:inspect('history') end
    end,
    ['<M-Up>'] = function() jump(-1) end,
    ['<M-Down>'] = function() jump(1) end,
  }
  api.nvim_buf_call(buf, function()
    for key, fn in pairs(keys) do
      if vim.fn.maparg(key, 'n') == '' then
        owned[key] = fn
        vim.keymap.set('n', key, fn, { buffer = buf, silent = true, desc = 'LLMFE · changes and output' })
      end
    end
  end)
end

function M.clear(workspace)
  for buf, keys in pairs(workspace.native_keys or {}) do
    if api.nvim_buf_is_loaded(buf) then
      api.nvim_buf_call(buf, function()
        for key, callback in pairs(keys) do
          if vim.fn.maparg(key, 'n', false, true).callback == callback then
            vim.keymap.del('n', key, { buffer = buf })
          end
        end
      end)
    end
  end
  workspace.native_keys = nil
end

return M
