local llmfe = require('llmfe')
local api = vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/src', 'p')
vim.env.XDG_STATE_HOME = root .. '/state'
vim.g.mapleader = ','
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function current() return api.nvim_buf_get_lines(0, 0, -1, false) end
local function wait(expect, ready)
  assert(
    vim.wait(1800, function() return llmfe.status().phase == expect and (not ready or ready()) end, 5),
    vim.inspect(llmfe.status())
  )
end
local function eq(a, b) assert(vim.deep_equal(a, b), vim.inspect(a) .. ' ~= ' .. vim.inspect(b)) end
local starts, compactions, requests, cancels = 0, 0, {}, 0
local reply
local fake = {
  start = function() starts = starts + 1 end,
  request = function(req, cb)
    local p = vim.json.decode(req.prompt)
    requests[#requests + 1] = p
    reply(p, function(value)
      if type(value) == 'table' then value = vim.json.encode({ edits = value }) end
      cb(nil, value, 'session-test')
    end)
  end,
  compact = function(decisions, cb)
    compactions = compactions + 1
    cb()
  end,
  cancel = function() cancels = cancels + 1 end,
}
local function simple(replacement)
  reply = function(p, cb)
    local t = p.targets[1]
    cb({ { target = t.id, before = t.text, after = replacement } })
  end
end

local lines = { 'a', '-', 'b', '-', 'c', '-', 'd', '-', 'e' }
vim.fn.writefile(lines, root .. '/src/example.lua')
vim.cmd.edit(root .. '/src/example.lua')
local original = api.nvim_get_current_buf()
local enter = function() error('old Enter') end
vim.keymap.set('n', '<CR>', enter, { buffer = true, desc = 'saved' })
dofile('tests/fixtures/adapter.lua')(fake)
llmfe.setup({ root = root })
simple('A\n-\nB\n-\nC\n-\nD\n-\nE')
feed('ggVG,auppercase<CR>')
wait('review')
eq(requests[1].instruction, 'uppercase')
eq(requests[1].targets[1].text, table.concat(lines, '\n'))
eq(llmfe.status().total, 5)
eq(current(), lines)
feed('<CR><BS><CR><BS><CR>')
wait('idle', function() return compactions == 1 end)
eq(current(), { 'A', '-', 'b', '-', 'C', '-', 'd', '-', 'E' })
eq(vim.fn.maparg('<CR>', 'n', false, true).callback, enter)
eq(vim.fn.readfile(root .. '/src/example.lua'), lines)
feed('uuu')
eq(current(), lines)
print('ok - visual mapping, 5 decisions, 3 undo blocks')

simple('initial')
feed('gg,aone<CR>')
wait('review')
for i = 1, 4 do
  simple('version' .. i)
  feed(',aretry<CR>')
  wait('review')
  eq(llmfe.status().variants, i + 1)
end
eq(requests[#requests].previous, 'version3')
eq(starts, 1)
feed('<Tab><Tab><CR>')
wait('idle')
eq(vim.fn.getline(1), 'version1')
eq(vim.fn.maparg('<Tab>', 'n'), '')
print('ok - four revisions, previous variants, same session')

local later
reply = function(_, cb) later = cb end
feed('gg,afix<CR>')
assert(vim.wait(1500, function() return later end, 5))
vim.cmd('enew')
local other = api.nvim_get_current_buf()
later({ { target = 'file_1', before = 'version1', after = 'background' } })
wait('paused')
eq(api.nvim_get_current_buf(), other)
feed(',a')
wait('review')
eq(api.nvim_get_current_buf(), original)
feed('<Esc>')
wait('paused')
eq(vim.fn.maparg('<CR>', 'n', false, true).callback, enter)
feed(',a<BS>')
wait('idle')
eq(vim.fn.getline(1), 'version1')
print('ok - background completion, pause, resume, reject')

local function defer()
  later = nil
  feed('gg,arewrite<CR>')
  assert(vim.wait(1500, function() return later end, 5))
end
defer()
api.nvim_buf_set_lines(0, 0, 1, false, { 'manual' })
later({ { target = 'file_1', before = 'version1', after = 'overwritten' } })
wait('review')
assert(llmfe.status().stale)
feed('<CR>')
eq(vim.fn.getline(1), 'manual')
simple('fresh')
feed(',aretry<CR>')
wait('review')
eq(requests[#requests].targets[1].text, 'manual')
feed('<CR>')
wait('idle')
eq(vim.fn.getline(1), 'fresh')
print('ok - stale result blocked, targeted retry')

reply = function(_, cb) later = cb end
defer()
vim.cmd('Llfme!')
eq(cancels, 1)
later({ { target = 'file_1', before = 'fresh', after = 'bad' } })
vim.wait(10)
wait('idle')
eq(vim.fn.getline(1), 'fresh')
simple('kept')
vim.cmd('Llfme revise')
wait('review')
reply = function(_, cb) cb('not JSON') end
vim.cmd('Llfme malformed')
wait('review')
eq(llmfe.status().error, 'json')
feed('<CR>')
eq(vim.fn.getline(1), 'kept')
print('ok - cancel race + invalid revision retains preview')

vim.fn.writefile({ 'second' }, root .. '/src/second.lua')
vim.fn.writefile({ 'excluded' }, root .. '/src/off.lua')
reply = function(p, cb)
  local a, b = unpack(p.targets)
  eq(#p.targets, 2)
  eq(a.path, 'src/example.lua')
  eq(b.path, 'src/second.lua')
  assert(a.text:match('^kept'))
  cb({
    { target = a.id, before = 'kept', after = 'first-edit' },
    { target = b.id, before = 'second', after = 'second-edit' },
  })
end
vim.cmd('Llfme @src/*.lua !src/off.lua update both')
wait('review')
local win = api.nvim_get_current_win()
feed('<CR>')
wait('review')
eq(api.nvim_get_current_win(), win)
eq(vim.fn.expand('%:t'), 'second.lua')
feed('<CR>')
wait('idle')
eq(vim.fn.getline(1), 'second-edit')
eq(api.nvim_buf_get_lines(original, 0, 1, false), { 'first-edit' })
eq(vim.fn.readfile(root .. '/src/second.lua'), { 'second' })
eq(vim.fn.readfile(root .. '/src/off.lua'), { 'excluded' })
print('ok - same-window multi-file, dirty sources + exclusions')

simple('new code')
vim.cmd('Llfme + src/new.lua implement')
wait('review')
eq(vim.fn.expand('%:t'), 'new.lua')
assert(not vim.uv.fs_stat(root .. '/src/new.lua'))
feed('<BS>')
wait('idle')
eq(vim.fn.expand('%:t'), 'second.lua')
assert(not vim.uv.fs_stat(root .. '/src/new.lua'))
vim.cmd('Llfme + src/new.lua implement')
wait('review')
feed('<CR>')
wait('idle')
eq(vim.fn.getline(1), 'new code')
assert(not vim.uv.fs_stat(root .. '/src/new.lua'))
vim.cmd('silent write')
eq(vim.fn.readfile(root .. '/src/new.lua'), { 'new code' })
print('ok - new file needs Enter and :w')
vim.fn.delete(root, 'rf')
