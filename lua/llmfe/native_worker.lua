local uv = vim.uv
local scope = require('llmfe.scope')
local collect = require('llmfe.native_delta')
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

local function record(info)
  return { key = stamp(info), mode = bit.band(info.mode, 511), ino = info.ino, size = info.size }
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

local function manifest(s, options)
  local names, explicit = sources(s, options)
  local state_dir = vim.fn.stdpath('state') .. '/llmfe'
  local state_real = uv.fs_realpath(state_dir)
  local live_policy = next(s.policies) ~= nil
  local function register(name)
    local path = s.root .. '/' .. name
    local raw = options.overlays[name]
    if raw == false or scope.excluded(name, s.exclude) or scope.within(state_dir, path)
        or (state_real and scope.within(state_real, path)) then return end
    if live_policy and not explicit[name] and scope.ignored(s.root, name, s.rules, false, true, s.policies) then
      return
    end
    local info = uv.fs_lstat(path)
    if info and info.type ~= 'file' then return end
    if not info and not raw then return end
    local file
    if raw then
      if not files.permitted(s.root, path, s.exclude, not info) then return end
      local overlay = s.dirty .. '/' .. name
      files.create(overlay, raw, 384)
      file = record(assert(uv.fs_lstat(overlay)))
      file.overlay = true
      file.mode = info and bit.band(info.mode, 511) or 420
      s.overlay_bytes = s.overlay_bytes + #raw
    else
      file = record(info)
    end
    s.original[name], s.stamps[name] = file, raw and stamp(info) or file.key
    local parent = name:match('^(.+)/')
    while parent and not s.parents[parent] do
      s.parents[parent] = true
      parent = parent:match('^(.+)/')
    end
  end
  for name in pairs(names) do register(name) end
  return explicit
end

local function overlay(s, command)
  local output, exited = '', nil
  s.holder = vim.system(command, {
    cwd = '/',
    clear_env = true,
    env = { PATH = '/usr/bin:/bin' },
    stdin = true,
    stdout = function(_, data)
      if data then output = output .. data end
    end,
  }, function(result) exited = result end)
  while not output:find('\n') and not exited do
    vim.wait(1000, function() return output:find('\n') or exited end, 1)
  end
  if exited then error('Bubblewrap OverlayFS unavailable ' .. vim.trim(exited.stderr or ''), 0) end
  local pid = tonumber(output)
  if not pid then error('Bubblewrap OverlayFS mount failed', 0) end
  s.path = '/proc/' .. pid .. '/root' .. s.private .. '/project'
  local info = uv.fs_statfs(s.path)
  if not info or info.type ~= 0x794c7630 then error('Bubblewrap OverlayFS mount unavailable', 0) end
  return pid
end

local function cleanup(s)
  if s.unwatch then pcall(s.unwatch) end
  if s.holder and not s.holder:is_closing() then
    s.holder:write(nil)
    s.holder:wait()
  end
  if s.filter then s.filter.close() end
  uv.fs_chmod(s.private .. '/work/work', 448)
  local info = uv.fs_lstat(s.base)
  if not info or info.dev == uv.fs_lstat(s.private).dev then vim.fn.delete(s.private, 'rf') end
end

function actions.open(options)
  local s, private = state, options.private
  s.root, s.private = options.root, private
  s.base, s.dirty, s.upper = private .. '/base', private .. '/dirty', private .. '/upper'
  s.exclude, s.patch = options.exclude, private .. '/diff/changes.patch'
  s.policies, s.rules, s.written = options.policies, {}, {}
  s.original, s.stamps, s.locked, s.cache, s.changes, s.serial = {}, {}, {}, {}, {}, 0
  s.parents, s.overlay_bytes = {}, 0
  vim.api.nvim_create_autocmd('VimLeavePre', { once = true, callback = function() cleanup(s) end })
  for _, path in ipairs({ s.base, s.dirty, s.upper, private .. '/work', private .. '/diff' }) do
    assert(uv.fs_mkdir(path, 448))
  end
  files.write(s.patch, '', 384)
  progress(options.progress, 'scanning', 'workspace')
  local filter = require('llmfe.native_filter')
  filter.prepare(s)
  local explicit = manifest(s, options)
  progress(options.progress, 'mounting', 'workspace')
  s.filter = filter.mount(s)
  for name in pairs(explicit) do
    if not uv.fs_lstat(s.base .. '/' .. name) then
      if s.locked[name] then error('unavailable reference ' .. name, 0) end
      s.stamps[name] = nil
    end
  end
  local keeper = overlay(s, options.command)
  return {
    keeper = keeper, path = s.path, stamps = s.stamps,
    metrics = { read_bytes = s.filter.bytes(), copied_bytes = s.overlay_bytes, changed_files = 0 },
  }
end

function actions.evidence(requests)
  return require('llmfe.native.evidence').resolve(state, requests)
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
  local before, after = old and old.raw or '', current and current.raw or ''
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

local function refresh(final)
  local s = state
  local paths = s.take and s.take()
  if s.rescan or final then paths = nil end
  s.rescan = true
  local changed = collect(s, allowed, paths, final)
  s.rescan = nil
  if changed then s.pending_delta = true end
  return changed
end

function actions.watch(request)
  if state.unwatch then state.unwatch() end
  state.unwatch, state.take = nil, nil
  if request.id then
    state.unwatch, state.take = require('llmfe.native_watch')(state.upper, allowed, function()
      local ok, changed = pcall(refresh)
      if ok and not changed then return end
      vim.rpcnotify(
        1,
        'nvim_exec_lua',
        [[require('llmfe.native_workspace').changed(...)]],
        { request.worker, request.id }
      )
    end)
  end
  return true
end

local function unique(paths, files_by_path)
  local by_mode = {}
  for name in pairs(paths) do
    local file = files_by_path[name]
    local index = by_mode[file.mode] or {}
    index[file.raw] = index[file.raw] == nil and name or false
    by_mode[file.mode] = index
  end
  return by_mode
end

local function renames(s, removed, additions)
  local paired = {}
  if not next(removed) or not next(additions) then return paired end
  local targets = unique(additions, s.cache)
  for mode, sources in pairs(unique(removed, s.original)) do
    local destinations = targets[mode]
    if destinations then
      for raw, source in pairs(sources) do
        local dest = destinations[raw]
        if source and dest then
          paired[source], additions[dest] = dest, nil
        end
      end
    end
  end
  return paired
end

local function patch(entry)
  local op = entry.op
  local a, b = 'a/' .. op.path, 'b/' .. (op.to or op.path)
  local parts = { 'diff --git ' .. a .. ' ' .. b .. '\n' }
  if op.to then
    parts[#parts + 1] = 'similarity index 100%\nrename from ' .. op.path .. '\nrename to ' .. op.to .. '\n'
  elseif op.new then
    parts[#parts + 1] = ('new file mode 100%03o\n'):format(op.mode)
    a = '/dev/null'
  elseif op.kind == 'delete' then
    parts[#parts + 1] = ('deleted file mode 100%03o\n'):format(op.old_mode)
    b = '/dev/null'
  elseif op.mode ~= op.old_mode then
    parts[#parts + 1] = ('old mode 100%03o\nnew mode 100%03o\n'):format(op.old_mode, op.mode)
  end
  if op.binary then
    parts[#parts + 1] = 'Binary files ' .. a .. ' and ' .. b .. ' differ\n'
  elseif op.kind == 'text' or op.kind == 'delete' then
    local before = op.new and '' or state.original[op.path].raw
    local after = entry.file and entry.file.raw or ''
    local diff = vim.text.diff(before, after, { ctxlen = 3 })
    if diff ~= '' then
      parts[#parts + 1] = '--- ' .. a .. '\n+++ ' .. b .. '\n'
      parts[#parts + 1] = diff
    end
  end
  return table.concat(parts)
end

local function publish(s, entries, paths)
  local chunks, size = {}, 0
  for i, name in ipairs(paths) do
    local entry = entries[name]
    entry.patch = entry.patch or patch(entry)
    chunks[i], size = entry.patch, size + #entry.patch
  end
  local fd, tmp = uv.fs_mkstemp(s.private .. '/patch-XXXXXX')
  assert(fd, tmp)
  local written = size == 0 or uv.fs_write(fd, chunks, 0) == size
  uv.fs_close(fd)
  if not written or not uv.fs_rename(tmp, s.patch) then
    uv.fs_unlink(tmp)
    error('workspace patch unavailable', 0)
  end
end

local function result(s, add)
  return {
    add = add,
    order = s.order or {},
    metrics = {
      read_bytes = s.filter.bytes(),
      copied_bytes = s.overlay_bytes + (s.rollback_bytes or 0) + (s.upper_bytes or 0),
      changed_files = s.changed_files or 0,
    },
  }
end

function actions.scan(request)
  local s = state
  refresh(request.final)
  if not s.pending_delta then return result(s, {}) end
  local current, removed, additions = s.cache, {}, {}
  s.upper_bytes = 0
  for name, file in pairs(current) do
    if file then
      s.upper_bytes = s.upper_bytes + file.size
      if not s.original[name] then additions[name] = true end
    else
      removed[name] = true
    end
  end
  local paired = renames(s, removed, additions)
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
    if not op then return end
    next_changes[name] = { op = insert(op), file = file, to = dest }
    if op.kind == 'text' or op.kind == 'binary' then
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
  for name, file in pairs(current) do
    local dest = paired[name]
    if dest then
      change(name, dest, current[dest])
    elseif s.original[name] or additions[name] then
      change(name, nil, file or nil)
    end
  end
  local names = vim.tbl_keys(next_changes)
  table.sort(names)
  for _, name in ipairs(names) do
    order[#order + 1] = next_changes[name].op.id
    local mode = next_changes[name].mode
    if mode then order[#order + 1] = mode.id end
  end
  if #add > 0 or #names ~= s.changed_files then publish(s, next_changes, names) end
  s.order, s.changed_files, s.changes, s.pending_delta = order, #names, next_changes, false
  return result(s, add)
end

function actions.syntax()
  local changes = {}
  for _, entry in pairs(state.changes) do
    changes[#changes + 1] = entry.op
  end
  table.sort(changes, function(a, b) return a.path < b.path end)
  return require('llmfe.native.checks').syntax(changes)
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
        files.at(s.upper, op.to or name, false, function(path)
          if stamp(uv.fs_lstat(path)) ~= entry.file.upper_key then error('stale operation', 0) end
        end)
      end
      if op.to or op.kind == 'delete' then
        local _, _, status = uv.fs_lstat(s.path .. '/' .. name)
        if status ~= 'ENOENT' then error('stale operation', 0) end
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
