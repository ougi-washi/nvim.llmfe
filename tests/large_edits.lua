-- Exercise the actual mapping, provider payload, review, and application.
local api, llmfe = vim.api, require('llmfe')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.env.XDG_STATE_HOME = root .. '/state'
vim.g.mapleader = ','
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function wait(check) assert(vim.wait(60000, check, 5), vim.inspect(llmfe.status())) end
local function review()
  wait(function() return llmfe.status().phase ~= 'generating' end)
  assert(llmfe.status().phase == 'review', vim.inspect(llmfe.status()))
end
local function large(kib, selection)
  local name = root .. '/large' .. kib
  local rows = { 'old' }
  local line = ('p'):rep(1023)
  for _ = 1, kib do rows[#rows + 1] = line end
  assert(vim.fn.writefile(rows, name) == 0)
  vim.cmd('hide edit ' .. name)
  local sent, reviewed = nil, {}
  llmfe.setup({
    root = root, memory = { persist = false },
    review = { independent = selection and 'required' or 'auto' },
    provider = {
      capabilities = function() return { review = selection } end,
      request = function(req, cb)
        local payload = vim.json.decode(req.prompt)
        local t = payload.targets[1]
        if req.stage == 'generate' then
          sent = #t.text
          assert(#payload.context == 0, 'plain text selection pulled in the rest of its containing file')
          return cb(nil, { edits = { { target = t.id, before = 'old', after = 'new' } } })
        end
        local file = payload.files[1]
        assert(t.text == 'old' and file.before == table.concat(rows, '\n'))
        assert(file.after == 'new' .. file.before:sub(4))
        for _, part in ipairs(payload.context) do assert(part.text ~= file.before) end
        reviewed[req.stage] = true
        cb(nil, { edits = {} })
      end,
    },
  })
  feed(selection and 'ggV,areplace old<CR>' or 'gg,areplace old<CR>')
  review()
  if selection then assert(reviewed.self_review and reviewed.independent_review) end
  assert(sent == (selection and 3 or kib * 1024 + 3))
  assert(vim.fn.getline(1) == 'old')
  feed('<CR>')
  assert(llmfe.status().phase == 'idle' and vim.fn.getline(1) == 'new')
  assert(vim.fn.line('$') == #rows and vim.fn.getline('$') == line)
  assert(llmfe.rollback() and vim.fn.getline(1) == 'old')
  assert(vim.fn.readfile(name, '', 1)[1] == 'old')
  vim.cmd('bwipeout!')
  vim.fn.delete(name)
  collectgarbage('collect')
end
large(256, false)
large(8192, true)
large(16384, false)
print('ok - whole files, selected lines in large files, review and rollback')

local count, lines, updated = 52, {}, {}
for i = 1, 20 do lines[i], updated[i] = ('before_%02d'):format(i), 'after' end
local function item(i) return root .. ('/item%02d.txt'):format(i) end
for i = 1, count do
  assert(vim.fn.writefile(lines, item(i)) == 0)
end
local ref = ('reference\n'):rep(5000) .. 'last'
assert(vim.fn.writefile(vim.split(ref, '\n', { plain = true }), root .. '/notes') == 0)
vim.cmd.edit(item(1))
local batch = '@item*.txt #notes update'
local body
llmfe.setup({
  root = root, memory = { persist = false },
  provider = { request = function(req, cb)
    body = vim.json.decode(req.prompt)
    local edits = {}
    for _, t in ipairs(body.targets) do
      for _, before in ipairs(lines) do
        edits[#edits + 1] = { target = t.id, before = before, after = 'after' }
      end
    end
    cb(nil, vim.json.encode({ edits = edits }))
  end },
})
-- Expire one real work slice at a known point, independent of machine speed.
-- Let the queued continuation run after cancellation to catch late resumes.
local function interrupt(module, name, midway)
  local original, steps, returned, cancelled = module[name], 0
  module[name] = function(a, b, project)
    local checkpoint = project.checkpoint
    function project:checkpoint()
      steps = steps + 1
      if steps == midway then
        self.slice = 0
        vim.schedule(function()
          vim.cmd('LLMFE! all')
          vim.defer_fn(function() cancelled = true end, 0)
        end)
      end
      checkpoint(self)
    end
    local result, err, details = original(a, b, project)
    returned = true
    return result, err, details
  end
  llmfe.edit(batch)
  wait(function() return cancelled or returned or llmfe.status().phase == 'error' end)
  module[name] = original
  assert(cancelled and not returned and steps == midway, name .. ' did not stop mid-batch')
  assert(llmfe.status().phase == 'idle' and vim.deep_equal(vim.fn.getline(1, '$'), lines))
end
interrupt(require('llmfe.targets'), 'snapshot', count / 2)
assert(not body, 'cancelled snapshot reached the provider')
-- Each edit is checked once while decoding, then matched against its target.
local edits = count * #lines
interrupt(require('llmfe.patch'), 'build', edits + edits / 2)
assert(body and #body.targets == count)
print('ok - cancel during target snapshots and proposal validation')

llmfe.edit(batch)
review()
assert(#body.targets == count and body.context[1].text == ref)
assert(llmfe.status().total == count)
feed('<CR>')
assert(vim.fn.getbufline(item(1), 20)[1] == 'after')
vim.cmd('LLMFE! all')
assert(llmfe.rollback() and vim.fn.getbufline(item(1), 20)[1] == lines[20])

local function check_files(expected)
  for i = 1, count do
    assert(vim.deep_equal(vim.fn.getbufline(item(i), 1, '$'), expected), item(i))
    assert(vim.deep_equal(vim.fn.readfile(item(i)), lines), item(i))
  end
end
llmfe.edit(batch)
review()
feed(('<CR>'):rep(count))
assert(llmfe.status().phase == 'idle')
check_files(updated)
assert(llmfe.rollback())
check_files(lines)
print('ok - 52 files, 1040 replacements, complete explicit reference, partial and full rollback')

-- A single hunk can itself span a large file. Refining it must keep the
-- exact original and the previous candidate, and the provider must see the
-- choice the user actually accepted when compacting.
local function block(ch, n) return ((ch:rep(1023) .. '\n'):rep(n) .. ch) end
local original, first, final = block('a', 270), block('b', 275), block('c', 2100)
local path = root .. '/refine'
assert(vim.fn.writefile(vim.split(original, '\n', { plain = true }), path) == 0)
vim.cmd('hide edit ' .. path)
local instruction, refinement = ('generate '):rep(100) .. 'code', ('refine '):rep(100) .. 'code'
local compact, late, stopped
llmfe.setup({
  root = root, discovery = false,
  provider = {
    request = function(req, done)
      local payload = vim.json.decode(req.prompt)
      assert(payload.targets[1].text == original)
      if payload.previous then
        assert(payload.previous == first and payload.instruction == refinement)
        assert(payload.original_instruction == instruction)
      end
      local after = payload.previous and final or first
      done(nil, vim.json.encode({ edits = { { target = 'file_1', before = original, after = after } } }))
    end,
    compact = function(data, done) compact, late = vim.json.decode(data), done end,
    stop = function() stopped = true end,
  },
})
llmfe.edit(instruction)
review()
llmfe.edit(refinement)
review()
assert(llmfe.status().variants == 2, vim.inspect(llmfe.status()))
feed('<CR>')
assert(table.concat(api.nvim_buf_get_lines(0, 0, -1, true), '\n') == final)
assert(vim.wait(5000, function() return compact ~= nil end, 5))
assert(compact and #compact == 1 and compact[1].after == final and compact[1].before == original)
assert(compact[1].instruction == instruction and compact[1].refinement == refinement)
assert(llmfe.status().compacting and not llmfe.status().warning)
vim.cmd('LLMFE! all')
assert(stopped and not llmfe.status().compacting)
late('late')
vim.wait(10)
assert(not llmfe.status().warning and llmfe.rollback())
assert(table.concat(api.nvim_buf_get_lines(0, 0, -1, true), '\n') == original)
vim.fn.delete(root, 'rf')
print('ok - complete generation, refinement, compaction, cancellation and rollback')
