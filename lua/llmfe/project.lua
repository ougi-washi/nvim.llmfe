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
  self.jobs, self.handles = {}, {}
end

-- Yield heavy work back to Neovim and allow independent lookups to overlap.
function Project:run(work, done)
  local co = coroutine.create(work)
  local function step(...)
    if self.stopped then return end
    self.slice = uv.hrtime()
    local ok, value, err = coroutine.resume(co, ...)
    if not ok then
      self.failure = value
      return done(nil, 'context')
    end
    if coroutine.status(co) == 'dead' then return done(value, err) end
    if value then
      value(vim.schedule_wrap(step))
    else
      vim.schedule(step)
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
    local source = scope.read(path, 1024 * 1024, not uv.fs_lstat(path))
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

local secret_keys = { 'apikey', 'password', 'secret', 'accesstoken', 'authtoken', 'privatekey' }
function M.sensitive(text)
  if text:find('[%z\1-\8\14-\31\127]') then return true end
  if text:find('BEGIN [A-Z ]*PRIVATE KEY', 1) or text:find('://[^%s/:]+:[^%s/]+@') then return true end
  for _, prefix in ipairs({ 'gh[pousr]_', 'github_pat_', '%f[%w]sk%-', 'AKIA', 'xox[abprs]%-' }) do
    for value in text:gmatch(prefix .. '([%w_%-]+)') do
      if #value >= 16 then return true end
    end
  end
  -- Anchor on token boundaries. Reattempting a greedy match at each byte
  -- of a long identifier would make validation quadratic.
  for name, value in text:gmatch([=[%f[%w_%-]([%w_%-]+)["']?%s*[:=]%s*["']?([^%s",'{};]+)]=]) do
    if #value >= 12 and value:match('^[%w_+%./=%-]+$') then
      local key = name:lower():gsub('[_%-]', '')
      for _, suffix in ipairs(secret_keys) do
        if vim.endswith(key, suffix) then return true end
      end
    end
  end
  return false
end

function Project:locate(name)
  if not self.names[name] or scope.ignored(self.root, name, self.rules, false, true) then
    return nil, 'excluded'
  end
  local path = vim.fs.joinpath(self.root, name)
  local buf = vim.fn.bufnr(path)
  local loaded = buf > 0 and api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_name(buf) == path
  local absent = loaded and not uv.fs_lstat(path)
  local ok, err = scope.allowed(self.root, path, self.exclude, absent)
  if not ok then return nil, err end
  if loaded then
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
        if line:find('\n', 1, true) or not scope.is_text(line) or M.sensitive(line) then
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
      if not scope.is_text(line) or M.sensitive(line) then return close(nil, 'excluded') end
      row = row + 1
      consume(line, row)
      start = stop + 1
    end
    if start <= #data then fragments[#fragments + 1] = data:sub(start) end
    self:checkpoint()
  end
  local tail = join('')
  if not scope.is_text(tail) or M.sensitive(tail) then return close(nil, 'excluded') end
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
      text, err = scope.read(src.path, block + 1, src.absent)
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
  return true, nil, src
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
        local ok, err = self:lines(name, function() end)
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

-- A small verified directory preview helps an agent choose its first
-- lookup. The rest of the project remains available through list/find.
function Project:catalog(terms, budget)
  local lead, other = {}, {}
  local seen = {}
  for _, name in ipairs(self.files) do
    local base = vim.fs.basename(name)
    local root = name:match('^([^/]+/)') or name
    if terms[base] or terms[base:match('^[^.]+')] then
      lead[#lead + 1] = { name, name }
    elseif not seen[root] and #other < 64 then
      other[#other + 1] = { root, name }
      seen[root] = true
    end
    self:checkpoint()
  end
  vim.list_extend(lead, other)
  local result = {}
  seen = {}
  for _, entry in ipairs(lead) do
    if #result >= 32 or budget <= 0 then break end
    local label, name = unpack(entry)
    if not seen[label] and #label <= budget then
      local src = self:locate(name)
      if src and src.size <= block and self:lines(name, function() end) then
        result[#result + 1] = label
        seen[label] = true
        budget = budget - #label
      end
    end
    self:checkpoint()
  end
  return result
end

-- One-based line ranges. Offset paginates a single very long UTF-8 line.
function Project:read(name, first, count, budget, offset)
  local lines, stop, more, rest, last = {}, first + count, nil, nil, 0
  local ok, err, src = self:lines(name, function(line, row)
    last = row
    if more or row < first then return end
    if row >= stop then
      more = row
      return
    end
    if row == first and offset and offset > 0 then
      if offset >= #line then
        more = first
        return
      end
      line = line:sub(offset + 1)
      if not scope.is_text(line) then
        more = first
        return
      end
    end
    local cost = #line + (#lines > 0 and 1 or 0)
    if cost > budget then
      more = row
      if #lines == 0 then
        local prefix = line:sub(1, budget)
        while #prefix > 0 and not scope.is_text(prefix) do
          prefix = prefix:sub(1, -2)
        end
        if #prefix > 0 then
          lines[1] = prefix
          rest = (offset or 0) + #prefix
        end
      end
      return
    end
    lines[#lines + 1] = line
    budget = budget - cost
  end)
  if not ok then return nil, err end
  if #lines == 0 then return nil, first > last and 'range' or 'max_bytes' end
  return self:describe({
    path = name,
    line = first,
    text = table.concat(lines, '\n'),
    next_line = more,
    next_offset = rest,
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

-- Cache syntax and symbol data on the same revision-bound, bounded source
-- entries as text. Large sources retain streaming semantics instead.
function Project:document(name)
  local src = self:locate(name)
  if not src or src.size > block then return end
  local item = cache[src.path]
  if not item or item.root ~= self.root or item.key ~= src.key then
    if not self:lines(name, function() end) then return end
    item = cache[src.path]
    if not item or item.key ~= src.key then return end
  end
  return item, src
end

return M
