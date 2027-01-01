local uv, fn = vim.uv, vim.fn
local base = fn.tempname()
vim.env.XDG_STATE_HOME = base .. '/state'
local j = require('llmfe.journal').open(base, 'test')
assert(j:read(function() error('unexpected state') end))
assert(not uv.fs_lstat(j.dir), 'empty read created state')
local writers = {}
for i = 1, 3 do
  writers[i] = vim.system({
    vim.v.progpath, '--headless', '-u', 'NONE', '-i', 'NONE', '-n', '--cmd', 'set rtp^=.',
    '-c', ([[lua local journal = require('llmfe.journal').open(%q, 'test')
      for n = 1, 50 do assert(journal:append({ id = %d, n = n, text = string.rep('a', 4096) })) end
    ]]):format(base, i),
    '+qa!',
  })
end
for _, p in ipairs(writers) do
  local result = p:wait(5000)
  assert(result.code == 0 and result.stderr == '', result.stderr)
end
local counts = { 0, 0, 0 }
assert(j:read(function(entry)
  counts[entry.id] = counts[entry.id] + 1
  assert(entry.n == counts[entry.id] and #entry.text == 4096)
end))
assert(vim.deep_equal(counts, { 50, 50, 50 }))
assert(bit.band(uv.fs_stat(j.dir).mode, 511) == 448)
assert(bit.band(uv.fs_stat(j.path).mode, 511) == 384)
assert(j:forget() and j:forget())

local large = ('α\n%s\t'):rep(80000)
assert(j:append(large))
assert(fn.writefile({ 'broken json', '{"torn":' }, j.path, 'ab') == 0)
assert(j:append('last'))
local items = {}
assert(j:read(function(item) items[#items + 1] = item end))
assert(vim.deep_equal(items, { large, 'last' }))
assert(uv.fs_chmod(j.path, 420))
assert(not j:read(print) and not j:append('private'))
assert(j:forget())

local target = base .. '/other'
fn.writefile({ '"safe"' }, target)
assert(uv.fs_chmod(target, 384))
for _, link in ipairs({ uv.fs_symlink, uv.fs_link }) do
  assert(link(target, j.path))
  assert(not j:read(print) and not j:append('private'))
  assert(j:forget() and uv.fs_stat(target))
  assert(vim.deep_equal(fn.readfile(target), { '"safe"' }))
end
assert(uv.fs_rmdir(j.dir) and uv.fs_symlink(base, j.dir))
assert(not j:append('private') and not j:read(print) and not j:forget())
fn.delete(base, 'rf')
print('ok - atomic journal appends, malformed and long records, permissions and linked paths')
