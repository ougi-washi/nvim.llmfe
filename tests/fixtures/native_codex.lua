vim.env.PATH = vim.fs.dirname(vim.env.PROVIDER) .. ':' .. vim.env.PATH
local module = require('llmfe.providers.native_codex')
local workspace = require('llmfe.native_workspace')
local ws, failed
workspace.open(
  { root = vim.fn.getcwd(), provider = 'codex', targets = { 'example.txt' } },
  function(err, opened)
    ws, failed = opened, err
  end
)
assert(vim.wait(10000, function() return failed or ws end))
assert(ws, failed)

local function adapter(readonly)
  return module.new({
    root = ws.root,
    readonly = readonly,
    effort = readonly and 'high' or nil,
    fast = readonly and true or nil,
    wrap = function(argv) return ws:wrap(argv, readonly) end,
  })
end

local function run(client, prompt, session_id)
  local outcome, events, message = nil, {}, ''
  client:run({ prompt = prompt, session_id = session_id }, function(event)
    events[#events + 1] = event
    if event.reply then
      event.reply(event.kind == 'permission' and event.detail:find('cat example.txt', 1, true) and 1 or nil)
    end
    if event.kind == 'message' then message = message .. event.text end
  end, function(err, result) outcome = { err = err, result = result } end)
  assert(vim.wait(15000, function() return outcome end))
  assert(not outcome.err, outcome.err)
  for _, event in ipairs(events) do
    if event.kind == 'warning' then
      assert(not event.detail:find('[features].multi_agent', 1, true), event.detail)
    end
  end
  assert(outcome.result.text == 'Ready' and message == 'Ready', vim.inspect(outcome))
  return outcome.result.session_id, events
end

local function seen(events, action, actor, path)
  for _, event in ipairs(events) do
    if event.action == action and event.actor == actor and event.path == path then return true end
  end
end

local edit = adapter(false)
if vim.env.MISSING_CODE_MODE_HOST then
  local outcome
  edit:run({ prompt = 'Inspect' }, function() end, function(err) outcome = err or 'done' end)
  assert(vim.wait(5000, function() return outcome end))
  assert(outcome == 'codex-code-mode-host', outcome)
  edit:close()
  ws:close()
  assert(vim.wait(5000, function() return not vim.uv.fs_stat(ws.private) end))
  return
end
local catalog = adapter(true)
local got
catalog:catalog(function(err, result) got = { err = err, result = result } end)
assert(vim.wait(5000, function() return got end))
assert(not got.err and got.result.source == 'fixture', vim.inspect(got))
assert(got.result.default == 'gpt-6.3-astra' and got.result.effort == 'low')
assert(vim.iter(got.result.models):any(function(model)
  return model.id == got.result.default and model.fast and vim.tbl_contains(model.efforts, 'high')
end))
catalog:close()
local id, events = run(edit, 'Inspect')
assert(vim.iter(events):any(function(event)
  return event.kind == 'model' and event.model == got.result.default and event.source == 'fixture'
    and event.effort == 'low'
end))
assert(vim.iter(events):any(function(e) return e.kind == 'permission' end))
assert(seen(events, 'reading', nil, 'example.txt'))
assert(seen(events, 'editing', nil, 'example.txt'))
assert(seen(events, 'agent'))
assert(seen(events, 'reading', 'agent', 'example.txt'))
local changes
ws:scan(function(err, items)
  failed, changes = err, items
end)
assert(vim.wait(10000, function() return failed or changes end))
assert(changes and #changes == 1 and changes[1].path == 'example.txt' and changes[1].kind == 'text', failed)
assert(id and run(edit, 'Again', id) == id)
edit:close()

local second = adapter(false)
assert(run(second, 'Resume', id) == id)
assert(run(second, 'Delegate without waiting', id) == id)
assert(vim.uv.fs_stat(ws.path .. '/late.txt'), 'parent returned before child edit finished')
local stopped
local cancel = second:run(
  { prompt = 'Long job', session_id = id },
  function() end,
  function(error) stopped = error or 'done' end
)
assert(vim.wait(10000, function() return vim.uv.fs_stat(ws.path .. '/started.txt') end))

local patch
ws:review_patch(function(err, path)
  failed, patch = err, path
end)
assert(vim.wait(10000, function() return failed or patch end))
assert(patch, failed)
local reviewer = adapter(true)
local review_id, review = run(reviewer, 'Test review ' .. patch)
assert(review_id and review_id ~= id)
assert(vim.iter(review):any(function(event)
  return event.kind == 'model' and event.source == 'fixture' and event.effort == 'high' and event.fast
end))
assert(seen(review, 'running'), vim.inspect(review))
reviewer:close()
assert(not stopped)
cancel()
assert(stopped == 'cancelled')
second:close()
assert(vim.fn.readfile(ws.path .. '/example.txt')[1] == 'changed')
ws:close()
assert(vim.wait(5000, function() return not vim.uv.fs_stat(ws.private) end))

-- Use the public command and the built-in provider. A dirty buffer must be
-- the source seen by both the editor and independent reviewer.
local llmfe = require('llmfe')
local path = vim.fn.getcwd() .. '/live.lua'
vim.cmd.edit(path)
vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'return 42' })
assert(require('llmfe.model').save({ provider = 'codex', model = 'gpt-6.3-astra', source = 'fixture' }))
llmfe.setup({
  root = vim.fn.getcwd(),
  memory = { persist = false },
})
vim.cmd('Llfme Bump live value')
assert(
  vim.wait(15000, function()
    local status = llmfe.status()
    return status.running == 0
  end),
  vim.inspect(llmfe.status())
)
local status, report = llmfe.status(), llmfe.report()
assert(status.phase == 'review' and status.total == 1, vim.inspect(status))
assert(report.reviews.independent == 'reviewed', vim.inspect(report))
assert(
  vim.iter(llmfe.context()):any(
    function(ref)
      return ref.relation == 'review' and ref.path == 'live.lua' and ref.line == 1 and ref.text == 'return 43'
    end
  ),
  vim.inspect(llmfe.context())
)
local virtual = {}
for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, { details = true })) do
  for _, line in ipairs(mark[4].virt_lines or {}) do
    for _, segment in ipairs(line) do
      virtual[#virtual + 1] = segment[1]
    end
  end
end
local hint = table.concat(virtual)
assert(hint:find('stale result → increment', 1, true) and hint:find('live.lua:1', 1, true), hint)
assert(vim.bo.modified and vim.fn.getline(1) == 'return 43')
assert(vim.fn.readfile(path)[1] == 'return 41')
vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
assert(vim.bo.modified and vim.fn.getline(1) == 'return 43')
assert(vim.fn.readfile(path)[1] == 'return 41')
assert(llmfe.rollback())
assert(vim.bo.modified and vim.fn.getline(1) == 'return 42')
assert(vim.fn.readfile(path)[1] == 'return 41')
