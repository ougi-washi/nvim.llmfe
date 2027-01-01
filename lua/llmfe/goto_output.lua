-- g prefixes many native commands. Let Neovim resolve longer mappings,
-- and return the native prefix whenever another key is already queued.
local api, fn = vim.api, vim.fn
local M = {}

local function install(workspace, buf)
  local prefix = false
  for _, mappings in ipairs({ api.nvim_buf_get_keymap(buf, 'n'), api.nvim_get_keymap('n') }) do
    for _, map in ipairs(mappings) do
      if map.lhs == 'g' then return end
      if map.lhs:sub(1, 1) == 'g' then prefix = true end
    end
  end
  local function go()
    if fn.state('m') ~= '' or vim.v.count > 0 or fn.reg_executing() ~= '' then return 'g' end
    local panel = workspace.panel
    if panel then return panel.buf == buf and panel.kind == 'history' and 'G$' or 'g' end
    local request = workspace:running_at_cursor()
    if not request then return 'g' end
    local serial, win = request.serial, api.nvim_get_current_win()
    -- An expression mapping runs under textlock. Recheck the exact owner
    -- before moving focus after a cancellation, buffer switch or reply.
    vim.schedule(function()
      if workspace.closed or workspace.panel or request.serial ~= serial then return end
      if api.nvim_get_current_win() == win and api.nvim_get_current_buf() == buf
          and workspace:running_at_cursor() == request then workspace:output_at_cursor() end
    end)
    -- Leave Neovim's input loop so the scheduled panel opens on this tap.
    return '<Ignore>'
  end
  local bound = { g = go }
  -- Even a minimal configuration needs a longer mapping for timeoutlen
  -- to distinguish a single tap from the start of a motion.
  if not prefix then bound.gg = function() return 'gg' end end
  for key, callback in pairs(bound) do
    vim.keymap.set('n', key, callback, { buffer = buf, expr = true, silent = true })
  end
  return bound
end

function M.attach(workspace, buf)
  if not workspace.config.key or not api.nvim_buf_is_loaded(buf) then return end
  if workspace.panel and workspace.panel.buf == buf then
    install(workspace, buf) -- scratch buffer is wiped on close
    return
  end
  -- Parallel requests may share a buffer and finish in any order.
  workspace.output_keys = workspace.output_keys or {}
  local keys = workspace.output_keys
  local item = keys[buf]
  if not item then
    local bound = install(workspace, buf)
    if not bound then return end
    item = { bound = bound, users = 0 }
    keys[buf] = item
  end
  item.users = item.users + 1
  return function()
    item.users = item.users - 1
    if item.users > 0 then return end
    keys[buf] = nil
    if not api.nvim_buf_is_valid(buf) then return end
    for _, map in ipairs(api.nvim_buf_get_keymap(buf, 'n')) do
      if map.callback and item.bound[map.lhs] == map.callback then
        vim.keymap.del('n', map.lhs, { buffer = buf })
      end
    end
  end
end

return M
