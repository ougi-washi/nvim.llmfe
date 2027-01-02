local llmfe, api, uv = require('llmfe'), vim.api, vim.uv
local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/src', 'p')
vim.fn.mkdir(root .. '/tests', 'p')
vim.fn.writefile({ 'long name = 1;', 'long next = 2;' }, root .. '/src/main.c')
vim.fn.writefile({ 'long name = 3;' }, root .. '/src/other.c')
vim.fn.writefile({ 'secret' }, root .. '/tests/deny.c')
vim.cmd.edit(root .. '/src/main.c')
vim.g.mapleader = ','
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait(state)
  assert(vim.wait(1800, function() return llmfe.status().phase == state end, 5), vim.inspect(llmfe.status()))
end
local checkout, normal_ga, completion = function() vim.bo.readonly = false end, function() end, function() end
vim.keymap.set('n', '<F2>', checkout)
vim.keymap.set('n', 'ga', normal_ga)
vim.keymap.set('i', '<CR>', completion)
local calls = {}
local fake = {
  request = function(req, reply)
    calls[#calls + 1] = vim.json.decode(req.prompt)
    local t = req.targets[1]
    reply(nil, { edits = { { target = t.id, before = t.text, after = 'edited' } } })
  end,
}
dofile('tests/fixtures/adapter.lua')(fake)
llmfe.setup({ root = root, memory = { persist = false }, discovery = false })
assert(vim.fn.maparg(',a', 'n', false, true).callback)
local function confirm(cmd, keys)
  local captured
  api.nvim_create_autocmd(
    'CmdlineLeave',
    { once = true, callback = function() captured = vim.fn.getcmdline() end }
  )
  api.nvim_feedkeys(vim.keycode(keys), 'nt', false)
  llmfe.edit(cmd)
  assert(vim.wait(2000, function() return captured ~= nil end, 5), vim.inspect(llmfe.status()))
  return captured
end
local filter = confirm('shorten in C files, skip generated and tests', '<CR>')
assert(filter == '@**/*.c !**/generated/** !**/tests/**', filter)
wait('review')
assert(#calls[1].targets == 2 and calls[1].instruction == 'shorten')
assert(not vim.json.encode(calls[1]):find('secret'))
feed('<BS>')
wait('idle')
filter = confirm('create src/test.h for these declarations', '<Esc>')
wait('idle')
assert(filter == '+ src/test.h' and #calls == 1)
filter = confirm('edit in C files', '<C-U>@src/other.c<CR>')
wait('review')
assert(#calls[2].targets == 1 and calls[2].targets[1].path == 'src/other.c')
feed('<BS>')
vim.cmd('edit ' .. root .. '/src/main.c')
print('ok - inferred scope, edit filter, exclusion, cancel creation')

vim.bo.readonly = true
feed('gg0wve:llmfe rename<CR>')
wait('review')
assert(calls[3].targets[1].text == 'name', vim.inspect(calls[3].targets))
feed('<CR>')
assert(vim.fn.getline(1) == 'long name = 1;' and llmfe.status().phase == 'review')
feed('<F2><CR>')
wait('idle')
assert(vim.fn.getline(1) == 'long edited = 1;')
feed('u')
assert(vim.fn.getline(1) == 'long name = 1;')
assert(vim.fn.maparg('<F2>', 'n', false, true).callback == checkout)
assert(vim.fn.maparg('ga', 'n', false, true).callback == normal_ga)
assert(vim.fn.maparg('<CR>', 'i', false, true).callback == completion)
print('ok - visual Ex range, read-only, F2 checkout, ga + completion')

-- An on-disk change of identity between preview and acceptance is not trusted.
llmfe.edit('rewrite')
wait('review')
local path = root .. '/src/main.c'
assert(uv.fs_rename(path, path .. '.original'))
assert(uv.fs_symlink(root .. '/tests/deny.c', path))
feed('<CR>')
wait('paused')
assert(llmfe.status().error == 'symlink', vim.inspect(llmfe.status()))
assert(vim.fn.getline(1) == 'long name = 1;')
assert(vim.fn.readfile(path)[1] == 'secret')
vim.cmd('Llmfe!')
assert(uv.fs_unlink(path))
assert(uv.fs_rename(path .. '.original', path))
print('ok - path rechecked before apply')
vim.fn.delete(root, 'rf')
