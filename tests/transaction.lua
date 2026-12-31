local api = vim.api
local range = require('llmfe.range')
local targets = require('llmfe.targets')
local transaction = require('llmfe.transaction')
local validation = require('llmfe.validation')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local config = { max_bytes = 65536 }

local function start(files, ft)
  local plan = { root = root, instruction = 'rename', targets = {} }
  local edits = {}
  for i, file in ipairs(files) do
    local name = file[1]
    local path = root .. '/' .. name
    vim.fn.writefile(vim.split(file[2], '\n', { plain = true }), path)
    plan.targets[i] = { kind = 'file', relative = name, path = path }
    edits[i] = { target = 'file_' .. i, before = file[2], after = file[3] }
  end
  vim.cmd('hide edit ' .. plan.targets[1].path)
  if ft then vim.bo.filetype = ft end
  assert(targets.snapshot(config, { buf = api.nvim_get_current_buf() }, plan))
  local report = assert(validation.check(plan, { edits = edits }, config))
  plan.validation = report
  local edit = { config = config, plan = plan, hunks = report.hunks, index = 1, decisions = {}, applied = 0 }
  function edit:preview()
    local h = self.hunks[self.index]
    local buf = assert(targets.bind(self.plan, self.hunks, h))
    vim.cmd('hide buffer ' .. buf)
    return transaction.check(self)
  end
  function edit:decide(accept)
    local ok, err = transaction.decide(self, accept)
    if not ok then return nil, err end
    if accept then self.applied = self.applied + 1 end
    self.decisions[self.index] = { accepted = accept }
    self.index = self.index + 1
    return true
  end
  function edit:finish()
    local result, rollback = transaction.finish(self)
    targets.release(self.plan)
    range.clear()
    return result, rollback
  end
  return edit
end

local example = function(n)
  return {
    { 'first-' .. n, 'declare oldSymbol\ntail', 'declare newSymbol\ntail' },
    { 'next-' .. n, 'call oldSymbol', 'call newSymbol' },
  }
end
local function read(t) return table.concat(api.nvim_buf_get_lines(t.buf, 0, -1, false), '\n') end
local edit = start(example(1))
local first, second = unpack(edit.plan.targets)
assert(edit:preview() and transaction.hint(edit) == '↔ 2')
vim.fn.writefile({ 'changed on disk' }, second.path)
local ok, err = edit:decide(true)
assert(not ok and err == 'stale', vim.inspect({ ok, err }))
assert(read(first) == first.text and not vim.bo[first.buf].modified)
assert(vim.fn.bufloaded(second.path) == 0, 'preflight loaded an unopened target')
edit:finish()
print('ok - stale unopened file aborts acceptance before any write')

edit = start(example(2))
first, second = unpack(edit.plan.targets)
assert(edit:preview() and edit:decide(true))
assert(edit:preview() and edit:decide(true))
local result, rollback = edit:finish()
assert(result.accepted == 2 and not result.partial and not result.error)
assert(rollback and #result.files == 2)
local front = api.nvim_get_current_buf()
vim.bo[second.buf].readonly = true
ok, err = rollback()
assert(not ok and err == 'readonly' and read(first):find('newSymbol'))
vim.bo[second.buf].readonly = false
assert(rollback())
assert(api.nvim_get_current_buf() == front)
assert(read(first) == first.text and read(second) == second.text)
assert(not rollback() and not vim.bo[first.buf].modified and not vim.bo[second.buf].modified)
assert(vim.fn.readfile(first.path)[1] == 'declare oldSymbol')
print('ok - guarded multi-buffer rollback · original clean state · single use')

edit = start(example(3))
first, second = unpack(edit.plan.targets)
assert(edit:preview() and edit:decide(true))
api.nvim_buf_set_lines(first.buf, 1, 2, true, { 'user text' })
assert(edit:preview() and edit:decide(true))
result, rollback = edit:finish()
assert(result.partial and rollback)
assert(rollback() and read(first) == 'declare oldSymbol\nuser text' and read(second) == second.text)
assert(vim.bo[first.buf].modified)
edit = start(example(4))
first, second = unpack(edit.plan.targets)
assert(edit:preview() and edit:decide(true))
assert(edit:preview() and edit:decide(true))
result, rollback = edit:finish()
api.nvim_buf_set_lines(second.buf, 0, 1, true, { 'manual' })
ok, err = rollback()
assert(not ok and err == 'stale' and read(first):find('newSymbol') and read(second) == 'manual')
print('ok - rollback preserves unrelated edits · later edits invalidate transaction')

edit = start(example(6))
first, second = unpack(edit.plan.targets)
assert(edit:preview() and edit:decide(true))
api.nvim_buf_set_lines(first.buf, 0, 1, true, { 'declare oldSymbol' })
ok, err = edit:preview()
assert(not ok and err == 'stale')
assert(not edit:decide(true) and read(second) == second.text)
assert(edit:decide(false))
edit:finish()
edit = start({ { 'keep', 'keep\nremove', 'keep' } })
assert(edit:preview())
api.nvim_buf_set_lines(0, 0, 1, true, {})
ok, err = edit:decide(true)
assert(not ok and err == 'deletion' and read(edit.plan.targets[1]) == 'remove')
edit:finish()
print('ok - reverted dependency blocks caller · rebasing cannot expand to a whole-file deletion')

edit = start({ { 'saved', 'first\nmid\nlast', 'FIRST\nmid\nLAST' } })
first = edit.plan.targets[1]
assert(edit:preview() and edit:decide(true))
vim.cmd('silent write')
assert(edit:preview() and edit:decide(true))
result, rollback = edit:finish()
assert(rollback() and read(first) == first.text)
assert(vim.bo[first.buf].modified and vim.fn.readfile(first.path)[1] == 'FIRST')
edit = start({ { 'ignore-me', 'before', 'after' } })
assert(edit:preview())
vim.fn.writefile({ 'ignore-me' }, root .. '/.ignore')
ok, err = edit:decide(true)
assert(not ok and err == 'excluded' and read(edit.plan.targets[1]) == 'before')
edit:finish()
print('ok - rollback preserves a native save · changed ignore rules block a pending edit')

config.semantic = function(files)
  if files[1] and files[1].text:find('newSymbol') and not (files[2] and files[2].text:find('newSymbol')) then
    return { { path = 'next-5', line = 1, message = 'unresolved' } }
  end
  return {}
end
edit = start(example(5))
first, second = unpack(edit.plan.targets)
assert(edit:preview() and edit:decide(true))
assert(edit:preview() and edit:decide(false))
result, rollback = edit:finish()
assert(result.error == 'semantic' and result.partial and result.rejected == 1)
assert(#result.files == 1 and result.diagnostics[1].message == 'unresolved')
assert(rollback() and read(first) == first.text and read(second) == second.text)
config.semantic = nil
print('ok - accepted subset revalidated against a dependent consumer')

if pcall(vim.treesitter.language.add, 'lua') then
  local function paired(name)
    return start({ { name, 'local n = call(\n  1\n)', 'local n = {\n  1\n}' } }, 'lua')
  end
  edit = paired('paired-1')
  first = edit.plan.targets[1]
  assert(edit:preview() and edit:decide(true))
  assert(edit:preview() and transaction.hint(edit) == '↔ syntax')
  assert(edit:decide(false))
  result, rollback = edit:finish()
  assert(result.error == 'syntax' and result.partial and rollback())
  assert(read(first) == first.text)

  edit = paired('paired-2')
  first = edit.plan.targets[1]
  assert(edit:preview() and edit:decide(false))
  ok, err = edit:preview()
  assert(not ok and err == 'syntax')
  assert(not edit:decide(true) and read(first) == first.text)
  assert(edit:decide(false))
  edit:finish()
  print('ok - partial syntax conflict · rollback or refuse invalid remaining edits')
end

vim.fn.delete(root, 'rf')
