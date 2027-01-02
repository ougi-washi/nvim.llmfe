local api, uv = vim.api, vim.uv
local Workspace = require('llmfe.native_workspace')
local parent = vim.fn.tempname()
local root = parent .. '/project with spaces'
local function put(path, bytes)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local fd = assert(uv.fs_open(path, 'w', 420))
  assert(uv.fs_write(fd, bytes, 0) == #bytes)
  uv.fs_close(fd)
end
local function get(path)
  local fd = assert(uv.fs_open(path, 'r', 0))
  local data = assert(uv.fs_read(fd, uv.fs_fstat(fd).size, 0))
  uv.fs_close(fd)
  return data
end
local function await(start)
  local result
  start(function(err, value) result = { err = err, value = value } end)
  assert(vim.wait(15000, function() return result ~= nil end, 5), 'workspace stalled')
  return result.value, result.err
end
local function call(ws, method, op)
  local value, err = await(function(done)
    if op then
      ws[method](ws, op, done)
    else
      ws[method](ws, done)
    end
  end)
  assert(not err, err)
  return value
end
local function shell(ws, command, readonly)
  local argv = assert(ws:wrap({ '/bin/sh', '-ec', command }, readonly))
  local result = vim.system(argv, { cwd = root }):wait()
  assert(result.code == 0, vim.inspect(result))
  return result.stdout
end
local function index(changes)
  local by = {}
  for _, op in ipairs(changes) do
    local key = op.kind .. '/' .. op.path
    assert(not by[key], 'duplicate ' .. key)
    by[key] = op
  end
  return by
end

vim.env.HOME, vim.env.CODEX_HOME = parent .. '/home', parent .. '/home/.codex'
vim.env.LLMFE_EXAMPLE_PRIVATE = 'private'
put(vim.env.CODEX_HOME .. '/config.toml', '# settings')
put(vim.env.HOME .. '/.ssh/id_rsa', 'private')
put(parent .. '/sibling', 'private')
put(root .. '/a.lua', 'return 0\n')
put(root .. '/folder/old', 'move\n')
put(root .. '/dirty', 'on disk\n')
put(root .. '/b.dat', 'asset\0raw')
put(root .. '/gone', 'delete\n')
put(root .. '/.dot', 'dotfile\n')
put(root .. '/dos', '\239\187\191old\r\nline')
put(root .. '/.gitignore', 'ignored\nselected\n')
put(root .. '/selected', 'chosen\n')
put(root .. '/ignored-dir/nested/selected', 'nested\n')
put(root .. '/ignored', 'ignored\n')
put(root .. '/newly-hidden', 'private\n')
put(root .. '/ref', 'locked\n')
put(root .. '/.env.prod', 'private')
put(root .. '/private.key', 'private')
put(root .. '/vendor/a', 'private')
put(root .. '/credentials-inline', 'api_key = "' .. vim.fn.sha256('dummy') .. '"')
put(root .. '/credentials-inline.dat', 'asset\0api_key = "' .. vim.fn.sha256('dummy') .. '"')
local secret = ('z'):rep(16)
local denied_assets = {
  'BEGIN\0RSA PRIVATE KEY',
  'https:' .. '//user:pass@example.org',
  'ghp_' .. secret,
  'github_pat_' .. secret,
  'sk-' .. secret,
  'AKIA' .. secret,
  'xoxb-' .. secret,
  'service-PaSs_WoRd"\0=\127"abcdefgh1234',
  "access_token:\1'secret+_./=-'",
}
for index, value in ipairs(denied_assets) do
  put(root .. '/asset-' .. index, 'data\0' .. value .. '\0more')
end
put(root .. '/asset-split', ('x'):rep(262144 - 2) .. 'ghp_' .. secret)
assert(uv.fs_symlink(parent .. '/sibling', root .. '/link'))
assert(vim.system({ 'git', 'init', '--quiet' }, { cwd = root }):wait().code == 0)
put(root .. '/.git/info/exclude', 'not-on-disk\n')
local host_head = get(root .. '/.git/HEAD')
vim.cmd.edit(vim.fn.fnameescape(root .. '/dirty'))
local buf = api.nvim_get_current_buf()
api.nvim_buf_set_lines(buf, 0, -1, true, { 'unsaved' })
local scratch = api.nvim_create_buf(true, false)
api.nvim_buf_set_lines(scratch, 0, -1, true, { 'untitled' })
local function load_file(name)
  local b = vim.fn.bufadd(root .. '/' .. name)
  vim.fn.bufload(b)
  return b
end
local function live(name, lines) api.nvim_buf_set_lines(load_file(name), 0, -1, true, lines) end
local moved, asset, gone = load_file('folder/old'), load_file('b.dat'), load_file('gone')
live('.gitignore', { 'ignored', 'selected', 'ignored-dir/', 'newly-hidden', 'unsaved-ignored' })
live('ignored', { 'dirty ignored' })
live('unsaved-ignored', { 'ignored' })
live('not-on-disk', { 'ignored by git' })
live('selected', { 'selected dirty' })
live('not-yet-saved', { 'visible' })
live('not-on-disk-dir/sub/file', { 'new directory' })
vim.fn.bufload(vim.fn.bufadd(root .. '/rejected'))
vim.fn.bufload(vim.fn.bufadd(root .. '/explicit-empty'))
local opts = {
  provider = 'codex',
  root = root,
  exclude = { '**/vendor/**' },
  readonly_paths = { 'ref' },
  targets = { 'selected', 'ignored-dir/nested/selected', 'explicit-empty' },
  unnamed = { buf = scratch, path = 'untitled' },
}
local function open(done) return Workspace.open(opts, done) end
local events = {}
opts.progress = function(action, detail) events[#events + 1] = action .. ' ' .. detail end
local ws, err = await(open)
if err and err:find('Bubblewrap') then
  assert(arg[1] ~= 'required', err)
  print('ok - sandbox unavailable · failed closed')
  return
end
assert(ws, err)
assert(vim.tbl_contains(events, 'mounting workspace'), vim.inspect(events))
local listing = shell(ws, 'ls -A')
for index in ipairs(denied_assets) do
  local name = 'asset-' .. index
  assert(not listing:find(name, 1, true), 'listed credential in binary asset ' .. index)
  assert(not uv.fs_lstat(ws.path .. '/' .. name), 'exposed credential in binary asset ' .. index)
end
assert(not listing:find('credentials-inline', 1, true))
assert(not listing:find('asset-split', 1, true))
assert(not uv.fs_lstat(ws.path .. '/asset-split'))
opts.progress = nil
local other = assert(await(open))
assert(ws.path ~= other.path and ws.root == root)
assert(ws:current('a.lua') and ws:current('fresh/sub/new') and not ws:current('../sibling'))
assert(ws.live.dirty.buf == buf and ws.live.dirty.modified)
assert(#call(ws, 'scan') == 0)
assert(vim.trim(shell(ws, 'pwd')) == root)
local codex = vim.env.CODEX_HOME
assert(uv.fs_symlink(root, parent .. '/project-alias'))
vim.env.CODEX_HOME = parent .. '/project-alias/state'
assert(not ws:wrap({ '/usr/bin/true' }) and not uv.fs_stat(root .. '/state'))
vim.env.CODEX_HOME = codex
shell(
  ws,
  [[
test "$(cat dirty)" = unsaved
test "$(cat untitled)" = untitled
test "$(cat selected)" = "selected dirty"
test "$(cat ignored-dir/nested/selected)" = nested
test "$(cat not-yet-saved)" = visible
test "$(cat not-on-disk-dir/sub/file)" = 'new directory'
test -f explicit-empty
test ! -e rejected
test "$(cat .dot)" = dotfile
test -z "$LLMFE_EXAMPLE_PRIVATE"
test -z "$NVIM"
test ! -e "$HOME/.ssh/id_rsa"
test ! -e ../sibling
for f in .env.prod private.key vendor/a ignored credentials-inline credentials-inline.dat asset-split link \
         newly-hidden unsaved-ignored not-on-disk; do
  test ! -e "$f" || exit 1
done
test ! -e .git
if git rev-parse --git-dir 2>/dev/null; then exit 1; fi
test "$(cat "$CODEX_HOME/config.toml")" = '# settings'
if (echo bad > "$CODEX_HOME/config.toml") 2>/dev/null; then exit 1; fi
echo session > "$CODEX_HOME/session"
echo ephemeral > "$HOME/scratch"
if (echo bad > ref) 2>/dev/null; then exit 1; fi
if mv ref stolen 2>/dev/null; then exit 1; fi
echo 'return 42' > a.lua
chmod 755 a.lua
echo changed > dirty
mv folder/old renamed
rm gone
mkdir -p fresh/sub
echo made > fresh/sub/new
chmod 755 fresh/sub/new
printf '\357\273\277new\r\nline\r\n' > dos
printf 'asset\0new' > b.dat
printf 'other\0new' > other.dat
]]
)
assert(get(vim.env.CODEX_HOME .. '/session') == 'session\n')
assert(not uv.fs_lstat(vim.env.HOME .. '/scratch'))
assert(get(root .. '/.git/HEAD') == host_head and get(root .. '/a.lua') == 'return 0\n')
assert(get(root .. '/dirty') == 'on disk\n' and vim.fn.getline(1) == 'unsaved')
assert(not uv.fs_lstat(root .. '/not-on-disk-dir'))
assert(get(root .. '/gone') == 'delete\n' and not uv.fs_stat(root .. '/renamed'))
assert(#call(other, 'scan') == 0)
assert(shell(other, 'cat a.lua') == 'return 0\n')
other:close()
local first = call(ws, 'scan')
local ops = index(first)
assert(#first == 10, vim.inspect(first))
assert(ops['text/a.lua'].after == 'return 42')
assert(ops['text/dirty'].before == 'unsaved')
assert(ops['text/fresh/sub/new'].new)
assert(ops['mode/a.lua'].mode == 493)
assert(ops['mode/fresh/sub/new'].mode == 493)
assert(ops['rename/folder/old'].to == 'renamed')
assert(ops['binary/b.dat'].size == 9 and ops['binary/other.dat'].new)
local dos = ops['text/dos']
assert(dos.fileformat == 'dos' and dos.bomb and not dos.old_eol and dos.eol)
assert(dos.before == 'old\nline' and dos.after == 'new\nline')
assert(vim.deep_equal(first, call(ws, 'scan')))
local syntax = call(ws, 'syntax')
assert(syntax.by_path['a.lua'].ft == 'lua', vim.inspect(syntax))
local patch = ws.patch_name
local read_patch = 'if (echo bad > ' .. patch .. ') 2>/dev/null; then exit 1; fi\ncat ' .. patch
local diff = shell(ws, 'if (echo bad > a.lua) 2>/dev/null; then exit 1; fi\n' .. read_patch, true)
assert(shell(ws, read_patch) == diff)
assert(diff:find('+return 42', 1, true) and diff:find('rename to renamed', 1, true), diff)
assert(not diff:find('untitled', 1, true))
print('ok - isolated native projects · live buffers · references · syntax · shared read-only patch')

call(ws, 'apply', ops['mode/a.lua'])
assert(bit.band(uv.fs_stat(root .. '/a.lua').mode, 511) == 493 and get(root .. '/a.lua') == 'return 0\n')
call(ws, 'apply', ops['binary/b.dat'])
call(ws, 'apply', ops['binary/other.dat'])
assert(get(root .. '/b.dat') == 'asset\0new' and get(root .. '/other.dat') == 'other\0new')
assert(api.nvim_buf_get_lines(asset, 0, -1, true)[1] == 'asset\0new' and not vim.bo[asset].modified)
call(ws, 'apply', ops['rename/folder/old'])
assert(not uv.fs_lstat(root .. '/folder/old') and get(root .. '/renamed') == 'move\n')
assert(api.nvim_buf_get_name(moved) == root .. '/renamed' and not vim.bo[moved].modified)
assert(api.nvim_get_current_buf() == buf and vim.fn.getline(1) == 'unsaved')
local function denied(op, reason)
  local _, problem = await(function(done) ws:apply(op, done) end)
  assert(problem and problem:find(reason, 1, true), tostring(problem))
end
denied(ops['rename/folder/old'], 'stale')
denied(ops['text/dirty'], 'stale')
denied(ops['mode/fresh/sub/new'], 'save')
local name = 'fresh/sub/new'
put(root .. '/' .. name, 'made\n')
local saved = vim.fn.bufadd(root .. '/' .. name)
vim.fn.bufload(saved)
ws:written(name, saved)
call(ws, 'apply', ops['mode/' .. name])
assert(bit.band(uv.fs_stat(root .. '/' .. name).mode, 511) == 493)
put(root .. '/gone', 'external edit\n')
assert(not ws:current('gone'))
denied(ops['delete/gone'], 'stale')
assert(get(root .. '/gone') == 'external edit\n')
ws:close()
assert(
  vim.wait(5000, function() return not uv.fs_lstat(ws.private) and not uv.fs_lstat(other.private) end, 5)
)
print('ok - separate binary · rename · chmod · stale source refusal · cleanup')

local next_ws = assert(await(open))
ws = next_ws
assert(ws.stamps.renamed and not ws.stamps['folder/old'])
if jit then
  local wakes = 0
  local stop = ws:watch(function() wakes = wakes + 1 end)
  assert(#call(ws, 'scan') == 0)
  local path = ws.path .. '/ignored-dir/nested/selected'
  local writer = assert(uv.fs_open(path, 'w', 420))
  assert(uv.fs_write(writer, 'editing', 0))
  vim.wait(70)
  assert(wakes == 0, 'partial write announced before close')
  put(ws.path .. '/fresh/folder/new.txt', 'created\n')
  assert(vim.wait(2000, function() return wakes > 0 end, 5), 'new directory write not announced')
  local nested = index(call(ws, 'scan'))
  assert(nested['text/fresh/folder/new.txt'] and not nested['text/ignored-dir/nested/selected'])
  -- A writer can open and fill a new file before the first watch on its
  -- parent exists. Both an immediate scan and a later one must skip it.
  vim.fn.mkdir(ws.path .. '/another/new', 'p')
  local nested_writer = assert(uv.fs_open(ws.path .. '/another/new/partial', 'w', 420))
  assert(uv.fs_write(nested_writer, 'part', 0))
  assert(not index(call(ws, 'scan'))['text/another/new/partial'])
  vim.wait(70)
  assert(not index(call(ws, 'scan'))['text/another/new/partial'])
  local active = wakes
  assert(uv.fs_write(nested_writer, 'ial', 4))
  uv.fs_close(nested_writer)
  assert(vim.wait(2000, function() return wakes > active end, 5))
  assert(index(call(ws, 'scan'))['text/another/new/partial'].after == 'partial')
  local opened = wakes
  uv.fs_close(writer)
  assert(vim.wait(2000, function() return wakes > opened end, 5), 'close not announced')
  local sealed = wakes
  assert(uv.fs_rename(path, ws.path .. '/moved'))
  assert(vim.wait(2000, function() return wakes > sealed end, 5), 'move not announced')
  stop()
  sealed = wakes
  put(ws.path .. '/moved', 'revised\n')
  local mixed = index(call(ws, 'scan'))
  assert(mixed['delete/ignored-dir/nested/selected'] and mixed['text/moved'])
  assert(not mixed['rename/ignored-dir/nested/selected'])
  assert(wakes == sealed, 'stopped listener delivered a callback')
  print('ok - completed writes and atomic moves wake a live request · edited moves stay reviewable')
end
shell(
  ws,
  [[
mv dirty dirty2
rm gone
echo 'return 10' > a.lua
]]
)
local pending = index(call(ws, 'scan'))
denied(pending['rename/dirty'], 'dirty')
assert(get(root .. '/dirty') == 'on disk\n' and not uv.fs_lstat(root .. '/dirty2'))
call(ws, 'apply', pending['delete/gone'])
assert(not uv.fs_stat(root .. '/gone') and not api.nvim_buf_is_loaded(gone))
shell(ws, 'echo "return 0" > a.lua')
local reverted = index(call(ws, 'scan'))
assert(not reverted['text/a.lua'])
shell(ws, 'ln -s ../sibling alias')
local _, conflict = await(function(done) ws:scan(done) end)
assert(conflict and conflict:find('link', 1, true))
assert(get(parent .. '/sibling') == 'private')
ws:close()
ws = assert(await(open))
assert(not ws.stamps.gone and not ws.stamps['folder/old'])
shell(
  ws,
  [[
printf 'updated\0binary' > b.dat
printf 'other\0binary' > other.dat
printf 'created\0binary' > executable.dat
mkdir incoming
printf 'no\0escape' > incoming/binary.dat
chmod 755 b.dat other.dat executable.dat
]]
)
local binaries = index(call(ws, 'scan'))
local function mode(name) return bit.band(uv.fs_stat(root .. '/' .. name).mode, 511) end
local k = 'binary/b.dat'
local binary = binaries[k]
assert(binary and binary.fingerprint and binaries['mode/b.dat'])
shell(ws, [[printf 'updated\0binary' > b.dat]])
binaries = index(call(ws, 'scan'))
assert(binary.fingerprint == binaries[k].fingerprint)
assert(uv.fs_symlink(parent, root .. '/incoming'))
denied(binaries['binary/incoming/binary.dat'], 'stale')
assert(not uv.fs_stat(parent .. '/binary.dat'))
assert(uv.fs_unlink(root .. '/incoming'))
denied(binary, 'stale')
call(ws, 'apply', binaries[k])
assert(get(root .. '/b.dat') == 'updated\0binary' and mode('b.dat') == 420)
call(ws, 'apply', binaries['mode/b.dat'])
assert(mode('b.dat') == 493)
call(ws, 'apply', binaries['mode/other.dat'])
assert(get(root .. '/other.dat') == 'other\0new' and mode('other.dat') == 493)
call(ws, 'apply', binaries['binary/other.dat'])
assert(get(root .. '/other.dat') == 'other\0binary' and mode('other.dat') == 493)
denied(binaries['mode/executable.dat'], 'approve')
call(ws, 'apply', binaries['binary/executable.dat'])
assert(mode('executable.dat') == 420)
call(ws, 'apply', binaries['mode/executable.dat'])
assert(mode('executable.dat') == 493)
ws:close()
print('ok - binary fingerprint · permissions require independent consent in either order')
local race = {}
for _, file in ipairs({ 'visible', 'late-rename', 'late-delete', 'late-binary', 'locked' }) do
  put(root .. '/' .. file, file .. '\n')
  race[file] = load_file(file)
end
local original = api.nvim_get_current_win()
local visible = api.nvim_open_win(race.visible, false, { split = 'right', win = original })
ws = assert(await(open))
shell(
  ws,
  [[
rm visible late-delete locked
mv late-rename renamed-late
printf 'replace\0asset' > late-binary
]]
)
local requested = index(call(ws, 'scan'))
call(ws, 'apply', requested['delete/visible'])
assert(api.nvim_win_get_buf(visible) == race.visible and api.nvim_get_current_win() == original)
assert(
  api.nvim_buf_get_name(race.visible) == ''
    and api.nvim_buf_get_lines(race.visible, 0, -1, true)[1] == 'visible'
)
api.nvim_win_close(visible, false)
local function pending_apply(kind, file)
  local source = race[file]
  local _, problem = await(function(done)
    ws:apply(requested[kind .. '/' .. file], done)
    if file == 'locked' then
      vim.bo[source].modifiable = false
    else
      api.nvim_buf_set_lines(source, 0, -1, true, { 'typed while applying' })
    end
  end)
  assert(not problem, problem)
  assert(api.nvim_buf_get_name(source) == root .. '/' .. file and api.nvim_get_current_win() == original)
  if file == 'locked' then
    assert(not vim.bo[source].modifiable)
  else
    assert(
      vim.bo[source].modified and api.nvim_buf_get_lines(source, 0, -1, true)[1] == 'typed while applying'
    )
  end
end
pending_apply('rename', 'late-rename')
pending_apply('delete', 'late-delete')
pending_apply('binary', 'late-binary')
pending_apply('delete', 'locked')
assert(get(root .. '/renamed-late') == 'late-rename\n' and get(root .. '/late-binary') == 'replace\0asset')
ws:close()
ws = assert(await(open))
assert(not ws.stamps.locked and not ws.stamps.visible)
assert(get(ws.path .. '/late-binary') == 'typed while applying\n')
ws:close()
print('ok - confirmed operation updates pristine buffers · windows, new typing and locks stay intact')
live('.gitignore', { '*' })
ws = assert(await(open))
assert(not ws.stamps['a.lua'] and not ws.stamps['.gitignore'] and not ws.stamps['dirty'])
assert(ws.stamps.selected and ws.stamps.ref and ws.stamps.untitled)
ws:close()
local interrupted
local cancel = open(function() interrupted = true end)
cancel()
vim.wait(50)
assert(not interrupted)
local stop, count = nil, 0
opts.progress = function(action)
  count = count + 1
  if action == 'scanning' then stop() end
end
stop = open(function() interrupted = true end)
assert(vim.wait(3000, function() return count >= 2 end, 5))
local at_cancel = count
vim.wait(100)
assert(not interrupted and count == at_cancel)
opts.progress = nil
local isolate = require('llmfe.native_isolate')
local command = isolate.command
isolate.command = function() error('provider configuration') end
local _, failure = await(open)
isolate.command = command
assert(failure == 'Bubblewrap configuration failed', failure)
print('ok - dirty rename blocked · revert · symlink refused · cancellation')
