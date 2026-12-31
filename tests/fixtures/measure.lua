-- A constant, offline workload. Change only the runtimepath between measurements.
local root, llmfe = vim.fn.tempname(), require('llmfe')
local function token(i) return 's' .. vim.fn.sha256(tostring(i)):sub(1, 14) end
local function write(path, text)
  vim.fn.mkdir(vim.fs.dirname(root .. '/' .. path), 'p')
  assert(vim.fn.writefile({ text }, root .. '/' .. path) == 0)
end
local source, link, contract, result = token(0), token(1), token(2), token(3)
write('source', source)
write('a/' .. token(9), source .. ' ' .. link)
write('b/' .. token(8), link .. ' ' .. contract)
write('c/' .. token(7), contract .. ' ' .. result)
for i = 1, 128 do write('d' .. i % 8 .. '/' .. token(i), token(i + 100) .. ' ' .. token(i + 500)) end
vim.cmd.edit(root .. '/source')
local hit, count, size, start, measured = 0, 0, 0, 0, false
local times, retrieval, heap = {}, {}, {}
local function now() return vim.uv.hrtime() / 1e6 end
llmfe.setup({
  root = root,
  memory = { persist = false },
  provider = {
    request = function(req, done)
      local text = vim.json.encode(vim.json.decode(req.prompt).context)
      if measured then
        count = count + 1
        if text:find(result, 1, true) then hit = hit + 1 end
        size = size + #req.prompt + #req.system + #vim.json.encode(req.schema)
        retrieval[#retrieval + 1] = now() - start
      end
      done(nil, { edits = { { target = 'file_1', before = source, after = result } } })
    end,
  },
})
for i = 1, 15 do
  measured = i > 3
  collectgarbage('collect')
  local kb = collectgarbage('count')
  start = now()
  llmfe.edit('Follow the linked identifiers')
  assert(vim.wait(5000, function() return llmfe.status().phase == 'review' end, 1), vim.inspect(llmfe.status()))
  if measured then
    times[#times + 1] = now() - start
    heap[#heap + 1] = collectgarbage('count') - kb
  end
  vim.cmd('LLMFE!')
end
local function med(values)
  table.sort(values)
  return values[math.ceil(#values / 2)]
end
print(('offline · hop3 %d/%d · mean prompt+schema %d B · p50 retrieval %.2f ms · p50 preview %.2f ms · heap delta %.0f KiB'):format(
  hit, count, size / count, med(retrieval), med(times), med(heap)))
vim.fn.delete(root, 'rf')
