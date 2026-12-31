local uv = vim.uv
local M = { legacy = 'ai_fe' }

function M.paths()
  local parent = vim.fn.stdpath('state') .. '/'
  return parent .. 'llmfe', parent .. M.legacy
end

local function directory(path) return (uv.fs_lstat(path) or {}).type == 'directory' end

-- Move only this project's private record. Prefer an existing new record.
function M.record(root, persist)
  local dir, previous = M.paths()
  local name = '/' .. vim.fn.sha256(root) .. '.json'
  local path, old = dir .. name, previous .. name
  if persist and not uv.fs_lstat(path) and directory(previous) and (uv.fs_lstat(old) or {}).type == 'file' then
    pcall(vim.fn.mkdir, dir, 'p', 448)
    if not directory(dir) or not uv.fs_rename(old, path) then return previous, old end
  end
  return dir, path
end

-- Providers bind existing sessions to their absolute working directory.
function M.workspace(root)
  local dir, previous = M.paths()
  local suffix = '/work/' .. vim.fn.sha256(root)
  if directory(previous) and directory(previous .. '/work') and directory(previous .. suffix) then
    return previous .. suffix
  end
  return dir .. suffix
end

return M
