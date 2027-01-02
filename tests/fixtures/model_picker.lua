local api = vim.api
local ns = api.nvim_create_namespace('llmfe.models')
local M = {}

function M.contents()
  local rows = {}
  for _, mark in ipairs(api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
    for _, line in ipairs(mark[4].virt_lines or {}) do
      local chunks = {}
      for i, chunk in ipairs(line) do chunks[i] = chunk[1] end
      rows[#rows + 1] = table.concat(chunks)
    end
  end
  if #rows == 0 then rows = api.nvim_buf_get_lines(0, 0, -1, false) end
  return table.concat(rows, '\n')
end

function M.pick(query)
  assert(vim.wait(2000, function() return M.contents():find(' › ', 1, true) end, 3), M.contents())
  api.nvim_buf_set_lines(0, 0, -1, false, { query })
  api.nvim_feedkeys(vim.keycode('<CR>'), 'mx', false)
end

return M
