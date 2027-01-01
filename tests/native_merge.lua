local plan = require('llmfe.native.merge').plan
local function check(base, ours, incoming, expected)
  local updates = plan(base, ours, incoming, {})
  local rows = vim.split(ours, '\n', { plain = true })
  for i = #updates, 1, -1 do
    local u = updates[i]
    assert(not u.conflict, vim.inspect(u))
    for _ = u.row + 1, u.stop do
      table.remove(rows, u.row + 1)
    end
    for j = #u.new, 1, -1 do
      table.insert(rows, u.row + 1, u.new[j])
    end
  end
  assert(table.concat(rows, '\n') == expected, vim.inspect({ updates, rows, expected }))
end
check('x\ny\nz', 'new\nx\ny\nz', 'x\nY\nz', 'new\nx\nY\nz')
check('x\ny\nz', 'x\nnew\ny\nz', 'x\nY\nz', 'x\nnew\nY\nz')
check('x\ny\nz', 'x\ny\nnew\nz', 'x\nY\nz', 'x\nY\nnew\nz')
check('x\ny\nz', 'y\nz', 'x\ny\nZ', 'y\nZ')
check('α = 1', 'β = 1', 'α = 42', 'β = 42')
check('x\ny', 'X\ny', 'x\ny\nz', 'X\ny\nz')
check('x\ny', 'X\ny', 'x', 'X')
check('x\ny', 'x\ny', '', '')
check('', '', 'first\nsecond', 'first\nsecond')
assert(plan('x', 'abc', 'def', {})[1].conflict)
assert(plan('x\ny', 'x\nx1\ny', 'x\nx2\ny', {})[1].conflict)
local a, b = { first = 0, last = 2 }, { first = 3, last = 4 }
local updates, kept = plan('1\n2\n3\n4', '1\n2\n3\n4', '1\nX\nY\n3\n4', { a, b })
assert(kept[1] == b and b.first == 4 and b.last == 5)
assert(#updates == 1 and updates[1].previous[1] == a and updates[1].first == 0 and updates[1].last == 3)
