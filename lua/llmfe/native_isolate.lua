-- Present the private tree at the real project path. Native tools retain
-- project identity, language-server paths and provider session keys.
local uv = vim.uv
local M = {}

local function within(path, parent)
  return parent == '/' or path == parent or vim.startswith(path, parent .. '/')
end

local function overlaps(a, b) return within(a, b) or within(b, a) end

local system = {
  '/usr',
  '/lib',
  '/lib64',
  '/bin',
  '/sbin',
  '/etc/ssl/certs',
  '/etc/ssl/cert.pem',
  '/etc/ssl/openssl.cnf',
  '/etc/ca-certificates',
  '/etc/pki/ca-trust',
  '/etc/pki/tls/certs',
  '/etc/pki/tls/cert.pem',
  '/etc/resolv.conf',
  '/etc/hosts',
  '/etc/nsswitch.conf',
  '/etc/gai.conf',
  '/etc/passwd',
  '/etc/group',
  '/etc/localtime',
  '/etc/ld.so.cache',
  '/etc/ld.so.conf',
  '/etc/alternatives',
  '/etc/protocols',
  '/etc/services',
  '/sys/devices/system/cpu',
}

function M.valid_root(root)
  if not vim.env.HOME or root == '/tmp' or within(vim.env.HOME, root) then return false end
  for _, prefix in ipairs({ '/dev', '/proc', '/sys', '/run' }) do
    if overlaps(root, prefix) then return false end
  end
  for _, path in ipairs(system) do
    if overlaps(root, path) then return false end
  end
  return true
end

local keep = {}
for name in
  ([[
HOME USER LOGNAME SHELL PATH LANG TERM COLORTERM TZ NO_COLOR
XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME
HTTPS_PROXY HTTP_PROXY ALL_PROXY NO_PROXY SSL_CERT_FILE SSL_CERT_DIR
]]):gmatch('%S+')
do
  keep[name] = true
end

local function environment(cmd, provider)
  for name in pairs(vim.fn.environ()) do
    local upper = name:upper()
    local native = provider == 'codex' and (name == 'CODEX_HOME' or name:match('^OPENAI_'))
      or provider == 'opencode' and name:match('^OPENCODE_')
    if not (native or keep[upper] or name:match('^LC_')) then vim.list_extend(cmd, { '--unsetenv', name }) end
  end
  vim.list_extend(cmd, { '--unsetenv', 'NVIM', '--setenv', 'TMPDIR', '/tmp' })
end

local function system_program(path)
  return within(path, '/usr') or within(path, '/bin') or within(path, '/sbin')
end

-- A bind at the launcher symlink changes what the process sees as its
-- executable. Codex resolves its native helpers relative to that location.
function M.runtime(provider, entry)
  local launcher = vim.fn.exepath(entry)
  local program = launcher ~= '' and uv.fs_realpath(launcher)
  if not program then return nil, 'executable' end
  local files = { program }
  if provider == 'codex' and not system_program(program) then
    local bin = vim.fs.dirname(program)
    local standalone = bin:find('/packages/standalone/', 1, true)
    for _, name in ipairs({ 'codex-code-mode-host', 'codex-exec-server' }) do
      local path = bin .. '/' .. name
      -- Older distributions and custom launchers can lack these tools.
      -- Never substitute a different installation's helper from PATH.
      if standalone or uv.fs_lstat(path) then
        local real = uv.fs_realpath(path)
        if not real or not within(real, bin) or vim.fn.executable(path) ~= 1 then return nil, name end
        files[#files + 1] = path
      end
    end
  end
  return files
end

local function mounts(ws, files)
  local home, root = vim.env.HOME, ws.root
  local cmd = {
    '/usr/bin/bwrap',
    '--unshare-user',
    '--die-with-parent',
    '--cap-drop',
    'ALL',
    '--proc',
    '/proc',
    '--dev',
    '/dev',
    '--tmpfs',
    '/tmp',
    '--tmpfs',
    home,
    '--dir',
    '/run',
  }
  local function mount(path, writable, parent)
    local real = uv.fs_realpath(path)
    if not real then return not writable end
    if parent and not within(real, parent) then return false end
    if overlaps(real, root) or overlaps(path, root) or overlaps(real, ws.private) then return false end
    if writable and (within(home, real) or (uv.fs_stat(real) or {}).type ~= 'directory') then return false end
    vim.list_extend(cmd, { writable and '--bind' or '--ro-bind', ws.keeper and path or real, path })
    return true
  end
  for _, path in ipairs(system) do
    if not mount(path) then return nil, 'workspace root' end
  end
  local function state(path)
    if path:sub(1, 1) ~= '/' or overlaps(path, root) or (path .. '/'):find('/../', 1, true) then
      return false
    end
    if not uv.fs_stat(path) then
      -- A symlinked XDG or provider home must never create state under
      -- the real checkout before the mount-overlap check can run.
      local ancestor = path
      while not uv.fs_lstat(ancestor) do
        ancestor = vim.fs.dirname(ancestor)
      end
      local real = uv.fs_realpath(ancestor)
      if not real or within(real, root) or within(real, ws.private) then return false end
      local ok = pcall(vim.fn.mkdir, path, 'p', 448)
      if not ok or not uv.fs_stat(path) then return false end
    end
    return mount(path, true)
  end
  -- Only this provider's native storage survives the request. Do not
  -- expose the rest of HOME, sibling workspaces, editor RPC or host /tmp.
  if ws.provider == 'opencode' then
    local function xdg(key, fallback)
      return (vim.env['XDG_' .. key .. '_HOME'] or (home .. '/' .. fallback)) .. '/opencode'
    end
    if
      not state(xdg('DATA', '.local/share'))
      or not state(xdg('STATE', '.local/state'))
      or not state(xdg('CACHE', '.cache'))
      or not mount(xdg('CONFIG', '.config'))
      or not mount(home .. '/.opencode')
    then
      return nil, 'OpenCode storage'
    end
  elseif ws.provider == 'codex' then
    local data = vim.env.CODEX_HOME or (home .. '/.codex')
    if not state(data) then return nil, 'Codex storage' end
    local parent = uv.fs_realpath(data)
    for _, name in ipairs({ 'config.toml', 'AGENTS.md', 'skills', 'rules', 'packages' }) do
      if not mount(data .. '/' .. name, false, parent) then return nil, 'Codex settings' end
    end
  end
  for _, path in ipairs(files) do
    if not system_program(path) then
      if not mount(path, false, vim.fs.dirname(path)) then return nil, 'executable' end
    end
  end

  return cmd
end

function M.overlay(ws, executable)
  local files, err = M.runtime(ws.provider, executable or ws.provider or '/usr/bin/true')
  if not files and not executable then files = {} end
  if not files then return nil, err end
  local cmd, reason = mounts(ws, files)
  if not cmd then return nil, reason end
  return vim.list_extend(cmd, {
    '--ro-bind', ws.diff, ws.diff,
    '--overlay-src', ws.base,
    '--overlay', ws.upper, ws.private .. '/work', ws.mount,
    '--chdir', '/',
    '--remount-ro', '/',
    '--', '/usr/bin/sh', '-c', 'echo $$; read -r _',
  })
end

function M.command(ws, argv, readonly)
  local root = ws.root
  if not M.valid_root(root) then return nil, 'workspace root' end
  local files, err = M.runtime(ws.provider, argv[1])
  if not files then return nil, err end
  local cmd, reason = mounts(ws, files)
  if not cmd then return nil, reason end
  vim.list_extend(cmd, { '--unshare-all', '--share-net', '--new-session' })
  environment(cmd, ws.provider)
  local view = ws.path
  if ws.keeper then
    if not uv.fs_stat(ws.path) then return nil, 'workspace mount unavailable' end
    cmd = vim.list_extend({
      '/usr/bin/nsenter', '--target', tostring(ws.keeper),
      '--user', '--mount', '--preserve-credentials', '--root', '--wdns=/', '--',
    }, cmd)
    view = ws.mount
    vim.list_extend(cmd, { '--ro-bind', ws.diff, ws.private })
  end
  vim.list_extend(cmd, { readonly and '--ro-bind' or '--bind', view, root })
  if not readonly then
    for _, name in ipairs(ws.readonly_paths) do
      local path = view .. '/' .. name
      if not pcall(require('llmfe.native_files').at, ws.path, name, false, function(file)
        assert(uv.fs_lstat(file).type == 'file')
      end) then return nil, 'reference missing' end
      vim.list_extend(cmd, { '--ro-bind', path, root .. '/' .. name })
    end
  end
  vim.list_extend(cmd, { '--chdir', root, '--remount-ro', '/', '--', files[1] })
  return vim.list_extend(cmd, argv, 2)
end

return M
