local patch = require('ai_fe.patch')
local target = { id = 'file_1', text = 'a\nb\nc\nd\ne', linewise = true }
local hunks = assert(patch.build({ target }, {
  edits = {
    { target = 'file_1', before = 'a', after = 'one' },
    { target = 'file_1', before = 'c', after = 'three' },
    { target = 'file_1', before = 'e', after = 'five' },
  },
}, 4096))
assert(#hunks == 3)
assert(hunks[1].offset == 0 and hunks[2].offset == 2 and hunks[3].offset == 4)
assert(hunks[1].old[1] == 'a' and hunks[3].variants[1][1] == 'five')
print('ok - edits to independent hunks')
local function invalid(proposal, reason)
  local result, err = patch.build({ target }, proposal, 4096)
  assert(not result and err == reason, vim.inspect({ result, err, reason }))
end
invalid('text', 'json')
invalid('{"edits":{} }', 'schema')
invalid({ edits = { { target = 'file_1', before = 'a', after = false } } }, 'schema')
invalid({
  edits = {
    { target = 'file_1', before = 'a', after = 'OK' },
    { target = '../other', before = 'c', after = 'bad' },
  },
}, 'scope')
invalid({
  edits = {
    { target = 'file_1', before = 'a', after = 'first' },
    { target = 'file_1', before = 'a\nb', after = 'second' },
  },
}, 'overlap')
invalid({ edits = { { target = 'file_1', before = 'a', after = 'bad\000data' } } }, 'schema')
target.text = 'aaa'
invalid({ edits = { { target = 'file_1', before = 'aa', after = 'b' } } }, 'ambiguous')
target.text = ''
invalid({
  edits = {
    { target = 'file_1', before = '', after = 'a' },
    { target = 'file_1', before = '', after = 'b' },
  },
}, 'overlap')
assert(#assert(patch.build({ target }, '{"edits":[]}', 4096)) == 0)
print('ok - strict all-or-nothing validation')
