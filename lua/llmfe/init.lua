local model = require('llmfe.model')
local M = { register = model.register }
local editor, mapping, callback

local defaults = {
  key = '<leader>a',
  exclude = { '**/vendor/**', '**/generated/**', '**/.env*' },
  discovery = true,
  review = { independent = 'auto' },
  verification = false,
  memory = { persist = true, compact = 'after_review', instructions = {}, conventions = {} },
}

local optional = { root = true, semantic = true }

local function configure(options)
  local function check(name, condition)
    if not condition then error('llmfe: ' .. name, 4) end
  end
  local function strings(xs)
    return type(xs) == 'table' and vim.islist(xs)
      and vim.iter(xs):all(function(s) return type(s) == 'string' and s ~= '' end)
  end
  check('options', type(options) == 'table')
  for key in pairs(options) do
    check(tostring(key), defaults[key] ~= nil or optional[key])
  end
  local opts = vim.tbl_extend('force', defaults, options)
  for _, name in ipairs({ 'review', 'memory' }) do
    check(name, type(opts[name]) == 'table')
    for field in pairs(opts[name]) do
      check(name .. '.' .. tostring(field), defaults[name][field] ~= nil)
    end
    opts[name] = vim.tbl_extend('force', defaults[name], opts[name])
  end
  check('key', opts.key == false or type(opts.key) == 'string')
  check('root', opts.root == nil or type(opts.root) == 'function' or type(opts.root) == 'string' and opts.root ~= '')
  check('discovery', type(opts.discovery) == 'boolean')
  check('exclude', strings(opts.exclude))
  check('memory.persist', type(opts.memory.persist) == 'boolean')
  check('memory.compact', opts.memory.compact == false or opts.memory.compact == 'after_review')
  check('semantic', opts.semantic == nil or type(opts.semantic) == 'function')
  check('review.independent', opts.review.independent == false
    or vim.tbl_contains({ 'auto', 'always', 'required' }, opts.review.independent))
  require('llmfe.verify').check(opts.verification)
  for _, name in ipairs({ 'instructions', 'conventions' }) do
    local value = opts.memory[name]
    check('memory.' .. name, type(value) == 'string' or strings(value))
  end
  return opts
end

function M.setup(options)
  if vim.fn.has('nvim-0.12') == 0 then error('llmfe: nvim 0.12+') end
  local opts = configure(options == nil and {} or options)
  if editor then editor:close() end
  if mapping then
    for _, mode in ipairs({ 'n', 'x' }) do
      for _, entry in ipairs(vim.api.nvim_get_keymap(mode)) do
        if entry.callback == callback and (entry.lhs == mapping or entry.lhsraw == vim.keycode(mapping)) then
          vim.keymap.del(mode, mapping)
          break
        end
      end
    end
    mapping = nil
  end
  local key = opts.key and opts.key:gsub('<[Ll]eader>', function() return vim.g.mapleader or '\\' end)
  opts.key_hint = key or ':LLMFE'
  if key and key ~= '' and vim.fn.mapcheck(key, 'n') == '' and vim.fn.mapcheck(key, 'x') == '' then
    mapping = key
    callback = function() editor:invoke(nil, nil, 'key') end
    vim.keymap.set({ 'n', 'x' }, key, callback, { silent = true, desc = 'LLMFE · edit / revise / resume' })
  else
    opts.key_hint = ':LLMFE'
  end
  editor = require('llmfe.workspace').new(opts)
  vim.api.nvim_create_user_command('LLMFEModel', function()
    editor:choose_model()
  end, { desc = 'Choose provider, model, speed and reasoning' })
  -- Ex passes the same line numbers for '<,'> and an explicit numeric
  -- range. Inspect the command before its visual marks are lost.
  local visual
  vim.api.nvim_create_autocmd('CmdlineLeave', {
    group = 'Llmfe',
    pattern = ':',
    callback = function()
      visual = vim.fn.getcmdline():match("^%s*'<,'>LLMFE%f[%A]") and vim.fn.visualmode() or nil
    end,
  })
  vim.api.nvim_create_user_command('LLMFE', function(cmd)
    local span = cmd.range > 0 and { cmd.line1, cmd.line2, visual = visual } or nil
    visual = nil
    if cmd.bang then return editor:reset(cmd.args == 'all') end
    editor:invoke(cmd.args ~= '' and cmd.args or nil, span, 'command')
  end, { bang = true, range = true, nargs = '*', desc = 'Inline edit' })
  vim.api.nvim_create_user_command(
    'LLMFEForget',
    function() editor:forget() end,
    { desc = 'Forget project memory' }
  )
  vim.api.nvim_create_user_command('LLMFEChanges', function()
    editor:inspect('changes')
  end, { desc = 'Inspect changes and revisit decisions' })
  vim.api.nvim_create_user_command('LLMFEHistory', function()
    editor:inspect('history')
  end, { desc = 'Inspect project requests and model output' })
  vim.api.nvim_create_user_command('LLMFEContext', function()
    local rows = {}
    for _, ref in ipairs(M.context()) do
      rows[#rows + 1] = ('%s  %d–%d  %s'):format(ref.path, ref.line, ref.last, ref.relation or '')
    end
    vim.api.nvim_echo({ { #rows > 0 and table.concat(rows, '\n') or '∅' } }, false, {})
  end, { desc = 'Retrieved project ranges' })
  vim.api.nvim_create_user_command('LLMFEReport', function()
    local rows = require('llmfe.report').lines(M.report())
    vim.api.nvim_echo({ { table.concat(rows, '\n') } }, false, {})
  end, { desc = 'Inspect evidence and verification' })
  vim.api.nvim_create_user_command('LLMFERollback', function()
    local ok, reason = M.rollback()
    vim.api.nvim_echo({ { ok and '↶ ✓' or '! ' .. reason, ok and 'DiagnosticOk' or 'DiagnosticWarn' } }, false, {})
  end, { desc = 'Undo the last reviewed group in memory' })
end

function M.report()
  if not editor then return {} end
  local root = editor:root()
  local edit = editor:current()
  local h = edit.phase == 'review' and edit.hunks and edit.hunks[edit.index]
  local live = edit.origin and edit.origin.root == root
  local failed = edit.outcome and edit.outcome.root == root and edit.outcome.report
  local result = vim.deepcopy(live and edit:report_for(h) or failed or editor.inspections[root] or {})
  if live and edit.activity then result.activity = edit.activity:visible() end
  -- Tab previews a version without changing the live buffer. Checks of
  -- the visible text cannot certify the version being compared.
  if live and h and edit.plan.native and (h.visible ~= h.variant or edit.stale) and result.verification then
    result.verification = { status = 'stale', checks = {} }
    for _, item in ipairs(result.requirements) do item.checks = {} end
    if result.status == 'complete' then result.status = 'unverified' end
  end
  return result
end

function M.rollback()
  if not editor then return nil, 'empty' end
  local root = editor:root()
  local undo = editor.rollbacks[root]
  if not undo then return nil, 'empty' end
  local ok, err = undo()
  if ok then
    editor.rollbacks[root] = nil
    editor:refresh()
  end
  return ok, err
end

function M.context()
  if not editor then return {} end
  local root = editor:root()
  local edit = editor:current()
  if edit.origin and edit.origin.root == root then return vim.deepcopy(edit.refs or {}) end
  return vim.deepcopy(editor.reports[root] or {})
end

function M.status()
  if not editor then return { phase = 'idle' } end
  local edit = editor:current()
  local h = edit.hunks and edit.hunks[edit.index]
  local activity
  if edit.activity and edit.origin and (edit.origin.buf == vim.api.nvim_get_current_buf()
      or edit.origin.root == editor:root()) then
    activity = edit.activity:visible()
  end
  local running, ready, compacting = 0, 0, false
  for _, item in ipairs(editor.edits) do
    if item.phase == 'generating' or item.run then running = running + 1 end
    if item.phase == 'review' or item.phase == 'paused' then ready = ready + 1 end
  end
  for session in pairs(editor.sessions) do if session.compacting then compacting = true break end end
  local selected = edit.phase == 'idle' and editor.config
    or edit.phase == 'error' and edit.outcome and edit.outcome.selection
    or edit.effective or edit.config
  return {
    phase = edit.phase,
    provider = selected.provider,
    model = selected.model,
    effort = selected.effort,
    fast = selected.fast,
    source = selected.source,
    running = running,
    ready = ready,
    checking = vim.tbl_count(editor.checks),
    index = edit.approval and edit.approval.index or edit.index,
    total = edit.approval and #edit.approval.items or edit.hunks and #edit.hunks or 0,
    decision = h and h.decision,
    conflict = h and h.conflict,
    extra = h and h.extra,
    operations = edit.plan and edit.plan.native and #edit.plan.native.operations or 0,
    accepted = edit.applied or 0,
    rejected = edit.decisions and #edit.decisions - edit.applied or 0,
    activity = activity,
    key = editor.config.key_hint,
    variant = h and h.variant,
    variants = h and #h.variants,
    stale = edit.stale,
    error = edit.issue,
    warning = editor.failure and editor.failure.reason or editor.model_warning
      or edit.session.warning or editor.group.primary.warning,
    compacting = compacting,
    stage = edit.inspection and edit.inspection.stage,
    approval = edit.approval ~= nil,
  }
end

function M.edit(instruction)
  if not editor then M.setup() end
  editor:invoke(instruction)
end

return M
