local api = vim.api
local buffers = require('llmfe.native.buffers')
local range = require('llmfe.range')
local questions = require('llmfe.native.questions')
local M = {}

function M.track(edit)
  local workspace, plan, order = edit.workspace, edit.plan, edit.order
  local state, root, inspection = plan.native, plan.root, edit.inspection
  state.hunks = edit.hunks
  for _, target in pairs(state.files) do
    require('llmfe.native.keys').attach(workspace, target.buf)
  end
  if workspace.rollback_orders[root] and workspace.rollback_orders[root] > order then return end
  workspace.rollback_orders[root] = order
  workspace.rollbacks[root] = function()
    if edit.plan == plan and edit.run then
      edit.run:detach(true)
      edit:pending('cancelled')
    end
    require('llmfe.native.checks').invalidate({ plan = plan, inspection = inspection })
    local ok, reason = buffers.rollback({ plan = plan, hunks = state.hunks })
    if not ok then return nil, reason end
    workspace:stop_checks(root, plan.request_id)
    if edit.plan == plan then edit:reset(true) end
    require('llmfe.changes').remove(workspace, order)
    local r = workspace.inspections[root]
    if r and r.id == plan.request_id then
      r.status, r.stage = 'partial', 'rolled_back'
    end
    workspace.rollback_orders[root] = nil
    return true
  end
end

function M.decide(edit, accept)
  local h, serial = edit.hunks[edit.index], edit.serial
  local pos, stale, live, options = buffers.current(edit.plan, h)
  if not pos then return edit:pending(stale) end
  local function choose()
    if edit.serial ~= serial or not edit.hunks or edit.hunks[edit.index] ~= h then return end
    local current, changed, lines, now = buffers.current(edit.plan, h)
    if
      not current
      or not vim.deep_equal(lines, live)
      or not vim.deep_equal(current, pos)
      or not vim.deep_equal(options, now)
    then
      return edit:pending('stale')
    end
    if changed or not accept or h.variant ~= h.visible then
      require('llmfe.native.checks').invalidate(edit)
    end
    local ok, err = buffers.decide(edit, h, accept)
    if not ok then return edit:display(err) end
    edit.reopened = nil
    M.track(edit)
    if edit.phase == 'review' and edit.workspace.front == edit then
      edit:advance()
    else
      edit.workspace:refresh()
    end
  end
  if not accept or not (stale or h.conflict) then return choose() end
  local selected = h.variant
  questions.cancel(edit)
  questions.ask(edit, 'LLMFE', {
    kind = 'permission',
    title = 'Replace your overlapping text?',
    detail = h.target.relative .. ':' .. (pos.row + 1),
    choices = { 'Cancel', 'Use agent version' },
    reply = function(answer)
      if answer == 2 and h.variant == selected then choose() end
    end,
  })
end

function M.refine(edit, instruction)
  local h = edit.hunks[edit.index]
  local pos, err = buffers.current(edit.plan, h)
  if not pos then return edit:pending(err) end
  local spec, reason = require('llmfe.scope_parse')(instruction, true)
  if not spec then return edit:display(reason) end
  local plan, t = edit.plan, h.target
  local references = vim.deepcopy(plan.references)
  for _, name in ipairs(spec.references) do
    if not vim.tbl_contains(references, name) then references[#references + 1] = name end
  end
  local origin = {
    buf = pos.buf,
    path = t.path,
    root = plan.root,
    selected = true,
    row = math.min(pos.row, api.nvim_buf_line_count(pos.buf) - 1),
    col = 0,
    span = range.track(pos, edit.ns),
  }
  edit.serial = edit.serial + 1
  edit.activity = require('llmfe.activity').new(edit, origin, instruction)
  edit:wait_at_cursor()
  require('llmfe.native').start(edit, {
    root = plan.root,
    targets = { { relative = t.relative } },
    exclude = plan.exclude,
    instruction = spec.instruction,
    refinement = instruction,
    references = references,
  }, origin, h)
end

return M
