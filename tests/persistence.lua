local uv, api, ai = vim.uv, vim.api, require('ai_fe')
local root = vim.env.AI_FE_PROJECT
if not root then
  root = vim.fn.tempname()
  vim.fn.mkdir(root, 'p')
  vim.fn.writefile({ 'first', 'keep', 'second' }, root .. '/test.lua')
  for i = 1, 3 do
    local result = vim
      .system({
        vim.v.progpath,
        '-u',
        'NONE',
        '-n',
        '-i',
        'NONE',
        '--headless',
        '--cmd',
        'set rtp+=.',
        '-l',
        'tests/persistence.lua',
      }, { env = { AI_FE_PROJECT = root, AI_FE_STAGE = tostring(i), XDG_STATE_HOME = root .. '/state' } })
      :wait(6000)
    assert(result.code == 0, result.stderr)
  end
  vim.fn.delete(root, 'rf')
  print('ok - 3 Neovim processes, immediate private records, reconcile undo, resume, forget')
  return
end

local stage = tonumber(vim.env.AI_FE_STAGE)
local path = vim.fn.stdpath('state') .. '/ai_fe/' .. vim.fn.sha256(root) .. '.json'
local function records()
  assert(bit.band(uv.fs_stat(path).mode, 511) == 384)
  return vim.json.decode(table.concat(vim.fn.readfile(path), '\n')).decisions
end
vim.cmd.edit(root .. '/test.lua')
local provider, resumed, submitted, summary = {}, false
function provider.resume(id) resumed = id end
function provider.request(req, cb)
  submitted = vim.json.decode(req.prompt)
  cb(nil, {
    edits = {
      { target = 'file_1', before = 'first', after = 'FIRST' },
      { target = 'file_1', before = 'second', after = 'SECOND' },
    },
  }, 'persisted-id')
end
function provider.compact(data, cb)
  assert(not summary)
  summary = vim.json.decode(data)
  cb()
end
ai.setup({ root = root, provider = provider, context_bytes = 0 })
assert(not submitted and resumed == false)
vim.cmd('AI update in this file')
assert(vim.wait(2000, function() return ai.status().phase == 'review' end, 5), vim.inspect(ai.status()))
if stage == 1 then
  assert(resumed == nil and #submitted.decisions == 0)
  api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
  assert(vim.fn.getline(1) == 'FIRST' and not summary)
  local partial = records()
  assert(#partial == 1 and partial[1].accepted, vim.inspect(partial))
  api.nvim_feedkeys(vim.keycode('<Esc>u'), 'mx', false)
  assert(vim.fn.getline(1) == 'first')
  vim.cmd('AI')
  api.nvim_feedkeys(vim.keycode('<BS>'), 'mx', false)
  assert(vim.wait(800, function() return not ai.status().compacting end, 5))
  assert(summary and #summary == 2 and summary[1].live == 'first', vim.inspect(summary))
  assert(not summary[2].accepted)
  assert(vim.deep_equal(summary, records()))
elseif stage == 2 then
  assert(resumed == 'persisted-id')
  assert(#submitted.decisions == 2 and submitted.decisions[1].live == 'first')
  vim.cmd('AIForget')
  assert(not uv.fs_lstat(path))
else
  assert(resumed == nil and #submitted.decisions == 0)
  vim.cmd('AI!')
end
