local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.env.XDG_STATE_HOME = root
for _, kind in ipairs({ 'pi', 'claude', 'acp' }) do
  local cmd = root .. '/' .. (kind == 'acp' and 'gemini' or kind)
  assert(vim.uv.fs_copyfile('tests/stream_fixture.py', cmd))
  assert(vim.uv.fs_chmod(cmd, 448))
  local a = require('llmfe.providers.' .. kind).new()
  local model = ({ pi = 'example/test', claude = 'sonnet', acp = 'gemini' })[kind]
  local config = {
    root = root,
    provider = kind,
    model = model,
    command = { cmd },
    max_bytes = 262144,
    memory = {
      persist = true,
    },
  }
  if kind ~= 'acp' then
    config.effort = 'low'
  else
    config.command[2] = '--acp'
  end
  a.start(config)
  local function run(i)
    local finished, err, result, sid
    a.request(
      { id = i, system = 'edits', schema = { type = 'object' }, prompt = '{}' },
      function(problem, out, session)
        finished, err, result, sid = true, problem, out, session
      end
    )
    assert(vim.wait(3000, function() return finished end, 5), kind .. ' timeout')
    assert(not err, kind .. ' ' .. tostring(err))
    if type(result) == 'string' then result = vim.json.decode(result) end
    assert(result.edits[1].after == 'bye' and sid == 'bbbbbbbb-1234-1234-1234-bbbbbbbbbbbb')
    return sid
  end
  local sid = run(1)
  run(2)
  if a.compact then
    local finished, err, cancelled
    a.request({ id = 42, prompt = '{}' }, function(reason) cancelled = reason end)
    a.cancel(42)
    a.compact('[]', function(problem)
      finished, err = true, problem
    end)
    assert(vim.wait(3000, function() return finished end, 5))
    assert(not err and cancelled == 'cancelled', tostring(err))
    if kind == 'pi' then
      finished = false
      a.compact('[{}]', function(problem)
        finished, err = true, problem
      end)
      assert(vim.wait(3000, function() return finished end, 5))
      assert(not err, tostring(err))
    end
  end
  a.stop()
  a.start(config)
  a.resume(sid)
  run(3)
  a.stop()
  if kind == 'acp' then
    -- The first prompt of a pre-rename session still verifies against its project and ID.
    local history = assert(vim.fs.find('synthetic-prompt.txt', { path = root, type = 'file' })[1])
    local text = table.concat(vim.fn.readfile(history), '\n')
    assert(text:find('[llmfe ', 1, true))
    local previous = text:gsub('%[llmfe ', '[' .. require('llmfe.state').legacy .. ' ', 1)
    vim.fn.writefile(vim.split(previous, '\n', { plain = true }), history)
    a.start(config)
    a.resume(sid)
    run(4)
    a.stop()
  end
  if kind == 'claude' then
    for _, case in ipairs({ { 'unknown', 'model' }, { false, 'effort' } }) do
      config.model = case[1] or nil
      a.start(config)
      local issue
      a.request(
        { id = 7, system = 'edits', schema = { type = 'object' }, prompt = '{}' },
        function(err) issue = err end
      )
      assert(vim.wait(2000, function() return issue end, 5))
      assert(issue == case[2], tostring(issue))
      a.stop()
    end
  end
  print('ok - ' .. kind .. ' stream, repeat, resume')
end
vim.fn.delete(root, 'rf')
