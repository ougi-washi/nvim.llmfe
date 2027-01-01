local Project = require('llmfe.project')
local scope = require('llmfe.scope')
local snapshot = require('llmfe.verify_snapshot')
local runner = require('llmfe.verify_runner')
local M = { forget = runner.forget }

local function valid(value, label)
  if not value then error('llmfe: verification.' .. label, 3) end
end

local function integer(n, low, high)
  return n == nil or type(n) == 'number' and n >= low and n <= high and n % 1 == 0
end

local function strings(list)
  return vim.islist(list) and #list <= 128 and vim.iter(list):all(function(s)
    return type(s) == 'string' and s ~= '' and not s:find('%z') and #s <= 8192
  end)
end

local settings = { checks = true, parallel = true, timeout = true, max_bytes = true }
local check_fields = {
  name = true, command = true, paths = true, symbols = true, depends_on = true,
  required = true, timeout = true, toolchain = true, cache = true, mode = true, cases = true,
  warmup = true, samples = true, max_ratio = true, max_allocation_ratio = true,
}

function M.check(options)
  if options == nil or options == false then return true end
  valid(type(options) == 'table' and vim.islist(options.checks) and #options.checks <= 32, 'checks')
  for key in pairs(options) do valid(settings[key], tostring(key)) end
  valid(integer(options.parallel, 1, 8), 'parallel')
  valid(integer(options.timeout, 1, 600000), 'timeout')
  valid(integer(options.max_bytes, 1, 67108864), 'max_bytes')
  local names, visiting, visited = {}, {}, {}
  for _, s in ipairs(options.checks) do
    valid(type(s) == 'table' and type(s.name) == 'string' and not names[s.name]
      and #s.name <= 64 and s.name:match('^[%w_%.%-]+$'), 'name')
    for key in pairs(s) do valid(check_fields[key], 'checks.' .. tostring(key)) end
    names[s.name] = s
    valid(strings(s.command) and #s.command > 0, 'command')
    local exe = s.command[1]
    valid(exe:match('^[%w_%.+%-]+$') or exe:match('^/usr/bin/[%w_%.+%-]+$')
      or exe:match('^/bin/[%w_%.+%-]+$')
      or vim.startswith(exe, './') and not scope.excluded(exe:sub(3), {}), 'command')
    for _, key in ipairs({ 'depends_on', 'toolchain', 'symbols', 'paths' }) do
      valid(s[key] == nil or strings(s[key]), key)
    end
    valid(scope.exclusions(s.paths, {}), 'paths')
    for _, tool in ipairs(s.toolchain or {}) do valid(tool:match('^[%w_%.+%-]+$'), 'toolchain') end
    valid(s.required == nil or type(s.required) == 'boolean', 'required')
    valid(s.cache == nil or type(s.cache) == 'boolean', 'cache')
    valid(integer(s.timeout, 1, 600000), 'timeout')
    valid(s.mode == nil or vim.tbl_contains({ 'check', 'regression', 'differential', 'benchmark' }, s.mode), 'mode')
    valid(s.cases == nil or s.cases == 'suggested' or type(s.cases) == 'function' or vim.islist(s.cases), 'cases')
    valid(integer(s.warmup, 1, 5) and integer(s.samples, 3, 20), 'samples')
    for _, name in ipairs({ 'max_ratio', 'max_allocation_ratio' }) do
      valid(s[name] == nil or s.mode == 'benchmark' and type(s[name]) == 'number' and s[name] > 0, name)
    end
  end
  local function visit(name)
    valid(names[name] and not visiting[name], 'depends_on')
    if visited[name] then return end
    visiting[name] = true
    for _, other in ipairs(names[name].depends_on or {}) do visit(other) end
    visiting[name], visited[name] = nil, true
  end
  for name in pairs(names) do visit(name) end
  return true
end

local function affected(spec, files, refs)
  if #files == 0 then return false end
  if #(spec.paths or {}) == 0 and #(spec.symbols or {}) == 0 then return true end
  for _, pattern in ipairs(spec.paths or {}) do
    local glob = vim.glob.to_lpeg((pattern:gsub('/$', '/**')))
    for _, group in ipairs({ files, refs }) do
      for _, item in ipairs(group) do
        if item.path and glob:match(item.path) then return true end
      end
    end
  end
  for _, symbol in ipairs(spec.symbols or {}) do
    for _, file in ipairs(files) do
      if (file.before or ''):find(symbol, 1, true) or file.after:find(symbol, 1, true) then return true end
    end
    for _, ref in ipairs(refs) do
      if ref.symbol == symbol or vim.tbl_contains(ref.symbols or {}, symbol) then return true end
    end
  end
  return false
end

local function schedule(checks, files, refs)
  local entries, by_name, selected = {}, {}, {}
  for _, spec in ipairs(checks) do
    local item = {
      name = spec.name, command = vim.deepcopy(spec.command), required = spec.required ~= false,
      mode = spec.mode or 'check', status = 'skipped', reason = 'unaffected', diagnostics = {}, coverage = {},
    }
    entries[#entries + 1], by_name[spec.name] = item, item
    selected[item] = spec
  end
  local function select(item)
    if item.status == 'pending' then return end
    item.status, item.reason = 'pending', nil
    for _, name in ipairs(selected[item].depends_on or {}) do select(by_name[name]) end
  end
  local count = 0
  for _, item in ipairs(entries) do
    if affected(selected[item], files, refs) then
      select(item)
      count = count + 1
    end
  end
  return entries, by_name, selected, count
end

-- Synthetic cases are data for a trusted harness. Provider expectations do
-- not establish coverage. A local generator can identify contingent checks.
local function cases(spec, files, criteria)
  local data, coverage = spec.cases, {}
  if data == nil then return 'null', coverage end
  if data == 'suggested' then
    data = criteria
  elseif type(data) == 'function' then
    local ok
    ok, data, coverage = pcall(data, vim.deepcopy(files), vim.deepcopy(criteria))
    if not ok then return end
    coverage = coverage or {}
  end
  if not vim.islist(data) or not vim.islist(coverage) then return end
  for _, index in ipairs(coverage) do
    if not integer(index, 1, #criteria) then return end
  end
  local ok, encoded = pcall(vim.json.encode, data)
  if ok and #encoded <= 262144 and not Project.sensitive(encoded) then return encoded, coverage end
end

local function median(values)
  table.sort(values)
  local i = math.floor((#values + 1) / 2)
  return (values[i] + values[#values - i + 1]) / 2
end

local function performance(spec, samples)
  local result = { warmup = spec.warmup or 1, samples = spec.samples or 5 }
  for side, runs in pairs(samples) do
    local times, allocations = {}, {}
    for _, run in ipairs(runs) do
      times[#times + 1] = run.duration_ms
      allocations[#allocations + 1] = run.allocations
    end
    result[side] = {
      duration_ms = median(times),
      allocations = #allocations == #runs and median(allocations) or nil,
    }
  end
  local a, b = result.before, result.after
  if a.duration_ms > 0 then result.ratio = b.duration_ms / a.duration_ms end
  if spec.max_allocation_ratio and not (a.allocations and b.allocations) then
    return result, 'unavailable', 'allocations'
  end
  if spec.max_ratio and not result.ratio then return result, 'unavailable', 'timing' end
  if spec.max_ratio and result.ratio > spec.max_ratio
    or spec.max_allocation_ratio and b.allocations > spec.max_allocation_ratio * a.allocations
  then return result, 'failed', 'performance' end
  return result, 'passed'
end

local function compare(item, spec, samples)
  local a, b = item.baseline, item.result
  item.status, item.reason = b.status, b.reason
  item.diagnostics = vim.deepcopy(b.diagnostics)
  if b.status == 'failed' then
    item.preexisting = a.status == 'failed' and a.code == b.code and a.signal == b.signal
      and a.output == b.output and a.stderr == b.stderr
    item.regression = a.status == 'passed'
  elseif b.status == 'passed' then
    if a.status == 'failed' and spec.mode ~= 'differential' then item.resolved = true end
    if spec.mode == 'regression' and not item.resolved then
      item.status, item.reason = 'failed', 'baseline did not reproduce'
    elseif spec.mode == 'differential' and a.status ~= 'passed' then
      item.status, item.reason = 'failed', 'baseline failed'
    elseif spec.mode == 'differential' and a.output ~= b.output then
      item.status, item.reason, item.regression = 'failed', 'output changed', true
    elseif spec.mode == 'benchmark' then
      item.benchmark, item.status, item.reason = performance(spec, samples)
      item.regression = item.status == 'failed'
    end
  end
  if item.status == 'failed' and #item.diagnostics == 0 then
    item.diagnostics[1] = { severity = 'error', message = item.reason or ('exit ' .. b.code) }
  end
end

local function execute(root, opts, pair, spec, item, files, criteria, prerequisites, complete)
  for _, tool in ipairs(spec.toolchain or {}) do
    if vim.fn.executable('/usr/bin/' .. tool) ~= 1 then
      item.status, item.reason = 'unavailable', 'toolchain'
      vim.schedule(complete)
      return function() end
    end
  end
  local data, coverage = cases(spec, files, criteria)
  if not data then
    item.status, item.reason = 'unavailable', 'cases'
    vim.schedule(complete)
    return function() end
  end
  local bench = spec.mode == 'benchmark'
  local timeout = spec.timeout or opts.timeout or 10000
  local identity = runner.identity(root, spec, data, timeout, prerequisites)
  local warmup, count = bench and (spec.warmup or 1) or 0, bench and (spec.samples or 5) or 1
  local samples = { before = {}, after = {} }
  local index, cancel = 0, nil
  local function step()
    index = index + 1
    if index > (count + warmup) * 2 then
      compare(item, spec, samples)
      if item.status == 'passed' then item.coverage = coverage end
      return complete(identity)
    end
    -- Alternate units between runs to avoid systematically measuring one last.
    local before = index % 4 == 1 or index % 4 == 0
    local side = before and 'before' or 'after'
    cancel = runner.run(root, spec, pair, side, data, timeout, identity, function(result)
      if result.cached then item.cache_hits = (item.cache_hits or 0) + 1 end
      item[before and 'baseline' or 'result'] = result
      if result.status == 'unavailable' or result.status == 'timed_out' or bench and result.status == 'failed' then
        item.status, item.reason = result.status, result.reason
        item.diagnostics = vim.deepcopy(result.diagnostics)
        return complete()
      end
      if index > warmup * 2 then table.insert(samples[side], result) end
      step()
    end)
  end
  step()
  return function() if cancel then cancel() end end
end

local priority = { skipped = 0, passed = 1, unavailable = 2, timed_out = 3, failed = 4, stale = 5 }

function M.run(config, project, files, done, refs, criteria)
  local opts = config.verification or { checks = {} }
  M.check(opts)
  local checks, by_name, specs, count = schedule(opts.checks, files, refs or {})
  local report = {
    status = 'skipped', required_failed = false, checks = checks,
    diagnostics = {}, discovered = {}, cache_hits = 0, regressions = 0,
  }
  local clock, stopped, jobs, view = vim.uv.hrtime(), false, {}, nil
  local function stop()
    if stopped then return end
    stopped = true
    if view then view:stop() end
    for _, cancel in pairs(jobs) do cancel() end
  end
  local function finish(reason, guard)
    if stopped then return end
    stop()
    local failures, preexisting = 0, 0
    for _, item in ipairs(checks) do
      if item.reason ~= 'unaffected' then
        if reason then
          item.status, item.reason = reason == 'stale' and 'stale' or 'unavailable', reason
          item.diagnostics, item.coverage = {}, {}
        end
        if item.required and item.status ~= 'passed' then report.required_failed = true end
        if item.status == 'failed' then
          failures = failures + 1
          if item.preexisting then preexisting = preexisting + 1 end
          if item.regression then report.regressions = report.regressions + 1 end
        end
        if priority[item.status] > priority[report.status] then report.status = item.status end
        report.cache_hits = report.cache_hits + (item.cache_hits or 0)
        for _, entry in ipairs(item.diagnostics) do
          entry.check = item.name
          report.diagnostics[#report.diagnostics + 1] = entry
        end
      end
    end
    report.preexisting = failures > 0 and failures == preexisting
    report.duration_ms = (vim.uv.hrtime() - clock) / 1e6
    done(report, guard)
  end

  view = Project.new({ root = project.root, exclude = project.exclude or {}, targets = {} })
  if count == 0 or not runner.available(project.root) then
    view.files, view.names = project.files or {}, project.names or {}
    view:run(function() return snapshot.discover(view) end, function(found)
      report.discovered = found or {}
      finish(count > 0 and 'sandbox' or nil)
    end)
    return stop
  end
  view:run(function()
    local pair, err = snapshot.capture(view, files, opts.max_bytes or 16777216, project.policy)
    if not pair then return nil, err end
    report.discovered = snapshot.discover(view)
    return pair
  end, function(pair, err)
    if stopped then return end
    if not pair then return finish(err or 'snapshot') end
    report.baseline, report.proposal = pair.before.fingerprint, pair.after.fingerprint
    local running, identities = 0, {}
    local function pump()
      if stopped then return end
      for _, item in ipairs(checks) do
        if running >= (opts.parallel or 2) then break end
        if item.status == 'pending' then
          local spec, ready, prerequisites = specs[item], true, {}
          for _, name in ipairs(spec.depends_on or {}) do
            local status = by_name[name].status
            if status ~= 'passed' then
              ready = false
              if status ~= 'pending' and status ~= 'running' then
                item.status, item.reason = 'skipped', 'dependency'
              end
            elseif not identities[name] then
              prerequisites = false
            elseif prerequisites then
              prerequisites[#prerequisites + 1] = { name, identities[name] }
            end
          end
          if ready then
            running, item.status = running + 1, 'running'
            local function complete(identity)
              identities[item.name] = identity
              jobs[item], running = nil, running - 1
              pump()
            end
            jobs[item] = execute(view.root, opts, pair, spec, item, files, criteria or {}, prerequisites, complete)
          end
        end
      end
      if running == 0 then
        for _, item in ipairs(checks) do
          if item.status == 'pending' then item.status, item.reason = 'skipped', 'dependency' end
        end
        view:run(function() return snapshot.current(view, pair) end, function(current)
          if current then
            -- Retain stamps only. The editing model may spend a long time
            -- on review and the verified snapshot can expire in that gap.
            return finish(nil, { policy = pair.policy, added = pair.added, stamps = pair.stamps,
              count = pair.count })
          end
          finish('stale')
        end)
      end
    end
    pump()
  end)
  return stop
end

return M
