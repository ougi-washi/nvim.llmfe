local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
vim.env.XDG_STATE_HOME = root .. '/private state'
assert(vim.uv.fs_symlink(vim.fn.exepath('python3'), root .. '/python3'))
vim.env.PATH = root
vim.env.NVIM, vim.env.NVIM_LISTEN_ADDRESS = 'editor', 'legacy-editor'
local process = require('llmfe.providers.process')
local spawn = process.spawn
local system = ('project instruction λ\n'):rep(8000) .. 'end of instructions'
local prompt_path
process.spawn = function(argv, opts)
  for i, arg in ipairs(argv) do
    if arg == '--system-prompt-file' or arg == '--system-prompt' then
      prompt_path = argv[i + 1]
      assert(bit.band(vim.uv.fs_stat(prompt_path).mode, 511) == 384)
      local text = table.concat(vim.fn.readfile(prompt_path, 'b'), '\n')
      assert(text == system or text == 'edits')
    end
  end
  return spawn(argv, opts)
end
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
    memory = {
      persist = true,
    },
  }
  if kind ~= 'acp' then config.effort = 'low' end
  a.start(config)
  local function run(i, prompt)
    local finished, err, result, sid
    local parts, comments = {}, {}
    local function observe(text, kind)
      if finished or vim.in_fast_event() then error('late stream event') end
      local dest = kind == 'commentary' and comments or parts
      dest[#dest + 1] = text
    end
    a.request(
      { id = i, system = system, schema = { type = 'object' }, prompt = prompt or '{}', on_output = observe },
      function(problem, out, session)
        finished, err, result, sid = true, problem, out, session
      end
    )
    assert(vim.wait(3000, function() return finished end, 5), kind .. ' timeout')
    assert(not err, kind .. ' ' .. tostring(err))
    if kind ~= 'acp' then assert(prompt_path and vim.uv.fs_lstat(prompt_path)) end
    if type(result) == 'string' then result = vim.json.decode(result) end
    assert(#parts >= 2 and vim.deep_equal(vim.json.decode(table.concat(parts)), result), kind)
    assert(table.concat(comments) == (kind == 'claude' and 'progress' or ''))
    assert(sid == 'bbbbbbbb-1234-1234-1234-bbbbbbbbbbbb')
    if prompt == 'large' then
      assert(result.edits[1].after == ('x'):rep(16 * 1024 * 1024) .. 'bye')
      print('ok - large ACP response across multiple stdio updates')
    else
      assert(result.edits[1].after == 'bye')
    end
    return sid
  end
  local sid = run(1)
  run(2, kind == 'acp' and 'large' or nil)
  if a.compact then
    local finished, err, cancelled, late
    a.request({ id = 42, prompt = '{}', on_output = function() late = true end }, function(reason)
      cancelled = reason
    end)
    a.cancel(42)
    a.compact('[]', function(problem)
      finished, err = true, problem
    end)
    assert(vim.wait(3000, function() return finished end, 5))
    assert(not err and cancelled == 'cancelled' and not late, tostring(err))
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
  if kind ~= 'acp' then assert(not vim.uv.fs_lstat(prompt_path)) end
  a.start(config)
  a.resume(sid)
  run(3)
  a.stop()
  if kind ~= 'acp' then assert(not vim.uv.fs_lstat(prompt_path)) end
  if kind ~= 'acp' then
    local broken = require('llmfe.providers.' .. kind).new()
    broken.start({ root = root })
    local issue
    vim.env.PATH = root .. '/missing'
    broken.request({ id = 5, system = system, schema = {}, prompt = '{}' }, function(err) issue = err end)
    vim.env.PATH = root
    assert(issue == 'spawn' and not vim.uv.fs_lstat(prompt_path), tostring(issue))
    broken.stop()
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
      assert(not vim.uv.fs_lstat(prompt_path))
      a.stop()
    end
  end
  print('ok - ' .. kind .. ' stream, repeat, resume')
end
vim.fn.delete(root, 'rf')
