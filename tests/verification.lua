local api = vim.api
local verify = require('llmfe.verify')
local root = vim.fn.tempname()
assert(vim.fn.mkdir(root, 'p') == 1)
local function write(path, lines)
  assert(vim.fn.writefile(lines, root .. '/' .. path) == 0)
end

local manifest = { 'test:', '\ttouch unexpected', 'lint:', '\tfalse' }
for _ = 1, 320 do manifest[#manifest + 1] = '#' .. ('x'):rep(420) end
for i = 1, 40 do manifest[#manifest + 1] = 'verify' .. i .. ':' end
write('Makefile', manifest)
write('input', { 'disk' })
write('consumer', { 'unchanged' })
write('.gitignore', { 'ignored' })
for _, name in ipairs({ '.env', 'denied', 'ignored', 'private.key' }) do
  write(name, { 'hidden' })
end
write('inline', { 'api_key = "' .. vim.fn.sha256(root) .. '"' })
assert(vim.uv.fs_symlink(root .. '/denied', root .. '/alias'))
vim.env.LLMFE_EXAMPLE_PRIVATE = 'hidden'
vim.cmd.edit(root .. '/input')
api.nvim_buf_set_lines(0, 0, -1, true, { 'unsaved' })
local tick = vim.b.changedtick
local changed = { { path = 'input', before = 'unsaved', after = 'proposed' } }
local project = require('llmfe.project').new({ root = root, exclude = { 'denied' }, targets = {} })
local ready
project:run(function() return project:index() end, function(ok) ready = ok end)
assert(vim.wait(1500, function() return ready end, 5))

local criteria = {
  { requirement = 'repeat', kind = 'state', example = 'x', expected = 'x' },
  { requirement = 'empty', kind = 'boundary', example = '', expected = 'empty' },
}
local function run(options, files, refs)
  local report
  verify.run({ verification = options }, project, files or changed, function(result)
    report = result
  end, refs, criteria)
  assert(vim.wait(5000, function() return report ~= nil end, 5), 'verification stalled')
  assert(vim.b.changedtick == tick and vim.fn.getline(1) == 'unsaved')
  assert(vim.fn.readfile(root .. '/input')[1] == 'disk')
  assert(not vim.uv.fs_stat(root .. '/unexpected'))
  return report
end

local absent = run()
assert(absent.status == 'skipped' and not absent.required_failed)
assert(vim.iter(absent.discovered):any(function(item) return item.kind == 'test' and item.path == 'Makefile' end))
assert(#absent.discovered == 42 and absent.discovered[42].line == #manifest)
print('ok - project checks discovered without execution')
local skipped = run({ checks = { { name = 'unrelated', paths = { 'other/**' }, command = { 'false' } } } })
assert(skipped.status == 'skipped' and not skipped.required_failed)
for _, invalid in ipairs({
  true,
  { checks = { { name = 'test', command = 'make test' } } },
  { checks = { { name = 'test', command = { 'test' }, depends_on = { 'test' } } } },
  { checks = { { name = 'test', command = { 'test' }, paths = { '../**' } } } },
  { checks = { { name = 'test', command = { 'test' }, cases = 'script' } } },
  { checks = { { name = 'test', command = { 'test' }, toolchain = { '../compiler' } } } },
  { checks = { { name = 'test', command = { '../program' } } } },
  { checks = {}, parallel = 0 },
}) do
  assert(not pcall(verify.check, invalid))
end
local python = { 'python3', '-I', '-S', '-c', [[
import os, pathlib
assert 'LLMFE_EXAMPLE_PRIVATE' not in os.environ
assert 'NVIM' not in os.environ
assert not pathlib.Path('/home').exists()
for path in ['denied', 'ignored', 'private.key', '.env', 'alias', 'inline']:
    assert not pathlib.Path(path).exists(), path
assert pathlib.Path('consumer').read_text() == 'unchanged\n'
pathlib.Path('unexpected').write_text('local')
before = pathlib.Path('input').read_text()
assert before in ('unsaved\n', 'proposed\n')
pathlib.Path('input').write_text('mutated')
if before.startswith('unsaved'):
    print('input:1:4: error: old behavior')
    raise SystemExit(1)
]] }
local regression = { checks = { { name = 'test', mode = 'regression', command = python } } }
assert(verify.check(regression))
local report = run(regression)
local check = assert(report.checks[1])
if report.status == 'unavailable' and check.reason == 'sandbox' then
  assert(arg[1] ~= 'required', 'expected Bubblewrap to work')
  assert(report.required_failed and check.required)
  print('ok - isolated verifiers unavailable on this host · fail closed')
else
  assert(report.status == 'passed' and not report.required_failed, vim.inspect(report))
  assert(check.baseline.code == 1 and check.result.code == 0 and check.resolved)
  assert(check.baseline.diagnostics[1].path == 'input')
  assert(run(regression).cache_hits == 1, 'only passing results can be reused')
  verify.forget(root)
  assert(run(regression).cache_hits == 0)
  print('ok - unsaved baseline · relative diagnostics · original untouched · successful cache')

  local function check_script(name, script, options)
    return vim.tbl_extend('force', { name = name, command = { 'python3', '-I', '-S', '-c', script } }, options or {})
  end
  local crash = check_script('crash', [[
import os
if open('input').read().strip() == 'unsaved':
    os.abort()
]], { mode = 'regression' })
  local abnormal = run({ checks = { crash } })
  assert(abnormal.required_failed and abnormal.status == 'unavailable', vim.inspect(abnormal))
  assert(abnormal.checks[1].reason == 'signal' and not abnormal.checks[1].resolved)
  print('ok - abnormal termination cannot reproduce a regression')

  local chain = { checks = {
    { name = 'last', command = { 'printf', 'C' }, depends_on = { 'middle' } },
    { name = 'middle', command = { 'printf', 'B' }, depends_on = { 'first' } },
    { name = 'first', command = { 'printf', 'A' }, paths = { 'other' } },
  } }
  assert(run(chain).cache_hits == 0 and run(chain).cache_hits == 6)
  chain.checks[3].command[2] = 'new'
  assert(run(chain).cache_hits == 0, 'prerequisites changed')
  chain.checks[3].cache = false
  assert(run(chain).cache_hits == 0, 'uncached prerequisites must refresh dependents')
  print('ok - prerequisite identity propagates through the check graph')

  local unfiltered = run({ checks = { { name = 'default', command = { 'false' }, paths = {}, symbols = {} } } })
  assert(unfiltered.required_failed and unfiltered.status == 'failed')
  local exact = run({ checks = { check_script('exact', "print('x' * 65536, end='')") } })
  assert(exact.status == 'passed', 'internal readiness marker counted as command output')
  local warnings = run({ checks = { check_script('diagnostics', [[
for i in range(40):
    print('input:1: warning: ' + str(i) + ' ' + 'x' * 1100)
print('input:1: error: password=private')
print('ignored:1: error: excluded')
]]) } })
  assert(#warnings.diagnostics == 40 and warnings.diagnostics[40].message == 'warning: 39 ' .. ('x'):rep(1100))
  local suggested = check_script('examples', [[
import json,os
xs = json.load(open(os.environ['LLMFE_CASES']))
assert [x['kind'] for x in xs] == ['state', 'boundary']
]], { cases = 'suggested', paths = { 'consumer' } })
  local calls = 0
  local properties = check_script('properties', [[
import json,os
xs = json.load(open(os.environ['LLMFE_CASES']))
assert len(xs) == 32
assert all(x[1] == x[0] + 1 for x in xs)
]], {
    depends_on = { 'examples' },
    cases = function(current, requested)
      calls = calls + 1
      assert(current[1].before == 'unsaved' and requested[2].kind == 'boundary')
      local xs = {}
      for i = 1, 32 do
        local n = math.random(1000)
        xs[i] = { n, n + 1 }
      end
      return xs, { 2 }
    end,
  })
  local generated = run({ checks = { properties, suggested } })
  assert(generated.status == 'passed' and calls == 1, vim.inspect(generated))
  assert(vim.deep_equal(generated.checks[1].coverage, { 2 }))
  assert(#generated.checks[2].coverage == 0, 'model cannot certify its tests')
  assert(run({ checks = { suggested } }, nil, { { path = 'consumer' } }).status == 'passed')
  print('ok - dependency scheduler · synthetic data · trusted harness coverage')

  local output = { name = 'outputs', command = { 'cat', 'input' }, mode = 'differential' }
  local condition = { name = 'precondition', command = { 'true' }, mode = 'regression' }
  local broken = check_script('broken', [[
import pathlib
if pathlib.Path('input').read_text() == 'proposed\n':
    print('/tmp/work/input:1:4: error: invalid transition')
    print('/outside/private:1:4: error: hidden')
    print('denied:2:4: error: hidden')
    print('input:3:2: error: token=hidden')
    print('input:4:4: error: /tmp/hidden')
    raise SystemExit(1)
]])
  local failures = run({ checks = {
    { name = 'blocked', command = { 'true' }, depends_on = { 'broken' } },
    broken, condition, output,
  } })
  assert(failures.status == 'failed' and failures.required_failed, vim.inspect(failures))
  assert(failures.checks[1].status == 'skipped' and failures.checks[1].reason == 'dependency')
  assert(failures.checks[2].regression and #failures.checks[2].diagnostics == 1)
  assert(failures.checks[3].reason == 'baseline did not reproduce')
  assert(failures.checks[4].reason == 'output changed')
  assert(failures.regressions == 2 and not failures.preexisting)
  assert(not vim.json.encode(failures.diagnostics):find('hidden', 1, true))
  local baseline = run({ checks = { { name = 'known', command = { 'false' } } } })
  assert(baseline.required_failed and baseline.preexisting and baseline.regressions == 0)
  local changed_failure = run({ checks = {
    check_script('changed', "print(open('input').read())\nraise SystemExit(1)"),
  } })
  assert(changed_failure.required_failed and not changed_failure.preexisting)
  print('ok - normalized failure · no reproduction · differential output · blocked dependency')

  local speed = check_script('speed', [[
import pathlib
print('LLMFE_ALLOCATIONS=' + ('1' if pathlib.Path('input').read_text() == 'unsaved\n' else '2'))
]], { mode = 'benchmark', samples = 3, max_allocation_ratio = 1 })
  local slower = run({ checks = { speed } })
  local stats = assert(slower.checks[1].benchmark)
  assert(slower.status == 'failed' and slower.checks[1].regression and slower.cache_hits == 0)
  assert(stats.before.allocations == 1 and stats.after.allocations == 2 and stats.ratio > 0)
  print('ok - repeated comparative measurement · allocation counter')

  local format = vim.uv.fs_open(root .. '/format', 'w', 384)
  assert(vim.uv.fs_write(format, '\239\187\191a\r\nb', 0))
  vim.uv.fs_close(format)
  local snapshot = check_script('snapshot', [[
import pathlib
if pathlib.Path('input').read_text() == 'unsaved\n':
    assert pathlib.Path('format').read_bytes() == b'\xef\xbb\xbfa\r\nb'
    assert not pathlib.Path('created').exists()
else:
    assert pathlib.Path('format').read_bytes() == b'\xef\xbb\xbfa\r\nc'
    assert pathlib.Path('created').read_text() == 'new\n'
]])
  local joint = run({ checks = { snapshot } }, {
    changed[1],
    { path = 'format', before = 'a\nb', after = 'a\nc' },
    { path = 'created', before = '', after = 'new', new = true },
  })
  assert(joint.status == 'passed', vim.inspect(joint))
  assert(not vim.uv.fs_stat(root .. '/created'))
  local created = api.nvim_create_buf(true, false)
  api.nvim_buf_set_name(created, root .. '/created')
  api.nvim_buf_set_lines(created, 0, -1, true, { 'new' })
  local applied = check_script('applied', [[
import pathlib
if pathlib.Path('input').read_text() == 'unsaved\n':
    assert pathlib.Path('created').read_text() == 'new\n'
else:
    assert pathlib.Path('input').read_text() == 'old\n'
    assert not pathlib.Path('created').exists()
]])
  local final = run({ checks = { applied } }, {
    { path = 'input', before = 'old', after = 'unsaved', applied = true },
    { path = 'created', before = '', after = 'new', new = true, applied = true },
  })
  assert(final.status == 'passed', vim.inspect(final))
  assert(not vim.uv.fs_stat(root .. '/created'))
  api.nvim_buf_delete(created, { force = true })
  print('ok - combined snapshots · BOM/CRLF · new files · actual accepted result')

  local never = { name = 'never', command = { 'true' } }
  for _, path in ipairs({ 'denied', 'ignored', 'alias', 'inline', '../input', 'input' }) do
    local denied = run({ checks = { never } }, { { path = path, before = 'incorrect', after = 'test' } })
    assert(denied.required_failed and not denied.checks[1].result, path)
  end
  local missing = { name = 'missing', command = { 'not-an-installed-command' }, required = false }
  local timer = { name = 'timeout', command = { 'sleep', '1' }, timeout = 20 }
  local limits = run({ checks = { missing, timer } })
  assert(limits.status == 'timed_out' and limits.required_failed)
  assert(limits.checks[1].status == 'unavailable' and limits.checks[2].status == 'timed_out')
  assert(not run({ checks = { missing } }).required_failed)
  assert(run({ checks = { never }, max_bytes = 4 }).status == 'unavailable')
  local bounded = run({ checks = {
    check_script('stdout', "print('x' * 100000)"),
    { name = 'compiler', command = { 'true' }, toolchain = { 'missing-test-compiler' } },
    { name = 'cases', command = { 'true' }, cases = function() return {}, { 100 } end },
  } })
  assert(bounded.required_failed and bounded.checks[1].reason == 'output_limit')
  assert(bounded.checks[2].reason == 'toolchain' and bounded.checks[3].reason == 'cases')
  local stale = run({ checks = { {
    name = 'during', command = { 'sleep', '0.06' },
    cases = function()
      vim.defer_fn(function() write('consumer', { 'different' }) end, 20)
      return {}
    end,
  } } })
  assert(stale.status == 'stale' and stale.required_failed)
  print('ok - changed source · outside permissions · unavailable · timed out · stale')

  local cancelled, answered, cancel
  local slow = {
    name = 'cancel', command = { 'sleep', '0.1' },
    cases = function()
      vim.schedule(function() cancel() cancelled = true end)
      return {}
    end,
  }
  cancel = verify.run({ verification = { checks = { slow } } }, project, changed, function() answered = true end)
  assert(vim.wait(2000, function() return cancelled end, 5))
  vim.wait(300)
  assert(not answered)
  print('ok - cancel in-flight verifier · no late completion')
end
project:stop()
vim.fn.delete(root, 'rf')
