-- Interactive, deterministic, no provider process or project files.
local llmfe = require('llmfe')
local api = vim.api
vim.g.mapleader = ','
vim.cmd('set number signcolumn=yes nowrap laststatus=0 noshowmode noshowcmd noruler')
local source = [[local function get_user(id)
    local user = db.find(id)
    if user ~= nil then
        return user.name
    else
        return "Guest"
    end
end

local function save_user(user)
    local saved = db.save(user)
    return saved
end

local function has_user(id)
    return db.find(id) ~= nil and true or false
end]]
api.nvim_buf_set_lines(0, 0, -1, false, vim.split(source, '\n', { plain = true }))
vim.bo.filetype = 'lua'
vim.bo.modified = false
vim.cmd('syntax enable')

local edits = {
  {
    [[    if user ~= nil then
        return user.name
    else
        return "Guest"
    end]],
    [[    if not user then return "Guest" end
    return user.name]],
    [[    return user and user.name or "Guest"]],
  },
  {
    [[    local saved = db.save(user)
    return saved]],
    [[    return db.save(user)]],
    [[    return (db.save(user))]],
  },
  {
    [[    return db.find(id) ~= nil and true or false]],
    [[    return db.find(id) ~= nil]],
    [[    return nil ~= db.find(id)]],
  },
}
local function request(req, reply)
  local t = req.targets[1]
  local previous = vim.json.decode(req.prompt).previous
  local proposals = {}
  for _, options in ipairs(edits) do
    if t.text:find(options[1], 1, true) then
      local after = options[2] == previous and options[3] or options[2]
      proposals[#proposals + 1] = { target = t.id, before = options[1], after = after }
    end
  end
  reply(nil, { edits = proposals })
end

dofile('tests/fixtures/adapter.lua')({ request = request })
llmfe.setup({ discovery = false, memory = { persist = false } })
llmfe.edit('simplify in this file')
