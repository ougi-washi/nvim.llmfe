local Workspace = require('llmfe.native_workspace')
local stamp = require('llmfe.inventory').stamp
local uv, fn = vim.uv, vim.fn
local root = fn.tempname()
local function put(name, text)
  local path = root .. '/' .. name
  fn.mkdir(vim.fs.dirname(path), 'p')
  assert(fn.writefile({ text }, path) == 0)
end
local function await(start)
  local result
  start(function(err, value) result = { err, value } end)
  assert(vim.wait(15000, function() return result end, 5), 'workspace stalled')
  return result[2], result[1]
end
local function open()
  return await(function(done) Workspace.open({ root = root }, done) end)
end
local function shell(ws, cmd, readonly)
  local argv = assert(ws:wrap({ '/bin/sh', '-ec', cmd }, readonly))
  local result = vim.system(argv):wait()
  assert(result.code == 0, cmd .. '\n' .. vim.inspect(result))
  return result.stdout
end
local function scan(ws)
  local changes = assert(await(function(done) ws:scan(done) end))
  local by_path = {}
  for _, op in ipairs(changes) do
    assert(not by_path[op.path], 'unexpected operation ' .. op.kind .. ' ' .. op.path)
    by_path[op.path] = op
  end
  return by_path, #changes
end
local function unchanged(ws)
  local _, count = scan(ws)
  return count == 0
end
local asset, size = 'assets/unused.bin', 32 * 1024 * 1024
put('src/main', 'original')
put('src/readme', 'reference')
put('remove/deep/a', 'gone')
put('remove/b', 'replace')
put('move/path/c', 'same')
put('late/stale', 'stale')
put('swap/f', 'ordinary')
put(asset, 'unused')
local fd = assert(uv.fs_open(root .. '/' .. asset, 'r+', 0))
assert(uv.fs_ftruncate(fd, size))
uv.fs_close(fd)
assert(vim.system({ 'git', 'init', '--quiet', '--template=' }, { cwd = root }):wait().code == 0)
local original = {}
for _, name in ipairs({ '.git/HEAD', 'src/main', 'src/readme', 'remove/deep/a', 'move/path/c', asset }) do
  original[name] = stamp(uv.fs_lstat(root .. '/' .. name))
end
local ws, err = open()
if err and err:find('Bubblewrap') then
  assert(arg[1] ~= 'required', err)
  print('ok - sandbox unavailable · failed closed')
  return
end
assert(ws, err)
assert(not uv.fs_lstat(ws.path .. '/.git'), 'sandbox created a Git repository')
assert(ws.stamps[asset], 'asset was excluded instead of lazy')
assert(not uv.fs_scandir_next(assert(uv.fs_scandir(ws.upper))), 'nonempty private storage')
assert(ws.metrics.read_bytes == 0 and ws.metrics.copied_bytes == 0, vim.inspect(ws.metrics))
assert(shell(ws, 'cat src/readme') == 'reference\n')
assert(unchanged(ws))
assert(ws.metrics.read_bytes >= #'reference\n' and ws.metrics.read_bytes < size, vim.inspect(ws.metrics))
assert(ws.metrics.copied_bytes == 0 and ws.metrics.changed_files == 0)
local validated = ws.metrics.read_bytes
assert(uv.fs_lstat(ws.path .. '/src/readme'))
assert(unchanged(ws) and ws.metrics.read_bytes == validated, 'validated file was reread on stat')
local other = assert(open())
assert(ws.upper ~= other.upper)
shell(ws, 'echo first > src/temp; mv src/temp src/main')
local changes, count = scan(ws)
assert(count == 1 and changes['src/main'].before == 'original' and changes['src/main'].after == 'first')
assert(ws.metrics.copied_bytes >= #'first\n' and ws.metrics.changed_files == 1, vim.inspect(ws.metrics))
assert(not uv.fs_lstat(ws.upper .. '/src/readme') and not uv.fs_lstat(ws.upper .. '/' .. asset))
assert(shell(other, 'cat src/main') == 'original\n' and unchanged(other))
assert(shell(ws, 'cat src/main', true) == 'first\n')
local read_patch = 'cat ' .. fn.shellescape(ws.patch_name)
assert(shell(ws, read_patch):find('+first', 1, true))
local output = ''
local editor = vim.system(assert(ws:wrap({ '/bin/sh', '-ec', 'echo ready; read -r _; ' .. read_patch })), {
  stdin = true,
  stdout = function(_, data) output = output .. (data or '') end,
})
assert(vim.wait(5000, function() return output == 'ready\n' end, 5))
shell(ws, 'echo corrected > src/main')
changes = scan(ws)
assert(changes['src/main'].before == 'original' and changes['src/main'].after == 'corrected')
local diff = shell(ws, read_patch)
assert(diff:find('+corrected', 1, true) and not diff:find('+first', 1, true), diff)
assert(shell(ws, read_patch, true) == diff)
editor:write('go\n')
assert(editor:wait(5000).code == 0 and output == 'ready\n' .. diff, 'editor saw revised patch')
assert(fn.readfile(root .. '/src/main')[1] == 'original')
shell(ws, 'rm src/main; echo original > src/main')
assert(unchanged(ws))
assert(ws.metrics.changed_files == 0 and shell(ws, read_patch) == '')
print('ok - no asset reads or copies · isolated mounts · atomic replacement · correction and reversion')

shell(ws, [[
mv move relocated
rm -r remove
mkdir remove
echo replacement > remove/b
echo new > remove/fresh
]])
changes, count = scan(ws)
assert(count == 4, vim.inspect(changes))
assert(changes['remove/deep/a'].kind == 'delete')
assert(changes['remove/b'].before == 'replace' and changes['remove/b'].after == 'replacement')
assert(changes['remove/fresh'].new and changes['remove/fresh'].after == 'new')
assert(changes['move/path/c'].kind == 'rename' and changes['move/path/c'].to == 'relocated/path/c')
assert(not uv.fs_lstat(root .. '/relocated') and fn.readfile(root .. '/remove/deep/a')[1] == 'gone')
assert(ws.metrics.read_bytes < size and ws.metrics.copied_bytes < size, vim.inspect(ws.metrics))
for name, key in pairs(original) do
  assert(stamp(uv.fs_lstat(root .. '/' .. name)) == key, 'checkout changed ' .. name)
end
print('ok - moved directory · deleted tree · replacement of opaque directory')

local first = assert(uv.fs_open(other.path .. '/src/main', 'w', 420))
local second = assert(uv.fs_open(other.path .. '/src/main', 'r+', 0))
assert(uv.fs_write(first, 'partial', 0))
uv.fs_close(first)
assert(unchanged(other), 'mirrored partial write while another writer remained open')
local incomplete, problem = await(function(done) other:scan(done, true) end)
assert(not incomplete and problem:find('unfinished write', 1, true), problem)
assert(uv.fs_write(second, 'proposed\n', 0))
uv.fs_close(second)
local completed = scan(other)['src/main']
assert(completed.before == 'original' and completed.after == 'proposed')

put('late/stale', 'different version')
put('late/new', 'new on host')
put('src/readme', 'api_key = "' .. fn.sha256('unrelated') .. '"')
assert(uv.fs_rename(root .. '/swap', root .. '/renamed'))
assert(uv.fs_symlink(root .. '/renamed', root .. '/swap'))
assert(not ws:current('late/stale') and not ws:current('swap/f'))
shell(ws, [[
test ! -e late/new
for f in late/stale swap/f; do
  if cat "$f" 2>/dev/null; then exit 1; fi
done
test "$(cat src/readme 2>/dev/null || echo reference)" = reference
]])
put('src/main', 'external')
shell(other, 'echo revised > src/main')
changes = scan(other)
assert(changes['src/main'].before == 'original' and changes['src/main'].after == 'revised')
assert(not other:current('src/main') and fn.readfile(root .. '/src/main')[1] == 'external')
ws:close()
other:close()
assert(vim.wait(5000, function() return not uv.fs_lstat(ws.private) and not uv.fs_lstat(other.private) end))
local fresh = assert(open())
assert(shell(fresh, 'cat src/main late/stale late/new') == 'external\ndifferent version\nnew on host\n')
fresh:close()
assert(vim.wait(5000, function() return not uv.fs_lstat(fresh.private) end))
print('ok - stale and substituted sources blocked · retained original · new request sees current files')

local cache, alias = vim.env.XDG_CACHE_HOME, fn.tempname()
assert(uv.fs_symlink(root, alias))
vim.env.XDG_CACHE_HOME = alias
local unsafe, reason = open()
vim.env.XDG_CACHE_HOME = cache
assert(uv.fs_unlink(alias))
assert(not unsafe and reason:find('cache', 1, true) and not uv.fs_stat(root .. '/nvim'), reason)
print('ok - refused helper cache inside project')
