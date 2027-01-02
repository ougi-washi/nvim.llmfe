-- A project is a cancellable view of a single edit's read permissions.
-- No background work between requests. Only verified source text is cached.
local api, uv = vim.api, vim.uv
local scope = require('llmfe.scope')
local inventory = require('llmfe.inventory')
local stamp = inventory.stamp
local Project = {}
Project.__index = Project
local M = {}
local cache, bytes, clock = {}, 0, 0
local max_cache, block = 8 * 1024 * 1024, 128 * 1024

function M.forget(root)
  inventory.forget(root)
  for path, item in pairs(cache) do
    if not root or item.root == root then
      bytes, cache[path] = bytes - #item.text, nil
    end
  end
end

local function remember(root, path, key, text)
  if cache[path] then bytes = bytes - #cache[path].text end
  clock = clock + 1
  cache[path] = { root = root, key = key, text = text, last = clock }
  bytes = bytes + #text
  while bytes > max_cache or vim.tbl_count(cache) > 512 do
    local oldest
    for name, item in pairs(cache) do
      if not oldest or item.last < cache[oldest].last then oldest = name end
    end
    bytes, cache[oldest] = bytes - #cache[oldest].text, nil
  end
end

function M.new(plan)
  return setmetatable({
    root = plan.root,
    source = plan.targets[1] and plan.targets[1].relative,
    exclude = plan.exclude or {},
    stats = { cache_hits = 0, cache_misses = 0, scans = 0, inventory_hits = 0, lsp_hits = 0, parsed = 0 },
    evidence = { resolved_symbols = {}, inspected_callers = {}, dependencies = {}, contracts = {}, unresolved = {} },
    cancel = {},
    checked = {},
    observed = {},
    documents = {},
    queries = {},
    jobs = {},
    handles = {},
    names = {},
    live = {},
    rules = {},
    files = {},
  }, Project)
end

-- rg only indexes files. Include empty directories when their parent is
-- explicitly listed. Never infer a directory from a blocked child.
function Project:empty_dirs(parent, known, add)
  local function scan(name)
    local path = scope.directory(self.root, name, self.exclude)
    if not path or (name ~= '' and scope.ignored(self.root, name .. '/', self.rules, false, true)) then
      return
    end
    return uv.fs_scandir(path)
  end
  local function empty(dir, top)
    local entries = scan(dir)
    if not entries then return end
    local first = true
    while true do
      local base, kind = uv.fs_scandir_next(entries)
      if not base then return first end
      first = false
      self:checkpoint()
      if kind == 'directory' then
        local name = dir == '' and base or dir .. '/' .. base
        if not known[name] and empty(name, false) then
          if not top or add({ path = name, directory = true }) then return true end
        end
      end
    end
  end
  empty(parent, true)
end

function Project:stop()
  self.stopped = true
  for fn in pairs(self.cancel) do fn() end
  self.cancel = {}
  for job in pairs(self.jobs) do
    if not job:is_closing() then pcall(job.kill, job, 15) end
  end
  for fd, pending in pairs(self.handles) do
    if not pending then uv.fs_close(fd) end
  end
  self.jobs, self.handles, self.documents = {}, {}, {}
end

-- Yield heavy work back to Neovim and allow independent lookups to overlap.
function Project:run(work, done)
  local co = coroutine.create(work)
  local function step(...)
    if self.stopped then return end
    self.slice = uv.hrtime()
    local ok, value, err, details = coroutine.resume(co, ...)
    if not ok then
      self.failure = value
      return done(nil, 'context')
    end
    if coroutine.status(co) == 'dead' then return done(value, err, details) end
    if value then
      value(vim.schedule_wrap(step))
    else
      -- Chaining scheduled callbacks can keep Neovim draining the same
      -- queue without polling for input, timers or cancellation.
      vim.defer_fn(step, 0)
    end
  end
  vim.schedule(step)
end

function Project:checkpoint()
  if uv.hrtime() - self.slice > 3500000 then coroutine.yield() end
end

function Project:process(argv, stdin, consume, environment)
  return coroutine.yield(function(resume)
    local job
    local ok, proc = pcall(vim.system, argv, {
      cwd = self.root,
      stdin = stdin,
      env = environment,
      clear_env = environment ~= nil,
      stdout = consume,
      stderr = false,
    }, function(result)
      if job then self.jobs[job] = nil end
      resume(result.stdout, result.code)
    end)
    if not ok then return resume(nil, -1) end
    job = proc
    self.jobs[job] = true
  end)
end

-- Derive an rg operand from a permitted file, never a raw query path.
-- The sorted inventory lets us skip absent and wholly excluded subtrees.
function Project:search_directory(prefix)
  if prefix == '' then return '.' end
  local dir = prefix .. '/'
  local first, last = 1, #self.files + 1
  while first < last do
    local mid = math.floor((first + last) / 2)
    if self.files[mid] < dir then first = mid + 1 else last = mid end
  end
  local file = self.files[first]
  if not file or not vim.startswith(file, dir) then return end
  local name = file:sub(1, #prefix)
  if scope.directory(self.root, name, self.exclude)
    and not scope.ignored(self.root, name .. '/', self.rules, false, true) then
    return './' .. name
  end
end

-- Literal patterns go over stdin, never in a shell or command line.
function Project:rg(args, input, consume)
  local cmd = {
    'rg',
    '--no-config',
    '--no-follow',
    '--hidden',
    '--no-require-git',
    '--null',
    '--glob=!**/.git/**',
    '--glob=!**/.env*',
  }
  for _, pattern in ipairs(self.exclude) do
    cmd[#cmd + 1] = '--glob=!' .. pattern
  end
  vim.list_extend(cmd, args)
  return self:process(cmd, input, consume)
end

local function read_policy(project)
  local policy = { vim.json.encode(project.exclude) }
  for _, name in ipairs(project.rule_names) do
    local path = vim.fs.joinpath(project.root, name)
    local source = scope.read(path, not uv.fs_lstat(path))
    policy[#policy + 1] = name .. ':' .. (source and vim.fn.sha256(source) or '-')
  end
  if project.git then
    policy[#policy + 1] = stamp(uv.fs_lstat(project.root .. '/.git/info/exclude'))
  end
  project.policy = vim.fn.sha256(table.concat(policy, '\0'))
end

-- A dispatch guard checks its actual inputs. Rebuilding the source version
-- table for a project-wide search is unnecessary when membership is stable.
function Project:recheck()
  if not inventory.current(self) then return self:index() end
  self.rules = {}
  read_policy(self)
  self.git_revision = inventory.git_version(self)
  return true
end

function Project:index()
  self.live, self.rules = {}, {}
  self.names, self.has_rg = inventory.read(self)
  local unsaved = {}
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' then
      local path = api.nvim_buf_get_name(buf)
      local name = scope.relative(self.root, path)
      if name and not scope.excluded(name, self.exclude) then
        if vim.bo[buf].binary then
          self.names[name] = nil
        elseif self.names[name] then
          self.live[name] = buf
        elseif
          scope.allowed(self.root, path, self.exclude, true)
          and not scope.ignored(self.root, name, self.rules, false, true)
        then
          self.names[name], self.live[name] = true, buf
          unsaved[#unsaved + 1] = name
        end
      end
    end
  end
  local git = vim.fn.executable('git') == 1
    and (uv.fs_stat(self.root .. '/.git/HEAD') or (uv.fs_lstat(self.root .. '/.git') or {}).type == 'file')
  self.git = not not git
  if git then
    local check = self.has_rg and unsaved or vim.tbl_keys(self.names)
    if #check > 0 then
      local denied, rc = self:process(
        { 'git', 'check-ignore', '-z', '--no-index', '--stdin' },
        table.concat(check, '\0') .. '\0'
      )
      if not denied or rc > 1 or rc < 0 then return nil, 'context' end
      for name in denied:gmatch('[^%z]+') do
        self.names[name], self.live[name] = nil, nil
      end
    end
  end
  self.files = vim.tbl_keys(self.names)
  self.stats.files = #self.files
  table.sort(self.files)
  self.rule_names = {}
  for _, name in ipairs(self.files) do
    if name:match('%.gitignore$') or name:match('%.ignore$') or name:match('%.rgignore$') then
      self.rule_names[#self.rule_names + 1] = name
    end
    self:checkpoint()
  end
  read_policy(self)
  inventory.version(self)
  return true
end

local printable = vim.lpeg.R('\9\13', ' \126', '\128\255') ^ 0 * -vim.lpeg.P(1)

-- This pure function also runs on libuv workers. Keep the input intact so
-- assignments split across lines are checked just like single-line ones.
local function secrets(text)
  if text:find('BEGIN ', 1, true) and text:find('BEGIN [A-Z ]*PRIVATE KEY')
    or text:find('://', 1, true) and text:find('://[^%s/:]+:[^%s/]+@') then return true end
  if text:find('gh', 1, true) or text:find('github_pat_', 1, true) or text:find('sk-', 1, true)
    or text:find('AKIA', 1, true) or text:find('xox', 1, true) then
    for _, prefix in ipairs({ 'gh[pousr]_', 'github_pat_', '%f[%w]sk%-', 'AKIA', 'xox[abprs]%-' }) do
      for value in text:gmatch(prefix .. '([%w_%-]+)') do
        if #value >= 16 then return true end
      end
    end
  end
  if not text:find(':', 1, true) and not text:find('=', 1, true) then return false end
  local secret_keys = { 'apikey', 'password', 'secret', 'accesstoken', 'authtoken', 'privatekey' }
  -- Anchor on token boundaries. Reattempting a greedy match at each byte
  -- of a long identifier would make validation quadratic.
  for name, value in text:gmatch([=[%f[%w_%-]([%w_%-]+)["']?%s*[:=]%s*["']?([^%s",'{};]+)]=]) do
    if #value >= 12 and value:match('^[%w_+%./=%-]+$') then
      local key = name:lower():gsub('[_%-]', '')
      for _, suffix in ipairs(secret_keys) do
        if key:sub(-#suffix) == suffix then return true end
      end
    end
  end
  return false
end

function M.sensitive(text, project)
  if not printable:match(text) then return true end
  if not project or #text <= block then return secrets(text) end
  local result = coroutine.yield(function(resume)
    local worker = uv.new_work(secrets, resume)
    if not worker:queue(text) then resume(true) end
  end)
  return result ~= false
end

local function asset_candidates()
  local l = vim.lpeg
  local id = l.R('az', 'AZ', '09') + l.S('_-')
  local space = l.R('\0\32') + l.S('\127')
  local url = l.P('://') * (1 - space - l.S('/:')) ^ 1 * ':' * (1 - space - l.S('/@')) ^ 0 * '@'
  local assignment = l.S(':=') * space ^ 0 * l.S([["']]) ^ -1 * (id + l.S('+./=')) ^ 12
  local token_start = l.S('gAsx')
  local marker = l.P('BEGIN') + url + assignment + token_start * id ^ 16
  local skip = (1 - l.S(':=B') - token_start) ^ 0
  return skip * (-marker * 1 * skip) ^ 0 * marker
end

local candidates
function M.sensitive_asset(raw)
  if printable:match(raw) then return secrets(raw) end
  candidates = candidates or asset_candidates()
  if not candidates:match(raw) then return false end
  return secrets((raw:gsub('[%z\1-\8\14-\31\127]', ' ')))
end

function Project:locate(name)
  if not self.names[name] or scope.ignored(self.root, name, self.rules, false, true) then
    return nil, 'excluded'
  end
  local path = vim.fs.joinpath(self.root, name)
  local buf = scope.loaded(path, self.live[name])
  local absent = buf and not uv.fs_lstat(path)
  local ok, err = scope.allowed(self.root, path, self.exclude, absent)
  if not ok then return nil, err end
  if buf then
    if vim.bo[buf].binary or vim.bo[buf].buftype ~= '' then return nil, 'binary' end
    return {
      path = path,
      buf = buf,
      absent = absent,
      size = api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf)),
      key = 'b:' .. buf .. ':' .. api.nvim_buf_get_changedtick(buf),
    }
  end
  local stat = uv.fs_lstat(path)
  if not stat or stat.type ~= 'file' then return nil, 'missing' end
  return { path = path, size = stat.size, key = stamp(stat) }
end

-- Stream larger files. Check the complete source before releasing any
-- excerpt, including trailing binary data. Never insert a file into Neovim.
local function stream(self, src, consume)
  if src.buf then
    local count = api.nvim_buf_line_count(src.buf)
    for first = 0, count - 1, 256 do
      local lines = api.nvim_buf_get_lines(src.buf, first, math.min(first + 256, count), true)
      for i, line in ipairs(lines) do
        if line:find('\n', 1, true) or not scope.is_text(line) or M.sensitive(line, self) then
          return nil, 'excluded'
        end
        consume(line, first + i)
      end
      self:checkpoint()
    end
    return true
  end
  local fd = uv.fs_open(src.path, uv.constants.O_RDONLY + (uv.constants.O_NONBLOCK or 0), 0)
  if not fd then return nil, 'read' end
  self.handles[fd] = false
  local function close(ok, err)
    self.handles[fd] = nil
    uv.fs_close(fd)
    return ok, err
  end
  local st = uv.fs_fstat(fd)
  if not st or st.type ~= 'file' or stamp(st) ~= src.key then return close(nil, 'stale') end
  local fragments, row = {}, 0
  local function join(last)
    if #fragments == 0 then return last end
    fragments[#fragments + 1] = last
    local line = table.concat(fragments)
    fragments = {}
    return line
  end
  for pos = 0, src.size - 1, block do
    local chunk = coroutine.yield(function(resume)
      self.handles[fd] = true
      local request = uv.fs_read(fd, block, pos, function(_, data)
        if self.stopped then
          uv.fs_close(fd)
          return
        end
        self.handles[fd] = false
        resume(data)
      end)
      if not request then
        self.handles[fd] = false
        resume(nil)
      end
    end)
    if not chunk or #chunk ~= math.min(block, src.size - pos) then return close(nil, 'stale') end
    if pos == 0 then chunk = chunk:gsub('^\239\187\191', '') end
    local data, start = chunk, 1
    while true do
      local stop = data:find('\n', start, true)
      if not stop then break end
      local line = join(data:sub(start, stop - 1)):gsub('\r$', '')
      if not scope.is_text(line) or M.sensitive(line, self) then return close(nil, 'excluded') end
      row = row + 1
      consume(line, row)
      start = stop + 1
    end
    if start <= #data then fragments[#fragments + 1] = data:sub(start) end
    self:checkpoint()
  end
  local tail = join('')
  if not scope.is_text(tail) or M.sensitive(tail, self) then return close(nil, 'excluded') end
  if tail ~= '' or row == 0 then consume(tail, row + 1) end
  return close(true)
end

function Project:lines(name, consume)
  local src, err = self:locate(name)
  if not src then return nil, err end
  if src.size > block then
    local ok, problem = stream(self, src, consume)
    if not ok then return nil, problem end
  else
    local cached = cache[src.path]
    local text
    if cached and cached.root == self.root and cached.key == src.key then
      self.stats.cache_hits = self.stats.cache_hits + 1
      clock = clock + 1
      cached.last = clock
      text = cached.text
    else
      self.stats.cache_misses = self.stats.cache_misses + 1
      text, err = scope.read(src.path, src.absent, src.buf)
      if not text then return nil, err end
      if M.sensitive(text) then return nil, 'excluded' end
      remember(self.root, src.path, src.key, text)
    end
    local row = 0
    for line in vim.gsplit(text, '\n', { plain = true }) do
      row = row + 1
      consume(line, row)
      if row % 256 == 0 then self:checkpoint() end
    end
  end
  local check = self:locate(name)
  if not check or check.key ~= src.key then return nil, 'stale' end
  self.checked[name] = src.key
  return true, nil, src
end

-- Recheck path permissions on every use. Avoid rescanning an entire unchanged
-- document on every follow-up, even if it is too large for the shared cache.
function Project:validate(name)
  local src, err = self:locate(name)
  if not src then return nil, err end
  if self.checked[name] == src.key then return true end
  return self:lines(name, function() end)
end

-- A short selection can be inside an otherwise private or binary file.
-- Validate the containing source even when discovery is disabled.
function Project:authorize(targets, indexed)
  local unchecked = {}
  for _, target in ipairs(targets) do
    local name = target.relative
    if name and name ~= '' then
      if scope.excluded(name, self.exclude) or scope.ignored(self.root, name, self.rules, false, true) then
        return nil, 'excluded'
      end
      if not indexed or target.kind == 'new' then unchecked[#unchecked + 1] = name end
      if target.kind ~= 'new' then
        if not indexed then self.names[name] = true end
        local ok, err = self:validate(name)
        if not ok then return nil, err end
      else
        local ok, err = scope.allowed(self.root, target.path, self.exclude, true)
        if not ok then return nil, err end
      end
    end
  end
  if
    #unchecked > 0
    and vim.fn.executable('git') == 1
    and (uv.fs_stat(self.root .. '/.git/HEAD') or (uv.fs_lstat(self.root .. '/.git') or {}).type == 'file')
  then
    local ignored, rc = self:process(
      { 'git', 'check-ignore', '-z', '--no-index', '--stdin' },
      table.concat(unchecked, '\0') .. '\0'
    )
    if not ignored or rc ~= 1 or #ignored > 0 then return nil, 'excluded' end
  end
  return true
end

-- One-based line ranges. A missing or zero count requests the entire tail.
-- An explicit byte offset must start on a UTF-8 boundary of the first line.
function Project:read(name, first, count, offset)
  local lines, more, invalid = {}
  local ok, err, src = self:lines(name, function(line, row)
    if more or row < first then return end
    if count and count > 0 and row - first >= count then
      more = row
      return
    end
    if row == first and offset and offset > 0 then
      if offset >= #line then invalid = true return end
      line = line:sub(offset + 1)
      if not scope.is_text(line) then invalid = true return end
    end
    lines[#lines + 1] = line
  end)
  if not ok then return nil, err end
  if invalid or #lines == 0 then return nil, 'range' end
  return self:describe({
    path = name,
    line = first,
    text = table.concat(lines, '\n'),
    next_line = more,
    offset = offset and offset > 0 and offset or nil,
  }, 'read', src)
end

-- A content fingerprint covers precisely the excerpt shown, even for a
-- partial UTF-8 line. A revision identifies its entire source at read time.
function Project:describe(part, relation, src)
  local key = src and src.key or self.versions and self.versions[part.path]
  part.last = part.line + select(2, part.text:gsub('\n', ''))
  part.fingerprint = vim.fn.sha256(part.text)
  part.revision = part.revision or (key and (key:match('^b:') and key or vim.fn.sha256(key))) or part.fingerprint
  part.relation = relation or part.relation or 'read'
  return part
end

-- Cache parsed documents by revision. Large files are streamed once and
-- retained only in the current investigation when a syntax query needs them.
function Project:document(name)
  local src = self:locate(name)
  if not src then return end
  local item = self.documents[name] or cache[src.path]
  if item and item.root == self.root and item.key == src.key then return item, src end
  self.documents[name] = nil
  if src.size > block then
    local lines = {}
    local ok, _, current = self:lines(name, function(line, row) lines[row] = line end)
    if not ok or current.key ~= src.key then return end
    item = { root = self.root, key = src.key, lines = lines, text = table.concat(lines, '\n') }
    self.documents[name] = item
  else
    if not self:lines(name, function() end) then return end
    item = cache[src.path]
    if not item or item.key ~= src.key then return end
  end
  return item, src
end

return M
