local llmfe, api = require('llmfe'), vim.api
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function key() return 'x' .. vim.fn.sha256(tostring(math.random()) .. root):sub(1, 12) end
local source, term, marker, large, long, live, wrong = key(), key(), key(), key(), key(), key(), key()
local function file(path, lines) assert(vim.fn.writefile(lines, root .. '/' .. path) == 0) end
local lines = {}
for i = 1, 12600 do
  lines[i] = term .. ' ' .. i .. ' ' .. key()
end
lines[12599] = marker
file(large, lines)
file(long, { ('⚡'):rep(3000), 'ok' })
file(live, { 'stale ' .. term })
file(source, { source })
vim.cmd.edit(root .. '/' .. source)
local buf = vim.fn.bufadd(root .. '/' .. live)
vim.fn.bufload(buf)
api.nvim_buf_set_lines(buf, 0, -1, false, { wrong })
local responses, started = {}, 0
local provider = {
  start = function() started = started + 1 end,
  request = function(r, cb) responses[#responses + 1] = { vim.json.decode(r.prompt), cb } end,
}
local function turn(i)
  assert(vim.wait(10000, function() return #responses == i or llmfe.status().phase == 'error' end, 5))
  assert(responses[i], vim.inspect(llmfe.status()))
  local data = responses[i][1]
  local bytes = 0
  for _, part in ipairs(data.context) do
    bytes = bytes + #part.text
  end
  for _, query in ipairs(data.results or {}) do
    for _, part in ipairs(query.items) do
      bytes = bytes + #(part.text or part.path)
    end
  end
  assert(bytes <= 1024, 'over budget ' .. bytes)
  assert(not vim.json.encode(data):find('stale ' .. term, 1, true))
  return data
end
local function ask(query)
  local i = #responses
  responses[i][2](nil, { queries = { query }, edits = {} })
  return turn(i + 1).results[1]
end
llmfe.setup({ provider = provider, root = root, context_bytes = 1024, memory = { persist = false } })
llmfe.edit(key())
turn(1)
local found = ask({ op = 'references', query = term, count = 10, offset = 10000 })
assert(#found.items == 10 and found.items[1].line == 10001 and found.next_offset == 10010)
local tail = ask({ op = 'read', path = large, line = 12599 })
assert(tail.items[1].text == marker .. '\n' .. lines[12600])
local part = ask({ op = 'read', path = large, line = 7890 }).items[1]
assert(#part.text <= 1024 and part.next_line > 7890)
assert(
  ask({ op = 'read', path = large, line = part.next_line, count = 1 }).items[1].text == lines[part.next_line]
)
local first = ask({ op = 'read', path = long }).items[1]
local nextpage =
  ask({ op = 'read', path = long, line = first.next_line, offset = first.next_offset }).items[1]
assert(#first.text == 1023 and #nextpage.text == 1023 and nextpage.next_offset == 2046)
assert(first.text .. nextpage.text == ('⚡'):rep(682))
local unsaved = ask({ op = 'search', query = wrong }).items[1]
assert(unsaved.path == live and unsaved.text == wrong)
local newer = key()
api.nvim_buf_set_lines(buf, 0, -1, false, { newer })
local latest = ask({ op = 'read', path = live }).items[1]
assert(latest.text == newer)
assert(
  not vim.json.encode(responses[#responses][1].context):find(wrong, 1, true),
  'old unsaved content replayed'
)
local newpath = key()
file(newpath, { marker })
assert(ask({ op = 'read', path = newpath }).items[1].text == marker)
assert(started == 1)
vim.cmd('LLMFE!')
print('ok - generated large file · search page >10k · UTF-8 range pages · new files · live buffers')

local nextid = #responses + 1
llmfe.edit(key())
turn(nextid)
local answer = responses[nextid][2]
local original = vim.uv.fs_read
local pending = {}
vim.uv.fs_read = function(fd, size, offset, cb)
  if not cb then return original(fd, size, offset) end
  return original(fd, size, offset, function(err, data)
    pending[#pending + 1] = function() cb(err, data) end
  end)
end
answer(nil, { edits = {}, queries = { { op = 'read', path = large }, { op = 'search', query = term } } })
local concurrent = vim.wait(3000, function() return #pending >= 2 end, 5)
vim.uv.fs_read = original
assert(concurrent, 'independent queries must overlap')
vim.cmd('LLMFE!')
for _, finish in ipairs(pending) do
  finish()
end
vim.wait(30)
assert(llmfe.status().phase == 'idle' and #responses == nextid)
assert(vim.fn.getline(1) == source and not vim.bo.modified)
print('ok - cancel concurrent reads and ignore late responses')
vim.fn.delete(root, 'rf')
