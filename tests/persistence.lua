local uv, api, llmfe = vim.uv, vim.api, require('llmfe')
local root = vim.env.LLMFE_PROJECT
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
      }, { env = { LLMFE_PROJECT = root, LLMFE_STAGE = tostring(i), XDG_STATE_HOME = root .. '/state' } })
      :wait(6000)
    assert(result.code == 0, result.stderr)
  end
  vim.fn.delete(root, 'rf')
  print('ok - 3 Neovim processes, immediate private records, reconcile undo, resume, forget')
  return
end

local stage = tonumber(vim.env.LLMFE_STAGE)
local path = vim.fn.stdpath('state') .. '/llmfe/' .. vim.fn.sha256(root) .. '.json'
local previous = vim.fn.stdpath('state') .. '/ai_fe'
if stage == 2 then
  -- Simulate upgrading a project that already has decisions and a provider session.
  assert(uv.fs_rename(vim.fs.dirname(path), previous))
  local workspace = previous .. '/work/' .. vim.fn.sha256(root)
  vim.fn.mkdir(workspace, 'p', 448)
  assert(require('llmfe.providers.process').workspace(root) == workspace)
end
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
llmfe.setup({ root = root, provider = provider, context_bytes = 0 })
assert(not submitted and resumed == false)
vim.cmd('LLMFE update in this file')
assert(vim.wait(2000, function() return llmfe.status().phase == 'review' end, 5), vim.inspect(llmfe.status()))
if stage == 1 then
  assert(resumed == nil and #submitted.decisions == 0)
  api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
  assert(vim.fn.getline(1) == 'FIRST' and not summary)
  local partial = records()
  assert(#partial == 1 and partial[1].accepted, vim.inspect(partial))
  api.nvim_feedkeys(vim.keycode('<Esc>u'), 'mx', false)
  assert(vim.fn.getline(1) == 'first')
  vim.cmd('LLMFE')
  api.nvim_feedkeys(vim.keycode('<BS>'), 'mx', false)
  assert(vim.wait(800, function() return not llmfe.status().compacting end, 5))
  assert(summary and #summary == 2 and summary[1].live == 'first', vim.inspect(summary))
  assert(not summary[2].accepted)
  assert(vim.deep_equal(summary, records()))
elseif stage == 2 then
  assert(resumed == 'persisted-id')
  assert(#submitted.decisions == 2 and submitted.decisions[1].live == 'first')
  assert(#records() == 2 and not uv.fs_lstat(previous .. '/' .. vim.fs.basename(path)))
  vim.cmd('LLMFEForget')
  assert(not uv.fs_lstat(path))
else
  assert(resumed == nil and #submitted.decisions == 0)
  vim.cmd('LLMFE!')
end
