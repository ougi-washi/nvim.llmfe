-- Generated graphs only. No syntax, parser, language or file layout assumptions.
local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
local function id() return 'x' .. vim.fn.sha256(tostring(math.random()) .. root):sub(1, 10) end
local function file(name, lines)
  vim.fn.mkdir(vim.fs.dirname(root .. '/' .. name), 'p')
  assert(vim.fn.writefile(lines, root .. '/' .. name) == 0)
end
local function capture(instruction)
  local payload
  llmfe.setup({
    root = root,
    memory = { persist = false },
    provider = {
      request = function(req, done)
        payload = vim.json.decode(req.prompt)
        done(nil, { edits = {} })
      end,
    },
  })
  llmfe.edit(instruction)
  assert(vim.wait(5000, function() return llmfe.status().phase ~= 'generating' end, 5))
  assert(payload, vim.inspect(llmfe.status()))
  return payload
end

local common, last, hint, hop, endpoint, repeated = id(), id(), id(), id(), id(), id()
local main, ref, final = id(), id() .. ' ' .. id() .. '/' .. id() .. '.' .. id(), id() .. '/' .. id()
local first, second, third = id(), id(), id()
local lines = {}
for i = 1, 6420 do
  lines[i] = common .. ' ' .. id()
end
lines[6140], lines[6375] = last .. ' ' .. first .. ' ' .. hop, hint .. ' ' .. second
file(ref, lines)
file(final, { hop .. ' ' .. endpoint .. ' ' .. third })
-- Multiple occurrences in one line must not drown out a separate rare match.
local fourth = id()
file(id(), { (repeated .. ' '):rep(5000) })
file(id(), { repeated .. ' ' .. fourth })
for i = 1, 150 do
  file(id() .. '/' .. id(), { common .. ' ' .. id() })
end
local long, linked = id():rep(12000), id()
file(id(), { long .. ' ' .. linked })
local selection = {}
for i = 1, 75 do
  selection[i] = common .. ' ' .. id()
end
selection[68], selection[69], selection[70] = last, repeated, long
file(main, selection)
vim.cmd.edit(root .. '/' .. main)
local function check()
  vim.cmd('normal! GVgg')
  local request = capture('resolve ' .. hint)
  local contents = vim.json.encode(request.context)
  assert(request.targets[1].text == table.concat(selection, '\n'))
  assert(#request.context > 150 and #request.project_paths > 150, 'lost matching files or catalog entries')
  assert(contents:find(lines[1], 1, true) and contents:find(lines[#lines], 1, true), 'clipped paragraph')
  assert(contents:find(linked, 1, true), 'missing long identifier')
  assert(contents:find(first, 1, true), 'rare dependency after popular hits')
  assert(contents:find(second, 1, true), 'instruction fragment in same file')
  assert(contents:find(third, 1, true), 'dependency two edges away')
  assert(contents:find(fourth, 1, true), 'duplicate tokens on one line should count once')
end
check()
local path = vim.env.PATH
vim.env.PATH = ''
assert(vim.fn.executable('rg') == 0 and vim.fn.executable('git') == 0)
local lsp = package.loaded['vim.lsp']
assert(vim.bo.filetype == '' and (not lsp or #lsp.get_clients({ bufnr = 0 }) == 0))
check()
vim.env.PATH = path
assert(vim.fn.readfile(root .. '/' .. main)[68] == last)
assert(not vim.bo.modified)
print('ok - whole selection and instruction → late regions → next dependency · native fallback')
vim.fn.delete(root, 'rf')
