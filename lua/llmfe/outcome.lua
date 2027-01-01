local report = require('llmfe.report')
local verify = require('llmfe.verify')
local M = {}

local function invalidate(r, status)
  if not r.preview_verification then r.preview_verification = r.verification end
  r.verification = { status = status, checks = {} }
  for _, req in ipairs(r.requirements) do req.checks = {} end
end

-- A decision belongs to the variant that was actually selected. A partial
-- review must never inherit a pass for the original all-hunks candidate.
function M.finish(editor, result)
  local plan, workspace = editor.plan, editor.workspace
  local first = editor.hunks[1]
  local r = first.evidence[first.committed or first.variant].report or editor.inspection
  if not r then return end
  local root, id, order = plan.root, r.id, editor.order
  editor.final_id = id
  local decisions, session, config = editor.decisions, editor.session, editor.config
  workspace.inspections[root] = r
  r.decisions = { accepted = result.accepted, rejected = result.rejected, remaining = result.remaining }
  local revised = 0
  for _, decision in ipairs(editor.decisions) do
    if decision.refinement then revised = revised + 1 end
  end
  local previous = plan.counted or { accepted = 0, rejected = 0, revised = 0 }
  plan.counted = { accepted = result.accepted, rejected = result.rejected, revised = revised }
  r.totals = session:project(root):measure({
    accepted = result.accepted - previous.accepted, rejected = result.rejected - previous.rejected,
    revised = revised - previous.revised,
  })
  r.stage, r.error = 'finished', nil
  if r.proposal_partial == nil then r.proposal_partial = r.partial == true end
  r.partial = r.proposal_partial or result.partial
  r.final = { syntax = result.syntax, semantic = result.semantic, fingerprint = result.fingerprint,
    diagnostics = result.diagnostics, error = result.error }
  if r.validation and r.validation.fingerprint ~= result.fingerprint then
    r.partial = true
    invalidate(r, 'skipped')
  end
  if result.accepted > 0 or workspace.rollback_orders[root] == order then
    workspace.rollbacks[root], workspace.rollback_orders[root] = nil, nil
  end
  if editor.rollback then
    local revert = editor.rollback
    workspace.rollback_orders[root] = order
    workspace.rollbacks[root] = function()
      local ok, err = revert()
      if ok then
        workspace:stop_checks(root, id)
        require('llmfe.changes').remove(workspace, order)
        invalidate(r, 'skipped')
        for _, decision in ipairs(decisions) do
          if decision.accepted then
            decision.rolled_back, decision.accepted = true, false
            if decision.context then decision.context.verified = {} end
          end
        end
        if not session:project(root):save() then session.warning = 'state' end
        r.status, r.stage = 'partial', 'rolled_back'
        workspace.inspections[root] = r
      end
      return ok, err
    end
  end
  r.status = report.status(r, result.error)
  if result.error then
    workspace.failure = { root = root, id = id, reason = result.error }
    invalidate(r, 'skipped')
    if not session:project(root):save() then session.warning = 'state' end
    return true
  end
  if workspace.group.suspended or #result.files == 0 then return end
  if not config.verification or #config.verification.checks == 0 then return end
  local check = { root = root }
  workspace.checks[id] = check
  local policy = plan.policy
  local project = { root = root, policy = policy, exclude = plan.exclude }
  for _, file in ipairs(result.files) do file.applied = true end
  local criteria = {}
  for _, item in ipairs(r.requirements) do
    if item.origin == 'model' then
      criteria[#criteria + 1] = { requirement = item.requirement, condition = item.condition,
        kind = item.kind, target = item.target, example = item.example, expected = item.expected }
    end
  end
  -- Save reconciled user decisions now, but defer native compaction until
  -- the accepted bytes (which can differ from the preview) were checked.
  if not session:project(root):save() then session.warning = 'state' end
  r.stage, r.status = 'checking', 'unverified'
  invalidate(r, 'pending')
  local stop = verify.run(config, project, result.files, function(actual)
    if workspace.checks[id] ~= check then return end
    workspace.checks[id] = nil
    report.verified(r, actual)
    r.stage = 'finished'
    r.status = report.status(r, actual.required_failed and actual.status or nil)
    if actual.status == 'passed' and not actual.required_failed then
      for _, choice in ipairs(decisions) do
        if choice.accepted and choice.context then
          local facts = choice.context
          facts.proposal = result.fingerprint
          for _, req in ipairs(r.requirements) do
            if req.path == choice.path then
              for _, name in ipairs(req.checks) do
                if not vim.tbl_contains(facts.verified, name) then facts.verified[#facts.verified + 1] = name end
              end
            end
          end
        end
      end
    elseif actual.required_failed and workspace.inspections[root] == r then
      workspace.failure = { root = root, id = id, reason = actual.status }
      workspace:refresh()
    end
    session:finish(root, decisions, policy, project.exclude)
  end, r.coverage.references, criteria)
  check.cancel = function()
    stop()
    if r.stage == 'checking' then
      r.stage, r.status = 'cancelled', 'unverified'
      invalidate(r, 'skipped')
    end
  end
  return true
end

return M
