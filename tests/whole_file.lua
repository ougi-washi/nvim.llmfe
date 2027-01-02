local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.g.mapleader = ','
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait(phase)
  assert(vim.wait(2000, function() return llmfe.status().phase == phase end, 5), vim.inspect(llmfe.status()))
end
local sent = {}
dofile('tests/fixtures/adapter.lua')({
  request = function(req, done)
    local body = vim.json.decode(req.prompt)
    sent[#sent + 1] = body
    local file = body.targets[1]
    done(nil, { edits = { { target = file.id, before = 'requested', after = 'revised' } } })
  end,
})
llmfe.setup({
  root = root,
  memory = { persist = false },
})

local lines = { 'requested', 'unchanged', 'elsewhere' }
local function whole_file()
  local body = sent[#sent]
  assert(#body.targets == 1)
  local t = body.targets[1]
  assert(t.mode == 'file' and t.line == nil and t.col == nil, vim.inspect(t))
  assert(t.text == table.concat(lines, '\n'), vim.inspect(t))
  for _, part in ipairs(body.context) do
    assert(part.path ~= t.path, 'cursor excerpt duplicated the editable file')
  end
end
api.nvim_buf_set_lines(0, 0, -1, false, lines)
feed('G$,areplace requested<CR>')
wait('review')
whole_file()
feed('<CR>')
wait('idle')
assert(vim.deep_equal(vim.fn.getline(1, '$'), { 'revised', 'unchanged', 'elsewhere' }))

for _, path in ipairs({ 'exists', 'unsaved' }) do
  if path == 'exists' then vim.fn.writefile({ 'disk' }, root .. '/' .. path) end
  vim.cmd('hide edit ' .. root .. '/' .. path)
  api.nvim_buf_set_lines(0, 0, -1, false, lines)
  api.nvim_win_set_cursor(0, { 3, 2 })
  vim.cmd('Llfme replace requested')
  wait('review')
  whole_file()
  assert(sent[#sent].targets[1].path == path)
  feed('<BS>')
  wait('idle')
  vim.cmd('1,1Llfme replace requested')
  wait('review')
  local target = sent[#sent].targets[1]
  assert(target.mode == 'lines' and target.line == 1 and target.text == 'requested')
  feed('<BS>')
  wait('idle')
end
assert(vim.fn.readfile(root .. '/exists')[1] == 'disk' and not vim.uv.fs_stat(root .. '/unsaved'))
vim.fn.delete(root, 'rf')
print('ok - plain requests can edit away from cursor, live file scope, exact ranges')
