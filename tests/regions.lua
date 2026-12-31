local api, ai = vim.api, require('ai_fe')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local replacement, sent
ai.setup({
  context_bytes = 0,
  root = root,
  memory = { persist = false },
  provider = {
    request = function(r, cb)
      local t = r.targets[1]
      sent = t.text
      cb(nil, { edits = { { target = t.id, before = t.text, after = replacement } } })
    end,
  },
})
local function wait()
  assert(vim.wait(500, function() return ai.status().phase ~= 'generating' end, 1))
  assert(ai.status().phase == 'review', vim.inspect(ai.status()))
end
local function feed(keys) api.nvim_feedkeys(vim.keycode(keys), 'mx', false) end
local function put(text)
  local lines = vim.split(text, '\n', { plain = true })
  api.nvim_buf_set_lines(0, 0, -1, true, lines)
  return lines
end
local function read() return table.concat(api.nvim_buf_get_lines(0, 0, -1, true), '\n') end
local function change(before, after, keys, expected)
  local ending = ' suffix'
  local original = 'prefix ' .. before .. ending
  local lines = put(original)
  replacement = after
  vim.o.selection = 'exclusive'
  vim.o.virtualedit = 'onemore'
  api.nvim_win_set_cursor(0, { 1, 7 })
  vim.cmd('normal! v')
  api.nvim_win_set_cursor(0, { #lines, #lines[#lines] - #ending })
  ai.edit('replace')
  wait()
  assert(sent == before, vim.inspect({ sent, before }))
  if keys then
    assert(#keys == ai.status().total, vim.inspect(ai.status()))
    feed(table.concat(keys))
  else
    feed(('<CR>'):rep(ai.status().total))
  end
  assert(ai.status().phase == 'idle', vim.inspect({ ai.status(), before, after, read() }))
  assert(read() == 'prefix ' .. (expected or after) .. ending, vim.inspect({ before, after, read() }))
end
change('abc\nkeep\ndef', 'ABC\nkeep\nDEF', { '<CR>', '<BS>' }, 'ABC\nkeep\ndef')
change('abc\nkeep\ndef', 'first\nabc\nkeep\ndef\nlast')
change('abc\nkeep\ndef', 'keep')
change('abc\nkeep\ndef', '')
change('abc\n', 'abc')
change('abc', 'abc\n')
change('abc', '\nabc')
change('abc\nx\ny\nz', 'ab\nq\nr\nx\nz')
change('αβ\n東\n漢', 'γδ\n東\n字')
change('a\nb', 'A\nb\nc')
change('a', 'b\na\nc')
change('a\n\nb', '\na\n\nb\n')
math.randomseed(23)
local function sample()
  local list = {}
  local words = { 'a', 'b', 'c', '', 'δ', '東' }
  for _ = 1, math.random(1, 8) do
    list[#list + 1] = words[math.random(#words)]
  end
  return table.concat(list, '\n')
end
for _ = 1, tonumber(vim.env.AI_FE_CASES or '100') do
  local a, b = sample(), sample()
  if a ~= '' and a ~= b then change(a, b) end
end
print('ok - partial multiline regions and independent choices')
vim.o.selection = 'inclusive'
put('XX foo YY')
api.nvim_win_set_cursor(0, { 1, 0 })
replacement = 'bar'
feed('3lvll:AI rename<CR>')
wait()
assert(sent == 'foo', vim.inspect(sent))
feed('<CR>')
assert(read() == 'XX bar YY')
vim.fn.delete(root, 'rf')
print('ok - exact visual Ex range')
