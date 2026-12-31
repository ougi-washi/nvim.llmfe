-- Read raw Git blobs, never external diff drivers, textconv, filters, hooks
-- or network objects. Only histories of currently permitted files qualify.
local scope = require('llmfe.scope')
local Project = require('llmfe.project')
local M = {}
local file_limit, total_limit = 256 * 1024, 2 * 1024 * 1024

local function git(project, mode, input)
  local exe = vim.fn.exepath('git')
  if exe == '' then return end
  local data, code = project:process({
    exe, '--no-pager', '--no-optional-locks', '--no-lazy-fetch', '--no-replace-objects',
    '-c', 'core.fsmonitor=false', '-c', 'protocol.allow=never', 'cat-file', mode,
  }, table.concat(input, '\n') .. '\n', nil, {
    GIT_CONFIG_GLOBAL = '/dev/null', GIT_CONFIG_NOSYSTEM = '1', GIT_TERMINAL_PROMPT = '0',
    GIT_DIR = project.root .. '/.git', GIT_WORK_TREE = project.root,
  })
  if code == 0 then return data end
end

local function snapshots(project, files)
  local requests, versions = {}, {}
  for _, file in ipairs(files) do
    for _, prefix in ipairs({ ':0:', 'HEAD:' }) do
      requests[#requests + 1] = prefix .. file.path
      versions[#versions + 1] = { file = file, name = prefix == ':0:' and 'index' or 'HEAD' }
    end
  end
  if #requests == 0 then return end
  local output = git(project, '--batch-check=%(objectname) %(objecttype) %(objectsize) %(objectmode)', requests)
  if not output then return end
  local blobs, order, bytes, i = {}, {}, 0, 0
  for line in output:gmatch('[^\n]+') do
    i = i + 1
    local id, size = line:match('^(%x+) blob (%d+) 100%d%d%d$')
    if id and tonumber(size) <= file_limit and versions[i] then
      if not blobs[id] and bytes + tonumber(size) <= total_limit then
        blobs[id] = { size = tonumber(size), revision = 'git:' .. id }
        order[#order + 1] = id
        bytes = bytes + tonumber(size)
      end
      versions[i].file[versions[i].name] = blobs[id]
    end
  end
  if #order == 0 or i ~= #requests then return end
  local raw = git(project, '--batch', order)
  if not raw then return end
  local start = 1
  for _, id in ipairs(order) do
    local blob = blobs[id]
    local header = id .. ' blob ' .. blob.size .. '\n'
    if raw:sub(start, start + #header - 1) ~= header then return end
    start = start + #header
    local text = raw:sub(start, start + blob.size - 1)
    if #text == blob.size and scope.is_text(text) and not Project.sensitive(text) then
      blob.text = text:gsub('^\239\187\191', ''):gsub('\r\n', '\n'):gsub('\n$', '')
    end
    start = start + blob.size + 1
    project:checkpoint()
  end
end

-- Keep before-images separate from the working text. The model can see
-- exactly which old definition belonged to HEAD and which was staged.
local function changes(project, file, which, after, result, filter)
  local prior = file[which]
  if not prior or not prior.text or not after or prior.text == after then return end
  local diffs = vim.text.diff(prior.text .. '\n', after .. '\n', { result_type = 'indices', ctxlen = 0 })
  local lines = vim.split(prior.text, '\n', { plain = true })
  for _, hunk in ipairs(diffs or {}) do
    local row, count, newrow, newcount = unpack(hunk)
    if count > 0 then
      local text = table.concat(lines, '\n', row, row + count - 1)
      local score = filter(file.path, text, row, newrow + (newcount == 0 and 1 or 0), newcount)
      if score and #text > 0 then
        local part = project:describe({
          path = file.path, text = text, line = row, snapshot = which, revision = prior.revision,
          replaced_at = math.max(1, newrow), replacement_lines = newcount,
        }, which == 'HEAD' and 'staged before' or 'working before')
        result[#result + 1] = { score = score, part = part }
      end
    end
    project:checkpoint()
  end
end

function M.collect(project, paths, filter)
  if not project.git then return {} end
  local dir = project.root .. '/.git'
  if (vim.uv.fs_lstat(dir) or {}).type ~= 'directory' or vim.uv.fs_realpath(dir) ~= dir
    or vim.uv.fs_lstat(dir .. '/objects/info/alternates') then return {} end
  local candidates, names = {}, {}
  for _, name in ipairs(paths) do
    if not names[name] then
      names[name] = true
      local src = project:locate(name)
      if src and src.size <= file_limit then
        local live = project:read(name, 1, math.huge, file_limit)
        if live and not live.next_line then
          candidates[#candidates + 1] = { path = name, key = src.key, live = live.text }
        end
      end
    end
  end
  snapshots(project, candidates)
  local found = {}
  for _, file in ipairs(candidates) do
    local check = project:locate(file.path)
    if check and check.key == file.key then
      changes(project, file, 'index', file.live, found, filter)
      if file.index then changes(project, file, 'HEAD', file.index.text, found, filter) end
    end
  end
  table.sort(found, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    a, b = a.part, b.part
    if a.path ~= b.path then return a.path < b.path end
    if a.snapshot ~= b.snapshot then return a.snapshot == 'index' end
    return a.line < b.line
  end)
  return found
end

return M
