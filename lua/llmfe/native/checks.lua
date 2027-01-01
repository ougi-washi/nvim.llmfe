-- The headless workspace worker parses the private revision. Semantic
-- callbacks and explicitly authorized verifier commands stay in the editor.
local diagnostics = require('llmfe.diagnostics')
local report = require('llmfe.report')
local verify = require('llmfe.verify')
local guard = require('llmfe.native.guard')
local validation = require('llmfe.validation')
local buffers = require('llmfe.native.buffers')
local api = vim.api
local M = {}

local function files(changes)
  local list = {}
  for _, c in ipairs(changes) do
    if c.kind == 'text' then
      local before = c.before or ''
      list[#list + 1] = {
        path = c.path,
        id = c.path,
        ids = { c.path },
        before = before,
        after = c.after,
        new = c.new,
        fingerprint = vim.fn.sha256(before),
        after_fingerprint = vim.fn.sha256(c.after),
        applied = true,
        format = { fileformat = c.fileformat, bomb = c.bomb, eol = c.eol },
        old_format = { fileformat = c.old_fileformat, bomb = c.old_bomb, eol = c.old_eol },
      }
    end
  end
  return list
end

function M.syntax(changes)
  local check = { files = files(changes), diagnostics = {} }
  for _, file in ipairs(check.files) do
    local ok, ft = pcall(vim.filetype.match, { filename = file.path })
    if ok then file.ft = ft end
  end
  local err = diagnostics.check(check, {}, {})
  local result = { by_path = {}, diagnostics = check.diagnostics, syntax = check.syntax, error = err }
  for _, file in ipairs(check.files) do
    result.by_path[file.path] = { ft = file.ft, syntax = file.syntax }
  end
  return result
end

function M.fingerprint(changes)
  local keys = {}
  for _, c in ipairs(changes) do
    keys[#keys + 1] = vim.json.encode({
      c.kind,
      c.path,
      c.to or '',
      c.mode or '',
      c.fileformat or '',
      tostring(c.eol),
      tostring(c.bomb),
      c.after and vim.fn.sha256(c.after) or c.fingerprint or '',
    })
  end
  table.sort(keys)
  return vim.fn.sha256(table.concat(keys, '\n'))
end

local function criterion(batch, h, index, variant, line)
  local path = h.target.relative
  local item = {
    target = path,
    kind = 'behavior',
    requirement = batch.instruction,
    condition = path .. ':' .. line,
    example = '',
    expected = '',
  }
  local location = {
    path = path,
    line = line,
    last = line + math.max(0, #h.variants[variant] - 1),
    hunk = index,
    removed = #h.old,
    added = #h.variants[variant],
  }
  batch.criteria[#batch.criteria + 1] = item
  batch.evidence[#batch.evidence + 1] = h.evidence[variant]
  batch.report.requirements[#batch.criteria] = vim.tbl_extend('force', item, {
    path = path,
    origin = 'native',
    checks = {},
    locations = { location },
  })
end

local function affected(r, list)
  local paths = {}
  for i, file in ipairs(list) do
    paths[i] = { path = file.path, before = file.fingerprint, after = file.after_fingerprint }
  end
  r.coverage.affected = paths
end

local function forget(r, status)
  if not r then return end
  r.verification = { status = status, checks = {} }
  for _, item in ipairs(r.requirements) do
    item.checks = {}
  end
  if r.status == 'complete' then r.status = 'unverified' end
end

function M.release(state)
  if not state then return end
  if state.check then state.check.cancel() end
  if state.verified then state.verified.guard:close() end
  state.verified = nil
end

function M.invalidate(edit)
  local state = edit.plan and edit.plan.native
  if not state then return end
  M.release(state)
  if edit.run and edit.run.batch then edit.run.batch.changed = true end
  if edit.inspection and edit.inspection.id == edit.plan.request_id then forget(edit.inspection, 'stale') end
end

-- A completed group may have been reopened while final checks were running.
-- Update only its still-visible header, without navigating to a hidden hunk.
local function refresh_hint(workspace, plan)
  local edit = workspace.front
  if edit.plan ~= plan or edit.phase ~= 'review' then return end
  local view, h = edit.view, edit.hunks[edit.index]
  local opts = view.opts
  if not opts or not opts.explanation then return end
  vim.schedule(function()
    if edit.plan ~= plan or view.opts ~= opts or not view:current() then return end
    local hint = require('llmfe.native.evidence').hint(edit, h, edit.stale)
    if hint.verified == opts.explanation.verified then return end
    opts.explanation = hint
    local page = view.page
    view:show(opts)
    view:restore_page(page)
  end)
end

local function expire(workspace, plan, r)
  plan.native.verified = nil
  forget(r, 'stale')
  refresh_hint(workspace, plan)
end

-- A test result and the review can arrive in either order. Never bless a
-- revision by sampling fresh changedticks after the tests have already run.
local function confirm(batch, done)
  local r, workspace, plan = batch.report, batch.workspace, batch.plan
  if r.verification.status ~= 'passed' then return done() end
  if batch.changed or not batch.receipt then
    forget(r, 'stale')
    return done()
  end
  local mapped, refs = {}, {}
  if batch.revision and r.reviews.independent == 'reviewed' and not r.verification.required_failed then
    for i, ev in ipairs(batch.evidence) do
      if ev.revision == batch.revision and ev.refs[1] and #r.requirements[i].checks > 0 then
        mapped[ev], refs[#refs + 1] = true, ev.refs[1]
      end
    end
  end
  return guard.check(plan, batch.receipt, refs, function() expire(workspace, plan, r) end, function(watch)
    if not watch or batch.changed then
      if watch then watch:close() end
      forget(r, 'stale')
    else
      plan.native.verified = { guard = watch, mapped = mapped }
      if batch.revision then
        -- Keep only identity, never a passing result. Re-accepting a
        -- rejected hunk still requires a fresh check of the entire tree.
        plan.native.reviewed = { id = r.id, revision = batch.revision, proposal = r.verification.proposal }
      end
    end
    done()
  end)
end

function M.confirmed(run, done)
  local batch = run.batch
  if not batch or not run.edit.hunks then return done() end
  local coverage = run.report.coverage
  coverage.references = {}
  for i, ref in ipairs(run.refs) do
    coverage.references[i] = { path = ref.path, line = ref.line, last = ref.last, relation = ref.relation }
  end
  local checked = run.report.validation
  if run.edit_error or #(run.problems or {}) > 0 or not checked or checked.error then batch.revision = nil end
  run.stop_verify = confirm(batch, function()
    run.stop_verify = nil
    if not run.cancelled then done() end
  end)
end

local function check_files(run, changes, result, done)
  local edit, r = run.edit, run.report
  local check = { files = files(changes), diagnostics = result.diagnostics }
  for _, file in ipairs(check.files) do
    local parsed = result.by_path[file.path]
    file.syntax, file.ft = parsed.syntax, parsed.ft
  end
  affected(r, check.files)
  local error_code = diagnostics.check(check, edit.plan, edit.config, 'proposal')
  if run.cancelled then return end
  r.validation = {
    syntax = check.syntax,
    semantic = check.semantic,
    diagnostics = check.diagnostics,
    error = error_code,
    fingerprint = run.fingerprint,
  }
  local defects = {}
  for _, d in ipairs(check.diagnostics) do
    local detail = ('%s:%d  %s  %s'):format(d.path, d.line, d.source, d.message)
    run:log('! ', detail)
    if d.severity == 'error' and error_code ~= 'semantic_unavailable' then defects[#defects + 1] = detail end
  end
  if error_code == 'semantic_unavailable' then report.gap(r, 'semantic') end
  local config = edit.config
  if not config.verification or #config.verification.checks == 0 or #check.files == 0 then
    return done(defects)
  end

  local batch = run.batch
  for index, h in ipairs(edit.hunks or {}) do
    if run.seen[h.target.relative] then criterion(batch, h, index, #h.variants, h.first + 1) end
  end
  local project = { root = edit.plan.root, exclude = edit.plan.exclude }
  run.stop_verify = verify.run(config, project, check.files, function(actual, receipt)
    if run.cancelled then return end
    run.stop_verify = nil
    batch.receipt = receipt
    report.verified(r, actual)
    for _, result_item in ipairs(actual.checks) do
      run:log('  ', result_item.name .. '  ' .. result_item.status)
      if result_item.regression then
        local detail = { result_item.name .. ' failed on the change' }
        for _, d in ipairs(result_item.diagnostics or {}) do
          if d.message then detail[#detail + 1] = d.message end
        end
        defects[#defects + 1] = table.concat(detail, '\n')
      end
    end
    if actual.required_failed then report.gap(r, 'verification ' .. actual.status) end
    done(defects)
  end, run.refs, batch.criteria)
end

function M.start(run, changes, done)
  run.report.requirements = {}
  run.batch = {
    report = run.report,
    workspace = run.edit.workspace,
    plan = run.edit.plan,
    instruction = run.instruction,
    criteria = {},
    evidence = {},
    revision = run.fingerprint,
  }
  run.stop_syntax = run.ws:syntax(function(err, result)
    if run.cancelled then return end
    run.stop_syntax = nil
    local ok, reason
    if not err then
      ok, reason = pcall(check_files, run, changes, result, done)
    end
    if not ok then
      report.gap(run.report, 'local checks')
      run:log('! ', tostring(err or reason))
      done({})
    end
  end)
end

-- The user can keep an older version or only part of the proposal. Read
-- the accepted buffers and reverse just their chosen hunks in memory to
-- reconstruct a baseline that preserves any unrelated edits.
local function accepted(batch, hunks)
  local groups, result = {}, { files = {} }
  for i, h in ipairs(hunks) do
    if h.decision == 'accepted' then
      local pos, stale, lines = buffers.current(batch.plan, h)
      if not pos or stale or not h.visible or h.committed ~= h.visible then return nil, 'stale' end
      local target = h.target
      local group = groups[target]
      if not group then
        group = { edits = {}, format = target.format }
        groups[target] = group
      end
      if h.old_format then group.format = h.old_format end
      group.edits[#group.edits + 1] = validation.splice(pos, lines, h.old)
      criterion(batch, h, i, h.committed, pos.row + 1)
      if h.committed ~= #h.variants then batch.report.partial = true end
    end
  end
  for target, group in pairs(groups) do
    local lines = api.nvim_buf_get_lines(target.buf, 0, -1, true)
    for _, line in ipairs(lines) do
      if line:find('\n', 1, true) then return nil, 'binary' end
    end
    local after = table.concat(lines, '\n')
    local before, err = validation.overlay(after, group.edits)
    if not before then return nil, err end
    local ft = vim.bo[target.buf].filetype
    if ft == '' then ft = vim.filetype.match({ filename = target.relative }) end
    local source = { text = before, fingerprint = vim.fn.sha256(before), ft = ft }
    local file = validation.file(target, source, after)
    file.applied, file.old_format = true, group.format
    result.files[#result.files + 1] = file
  end
  table.sort(result.files, function(a, b) return a.path < b.path end)
  return result
end

local function check_final(batch, hunks, config, finish)
  local r, plan = batch.report, batch.plan
  local result, problem = accepted(batch, hunks)
  if not result then
    r.final = { error = problem, diagnostics = {} }
    forget(r, 'stale')
    return finish(problem)
  end
  local err = validation.inspect(result, plan, config, 'final')
  if batch.cancelled then return end
  r.final = {
    syntax = result.syntax,
    semantic = result.semantic,
    error = err,
    diagnostics = result.diagnostics,
    fingerprint = result.fingerprint,
  }
  affected(r, result.files)
  if err or #result.files == 0 or not config.verification or #config.verification.checks == 0 then
    forget(r, 'skipped')
    return finish(err)
  end
  batch.stop = verify.run(config, plan, result.files, function(actual, receipt)
    if batch.cancelled then return end
    report.verified(r, actual)
    batch.receipt = receipt
    -- Passing tests of a subset are useful, but the independent explanation
    -- belongs to the complete revision the reviewer actually inspected.
    if not batch.proposal or batch.proposal ~= actual.proposal then
      batch.revision = nil
      if actual.status == 'passed' then r.partial = true end
    end
    batch.stop = confirm(batch, function()
      if not batch.cancelled then finish(actual.required_failed and actual.status or nil) end
    end)
  end, batch.refs, batch.criteria)
end

function M.final(edit)
  local plan, r, workspace = edit.plan, edit.inspection, edit.workspace
  if not r then return end
  local state, id, root = plan.native, r.id, plan.root
  local reviewed = state.reviewed
  local batch = {
    workspace = workspace,
    report = r,
    plan = plan,
    root = root,
    refs = r.coverage.references,
    instruction = plan.instruction,
    criteria = {},
    evidence = {},
  }
  if reviewed and reviewed.id == id then
    batch.revision, batch.proposal = reviewed.revision, reviewed.proposal
  end
  M.release(state)
  local hunks, config = edit.hunks, edit.config
  if not r.final then r.review_error = r.error ~= 'verification' and r.error or nil end
  local issue = r.review_error
  if workspace.failure and workspace.failure.id == id then workspace.failure = nil end
  r.requirements, r.final, r.error = {}, nil, nil
  r.partial = r.decisions.rejected > 0 or issue ~= nil
  r.stage, r.status = 'checking', 'unverified'
  forget(r, 'pending')
  workspace.inspections[root], workspace.checks[id], state.check = r, batch, batch
  edit.final_id = id
  local function finish(err)
    if state.check ~= batch then return end
    workspace.checks[id], state.check = nil, nil
    r.stage, r.error = 'finished', err or issue
    r.status = report.status(r, err)
    if err and workspace.inspections[root] == r then
      workspace.failure = { root = root, id = id, reason = err }
    end
    refresh_hint(workspace, plan)
    workspace:refresh()
  end
  batch.cancel = function()
    if state.check ~= batch then return end
    workspace.checks[id], state.check = nil, nil
    batch.cancelled, r.stage, r.status = true, 'cancelled', 'unverified'
    if batch.stop then batch.stop() end
    forget(r, 'skipped')
  end
  vim.schedule(function()
    if batch.cancelled then return end
    if not pcall(check_final, batch, hunks, config, finish) then
      forget(r, 'unavailable')
      finish('validation')
    end
  end)
end

return M
