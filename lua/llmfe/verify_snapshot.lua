local uv = vim.uv
local scope = require('llmfe.scope')
local Project = require('llmfe.project')
local stamp_source = require('llmfe.inventory').stamp
local M = {}

-- Hints, never an allowlist. A project file cannot grant permission to run a check.
local actions = {
  test = 'test', tests = 'test', check = 'test', verify = 'test', spec = 'test',
  bench = 'benchmark', benchmark = 'benchmark', benchmarks = 'benchmark',
  lint = 'lint', build = 'build', compile = 'build', all = 'build',
  analyze = 'analysis', analyse = 'analysis', analysis = 'analysis', typecheck = 'analysis',
}
local manifests = {
  ['package.json'] = true, ['taskfile.yml'] = true, ['taskfile.yaml'] = true,
  makefile = true, gnumakefile = true, justfile = true, ['.justfile'] = true,
}

function M.discover(view)
  local results = {}
  for _, path in ipairs(view.files) do
    local name = vim.fs.basename(path):lower()
    local action = actions[name:match('^%a+')]
    if action then
      if view:validate(path) then
        results[#results + 1] = { path = path, line = 1, kind = action }
      end
    elseif manifests[name] or path:find('/workflows/', 1, true) then
      -- A private or binary line anywhere invalidates the entire manifest.
      local hints = {}
      local valid = view:lines(path, function(line, row)
        local target = line:match('^ *["\']?(%a[%w_%-:]*)["\']?%s*[:=]')
        local kind = target and actions[target:match('^%a+'):lower()]
        if kind then hints[#hints + 1] = { path = path, line = row, kind = kind, target = target } end
      end)
      if valid then vim.list_extend(results, hints) end
    end
    view:checkpoint()
  end
  return results
end

local bom = '\239\187\191'
local function render(text, prefix, newline, eol)
  if newline ~= '\n' then text = text:gsub('\n', newline) end
  return prefix .. text .. (eol and newline or '')
end

local function encoded(text, format)
  local sep = ({ dos = '\r\n', mac = '\r' })[format.fileformat] or '\n'
  return render(text, format.bomb and bom or '', sep, format.eol)
end

-- The editor and patch validator work in logical lines. Preserve executable
-- mode, BOM, CRLF and missing terminal newlines in the executable snapshot.
local function contents(view, src, stat, change)
  local text, raw, prefix, newline, eol
  if src.buf then
    local reason
    text, reason = scope.read(src.path, src.absent)
    if not text then return nil, reason end
    local options = vim.bo[src.buf]
    prefix = options.bomb and bom or ''
    newline = ({ dos = '\r\n', mac = '\r' })[options.fileformat] or '\n'
    eol = options.endofline and (text ~= '' or src.size > 0)
    raw = render(text, prefix, newline, eol)
  else
    if not stat or stat.type ~= 'file' then return nil, 'stale' end
    local flags = uv.constants.O_RDONLY + (uv.constants.O_NONBLOCK or 0) + (uv.constants.O_NOFOLLOW or 0)
    local fd = uv.fs_open(src.path, flags, 0)
    if not fd then return nil, 'read' end
    local info = uv.fs_fstat(fd)
    if not info or info.type ~= 'file' or stamp_source(info) ~= src.key then
      uv.fs_close(fd)
      return nil, 'stale'
    end
    raw = coroutine.yield(function(resume)
      local request
      local function cancel() pcall(uv.cancel, request) end
      local function close(_, data)
        view.cancel[cancel] = nil
        uv.fs_close(fd)
        resume(data)
      end
      request = uv.fs_read(fd, src.size + 1, 0, close)
      if request then view.cancel[cancel] = true else close() end
    end)
    if not raw or #raw ~= src.size then return nil, 'stale' end
    if uv.fs_realpath(src.path) ~= src.path or stamp_source(uv.fs_lstat(src.path)) ~= src.key then
      return nil, 'stale'
    end
    if not scope.is_text(raw) then return nil, 'binary' end
    prefix = raw:sub(1, 3) == bom and bom or ''
    newline = raw:find('\r\n', 1, true) and '\r\n' or '\n'
    eol = raw:sub(-1) == '\n'
    text = raw:sub(#prefix + 1):gsub('\r\n', '\n'):gsub('\n$', '')
  end
  if Project.sensitive(raw) then return nil, 'excluded' end
  if not change then return raw, raw end
  if change.applied then
    if text ~= change.after then return nil, 'stale' end
    if change.format and raw ~= encoded(text, change.format) then return nil, 'stale' end
    if change.old_format then return encoded(change.before or '', change.old_format), raw end
    return render(change.before or '', prefix, newline, eol), raw
  end
  if text ~= change.before then return nil, 'stale' end
  return raw, render(change.after, prefix, newline, eol or text == '' and change.after ~= '')
end

local function stamp(src, stat)
  if not src then return '-' end
  local opt = src.buf and vim.bo[src.buf]
  return table.concat({
    src.key, stat and stat.mode or 0, opt and stamp_source(stat) or '', opt and opt.fileformat or '',
    opt and opt.bomb and 1 or 0, opt and opt.endofline and 1 or 0,
  }, ':')
end
M.stamp = stamp

-- Read all permitted files before invoking any verifier. An incomplete
-- snapshot must never produce a passing result.
function M.capture(view, files, limit, policy)
  if not view:index() then return nil, 'index' end
  if policy and view.policy ~= policy then return nil, 'stale' end
  local changes, added = {}, {}
  for _, file in ipairs(files) do
    local name = file.path
    if
      scope.excluded(name, view.exclude) or changes[name] or not scope.is_text(file.after)
      or Project.sensitive(file.after) or Project.sensitive(file.before or '')
    then return nil, 'excluded' end
    if file.new and not file.applied then
      local target = { kind = 'new', relative = name, path = vim.fs.joinpath(view.root, name) }
      if view.names[name] or not view:authorize({ target }, true) then return nil, 'stale' end
      added[#added + 1] = target
    elseif not view.names[name] then
      return nil, 'stale'
    end
    changes[name] = file
  end

  local snapshot = { policy = view.policy, added = added, stamps = {}, allowed = {}, count = #view.files }
  local before, after, bytes = {}, {}, 0
  local function append(path, raw, updated, executable)
    bytes = bytes + math.max(raw and #raw or 0, #updated) + #path + 16
    if bytes > limit then return false end
    snapshot.allowed[path] = true
    if raw then before[#before + 1] = { path, raw, executable } end
    after[#after + 1] = { path, updated, executable }
    return true
  end
  for _, name in ipairs(view.files) do
    local src = view:locate(name)
    local stat = src and uv.fs_lstat(src.path)
    snapshot.stamps[name] = stamp(src, stat)
    if src then
      if src.size > limit then return nil, 'snapshot_size' end
      local raw, updated = contents(view, src, stat, changes[name])
      if raw then
        local exec = stat and bit.band(stat.mode, 73) ~= 0 or false
        if changes[name] and changes[name].new then raw = nil end
        if not append(name, raw, updated, exec) then return nil, 'snapshot_size' end
      elseif changes[name] or (updated ~= 'excluded' and updated ~= 'binary') then
        return nil, updated
      end
    elseif changes[name] then
      return nil, 'stale'
    end
    view:checkpoint()
  end
  for _, target in ipairs(added) do
    local path = target.relative
    local text = changes[path].after
    if not append(path, nil, text .. (text ~= '' and '\n' or ''), false) then return nil, 'snapshot_size' end
  end
  if #added > 0 then table.sort(after, function(a, b) return a[1] < b[1] end) end
  for side, data in pairs({ before = before, after = after }) do
    local payload = vim.json.encode(data)
    snapshot[side] = { payload = payload, fingerprint = vim.fn.sha256(payload) }
    view:checkpoint()
  end
  return snapshot
end

function M.current(view, snapshot, observe)
  if not view:index() or view.policy ~= snapshot.policy or #view.files ~= snapshot.count then return false end
  if #snapshot.added > 0 and not view:authorize(snapshot.added, true) then return false end
  if observe and not observe(view) then return false end
  for _, name in ipairs(view.files) do
    local src = view:locate(name)
    if snapshot.stamps[name] ~= stamp(src, src and uv.fs_lstat(src.path)) then return false end
    view:checkpoint()
  end
  return true
end

return M
