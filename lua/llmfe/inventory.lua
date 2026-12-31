-- A policy owns its inventory. Watchers only invalidate entries. No indexing,
-- reads, timers or editor callbacks run between requests.
local uv = vim.uv
local scope = require('llmfe.scope')
local M = {}
local states, tick = {}, 0
-- Buffer numbers and changedticks can both recur across editor restarts.
-- A saved investigation may replay its queries but must refresh those facts.
M.epoch = vim.fn.sha256(tostring(uv.hrtime()))
local ignore = { ['.gitignore'] = true, ['.ignore'] = true, ['.rgignore'] = true }

function M.stamp(stat)
  if not stat then return '-' end
  return table.concat(
    { stat.dev, stat.ino, stat.size, stat.mtime.sec, stat.mtime.nsec, stat.ctime.sec, stat.ctime.nsec },
    ':'
  )
end

local function close(entry)
  for _, watcher in pairs(entry.watchers) do
    if not watcher:is_closing() then watcher:close() end
  end
  entry.watchers = {}
end

function M.forget(root)
  for key, entry in pairs(states) do
    if not root or entry.root == root then
      entry.closed, states[key] = true, nil
      close(entry)
    end
  end
end

local function acquire(project, rg)
  local key = vim.json.encode({ project.root, project.exclude, rg })
  tick = tick + 1
  local entry = states[key]
  if not entry then
    if vim.tbl_count(states) >= 4 then
      local oldest
      for k, item in pairs(states) do
        if not oldest or item.used < states[oldest].used then oldest = k end
      end
      close(states[oldest])
      states[oldest].closed, states[oldest] = true, nil
    end
    entry = { root = project.root, watchers = {}, negative = {}, semantic = {} }
    states[key] = entry
  end
  entry.used = tick
  project.inventory = entry
  return entry
end

local function watch(entry, path)
  if entry.closed or entry.watchers[path] or entry.count >= 128 then return end
  local watcher = uv.new_fs_event()
  if not watcher then return end
  local ok = watcher:start(path, {}, function(err, name, events)
    if err or not name or events.rename or ignore[name] then entry.changed = true end
  end)
  if not ok then return watcher:close() end
  watcher:unref()
  entry.watchers[path] = watcher
  entry.count = entry.count + 1
end

-- Check directory identities even with notifications. A rename can happen
-- immediately before the next query, before libuv has delivered its event.
local function reusable(project, entry)
  if not entry.names or entry.changed then return false end
  for path, stamp in pairs(entry.dirs) do
    if M.stamp(uv.fs_lstat(path)) ~= stamp or uv.fs_realpath(path) ~= path then return false end
    project:checkpoint()
  end
  for path, before in pairs(entry.rules) do
    if M.stamp(uv.fs_lstat(path)) ~= before then return false end
  end
  return not entry.changed
end

function M.current(project)
  local entry = project.inventory
  return entry and not entry.closed and project.directory_index == entry.names and reusable(project, entry)
end

-- Record empty directories too. A new file deep in a formerly empty subtree
-- need not change the timestamp of any directory in an rg --files listing.
local function scan(project, entry, rel, names, dirs, rules)
  local path = scope.directory(project.root, rel, project.exclude)
  if not path then return end
  local scan_dir = uv.fs_scandir(path)
  if not scan_dir then return end
  dirs[path] = M.stamp(uv.fs_lstat(path))
  watch(entry, path)
  while true do
    local base, kind = uv.fs_scandir_next(scan_dir)
    if not base then break end
    local name = rel == '' and base or rel .. '/' .. base
    if ignore[base] then
      local rule = vim.fs.joinpath(path, base)
      rules[rule] = M.stamp(uv.fs_lstat(rule))
    end
    if
      (kind == 'directory' or names and kind == 'file')
      and not scope.excluded(name, project.exclude)
      and not scope.ignored(project.root, name .. (kind == 'directory' and '/' or ''), project.rules, false, true)
    then
      if kind == 'directory' then
        scan(project, entry, name, names, dirs, rules)
      else
        names[name] = true
      end
    end
    project:checkpoint()
  end
end

function M.read(project)
  local rg = vim.fn.executable('rg') == 1
  local entry = acquire(project, rg)
  if reusable(project, entry) then
    project.stats.inventory_hits = project.stats.inventory_hits + 1
    project.directory_index = entry.names
    return vim.tbl_extend('force', {}, entry.names), entry.has_rg
  end
  project.stats.scans = project.stats.scans + 1
  local names, dirs, rules = {}, {}, {}
  local output, code
  if rg then output, code = project:rg({ '--files' }) end
  local has_rg = output ~= nil and (code == 0 or code == 1)
  if has_rg then
    for name in output:gmatch('[^%z]+') do
      if not scope.excluded(name, project.exclude) then names[name] = true end
      project:checkpoint()
    end
  end
  close(entry)
  entry.count, entry.changed = 0, false
  scan(project, entry, '', not has_rg and names or nil, dirs, rules)
  local git_exclude = vim.fs.joinpath(project.root, '.git', 'info', 'exclude')
  rules[git_exclude] = M.stamp(uv.fs_lstat(git_exclude))
  entry.dirs, entry.rules, entry.has_rg = dirs, rules, has_rg
  entry.names = vim.tbl_extend('force', {}, names)
  project.directory_index = entry.names
  return names, has_rg
end

function M.git_version(project)
  if not project.git then return end
  local stamps = {}
  for _, path in ipairs({ 'index', 'HEAD', 'packed-refs', 'logs/HEAD' }) do
    stamps[#stamps + 1] = M.stamp(uv.fs_lstat(project.root .. '/.git/' .. path))
  end
  return vim.fn.sha256(table.concat(stamps, '\0'))
end

-- Fingerprint membership and source revisions, not just the filenames.
-- A loaded buffer supersedes every filesystem version of the same source.
function M.version(project)
  local versions, parts = {}, { project.policy }
  for _, name in ipairs(project.files) do
    local buf = project.live[name]
    local version
    if buf and vim.api.nvim_buf_is_loaded(buf) then
      version = 'b:' .. buf .. ':' .. vim.api.nvim_buf_get_changedtick(buf)
    else
      version = M.stamp(uv.fs_lstat(vim.fs.joinpath(project.root, name)))
    end
    versions[name] = version
    parts[#parts + 1] = name .. '\0' .. (buf and M.epoch or '') .. version
    project:checkpoint()
  end
  project.git_revision = M.git_version(project)
  if project.git_revision then parts[#parts + 1] = project.git_revision end
  project.versions = versions
  project.revision = vim.fn.sha256(table.concat(parts, '\0'))
  local entry = project.inventory
  if entry.revision ~= project.revision then
    entry.negative, entry.semantic = {}, {}
    entry.revision = project.revision
  end
end

return M
