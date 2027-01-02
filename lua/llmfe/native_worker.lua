-- Runs only in the workspace's clean headless child. All project-wide
-- traversal, content checks and diff construction stay off the editor loop.
local uv = vim.uv
local scope = require('llmfe.scope')
local sensitive = require('llmfe.project').sensitive_asset
local stamp = require('llmfe.inventory').stamp
local files = require('llmfe.native_files')
local actions, state = {}, {}
local bom = '\239\187\191'

local control = '[%z\1-\8\14-\31\127]'

local function run(argv, cwd, stdin)
  return vim
    .system(argv, {
      cwd = cwd,
      clear_env = true,
      stdin = stdin,
      env = {
        PATH = '/usr/bin:/bin',
        HOME = '/',
        LANG = 'C.UTF-8',
        GIT_CONFIG_NOSYSTEM = '1',
        GIT_CONFIG_GLOBAL = '/dev/null',
        GIT_TERMINAL_PROMPT = '0',
      },
    })
    :wait()
end

local function inventory(root, exclude)
  local names = {}
  if vim.fn.executable('/usr/bin/rg') == 0 then
    local rules = {}
    files.visit(
      root,
      function(name)
        return not scope.excluded(name, exclude) and not scope.ignored(root, name, rules, false, true)
      end,
      function(name) names[name] = true end,
      true
    )
    return names
  end
  local result = run({
    '/usr/bin/rg',
    '--files',
    '--no-config',
    '--null',
    '--hidden',
    '--no-follow',
    '--no-require-git',
    '--glob=!**/.git/**',
  }, root)
  if result.code ~= 0 and result.code ~= 1 then error('workspace inventory failed', 0) end
  for path in result.stdout:gmatch('[^%z]+') do
    names[path] = true
  end
  return names
end

local function sources(s, options)
  local names, explicit, unsaved = inventory(s.root, s.exclude), {}, {}
  for _, name in ipairs(options.targets) do
    explicit[name] = true
  end
  for _, name in ipairs(options.readonly) do
    explicit[name], s.locked[name] = true, true
  end
  if options.unnamed then explicit[options.unnamed] = true end
  -- A dirty buffer must not bring back a file omitted by the inventory.
  -- Only absent files need an extra Git check, including .git/info/exclude.
  for name in pairs(options.overlays) do
    if not names[name] and not explicit[name] and not uv.fs_lstat(s.root .. '/' .. name) then
      names[name], unsaved[#unsaved + 1] = true, name
    end
  end
  local git = s.root .. '/.git'
  if
    #unsaved > 0
    and vim.fn.executable('/usr/bin/git') == 1
    and ((uv.fs_lstat(git) or {}).type == 'file' or uv.fs_stat(git .. '/HEAD'))
  then
    local result = run({
      '/usr/bin/git',
      '-c',
      'core.fsmonitor=false',
      '-c',
      'core.hooksPath=/dev/null',
      '--no-optional-locks',
      'check-ignore',
      '-z',
      '--no-index',
      '--stdin',
    }, s.root, table.concat(unsaved, '\0') .. '\0')
    if result.code ~= 0 and result.code ~= 1 then error('workspace ignore check failed', 0) end
    for path in result.stdout:gmatch('[^%z]+') do
      names[path] = nil
    end
  end
  for name in pairs(explicit) do
    names[name] = true
  end
  return names, explicit
end

local function git_baseline(path)
  -- The host index, hooks, remotes and historical blobs may contain
  -- excluded material. A private baseline supports normal git status/diff.
  local function git(...)
    local result = run({
      '/usr/bin/git',
      '-c',
      'core.hooksPath=/dev/null',
      '-c',
      'core.autocrlf=false',
      '-c',
      'user.name=LLMFE',
      '-c',
      'user.email=llmfe@localhost',
      ...,
    }, path)
    if result.code ~= 0 then error('private git baseline failed', 0) end
  end
  git('init', '-q', '--template=')
  git('add', '-f', '--all')
  git('commit', '-q', '--allow-empty', '-m', 'Workspace at request start')
end

local function record(info)
  return { key = stamp(info), mode = bit.band(info.mode, 511), ino = info.ino, size = info.size }
end

local function snapshot(s, name, overlay)
  local path = s.root .. '/' .. name
  local info = uv.fs_lstat(path)
  if overlay == false or not files.permitted(s.root, path, s.exclude, not info and overlay ~= nil) then
    return
  end
  local key = stamp(info)
  local raw = overlay or files.at(s.root, name, false, function(file) return files.read(file, key) end)
  if sensitive(raw) then return end
  local mode = info and bit.band(info.mode, 511) or 420
  local src, dest = s.base .. '/' .. name, s.path .. '/' .. name
  files.create(src, raw, 384)
  local dir = vim.fs.dirname(dest)
  if not uv.fs_stat(dir) then vim.fn.mkdir(dir, 'p', 448) end
  assert(uv.fs_copyfile(src, dest, { ficlone = true }))
  assert(uv.fs_chmod(dest, mode))
  s.original[name], s.stamps[name] = record(assert(uv.fs_lstat(dest))), key
  -- A named target can deliberately be nested under an ignored folder.
  local parent = vim.fs.dirname(name)
  while parent and parent ~= '.' and not s.parents[parent] do
    s.parents[parent] = true
    parent = vim.fs.dirname(parent)
  end
  return #raw
end

local function progress(worker, action, detail)
  if worker then
    vim.rpcnotify(
      1,
      'nvim_exec_lua',
      [[require('llmfe.native_workspace').progress(...)]],
      { worker, action, detail }
    )
  end
end

local function size(bytes)
  if bytes < 1024 then return bytes .. ' B' end
  if bytes < 1048576 then return ('%.1f KiB'):format(bytes / 1024) end
  return ('%.1f MiB'):format(bytes / 1048576)
end

function actions.open(options)
  local s = state
  -- The parent's on_exit handles cancellation and worker failures. A
  -- disconnected embedded worker must also clean up if the editor dies.
  local private = options.private
  vim.api.nvim_create_autocmd('VimLeavePre', {
    once = true,
    callback = function()
      if s.unwatch then s.unwatch() end
      vim.fn.delete(private, 'rf')
    end,
  })
  s.root, s.base, s.path = options.root, options.private .. '/base', options.private .. '/project'
  s.exclude, s.patch, s.rules, s.written = options.exclude, options.private .. '/review.patch', {}, {}
  s.original, s.stamps, s.locked, s.cache, s.changes, s.serial = {}, {}, {}, {}, {}, 0
  s.parents = {}
  assert(uv.fs_mkdir(s.base, 448))
  assert(uv.fs_mkdir(s.path, 448))
  local worker = options.progress
  progress(worker, 'scanning', 'workspace')
  local names, explicit = sources(s, options)
  local checked, copied, bytes = 0, 0, 0
  local total, next_update
  if worker then
    total = vim.tbl_count(names)
    progress(worker, 'copying', '0/' .. total .. ' files')
    next_update = uv.hrtime() + 5e8
  end
  s.policies = options.policies
  local live_policy = next(s.policies) ~= nil
  -- Apply modified ignore files before copying project data. The original
  -- inventory still excludes files the disk policy has already hidden.
  for name in pairs(names) do
    if
      not scope.excluded(name, s.exclude)
      and (
        explicit[name]
        or not live_policy
        or not scope.ignored(s.root, name, s.rules, false, true, s.policies)
      )
    then
      local count = snapshot(s, name, options.overlays[name])
      if count then copied, bytes = copied + 1, bytes + count end
    end
    checked = checked + 1
    if worker and checked < total and uv.hrtime() >= next_update then
      progress(worker, 'copying', ('%d/%d files · %s'):format(checked, total, size(bytes)))
      next_update = uv.hrtime() + 5e8
    end
  end
  if worker then progress(worker, 'copied', ('%d files · %s'):format(copied, size(bytes))) end
  for name in pairs(s.locked) do
    if not s.original[name] then error('unavailable reference ' .. name, 0) end
  end
  if uv.fs_lstat(s.root .. '/.git') and vim.fn.executable('/usr/bin/git') == 1 then
    progress(worker, 'indexing', 'private Git')
    git_baseline(s.path)
  end
  return s.stamps
end

local function baseline(name)
  local path = state.base .. '/' .. name
  return files.read(path, stamp(uv.fs_lstat(path)))
end

-- Match Neovim's logical lines without losing the bytes needed to
-- distinguish an empty file, a final newline, DOS endings and a BOM.
local function decode(raw, op, prefix)
  if not scope.is_text(raw) or raw:find(control) then return end
  local has_bom = raw:sub(1, 3) == bom
  local text = has_bom and raw:sub(4) or raw
  local format, sep = 'unix', '\n'
  if text:find('\r\n', 1, true) then
    format, sep = 'dos', '\r\n'
    if text:gsub('\r\n', ''):find('\n', 1, true) then return end
  elseif text:find('\r', 1, true) and not text:find('\n', 1, true) then
    format, sep = 'mac', '\r'
  end
  local eol = text:sub(-#sep) == sep
  op[prefix .. 'fileformat'], op[prefix .. 'bomb'], op[prefix .. 'eol'] = format, has_bom, eol
  if eol then text = text:sub(1, -#sep - 1) end
  if format ~= 'unix' then text = text:gsub(sep, '\n') end
  return text
end

local function classify(name, dest, current)
  local old = state.original[name]
  local op = {
    path = name,
    to = dest,
    new = not old,
    stamp = state.stamps[name] or '-',
    old_mode = old and old.mode,
    mode = current and current.mode,
  }
  op.size = current and current.size or 0
  if dest then
    op.kind, op.fingerprint = 'rename', 'rename'
    return op
  end
  local before, after = old and baseline(name) or '', current and current.raw or ''
  if not current then
    op.kind, op.fingerprint = 'delete', 'delete'
    op.binary = not scope.is_text(before)
  elseif old and before == after then
    if op.mode == op.old_mode then return end
    op.kind, op.fingerprint = 'mode', 'mode'
  else
    op.before, op.after = decode(before, op, 'old_'), decode(after, op, '')
    if not op.before or not op.after then
      op.kind, op.before, op.after, op.binary = 'binary', nil, nil, true
      op.fingerprint = vim.fn.sha256(vim.base64.encode(after))
    else
      op.kind = 'text'
    end
  end
  return op
end

local function allowed(name)
  local s = state
  return s.original[name]
    or s.parents[name]
    or (
      not scope.excluded(name, s.exclude)
      and not scope.ignored(s.root, name, s.rules, false, true, s.policies)
    )
end

function actions.watch(request)
  if state.unwatch then state.unwatch() end
  state.unwatch, state.writing = nil, nil
  if request.id then
    state.unwatch, state.writing = require('llmfe.native_watch')(
      state.path,
      allowed,
      function()
        vim.rpcnotify(
          1,
          'nvim_exec_lua',
          [[require('llmfe.native_workspace').changed(...)]],
          { request.worker, request.id }
        )
      end
    )
  end
  return true
end

local function collect(s)
  local current, removed, additions = {}, {}, {}
  files.visit(s.path, allowed, function(name, path, stat)
    local original, cached = s.original[name], s.cache[name]
    local key = stamp(stat)
    if s.writing and s.writing(name, path, not original and not cached) then
      -- A close in another file must not mirror an open writer's
      -- truncation. The final scan runs after removing the watch.
      current[name] = cached or original
      if not current[name] then return end
    elseif original and original.key == key then
      current[name] = original
    elseif cached and cached.key == key then
      current[name] = cached
    else
      local file = record(stat)
      file.raw = files.read(path, key)
      if sensitive(file.raw) then error('excluded content ' .. name, 0) end
      if not original and not s.written[name] and uv.fs_lstat(s.root .. '/' .. name) then
        error('stale ' .. name, 0)
      end
      current[name] = file
    end
    if not original then additions[name] = true end
  end)
  for name, original in pairs(s.original) do
    if s.locked[name] and current[name] ~= original then error('reference changed ' .. name, 0) end
    if not current[name] then removed[name] = true end
  end
  s.cache = current
  return current, removed, additions
end

-- A displayed rename must never smuggle in edits or permissions. A move
-- with any other change becomes a reviewed addition and confirmed removal.
local function renames(s, current, removed, additions)
  local by_inode, paired = {}, {}
  if not next(removed) or not next(additions) then return paired end
  local function pair(source, dest)
    local old, new = s.original[source], current[dest]
    if old.mode == new.mode and old.size == new.size and baseline(source) == new.raw then
      paired[source], removed[source], additions[dest] = dest, nil, nil
    end
  end
  for name in pairs(removed) do
    by_inode[s.original[name].ino] = name
  end
  for name in pairs(additions) do
    local source = by_inode[current[name].ino]
    if source then pair(source, name) end
  end
  if next(removed) and next(additions) then
    local sources, destinations = {}, {}
    local function index(map, name, file, raw)
      if not file.digest then
        file.digest = file.mode .. ':' .. vim.fn.sha256(vim.base64.encode(raw or baseline(name)))
      end
      if map[file.digest] ~= nil then
        map[file.digest] = false
      else
        map[file.digest] = name
      end
    end
    for name in pairs(removed) do
      index(sources, name, s.original[name])
    end
    for name in pairs(additions) do
      index(destinations, name, current[name], current[name].raw)
    end
    for digest, source in pairs(sources) do
      local dest = destinations[digest]
      if source and dest then pair(source, dest) end
    end
  end
  return paired
end

function actions.scan()
  local s = state
  local current, removed, additions = collect(s)
  local paired = renames(s, current, removed, additions)
  local next_changes, order, add = {}, {}, {}
  local function insert(op)
    s.serial = s.serial + 1
    op.id = s.serial
    add[#add + 1] = op
    return op
  end
  local function change(name, dest, file)
    local old = s.changes[name]
    if old and old.file == file and old.to == dest then
      next_changes[name] = old
      return
    end
    local op = classify(name, dest, file)
    next_changes[name] = { op = op, file = file, to = dest }
    if op then insert(op) end
    if op and (op.kind == 'text' or op.kind == 'binary') then
      -- A new file starts owner-writable, with no execute, group-write
      -- or world-write permission. Existing bytes retain their disk mode.
      local initial = op.old_mode or bit.bor(384, bit.band(op.mode, 36))
      if op.mode == initial then return end
      next_changes[name].mode = insert({
        kind = 'mode',
        path = name,
        new = op.new,
        mode = op.mode,
        old_mode = initial,
        stamp = op.stamp,
        text = op.kind == 'text',
        binary = op.kind == 'binary',
        fingerprint = 'mode',
      })
    end
  end
  for name, original in pairs(s.original) do
    if paired[name] then
      change(name, paired[name], current[paired[name]])
    elseif current[name] ~= original then
      change(name, nil, current[name])
    end
  end
  for name in pairs(additions) do
    change(name, nil, current[name])
  end
  s.changes = next_changes
  local names = vim.tbl_keys(next_changes)
  table.sort(names)
  for _, name in ipairs(names) do
    local op = next_changes[name].op
    if op then order[#order + 1] = op.id end
    local mode = next_changes[name].mode
    if mode then order[#order + 1] = mode.id end
  end
  return { add = add, order = order }
end

function actions.syntax()
  local changes = {}
  for _, entry in pairs(state.changes) do
    if entry.op then changes[#changes + 1] = entry.op end
  end
  table.sort(changes, function(a, b) return a.path < b.path end)
  return require('llmfe.native.checks').syntax(changes)
end

function actions.review()
  local s, parts = state, {}
  local names = vim.tbl_keys(s.changes)
  table.sort(names)
  for _, name in ipairs(names) do
    local entry = s.changes[name]
    local op = entry.op
    if op then
      local a, b = 'a/' .. name, 'b/' .. (op.to or name)
      parts[#parts + 1] = 'diff --git ' .. a .. ' ' .. b .. '\n'
      if op.to then parts[#parts + 1] = 'rename from ' .. name .. '\nrename to ' .. op.to .. '\n' end
      if op.mode ~= op.old_mode then
        if op.old_mode then parts[#parts + 1] = ('old mode 100%03o\n'):format(op.old_mode) end
        if op.mode then parts[#parts + 1] = ('new mode 100%03o\n'):format(op.mode) end
      end
      if op.binary then
        parts[#parts + 1] = 'Binary files differ\n'
      elseif op.kind ~= 'mode' and op.kind ~= 'rename' then
        local before = op.new and '' or baseline(name)
        local after = entry.file and entry.file.raw or ''
        local diff = vim.text.diff(before, after, { ctxlen = 3 })
        if diff ~= '' then
          parts[#parts + 1] = '--- '
            .. (op.new and '/dev/null' or a)
            .. '\n+++ '
            .. (op.kind == 'delete' and '/dev/null' or b)
            .. '\n'
            .. diff
        end
      end
    end
  end
  uv.fs_unlink(s.patch)
  files.write(s.patch, table.concat(parts), 384)
  return true
end

function actions.written(saved)
  state.written[saved.path] = saved.stamp
  return true
end

function actions.apply(id)
  local s = state
  for name, entry in pairs(s.changes) do
    local op = entry.mode and entry.mode.id == id and entry.mode or entry.op
    if op and op.id == id and op.kind ~= 'text' then
      if entry.file then
        files.at(s.path, op.to or name, false, function(path)
          if stamp(uv.fs_lstat(path)) ~= entry.file.key then error('stale operation', 0) end
        end)
      end
      if (op.to or op.kind == 'delete') and uv.fs_lstat(s.path .. '/' .. name) then
        error('stale operation', 0)
      end
      local approved = vim.deepcopy(op)
      if entry.revision then
        approved.stamp = entry.revision
      elseif op.kind == 'mode' and not op.binary and s.written[name] then
        approved.stamp = s.written[name]
      end
      if op.kind == 'binary' and entry.mode and not entry.permission then
        approved.mode = entry.mode.old_mode
      end
      files.apply(s.root, approved, entry.file and entry.file.raw)
      if op.kind == 'mode' then entry.permission = true end
      entry.revision = stamp(uv.fs_lstat(s.root .. '/' .. name))
      return entry.revision
    end
  end
  error('stale operation', 0)
end

return actions
