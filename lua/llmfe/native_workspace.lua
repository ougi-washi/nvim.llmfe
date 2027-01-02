local api, uv = vim.api, vim.uv
local scope = require('llmfe.scope')
local stamp = require('llmfe.inventory').stamp
local isolate = require('llmfe.native_isolate')
local files = require('llmfe.native_files')
local module = vim.fs.dirname(uv.fs_realpath(debug.getinfo(1, 'S').source:sub(2)))
local Workspace = {}
Workspace.__index = Workspace
local workers = {}
local policy = { ['.gitignore'] = true, ['.ignore'] = true, ['.rgignore'] = true }

-- Wrap loading too. A missing worker module must report an error instead
-- of leaving a live embedded child with a request that never completes.
local dispatch = [=[
local worker, id, method, payload = ...
local ok, value = pcall(function() return require('llmfe.native_worker')[method](payload) end)
vim.rpcnotify(1, 'nvim_exec_lua', [[require('llmfe.native_workspace').receive(...)]],
  { worker, id, not ok and tostring(value) or false, ok and value or false })
]=]

local function capture(self, unnamed, targets)
  local overlays, explicit, rules, policies = {}, {}, {}, {}
  for _, name in ipairs(targets) do
    explicit[name] = true
  end
  for _, name in ipairs(self.readonly_paths) do
    explicit[name] = true
  end
  if unnamed then explicit[unnamed.path] = true end
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
      local source = api.nvim_buf_get_name(buf)
      local name = scope.relative(self.root, source)
      if unnamed and unnamed.buf == buf and source == '' then name = unnamed.path end
      -- Keep live rules private even if a wildcard hides the policy file
      -- itself. Only the scoped inventory decides what reaches the model.
      if name and policy[vim.fs.basename(name)] and vim.bo[buf].modified then
        policies[source] = scope.read(source, not uv.fs_lstat(source), buf) or false
      end
      if
        name
        and not scope.excluded(name, self.exclude)
        and (explicit[name] or not scope.ignored(self.root, name, rules, false, true))
      then
        local path, opt = self.root .. '/' .. name, vim.bo[buf]
        local info = uv.fs_lstat(path)
        if source == '' and info then error('unnamed buffer target exists', 0) end
        -- A deleted or moved file can leave a clean named buffer. Only
        -- intentional unsaved edits and explicit inputs can add a file.
        if
          (info or explicit[name] or opt.modified)
          and files.permitted(self.root, path, self.exclude, not info)
        then
          local live = { buf = buf, tick = api.nvim_buf_get_changedtick(buf), modified = opt.modified }
          self.live[name] = live
          -- Reading clean files in the worker avoids serializing every
          -- line of a large, already open project through the UI thread.
          if opt.modified or not info then
            local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
            local sep = ({ dos = '\r\n', mac = '\r' })[opt.fileformat] or '\n'
            local data = table.concat(lines, sep)
            local eol = opt.endofline and (data ~= '' or api.nvim_buf_get_offset(buf, #lines) > 0)
            if opt.binary or not scope.is_text(data) then
              overlays[name] = false
            else
              overlays[name] = (opt.bomb and '\239\187\191' or '') .. data .. (eol and sep or '')
            end
          end
        end
      end
    end
  end
  return overlays, policies
end

-- A confirmed disk operation has already succeeded. Follow it only in
-- the exact clean buffer seen at confirmation. A user can still type,
-- rename, lock or close that buffer while the worker is applying it.
local function synchronize(self, op, before, revision)
  if not before then return end
  local buf, path = before.buf, self.root .. '/' .. op.path
  if
    not api.nvim_buf_is_loaded(buf)
    or api.nvim_buf_get_name(buf) ~= path
    or api.nvim_buf_get_changedtick(buf) ~= before.tick
  then
    return
  end
  local opt = vim.bo[buf]
  if opt.buftype ~= '' or opt.modified or opt.readonly or not opt.modifiable then return end
  if stamp(uv.fs_lstat(path)) ~= revision then return end
  if op.kind == 'binary' then
    if not scope.allowed(self.root, path, self.exclude) then return end
    api.nvim_buf_call(buf, function()
      local view = vim.fn.winsaveview()
      vim.cmd('silent noautocmd keepalt keepjumps edit')
      vim.fn.winrestview(view)
    end)
    self.live[op.path] = { buf = buf, tick = api.nvim_buf_get_changedtick(buf), modified = false }
  elseif revision == '-' then
    if op.kind == 'rename' then
      local dest = self.root .. '/' .. op.to
      local info = uv.fs_lstat(dest)
      if
        info
        and before.disk
        and info.dev == before.disk.dev
        and info.ino == before.disk.ino
        and scope.allowed(self.root, dest, self.exclude)
        and not scope.loaded(dest)
      then
        api.nvim_buf_set_name(buf, dest)
        return
      end
    end
    if #vim.fn.win_findbuf(buf) == 0 then
      api.nvim_buf_delete(buf, { unload = true })
    else
      -- Keep all windows and their text. A visible deleted file becomes
      -- untitled, so a later :write cannot accidentally resurrect it.
      api.nvim_buf_set_name(buf, '')
    end
  end
end

local function shutdown(self, reason)
  if self.closed then return end
  self.closed, self.update = true, nil
  if self.probe and not self.probe:is_closing() then pcall(self.probe.kill, self.probe, 9) end
  if self.worker then
    workers[self.worker] = nil
    pcall(vim.fn.jobstop, self.worker)
  else
    vim.fn.delete(self.private, 'rf')
  end
  local pending = self.pending
  self.pending = {}
  if reason then
    for _, callback in pairs(pending) do
      callback(reason)
    end
  end
end

function Workspace:close() shutdown(self) end

local function advance(self, action, detail)
  if self.update then pcall(self.update, action, detail) end
  return not self.closed
end

function Workspace.progress(worker, action, detail)
  local self = workers[worker]
  if self then advance(self, action, detail) end
end

-- IDs let an older scan finish without invoking a cancelled continuation.
function Workspace.receive(worker, id, err, value)
  local self = workers[worker]
  if not self or not self.pending[id] then return end
  local cb = self.pending[id]
  self.pending[id] = nil
  cb(err or nil, value)
end

local function request(self, method, payload, done)
  if self.closed then return done('workspace closed') end
  self.sequence = self.sequence + 1
  local id = self.sequence
  self.pending[id] = done
  local ok =
    pcall(vim.rpcnotify, self.worker, 'nvim_exec_lua', dispatch, { self.worker, id, method, payload })
  if not ok then shutdown(self, 'workspace worker unavailable') end
end

function Workspace:wrap(argv, readonly)
  if self.closed then return nil, 'workspace closed' end
  return isolate.command(self, argv, readonly)
end

function Workspace:current(name)
  if self.closed or scope.excluded(name, self.exclude) then return false end
  local path = self.root .. '/' .. name
  local info, _, code = uv.fs_lstat(path)
  if not info and code ~= 'ENOENT' then return false end
  if (self.stamps[name] or '-') ~= stamp(info) then return false end
  return files.permitted(self.root, path, self.exclude, not info)
end

function Workspace.changed(worker, id)
  local self = workers[worker]
  if self and self.watch_id == id and self.notify then self.notify() end
end

function Workspace:watch(callback)
  local id = (self.watch_id or 0) + 1
  self.watch_id, self.notify = id, callback
  request(self, 'watch', { worker = self.worker, id = id }, function() end)
  return function()
    if self.watch_id ~= id or not self.notify then return end
    self.notify = nil
    if not self.closed then request(self, 'watch', {}, function() end) end
  end
end

function Workspace:scan(done, final)
  local cancelled = false
  request(self, 'scan', { final = final == true }, function(err, result)
    if err then
      if not cancelled then done(err) end
      return
    end
    self.metrics = result.metrics
    -- Only deltas cross the RPC channel. Every caller sees a full,
    -- sorted change set against the exact snapshot this task started on.
    local changes, by_id = {}, {}
    for _, item in ipairs(result.add) do
      self.changes[item.id] = item
    end
    for _, id in ipairs(result.order) do
      local item = self.changes[id]
      by_id[id], changes[#changes + 1] = item, vim.deepcopy(item)
    end
    self.changes = by_id
    if not cancelled then done(nil, changes) end
  end)
  return function() cancelled = true end
end

function Workspace:evidence(refs, done)
  local cancelled = false
  request(self, 'evidence', refs, function(err, result)
    if not cancelled then done(err, result) end
  end)
  return function() cancelled = true end
end

function Workspace:syntax(done)
  local cancelled = false
  request(self, 'syntax', {}, function(err, summary)
    if not cancelled then done(err, summary) end
  end)
  return function() cancelled = true end
end

function Workspace:written(name, buf)
  if self.closed or scope.excluded(name, self.exclude) or not api.nvim_buf_is_loaded(buf) then return end
  local path = self.root .. '/' .. name
  if
    api.nvim_buf_get_name(buf) ~= path
    or vim.bo[buf].modified
    or not scope.allowed(self.root, path, self.exclude)
  then
    return
  end
  local key = stamp(uv.fs_lstat(path))
  self.live[name] = { buf = buf, tick = api.nvim_buf_get_changedtick(buf), modified = false }
  self.stamps[name] = key
  request(self, 'written', { path = name, stamp = key }, function() end)
end

function Workspace:apply(op, done)
  local change = self.changes[op.id]
  if not change or self.applied[op.id] or change.kind == 'text' or not vim.deep_equal(change, op) then
    return done('stale operation')
  end
  if change.kind == 'mode' and change.new and not uv.fs_lstat(self.root .. '/' .. change.path) then
    return done((change.binary and 'approve ' or 'save ') .. change.path .. ' first')
  end
  local before
  for _, name in ipairs({ op.path, op.to }) do
    if not self:current(name) then return done('stale ' .. name) end
    local live = self.live[name]
    local buf = scope.loaded(self.root .. '/' .. name)
    local mode_only = change.kind == 'mode' and change.text
    if
      (
        not mode_only
        and live
        and (live.modified or live.buf ~= buf or api.nvim_buf_get_changedtick(buf) ~= live.tick)
      )
      or (buf and (vim.bo[buf].buftype ~= '' or (not mode_only and vim.bo[buf].modified) or vim.bo[buf].readonly or not vim.bo[buf].modifiable))
      or (name == op.to and buf)
    then
      return done('dirty ' .. name)
    end
    if buf and change.kind ~= 'mode' then
      before =
        { buf = buf, tick = api.nvim_buf_get_changedtick(buf), disk = uv.fs_lstat(self.root .. '/' .. name) }
    end
  end
  request(self, 'apply', op.id, function(err, revision)
    if not err then
      self.applied[op.id] = true
      if change.kind == 'mode' or change.kind == 'binary' then self.stamps[change.path] = revision end
      if not pcall(synchronize, self, change, before, revision) then
        vim.notify('LLMFE changed ' .. change.path .. ' on disk. Buffer refresh failed.', vim.log.levels.WARN)
      end
    end
    done(err)
  end)
end

function Workspace.open(options, done)
  local self
  local function begin()
    local root = options.root
    if
      not root
      or not isolate.valid_root(root)
      or uv.fs_realpath(root) ~= root
      or (uv.fs_stat(root) or {}).type ~= 'directory'
    then
      return done('invalid project root')
    end
    if uv.os_uname().sysname ~= 'Linux' or vim.fn.executable('/usr/bin/bwrap') == 0 then
      return done('Bubblewrap required')
    end
    if vim.fn.executable('/usr/bin/nsenter') == 0 then return done('Bubblewrap requires nsenter (util-linux)') end
    local private = uv.fs_mkdtemp('/tmp/llmfe-native-XXXXXX')
    if not private then return done('workspace directory unavailable') end
    self = setmetatable({
      root = root,
      mount = private .. '/project',
      base = private .. '/base',
      upper = private .. '/upper',
      diff = private .. '/diff',
      private = private,
      patch_name = private .. '/changes.patch',
      provider = options.provider,
      update = options.progress,
      live = {},
      readonly_paths = options.readonly_paths or {},
      exclude = options.exclude or {},
      sequence = 0,
      pending = {},
      changes = {},
      applied = {},
    }, Workspace)
    local function fail(err)
      self:close()
      done(err)
    end
    if not advance(self, 'reading', 'buffers') then return end
    local ok, overlays, policies = pcall(capture, self, options.unnamed, options.targets or {})
    if not ok then return fail(overlays) end
    local prepared, command, reason = pcall(isolate.overlay, self, options.executable)
    if not prepared then return fail('Bubblewrap configuration failed') end
    if not command then return fail(reason) end
    local started, worker = pcall(vim.fn.jobstart, {
      vim.v.progpath,
      '--headless',
      '--embed',
      '-u',
      'NONE',
      '-i',
      'NONE',
      '-n',
    }, {
      rpc = true,
      cwd = '/',
      on_exit = function()
        if uv.fs_lstat(private) then
          vim.system({
            '/usr/bin/sh', '-c',
            [[if grep -Fq " $1/base " /proc/self/mountinfo; then fusermount3 -uz "$1/base" || exit 1; fi
              chmod 700 "$1/work/work" 2>/dev/null
              exec rm --one-file-system -rf -- "$1"]],
            'cleanup', private,
          }, { cwd = '/', clear_env = true, env = { PATH = '/usr/bin:/bin' } })
        end
        if not self.closed and self.probe then return fail('workspace worker exited') end
        shutdown(self, 'workspace worker exited')
      end,
    })
    if not started or worker < 1 then return fail('workspace worker unavailable') end
    self.worker, workers[worker] = worker, self
    local ready = pcall(
      vim.rpcnotify,
      worker,
      'nvim_exec_lua',
      [[package.path = ... .. '/?.lua;' .. package.path]],
      { vim.fs.dirname(module) }
    )
    if not ready then return fail('workspace worker unavailable') end
    request(self, 'open', {
      root = root,
      private = private,
      command = command,
      progress = self.update and worker or nil,
      overlays = overlays,
      policies = policies,
      targets = options.targets or {},
      unnamed = options.unnamed and options.unnamed.path,
      exclude = self.exclude,
      readonly = self.readonly_paths,
    }, function(err, result)
      if err then return fail(err) end
      self.stamps, self.metrics = result.stamps, result.metrics
      self.keeper, self.path = result.keeper, result.path
      if not advance(self, 'checking', 'Bubblewrap') then return end
      self.update = nil
      local wrapped, cmd, reason = pcall(self.wrap, self, { '/usr/bin/true' })
      if not wrapped then return fail('Bubblewrap configuration failed') end
      if not cmd then return fail(reason) end
      local spawned, probe = pcall(
        vim.system,
        cmd,
        { cwd = '/' },
        vim.schedule_wrap(function(result)
          if self.closed then return end
          self.probe = nil
          if result.code ~= 0 then return fail('Bubblewrap unavailable ' .. vim.trim(result.stderr or '')) end
          done(nil, self)
        end)
      )
      if not spawned then return fail('Bubblewrap unavailable') end
      self.probe = probe
    end)
  end
  local cancelled = false
  vim.schedule(function()
    if not cancelled then begin() end
  end)
  return function()
    cancelled = true
    if self then self:close() end
  end
end

return Workspace
