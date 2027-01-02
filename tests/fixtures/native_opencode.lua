vim.env.PATH = vim.fs.dirname(vim.env.PROVIDER) .. ':' .. vim.env.PATH
local module = require('llmfe.providers.native_opencode')
local workspace = require('llmfe.native_workspace')
local http = require('llmfe.providers.http')
local request, interrupted = http.request, false
-- Force a real socket reconnect at the exact instant an approval arrives.
http.request = function(options, callback)
  local event, cancel = options.on_event
  if event then
    options.on_event = function(packet)
      if not interrupted and packet.type == 'permission.asked' then
        interrupted = true
        return cancel()
      end
      return event(packet)
    end
  end
  cancel = request(options, callback)
  return cancel
end

local ws, problem
workspace.open(
  { root = vim.fn.getcwd(), provider = 'opencode', targets = { 'target.txt' } },
  function(err, result)
    problem, ws = err, result
  end
)
assert(vim.wait(5000, function() return ws or problem end, 5) and ws, problem)
local function adapter(readonly)
  return module.new({
    root = ws.root,
    readonly = readonly,
    model = not readonly and 'fixture/stub' or nil,
    effort = not readonly and 'high' or nil,
    wrap = function(argv) return ws:wrap(argv, readonly) end,
  })
end

local function begin(client, prompt, session_id)
  local turn = { events = {}, messages = {}, count = 0 }
  turn.cancel = client:run({ prompt = prompt, session_id = session_id }, function(event)
    turn.events[#turn.events + 1] = event
    if event.kind == 'message' then turn.messages[#turn.messages + 1] = event.text end
    if event.reply then
      if prompt == 'Pause' or (event.kind == 'permission' and prompt == 'Modify target') then
        turn.deferred = event.reply
      else
        local read_patch = event.title == 'read' and event.detail == ws.patch_name
        event.reply((event.kind == 'question' or read_patch) and 1 or nil)
      end
    end
  end, function(err, result)
    turn.err, turn.result, turn.count = err, result, turn.count + 1
  end)
  return turn
end

local function finish(turn, text)
  assert(vim.wait(15000, function() return turn.count > 0 end, 5), vim.inspect(turn.events))
  assert(not turn.err, tostring(turn.err) .. ' ' .. vim.inspect(turn.events))
  assert(turn.result.text == text, vim.inspect(turn))
  assert(turn.count == 1)
  return turn.result.session_id
end

local function seen(turn, kind, action, actor)
  return vim
    .iter(turn.events)
    :any(function(e) return e.kind == kind and e.action == action and e.actor == actor end)
end

local client = adapter()
local catalog, issue
client:catalog(function(err, result)
  issue, catalog = err, result
end)
assert(vim.wait(10000, function() return catalog or issue end, 5) and catalog, issue)
assert(catalog.default == 'fixture/stub' and catalog.source == 'Fixture')
assert(vim.iter(catalog.models):any(function(model)
  return model.id == 'fixture/stub' and model.name == 'Stub' and vim.deep_equal(model.efforts, { 'high' })
end))
assert(not client.proc)
client:close()

local edit, paused = adapter(), adapter()
local stalled = begin(paused, 'Pause')
local main = begin(edit, 'Modify target')
assert(
  vim.wait(15000, function() return (stalled.deferred and main.deferred) or stalled.err or main.err end, 5),
  'no question'
)
assert(not stalled.err and not main.err, stalled.err or main.err)
assert(interrupted)
local marker = ws.path .. '/running.txt'
local old_reply = stalled.deferred
old_reply(1)
assert(vim.wait(5000, function()
  local stat = vim.uv.fs_stat(marker)
  return (stat and stat.size > 0 and seen(stalled, 'activity', 'running')) or stalled.count > 0
end, 5))
assert(stalled.count == 0 and seen(stalled, 'activity', 'running'), vim.inspect(stalled))
local started = vim.uv.hrtime()
stalled.cancel()
old_reply(1)
assert(stalled.count == 1 and stalled.err == 'cancelled')
paused:close()
main.deferred(1)
local id = finish(main, 'Reviewed')
assert(vim.iter(main.events):any(function(event)
  return event.kind == 'model' and event.model == 'fixture/stub' and event.effort == 'high'
end))
assert(seen(main, 'permission') and seen(main, 'question'))
assert(seen(main, 'activity', 'reading') and seen(main, 'activity', 'editing'))
assert(seen(main, 'activity', 'agent') and seen(main, 'activity', 'reading', 'agent'))
assert(seen(main, 'checkpoint'))
local output = table.concat(main.messages)
assert(output:find('Reading') and output:find('Reviewed') and not output:find('Peer checked'), output)
assert(finish(begin(edit, 'Resume', id), 'Remembered') == id)
assert(finish(begin(edit, 'Fresh'), 'Clean') ~= id)
local refused = begin(edit, 'Refused')
assert(vim.wait(5000, function() return refused.count > 0 end, 5))
assert(refused.err == 'http_401' and not vim.inspect(refused.events):find('private response', 1, true))
edit:close()
local restart = adapter()
assert(finish(begin(restart, 'Resume', id), 'Remembered') == id)
restart:close()
-- Killing the server must also stop the shell tool's descendants.
vim.wait(1200, function() return vim.uv.hrtime() - started > 1.1e9 end, 10)
assert(vim.fn.readfile(marker)[1] == 'started')
assert(vim.uv.fs_unlink(marker))
assert(stalled.count == 1)
local changes
ws:scan(function(err, result)
  problem, changes = err, result
end)
assert(vim.wait(5000, function() return changes or problem end, 5) and changes, problem)
assert(#changes == 1 and changes[1].path == 'target.txt' and changes[1].after == 'new', vim.inspect(changes))
local patch
ws:review_patch(function(err, result)
  problem, patch = err, result
end)
assert(vim.wait(5000, function() return patch or problem end, 5) and patch, problem)
local review = adapter(true)
local checked = begin(review, 'Review ' .. patch, id)
assert(
  finish(checked, 'Checked') ~= id and seen(checked, 'activity', 'reading') and seen(checked, 'permission')
)
review:close()
ws:close()
assert(vim.wait(5000, function() return not vim.uv.fs_stat(ws.private) end, 5))

-- Complete editor path. Only approve this fixture's edit and the separate
-- reviewer's read of its specific private diff. No real file is written.
http.request = request
local llmfe = require('llmfe')
local approvals, live = {}, false
vim.ui.select = function(choices, options, cb)
  local prompt = options.prompt
  approvals[#approvals + 1] = prompt
  local edit_target = prompt == 'opencode · edit\ntarget.txt'
  local read_patch = prompt:match('^reviewer · read\n/tmp/llmfe%-native%-%w+%.patch$')
  if read_patch then live = vim.fn.getline(1) == 'new' and vim.bo.modified end
  if (edit_target or read_patch) and choices[1] == 'Allow once' then
    cb(choices[1], 1)
  else
    cb(nil, nil)
  end
end
vim.cmd.edit('target.txt')
assert(require('llmfe.model').save({ provider = 'opencode', model = 'fixture/stub', source = 'Fixture' }))
llmfe.setup({
  root = vim.fn.getcwd(),
  review = { independent = 'required' },
  memory = { persist = false },
})
vim.cmd('Llmfe Update target value')
local reached = vim.wait(16000, function()
  local state = llmfe.status()
  return state.phase == 'error' or (state.running == 0 and state.phase == 'review')
end, 5)
local state, report = llmfe.status(), llmfe.report()
assert(
  reached and not state.error and state.total == 1 and report.reviews.independent == 'reviewed',
  vim.inspect({ approvals, state, report })
)
assert(live and #approvals == 2 and vim.fn.getline(1) == 'new', vim.inspect(approvals))
assert(
  vim.iter(llmfe.context()):any(
    function(ref)
      return ref.relation == 'review' and ref.path == 'target.txt' and ref.line == 1 and ref.text == 'new'
    end
  ),
  vim.inspect(llmfe.context())
)
vim.api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
assert(vim.wait(3000, function() return llmfe.status().phase == 'idle' end, 5), vim.inspect(llmfe.status()))
assert(vim.fn.getline(1) == 'new' and vim.fn.readfile('target.txt')[1] == 'old')
assert(llmfe.rollback())
assert(vim.fn.getline(1) == 'old')
