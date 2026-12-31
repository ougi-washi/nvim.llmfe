local api, uv = vim.api, vim.uv
local state = require('llmfe.state')
local M = {}

local lpeg = vim.lpeg
-- LPeg scans runs of non-NUL ASCII in one pass. Validate non-ASCII
-- codepoints separately, excluding surrogate codepoints.
local ascii = lpeg.R('\1\127') ^ 0
local wide = lpeg.utfR(0x80, 0xd7ff) + lpeg.utfR(0xe000, 0x10ffff)
local utf8 = ascii * (wide * ascii) ^ 0 * -lpeg.P(1)

function M.is_text(text) return utf8:match(text) ~= nil end

local function relative(root, path)
  local prefix = root == '/' and '/' or root .. '/'
  if vim.startswith(path, prefix) then return path:sub(#prefix + 1) end
end
M.relative = relative

-- Paths in a plan are literal, root-relative names. Never expand $VAR or ~.
local function safe(name)
  if type(name) ~= 'string' or name == '' or name:find('[%c\\]') or not M.is_text(name) then return false end
  local parts = '/' .. name .. '/'
  return not (parts:find('//', 1, true) or parts:find('/./', 1, true) or parts:find('/../', 1, true))
end

local cache = setmetatable({}, { __mode = 'v' })
local function compile(globs)
  if globs ~= nil and (type(globs) ~= 'table' or not vim.islist(globs)) then return nil end
  local result = {}
  for _, glob in ipairs(globs or {}) do
    if type(glob) ~= 'string' then return nil end
    if glob:sub(-1) == '/' then glob = glob .. '**' end
    if not safe(glob) then return nil end
    if not cache[glob] then
      local ok, matcher = pcall(vim.glob.to_lpeg, glob)
      if not ok then return nil end
      cache[glob] = matcher
    end
    result[#result + 1] = cache[glob]
  end
  return result
end

local function matches(matchers, name)
  for _, matcher in ipairs(matchers) do
    if matcher:match(name) then return true end
  end
  return false
end

function M.exclusions(base, extra)
  local result, seen = {}, {}
  for _, patterns in ipairs({ base or {}, extra or {} }) do
    if not compile(patterns) then return nil end
    for _, glob in ipairs(patterns) do
      if not seen[glob] then
        table.insert(result, glob)
        seen[glob] = true
      end
    end
  end
  return result
end

-- Always apply this boundary, including to explicit references, unsaved
-- buffers, and direct reads requested by the provider.
local private = {}
for part in
  (
    '.ssh .aws .gnupg .kube .azure .netrc .npmrc .pypirc .git-credentials .pgpass '
    .. '.docker .password-store credentials credentials.json secrets.json secrets.yaml secrets.yml '
    .. 'id_rsa id_dsa id_ecdsa id_ed25519 auth.json .codex .claude .gemini'
  ):gmatch('%S+')
do
  private[part] = true
end
local extensions = { pem = true, key = true, p12 = true, pfx = true, jks = true, keystore = true }
local function restriction(name, exclude)
  if not safe(name) then return 'path' end
  for part in name:lower():gmatch('[^/]+') do
    if part == '.git' then return 'path' end
    if private[part] or part:match('^%.env') or extensions[part:match('%.([^.]*)$')] then
      return 'excluded'
    end
  end
  local deny = compile(exclude)
  if not deny then return 'scope' end
  if matches(deny, name) then return 'excluded' end
end

function M.excluded(name, exclude) return restriction(name, exclude) ~= nil end

local function inside(dir, path)
  if path == dir or relative(dir, path) then return true end
  local canonical = uv.fs_realpath(dir)
  return canonical and (canonical == path or relative(canonical, path))
end

local function state_path(path)
  local dir, previous = state.paths()
  return inside(dir, path) or inside(previous, path)
end

function M.directory(root, name, exclude)
  if name == '' then return root end
  if restriction(name, exclude) or matches(compile(exclude), name .. '/') then return end
  local path = vim.fs.joinpath(root, name)
  if state_path(path) or uv.fs_realpath(path) ~= path then return end
  if (uv.fs_lstat(path) or {}).type == 'directory' then return path end
end

function M.allowed(root, path, exclude, new)
  local reason = restriction(relative(root, path), exclude)
  if reason then return false, reason end
  if state_path(path) then return false, 'excluded' end
  local info, _, code = uv.fs_lstat(path)
  if info and info.type == 'link' then return false, 'symlink' end
  if new then
    if info or code ~= 'ENOENT' then return false, 'exists' end
    local parent = vim.fs.dirname(path)
    if uv.fs_realpath(parent) ~= parent then return false, 'path' end
    if (uv.fs_stat(parent) or {}).type ~= 'directory' then return false, 'missing' end
  else
    if not info then return false, 'missing' end
    if info.type ~= 'file' then return false, 'path' end
    if uv.fs_realpath(path) ~= path then return false, 'symlink' end
  end
  return true
end

-- Match nvim_buf_get_lines: preserve blank lines, omit one terminal newline.
function M.read(path, limit, bind_absent)
  limit = limit or 8 * 1024 * 1024
  local info = uv.fs_lstat(path)
  if info and bind_absent then return nil, 'exists' end
  if not info and not bind_absent then return nil, 'missing' end
  if info and (info.type ~= 'file' or uv.fs_realpath(path) ~= path) then return nil, 'path' end
  local buf = vim.fn.bufnr(path)
  local text
  if buf > 0 and api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_name(buf) == path then
    if vim.bo[buf].buftype ~= '' then return nil, 'buffer' end
    if vim.bo[buf].binary then return nil, 'binary' end
    if api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf)) > limit + 1 then return nil, 'max_bytes' end
    local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
    for _, line in ipairs(lines) do
      if line:find('\n', 1, true) then return nil, 'binary' end
    end
    text = table.concat(lines, '\n')
  else
    if not info then return nil, 'missing' end
    -- A normalized byte can span CRLF. Count the BOM and final CRLF here,
    -- then enforce the exact budget after newline normalization.
    if info.size > 2 * limit + 5 then return nil, 'max_bytes' end
    local fd = uv.fs_open(path, (uv.constants.O_NONBLOCK or 0) + uv.constants.O_RDONLY, 0)
    if not fd then return nil, 'read' end
    local stat = uv.fs_fstat(fd)
    if stat and stat.type == 'file' and stat.ino == info.ino and stat.dev == info.dev then
      text = uv.fs_read(fd, info.size + 1, 0)
    end
    uv.fs_close(fd)
    if not text or #text ~= info.size then return nil, 'read' end
    if text:sub(1, 3) == '\239\187\191' then text = text:sub(4) end
    if text:find('\r\n', 1, true) then text = text:gsub('\r\n', '\n') end
    if text:sub(-1) == '\n' then text = text:sub(1, -2) end
  end
  if #text > limit then return nil, 'max_bytes' end
  if not M.is_text(text) then return nil, 'binary' end
  return text
end

function M.root(buf, config)
  local override = config.root
  if type(override) == 'function' then
    local ok, result = pcall(override, buf)
    if not ok then return nil, 'root' end
    override = result
  end
  if override ~= nil then
    if type(override) ~= 'string' or override == '' then return nil, 'root' end
    local dir = uv.fs_realpath(vim.fs.normalize(override))
    if dir and (uv.fs_stat(dir) or {}).type == 'directory' then return dir end
    return nil, 'root'
  end
  local path = api.nvim_buf_get_name(buf)
  local cwd = uv.fs_realpath(vim.fn.getcwd())
  local dir = path ~= '' and vim.fs.dirname(path) or cwd
  if not dir then return nil, 'root' end
  local project = vim.fs.root(dir, { { '.git', '.p4config' } })
  if project then return uv.fs_realpath(project) end
  local best
  local function workspace(folder)
    local real = folder and uv.fs_realpath(folder)
    if real and (dir == real or relative(real, dir)) and (not best or #real > #best) then best = real end
  end
  local lsp = package.loaded['vim.lsp']
  for _, client in ipairs(lsp and lsp.get_clients({ bufnr = buf }) or {}) do
    workspace(client.root_dir)
    for _, folder in ipairs(client.workspace_folders or {}) do
      if vim.startswith(folder.uri, 'file:') then workspace(vim.uri_to_fname(folder.uri)) end
    end
  end
  if best then return best end
  if cwd and (cwd == dir or relative(cwd, dir)) then return cwd end
  return uv.fs_realpath(dir)
end

-- rg cannot list a name that only exists in Neovim. Check the same ignore
-- files for those names, using git check-ignore for a real Git worktree.
local function ignored(root, name, rules, git, hidden)
  if not hidden and ('/' .. name):find('/%.') then return true end
  local dir, blocked = root, false
  while true do
    if rules[dir] == false then return true end
    if not rules[dir] then
      rules[dir] = {}
      local sources = git and { '.ignore', '.rgignore' } or { '.gitignore', '.ignore', '.rgignore' }
      for _, file in ipairs(sources) do
        local path = vim.fs.joinpath(dir, file)
        local exists = uv.fs_lstat(path)
        if exists or vim.fn.bufloaded(path) == 1 then
          local data = M.read(path, 1024 * 1024, not exists)
          if not data then
            rules[dir] = false
            return true
          end
          for line in data:gmatch('[^\n]+') do
            if not line:match('^#') and line:find('%S') then
              local rule, neg = line:gsub('^!', '')
              rule = rule:gsub('%s+$', '')
              local directory = rule:sub(-1) == '/'
              rule = rule:gsub('/$', '')
              rule = rule:find('/') and rule:gsub('^/', '') or '**/' .. rule
              local patterns = directory and {} or { rule }
              if rule ~= '**' and not rule:match('/%*%*$') then table.insert(patterns, rule .. '/**') end
              local glob = compile(patterns)
              if glob then table.insert(rules[dir], { match = glob, deny = neg == 0 }) end
            end
          end
        end
      end
    end
    for _, rule in ipairs(rules[dir]) do
      if matches(rule.match, name) then blocked = rule.deny end
    end
    local head, tail = name:match('^([^/]+)/(.+)$')
    if not head then return blocked end
    dir, name = vim.fs.joinpath(dir, head), tail
  end
end
M.ignored = ignored

local function add_unsaved(plan, limit, include, deny, seen, cb)
  local dotgit = vim.fs.joinpath(plan.root, '.git')
  local git = vim.fn.executable('git') == 1
    and ((uv.fs_lstat(dotgit) or {}).type == 'file' or uv.fs_stat(dotgit .. '/HEAD'))
  local candidates, names, rules = {}, {}, {}
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == '' and not vim.bo[buf].binary then
      local path = api.nvim_buf_get_name(buf)
      local name = relative(plan.root, path)
      if
        name
        and not seen[name]
        and matches(include, name)
        and not matches(deny, name)
        and M.allowed(plan.root, path, plan.exclude, true)
        and not ignored(plan.root, name, rules, git)
      then
        seen[name] = true
        table.insert(names, name)
        table.insert(
          candidates,
          { path = path, relative = name, kind = 'file', buf = buf, bind_absent = true }
        )
      end
    end
  end
  local function finish(skip)
    for _, candidate in ipairs(candidates) do
      if not skip[candidate.relative] then
        if #plan.targets >= limit then return cb('max_files') end
        table.insert(plan.targets, candidate)
      end
    end
    if #plan.targets == 0 then return cb('empty') end
    table.sort(plan.targets, function(a, b) return a.relative < b.relative end)
    cb(nil, plan)
  end
  if not git or #names == 0 then return finish({}) end
  local ok, job = pcall(
    vim.system,
    { 'git', 'check-ignore', '-z', '--no-index', '--stdin' },
    {
      cwd = plan.root,
      stdin = table.concat(names, '\0') .. '\0',
      stderr = false,
      timeout = 2000,
    },
    vim.schedule_wrap(function(result)
      if result.code > 1 or result.signal ~= 0 then return cb('read') end
      local skip = {}
      for name in (result.stdout or ''):gmatch('[^%z]+') do
        skip[name] = true
      end
      finish(skip)
    end)
  )
  if not ok then return cb('read') end
  return job
end

-- Stream NUL-delimited file names. Do not pass positive globs to rg: they
-- would override repository ignore rules.
local function discover(plan, limit, include, deny, cb)
  local cmd = { 'rg', '--no-config', '--files', '--null', '--no-follow' }
  if vim.fn.executable('rg') == 0 then
    if not uv.fs_stat(plan.root .. '/.git') or vim.fn.executable('git') == 0 then return cb('rg') end
    cmd = { 'git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard' }
  end
  local proc, failure, stopped
  local seen, tail = {}, ''
  for _, name in ipairs(plan.references) do
    seen[name] = true
  end
  local function consume(err, chunk)
    if err then failure = 'read' end
    if not chunk or failure then return end
    local data, pos = tail .. chunk, 1
    while true do
      local stop = data:find('\0', pos, true)
      if not stop then break end
      local name = data:sub(pos, stop - 1)
      pos = stop + 1
      if not seen[name] and matches(include, name) and not matches(deny, name) then
        local path = vim.fs.joinpath(plan.root, name)
        if M.allowed(plan.root, path, plan.exclude) then
          seen[name] = true
          if #plan.targets >= limit then
            failure = 'max_files'
            if proc then proc:kill(15) end
            return
          end
          table.insert(plan.targets, { path = path, relative = name, kind = 'file' })
        end
      end
    end
    tail = data:sub(pos)
  end
  local ok, job = pcall(
    vim.system,
    cmd,
    {
      cwd = plan.root,
      stdout = consume,
      stderr = false,
      timeout = 5000,
    },
    vim.schedule_wrap(function(result)
      if stopped then return end
      if failure then return cb(failure) end
      if result.code > 1 or result.signal ~= 0 then return cb('read') end
      proc = add_unsaved(plan, limit, include, deny, seen, cb)
    end)
  )
  if not ok then return cb('read') end
  proc = job
  return function()
    stopped = true
    if proc and not proc:is_closing() then proc:kill(15) end
  end
end

function M.resolve(config, origin, instruction, cb)
  local cancelled, cancel_scan
  local function finish(...)
    if not cancelled then cb(...) end
  end
  vim.schedule(function()
    if cancelled then return end
    local spec, err = require('llmfe.scope_parse')(instruction)
    if not spec then return finish(err) end
    local limit = config.max_files or 50
    if type(limit) ~= 'number' or limit < 1 or limit % 1 ~= 0 then return finish('max_files') end
    local exclude = M.exclusions(config.exclude, spec.exclude)
    if not exclude then return finish('scope') end
    local plan = {
      root = origin.root,
      instruction = spec.instruction,
      references = spec.references,
      include = spec.include,
      exclude = exclude,
      targets = {},
      confirm = spec.confirm,
    }
    local include, deny = compile(plan.include), compile(plan.exclude)
    if not include or not deny then return finish('scope') end
    if #include > 0 then
      cancel_scan = discover(plan, limit, include, deny, finish)
      return
    end
    local path = origin.path
    if spec.kind == 'new' then
      if not safe(spec.path) then return finish('path') end
      path = vim.fs.joinpath(plan.root, spec.path)
      local buf = vim.fn.bufnr(path)
      if
        buf > 0
        and api.nvim_buf_is_loaded(buf)
        and api.nvim_buf_get_name(buf) == path
        and vim.bo[buf].modified
      then
        return finish('exists')
      end
    end
    local target = { path = path, relative = relative(plan.root, path) or '', kind = spec.kind }
    if path ~= '' then
      local ok, reason = M.allowed(plan.root, path, plan.exclude, spec.kind == 'new')
      if
        reason == 'missing'
        and spec.kind ~= 'new'
        and api.nvim_buf_is_loaded(origin.buf)
        and api.nvim_buf_get_name(origin.buf) == path
        and vim.bo[origin.buf].buftype == ''
      then
        ok, reason = M.allowed(plan.root, path, plan.exclude, true)
        target.bind_absent = true
        target.buf = origin.buf
      end
      if not ok then return finish(reason) end
    end
    plan.targets[1] = target
    finish(nil, plan)
  end)
  return function()
    cancelled = true
    if cancel_scan then cancel_scan() end
  end
end

return M
