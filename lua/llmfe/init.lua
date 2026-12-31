local M = {}
local editor, mapping, callback

local defaults = {
  provider = 'codex',
  key = '<leader>a',
  timeout = 120000,
  exclude = { '**/vendor/**', '**/generated/**', '**/.env*' },
  memory = { persist = true, compact = 'after_review' },
  review = { independent = 'auto', max_corrections = 2, max_rounds = 20 },
  context_bytes = 32768,
  max_files = 50,
  max_bytes = 262144,
}

local function validate(opts)
  local function check(name, condition)
    if not condition then error('llmfe: ' .. name, 4) end
  end
  local function strings(xs)
    return vim.islist(xs) and vim.iter(xs):all(function(s) return type(s) == 'string' and s ~= '' end)
  end
  for _, name in ipairs({ 'timeout', 'max_files', 'max_bytes', 'context_bytes' }) do
    local n = opts[name]
    check(name, type(n) == 'number' and n % 1 == 0 and n >= (name == 'context_bytes' and 0 or 1))
  end
  for _, name in ipairs({ 'model', 'effort', 'url' }) do
    check(name, opts[name] == nil or type(opts[name]) == 'string' and opts[name] ~= '')
  end
  check('key', opts.key == false or type(opts.key) == 'string')
  check('fast', opts.fast == nil or type(opts.fast) == 'boolean')
  check('command', opts.command == nil or strings(opts.command) and #opts.command > 0)
  check('exclude', strings(opts.exclude))
  check('memory.persist', type(opts.memory.persist) == 'boolean')
  check('memory.compact', opts.memory.compact == false or opts.memory.compact == 'after_review')
  check('semantic', opts.semantic == nil or type(opts.semantic) == 'function')
  check('review.independent', opts.review.independent == false
    or vim.tbl_contains({ 'auto', 'always', 'required' }, opts.review.independent))
  for _, field in ipairs({ 'max_corrections', 'max_rounds' }) do
    local value = opts.review[field]
    check('review.' .. field, type(value) == 'number' and value % 1 == 0
      and value >= (field == 'max_rounds' and 1 or 0) and value <= 128)
  end
  require('llmfe.verify').check(opts.verification)
  for _, name in ipairs({ 'instructions', 'conventions' }) do
    local value = opts.memory[name]
    check('memory.' .. name, value == nil or type(value) == 'string' or strings(value))
  end
end

function M.setup(options)
  if vim.fn.has('nvim-0.12') == 0 then error('llmfe: nvim 0.12+') end
  options = options or {}
  local opts = vim.tbl_extend('force', defaults, options)
  opts.memory = vim.tbl_extend('force', defaults.memory, options.memory or {})
  opts.review = vim.tbl_extend('force', defaults.review, options.review or {})
  validate(opts)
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
  editor = require('llmfe.workspace').new(opts)
  if key and key ~= '' and vim.fn.mapcheck(key, 'n') == '' and vim.fn.mapcheck(key, 'x') == '' then
    mapping = key
    callback = function() editor:invoke() end
    vim.keymap.set({ 'n', 'x' }, key, callback, { silent = true, desc = 'LLMFE · edit / revise / resume' })
  else
    opts.key_hint = ':LLMFE'
  end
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
    editor:invoke(cmd.args ~= '' and cmd.args or nil, span, true)
  end, { bang = true, range = true, nargs = '*', desc = 'Inline edit' })
  vim.api.nvim_create_user_command(
    'LLMFEForget',
    function() editor:forget() end,
    { desc = 'Forget project memory' }
  )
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
  local root = require('llmfe.scope').root(vim.api.nvim_get_current_buf(), editor.config)
  local edit = editor:current()
  local h = edit.phase == 'review' and edit.hunks and edit.hunks[edit.index]
  local live = edit.origin and edit.origin.root == root
  local variant = h and h.evidence[h.variant].report
  return vim.deepcopy(live and (variant or edit.inspection) or editor.inspections[root] or {})
end

function M.rollback()
  if not editor then return nil, 'empty' end
  local root = require('llmfe.scope').root(vim.api.nvim_get_current_buf(), editor.config)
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
  local root = require('llmfe.scope').root(vim.api.nvim_get_current_buf(), editor.config)
  local edit = editor:current()
  if edit.origin and edit.origin.root == root then return vim.deepcopy(edit.refs or {}) end
  return vim.deepcopy(editor.reports[root] or {})
end

function M.status()
  if not editor then return { phase = 'idle' } end
  local edit = editor:current()
  local h = edit.hunks and edit.hunks[edit.index]
  local running, ready, compacting = 0, 0, false
  for _, item in ipairs(editor.edits) do
    if item.phase == 'generating' then running = running + 1 end
    if item.phase == 'review' or item.phase == 'paused' then ready = ready + 1 end
    if item.session.compacting then compacting = true end
  end
  return {
    phase = edit.phase,
    running = running,
    ready = ready,
    checking = vim.tbl_count(editor.checks),
    index = edit.index,
    total = edit.hunks and #edit.hunks or 0,
    key = editor.config.key_hint,
    variant = h and h.variant,
    variants = h and #h.variants,
    stale = edit.stale,
    error = edit.issue,
    warning = editor.failure and editor.failure.reason or edit.session.warning or editor.group.primary.warning,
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
