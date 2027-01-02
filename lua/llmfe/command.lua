local api, fn = vim.api, vim.fn
local M = {}

local function is_command(head)
  local ok, parsed = pcall(api.nvim_parse_cmd, head, {})
  return ok and parsed.cmd == 'Llmfe' and #parsed.args == 0
end

local function command_line(leaving)
  local line = fn.getcmdline()
  local first, last = line:find('llmfe%f[%s!%z]')
  if not first or (not leaving and last == #line) then return line end
  local head = line:sub(1, first - 1) .. 'Llmfe'
  if first > 1 and not is_command(head) then return line end
  line = head .. line:sub(last + 1)
  fn.setcmdline(line, fn.getcmdpos())
  return line
end

function M.install(editor, llmfe)
  local actions = {
    model = function() editor:choose_model() end,
    changes = function() editor:inspect('changes') end,
    history = function() editor:inspect('history') end,
    forget = function() editor:forget() end,
    context = function()
      local rows = {}
      for _, ref in ipairs(llmfe.context()) do
        rows[#rows + 1] = ('%s  %d–%d  %s'):format(ref.path, ref.line, ref.last, ref.relation or '')
      end
      api.nvim_echo({ { #rows > 0 and table.concat(rows, '\n') or '∅' } }, false, {})
    end,
    report = function()
      local rows = require('llmfe.report').lines(llmfe.report())
      api.nvim_echo({ { table.concat(rows, '\n') } }, false, {})
    end,
    rollback = function()
      local ok, reason = llmfe.rollback()
      api.nvim_echo({ { ok and '↶ ✓' or '! ' .. reason, ok and 'DiagnosticOk' or 'DiagnosticWarn' } }, false, {})
    end,
  }

  local names = vim.tbl_keys(actions)
  table.sort(names)
  local function complete(lead, line, pos)
    local ok, parsed = pcall(api.nvim_parse_cmd, line:sub(1, pos), {})
    if not ok or parsed.range or #parsed.args > 1 or (parsed.args[1] or '') ~= lead then return {} end
    return vim.tbl_filter(function(name) return vim.startswith(name, lead) end, parsed.bang and { 'all' } or names)
  end

  local visual
  api.nvim_create_autocmd({ 'CmdlineChanged', 'CmdlineLeave' }, {
    group = 'Llmfe',
    pattern = ':',
    callback = function(event)
      local leaving = event.event == 'CmdlineLeave'
      if leaving then visual = nil end
      if leaving and vim.v.event.abort then return end
      local line = command_line(leaving)
      if not leaving then return end
      local _, last = line:find("'<%s*,%s*'>%s*Llmfe%f[%A]")
      if last and is_command(line:sub(1, last)) then visual = fn.visualmode() end
    end,
  })

  api.nvim_create_user_command('Llmfe', function(cmd)
    local span = cmd.range > 0 and { cmd.line1, cmd.line2, visual = visual } or nil
    visual = nil
    local arg = vim.trim(cmd.args)
    if span and (cmd.bang or actions[arg]) then error('llmfe: ranges apply only to edits', 0) end
    if cmd.bang then
      if arg ~= '' and arg ~= 'all' then error('usage: :llmfe! [all]', 0) end
      return editor:reset(arg == 'all')
    end
    if actions[arg] then return actions[arg]() end
    local prompt = cmd.args:gsub('^%-%-%s+', '')
    editor:invoke(prompt ~= '' and prompt or nil, span, 'command')
  end, { bang = true, range = true, nargs = '*', complete = complete, desc = 'Edit, review or configure LLMFE' })
end

return M
