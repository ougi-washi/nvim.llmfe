-- A launcher outside the provider's state directory must work without
-- exposing the entire installation directory inside the private tree.
local isolate = require('llmfe.native_isolate')
local fn, uv = vim.fn, vim.uv
local tmp = fn.tempname()
local home, launch = tmp .. '/home', tmp .. '/home/.local/bin'
local release = tmp .. '/other install/packages/standalone/releases/fixture/bin'
local ws = {
  provider = 'codex',
  private = tmp .. '/private',
  path = tmp .. '/private/project',
  root = tmp .. '/project',
  readonly_paths = {},
}
for _, path in ipairs({ launch, release, ws.root, ws.path }) do
  fn.mkdir(path, 'p')
end
vim.env.HOME, vim.env.CODEX_HOME = home, home .. '/.codex'
vim.env.PATH = launch .. ':/usr/bin:/bin'
local function script(name, body)
  assert(fn.writefile({ '#!/bin/sh', 'set -eu', body }, name) == 0)
  assert(uv.fs_chmod(name, 493))
end
local function fails(name, reason)
  local cmd, err = isolate.command(ws, { name })
  assert(not cmd and err == reason, vim.inspect({ cmd, err }))
end

local program = release .. '/codex-0.180'
local host, server = release .. '/codex-code-mode-host', release .. '/codex-exec-server'
local entry = launch .. '/codex'
assert(uv.fs_symlink(program, entry))
fails(entry, 'executable')
script(program, 'test ! -e "${0%/*}/unrelated" && "${0%/*}/codex-code-mode-host" "$@"')
script(release .. '/unrelated', 'exit 1')
fails('codex', 'codex-code-mode-host')
-- A large project must not be copied just to discover a missing helper.
local llmfe = require('llmfe')
vim.cmd.edit(ws.root .. '/dirty.txt')
vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'unsaved' })
require('llmfe.model').load = function() return { provider = 'codex', model = 'example' } end
llmfe.setup({
  root = ws.root,
  memory = { persist = false },
})
llmfe.edit('try the configured Codex')
assert(vim.wait(3000, function() return llmfe.status().running == 0 end))
local report = llmfe.report()
assert(report.error == 'codex-code-mode-host' and report.metrics.rounds == 0, vim.inspect(report))
assert(not report.metrics.preparation_ms and report.reviews.independent == 'skipped')
assert(vim.bo.modified and fn.getline(1) == 'unsaved' and not uv.fs_stat(ws.root .. '/dirty.txt'))
vim.cmd('Llfme!')
assert(uv.fs_symlink(release .. '/unrelated', launch .. '/codex-code-mode-host'))
assert(uv.fs_symlink('/usr/bin/true', host))
fails('codex', 'codex-code-mode-host')
assert(uv.fs_unlink(host))
script(host, '"${0%/*}/codex-exec-server" "$@"')
fails('codex', 'codex-exec-server')
script(server, 'test ! -w "$0" && echo "$@"')
assert(uv.fs_chmod(server, 420))
fails('codex', 'codex-exec-server')
assert(uv.fs_chmod(server, 493))
local args = { 'codex', 'app-server', '--stdio' }
local edit = assert(isolate.command(ws, args))
local review = assert(isolate.command(ws, args, true))
assert(edit[#edit - 2] == program and review[#review - 2] == program and args[1] == 'codex')
for _, name in ipairs({ program, host, server }) do
  local index = vim.fn.index(edit, name)
  assert(index > 0 and edit[index] == '--ro-bind' and edit[index + 2] == name)
end
assert(not vim.tbl_contains(edit, release) and not vim.tbl_contains(edit, launch))
ws.provider = 'opencode'
assert(uv.fs_symlink(release .. '/unrelated', launch .. '/opencode'))
local other = assert(isolate.command(ws, { 'opencode', 'serve' }))
assert(other[#other - 1] == release .. '/unrelated' and not vim.tbl_contains(other, host))
script(ws.root .. '/opencode', 'exit 1')
fails(ws.root .. '/opencode', 'executable')

local probe = assert(isolate.command(ws, { '/usr/bin/true' }))
if fn.executable(probe[1]) == 1 and vim.system(probe):wait().code == 0 then
  for _, cmd in ipairs({ edit, review }) do
    local result = vim.system(cmd):wait()
    assert(result.code == 0 and result.stdout == 'app-server --stdio\n', vim.inspect(result))
  end
else
  assert(arg[1] ~= 'required', 'Bubblewrap unavailable')
end
fn.delete(tmp, 'rf')
print('ok - resolved launchers, required helpers, narrow read-only executable mounts')
