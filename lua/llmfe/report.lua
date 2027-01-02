local M = {}
local now = function() return vim.uv.hrtime() / 1e6 end
M.now = now

function M.new(id)
  return {
    id = id, status = 'unverified', stage = 'searching',
    findings = {}, required_targets = {}, assumptions = {}, questions = {}, requirements = {},
    verification = { status = 'skipped', checks = {} },
    reviews = { self = 'skipped', independent = 'skipped' },
    metrics = {
      rounds = 0, corrections = 0, queries = 0, misses = 0, cache_hits = 0, retrieved_bytes = 0,
      retrieval_ms = 0, model_ms = 0, verification_ms = 0, prompt_bytes = 0,
    },
    coverage = { gaps = {}, affected = {}, references = {} },
    decisions = { accepted = 0, rejected = 0, remaining = 0 },
  }
end

function M.gap(report, reason)
  local gaps = report.coverage.gaps
  if not vim.tbl_contains(gaps, reason) then gaps[#gaps + 1] = reason end
end

local function locations(hunks, target)
  local rows = {}
  for index, h in ipairs(hunks) do
    local t = h.target
    if not target or t.id == target then
      local span = t.span and (t.span.mark and require('llmfe.range').position(t.span) or t.span)
      local offset = h.offset
      if not span and t.changes then offset = require('llmfe.targets').relocate(offset, #h.old, t.changes) end
      local line = (span and span.row or 0) + offset + 1
      rows[#rows + 1] = { path = t.relative, line = line, last = line + math.max(0, #h.old - 1),
        target = t.id, hunk = index, removed = #h.old, added = #h.variants[h.variant] }
    end
  end
  return rows
end

function M.trace(report, plan, value, checked)
  local paths = {}
  for _, target in ipairs(plan.targets) do paths[target.id] = target.relative end
  local requirements, criteria = {}, value.verification or {}
  for index, item in ipairs(criteria) do
    local row = vim.deepcopy(item)
    row.path = paths[item.target]
    row.origin = 'model'
    row.checks = {}
    if value.unmapped and value.unmapped[index] then row.unmapped = true end
    row.locations = row.unmapped and {} or locations(checked.hunks, item.target ~= '' and item.target or nil)
    requirements[#requirements + 1] = row
  end
  if #requirements == 0 then
    requirements[1] = { requirement = plan.instruction, origin = 'user', checks = {},
      locations = locations(checked.hunks) }
  end
  report.requirements = requirements
  report.coverage.affected = {}
  for _, file in ipairs(checked.files) do
    report.coverage.affected[#report.coverage.affected + 1] = {
      path = file.path, before = file.fingerprint, after = file.after_fingerprint,
      revision = file.revision,
    }
  end
  return criteria
end

function M.verified(report, result)
  report.verification = result
  local metrics = report.metrics
  metrics.verification_ms = metrics.verification_ms + (result.duration_ms or 0)
  metrics.cache_hits = metrics.cache_hits + (result.cache_hits or 0)
  -- Recompute coverage on every run, including checks of accepted text.
  local gaps = report.coverage.gaps
  for i = #gaps, 1, -1 do
    if gaps[i] == 'unmapped behavior' then table.remove(gaps, i) end
  end
  for i, item in ipairs(report.requirements) do
    item.checks = {}
    for _, check in ipairs(result.checks or {}) do
      if (item.origin == 'model' or item.origin == 'native') and #item.locations > 0
          and check.status == 'passed' and vim.tbl_contains(check.coverage or {}, i) then
        -- The runner is evidence that a command ran. Only an explicit test
        -- association can establish that a particular behavior was exercised.
        item.checks[#item.checks + 1] = check.name
      end
    end
    if result.status == 'passed' and #item.checks == 0 then M.gap(report, 'unmapped behavior') end
  end
end

function M.risk(value, validation, evidence)
  if value.risk == 'high' or value.risk == 'uncertain' then return value.risk end
  if #(value.assumptions or {}) > 0 or #(value.questions or {}) > 0 then return 'uncertain' end
  if #validation.files > 1 or #validation.hunks > 2 or #(evidence.inspected_callers or {}) > 0 then
    return 'high'
  end
  for _, criterion in ipairs(value.verification or {}) do
    if vim.tbl_contains({ 'ownership', 'lifetime', 'compatibility', 'concurrency', 'failure', 'state' },
      criterion.kind) then return 'high' end
  end
  local lines, bytes = 0, 0
  for _, h in ipairs(validation.hunks) do
    local replacement = h.variants[h.variant]
    lines = lines + math.max(#h.old, #replacement)
    bytes = bytes + #table.concat(h.old, '\n') + #table.concat(replacement, '\n')
    if #replacement == 0 and #h.old > 1 then return 'high' end
  end
  return (lines >= 12 or bytes > 1536) and 'high' or 'low'
end

local invalid = { schema = true, json = true, scope = true, overlap = true, match = true,
  ambiguous = true, syntax = true, semantic = true, evidence = true, invalid = true }
function M.status(report, err)
  if err then
    report.error = err
    return invalid[err] and 'invalid' or 'blocked'
  end
  if report.partial then return 'partial' end
  if report.verification.status ~= 'passed' or #report.coverage.gaps > 0 or #report.assumptions > 0 then
    return 'unverified'
  end
  return 'complete'
end

-- Inspection is opt-in. Keep ordinary editing inline and silent.
function M.lines(r)
  if not r or not r.metrics then return { '∅' } end
  local m, v = r.metrics, r.verification
  local rows = { ('%s  ·  %s  ·  %s'):format(r.status, r.stage, r.error or v.status) }
  local latest = r.final or r.validation or {}
  if m.preparation_ms then
    rows[2] = ('workspace %.0f ms  ·  prompt %d B'):format(m.preparation_ms, m.prompt_bytes)
    if m.first_edit_ms then rows[2] = rows[2] .. ('  ·  first edit %.0f ms'):format(m.first_edit_ms) end
    rows[3] = ('↻ %d  ·  model %.0f ms  ·  checks %.0f ms'):format(m.corrections, m.model_ms, m.verification_ms)
  else
    rows[2] = ('↻ %d  ·  %d queries  ·  %d cached  ·  %d B'):format(
      m.corrections, m.queries, m.cache_hits, m.retrieved_bytes)
    rows[3] = ('read %.0f ms  ·  model %.0f ms  ·  checks %.0f ms'):format(
      m.retrieval_ms, m.model_ms, m.verification_ms)
  end
  local self_review = m.preparation_ms and '' or '  ·  self ' .. r.reviews.self
  rows[4] = ('syntax %s  ·  semantic %s%s  ·  independent %s'):format(
    latest.syntax or 'skipped', latest.semantic or 'skipped', self_review, r.reviews.independent)
  if m.read_bytes then
    table.insert(rows, 3, ('read %d B  ·  private %d B  ·  %d changed'):format(
      m.read_bytes, m.copied_bytes, m.changed_files))
  end
  if r.activity then table.insert(rows, 2, r.activity) end
  if r.model then table.insert(rows, 2, r.model) end
  for _, check in ipairs(v.checks or {}) do
    rows[#rows + 1] = check.name .. '  ' .. check.status .. (check.reason and '  ' .. check.reason or '')
  end
  for _, item in ipairs(r.requirements) do
    if item.condition then
      local checks = #item.checks > 0 and table.concat(item.checks, ', ') or '?'
      rows[#rows + 1] = ('%s  %s  [%s]'):format(item.path or '', item.condition, checks)
    end
  end
  for _, list in ipairs({ r.required_targets, r.findings, r.diagnostics or {}, latest.diagnostics or {},
      v.diagnostics or {} }) do
    for _, issue in ipairs(list) do
      if not issue.superseded then
        rows[#rows + 1] = ('%s:%d–%d  %s  %s'):format(issue.path or '', issue.line or 0,
          issue.last or issue.line or 0, issue.severity or '+', issue.message or issue.correction or '')
      end
    end
  end
  for _, assumption in ipairs(r.assumptions) do rows[#rows + 1] = '~ ' .. assumption end
  for _, question in ipairs(r.questions) do rows[#rows + 1] = '? ' .. question end
  for _, gap in ipairs(r.coverage.gaps) do rows[#rows + 1] = '? ' .. gap end
  for i, row in ipairs(rows) do rows[i] = vim.fn.strtrans(row) end
  return rows
end

return M
