local name = vim.env.ADAPTER
local system, launches = vim.system, 0
vim.system = function(...)
  local cmd = select(1, ...)
  if cmd[1] ~= 'rg' and cmd[1] ~= 'git' then launches = launches + 1 end
  return system(...)
end
local models = {
  opencode = 'fixture/stub',
  pi = 'fixture/stub',
  claude = 'sonnet',
  acp = 'gemini-2.5-flash',
  codex = 'gpt-6.3-astra',
}
local function open(id)
  local a = require('llmfe.providers.' .. name).new()
  local config = { root = vim.env.HOME }
  if not vim.env.LLMFE_NATIVE_DEFAULTS then
    config.effort = name == 'codex' and 'low' or name ~= 'acp' and 'high' or nil
    config.fast = name == 'codex' or nil
    config.model = models[name]
    if name == 'pi' then config.source = 'fixture' end
  end
  a.start(config)
  a.resume(id)
  return a
end

local function await(start)
  local done, err, output, session
  start(function(e, value, id)
    assert(not done)
    done, err, output, session = true, e, value, id
  end)
  assert(vim.wait(12000, function() return done end, 5), 'timeout')
  assert(not err, err)
  return output, session
end

local function streamed(a, request)
  local parts = {}
  request.on_output = function(text, kind)
    if not kind then parts[#parts + 1] = text end
  end
  local output, session = await(function(cb) a.request(request, cb) end)
  assert(#parts > 0, name .. ' missing streamed answer')
  local answer = type(output) == 'string' and vim.json.decode(output) or output
  assert(vim.deep_equal(answer, vim.json.decode(table.concat(parts))), name .. ' stream mismatch')
  return output, session
end

local function edit(a, id)
  local targets = { { id = 'file_1', relative = 'example.lua', text = 'return 41', linewise = true } }
  local marker = id == 6 and 'project_fresh' or id == 4 and 'project_beta' or 'project_alpha'
  local plan = { targets = targets, instruction = marker .. ' replace 41 with 42' }
  local request = require('llmfe.prompt').build(id, plan, {}, {}, nil, {}, { results = {} })
  local output, session = streamed(a, request)
  local parsed = assert(require('llmfe.protocol').decode(output))
  local changes = assert(require('llmfe.patch').build(targets, parsed.proposal))
  assert(session and #changes == 1 and changes[1].variants[1][1] == 'return 42')
  return session
end

local first = open()
-- A generated, extension-free dependency is discoverable only by asking
-- the editor for it. All protocol rounds must use one native session.
local llmfe, id, rounds = require('llmfe'), nil, 0
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local source, dep, extra = vim.env.GRAPH_SOURCE, vim.env.GRAPH_PATH, vim.env.GRAPH_EXTRA
local before = { 'first', source, 'last' }
if extra then vim.fn.writefile(before, root .. '/' .. extra) end
vim.fn.writefile({ source }, root .. '/input')
vim.fn.writefile({ vim.env.GRAPH_VALUE }, root .. '/' .. dep)
vim.cmd.edit(root .. '/input')
local original = vim.api.nvim_get_current_buf()
dofile(vim.api.nvim_get_runtime_file('tests/fixtures/adapter.lua', false)[1])({
  capabilities = first.capabilities,
  request = function(req, cb)
    rounds = rounds + 1
    if rounds == 2 then assert(#vim.json.decode(req.prompt).context == 0, 'replayed native context') end
    if extra then
      local fields = req.schema.properties
      local ids = rounds == 3 and { 'file_1', 'file_2' } or { 'file_1' }
      assert(vim.deep_equal(fields.edits.items.properties.target.enum, ids))
      ids[#ids + 1] = ''
      assert(vim.deep_equal(fields.verification.items.properties.target.enum, ids))
      if rounds == 3 then
        local targets = vim.json.decode(req.prompt).targets
        local t = targets[2]
        assert(#targets == 2 and t.id == 'file_2' and t.path == extra and t.line == 2 and t.text == source)
      end
    end
    first.request(req, function(err, answer, session)
      assert(session and (not id or id == session), err or 'session changed')
      id = session
      cb(err, answer, session)
    end)
  end,
})
llmfe.setup({
  root = root,
  memory = { persist = false },
})
llmfe.edit('project_alpha ' .. source)
assert(vim.wait(20000, function() return llmfe.status().phase ~= 'generating' end, 5))
assert(llmfe.status().phase == 'review' and rounds == 2, vim.inspect(llmfe.status()))
if extra then
  assert(llmfe.status().approval and vim.fn.bufloaded(root .. '/' .. extra) == 0)
  assert(vim.api.nvim_buf_get_lines(original, 0, 1, true)[1] == source)
  assert(vim.deep_equal(vim.fn.readfile(root .. '/' .. extra), before))
  vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
  assert(vim.wait(20000, function() return llmfe.status().phase ~= 'generating' end, 5))
  local status = llmfe.status()
  assert(status.phase == 'review' and rounds == 3 and not status.approval, vim.inspect(status))
  assert(vim.fn.expand('%:t') == extra and vim.deep_equal(vim.fn.getline(1, '$'), before))
  local criteria = llmfe.report().requirements
  assert(#criteria == 2 and criteria[1].target == 'file_2' and criteria[1].path == extra, vim.inspect(criteria))
  assert(criteria[2].unmapped and criteria[2].target == '' and #criteria[2].locations == 0)
  assert(llmfe.status().total == 1 and llmfe.report().verification.status ~= 'passed')
end
vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
if extra then
  assert(vim.deep_equal(vim.fn.getline(1, '$'), { 'first', vim.env.GRAPH_VALUE, 'last' }))
  assert(vim.deep_equal(vim.fn.readfile(root .. '/' .. extra), before))
  assert(vim.api.nvim_buf_get_lines(original, 0, 1, true)[1] == source)
else
  assert(vim.fn.getline(1) == vim.env.GRAPH_VALUE)
end
assert(vim.fn.readfile(root .. '/input')[1] == source)
local dependency = root .. '/' .. dep
assert(vim.fn.readfile(dependency)[1] == vim.env.GRAPH_VALUE and vim.fn.bufloaded(dependency) == 0)
vim.fn.delete(root, 'rf')
if first.compact then
  await(function(cb) first.compact('[{"path":"offline.lua","accepted":true}]', cb) end)
end
if name ~= 'claude' then
  assert(first.switch_project(vim.env.HOME .. '/other', nil))
  assert(id ~= edit(first, 4))
  assert(first.switch_project(vim.env.HOME, id))
  assert(id == edit(first, 5))
end
assert(launches == 1, 'extra process')
first.stop()
local second = open(id)
assert(id == edit(second, 3))
assert(launches == 2)
second.stop()
local missing = id:sub(1, -2) .. (id:sub(-1) == 'a' and 'b' or 'a')
local third = open(missing)
local recovered = edit(third, 6)
assert(recovered ~= id and (name == 'pi' or recovered ~= missing))
if name == 'acp' then
  local unknown = (id:sub(1, 1) == 'a' and 'b' or 'a') .. id:sub(2)
  assert(third.switch_project(vim.env.HOME, unknown))
  local fresh = edit(third, 6)
  assert(fresh ~= id and fresh ~= unknown and fresh ~= recovered)
end
third.stop()
