local parse = require('llmfe.scope_parse')
local function plain(text)
  local spec = assert(parse(text))
  assert(spec.kind == 'selection' and not spec.confirm, vim.inspect(spec))
  assert(#spec.include == 0 and #spec.exclude == 0 and #spec.references == 0)
  assert(spec.instruction == text, vim.inspect(spec.instruction))
end

-- Only the first line can request more files. Everything below it is data.
plain('keep these words\n@src/** #ref !tests/**\nchange in this file')
plain('preserve\n\n\t"αβ"  \n+ new.txt\nskip generated and tests')
plain('  leading spaces\n\nlast line\t\n')
plain('\n@src/**\nchange')
plain('# Heading\n\n#ref\nbody')
plain('#include <header>\n\tvalue')
plain('#!/usr/bin/example\nbody')
plain('@decorator\nbody')
plain('+ inserted\n- removed')
plain('+ inserted code\n- removed code')
local body = '# Header\n\n\t"quoted"  \n@literal\nignore foo'
assert(parse('!generated\n' .. body).exclude[1] == 'generated')
assert(parse('@"file"\n' .. body).include[1] == 'file')
assert(parse('@file --\n' .. body).instruction == body)
local spec = assert(parse('@"src/my path" !tests/** #src/ref\n' .. body))
assert(spec.include[1] == 'src/my path' and spec.exclude[1] == 'tests/**')
assert(spec.references[1] == 'src/ref' and spec.instruction == body)
spec = assert(parse('simplify in this file\n' .. body))
assert(spec.kind == 'file' and spec.instruction == 'simplify\n' .. body)
spec = assert(parse('simplify in *.abc, skip tests\n' .. body))
assert(spec.confirm == '@**/*.abc !**/tests/**' and spec.instruction == 'simplify\n' .. body)
spec = assert(parse('#src/ref refine\n' .. body, true))
assert(spec.references[1] == 'src/ref' and spec.instruction == 'refine\n' .. body)
print('ok - multiline scope header · literal pasted body · explicit exclusions and references')

local llmfe, api, calls = require('llmfe'), vim.api, {}
api.nvim_buf_set_lines(0, 0, -1, true, { 'source', 'untouched' })
dofile('tests/fixtures/adapter.lua')({
  request = function(req, cb)
    calls[#calls + 1] = vim.json.decode(req.prompt)
    cb(nil, { edits = { { target = 'file_1', before = 'source', after = 'proposal' } } })
  end,
})
llmfe.setup({
  discovery = false,
  memory = { persist = false },
})
for i = 1, 2 do
  if i == 1 then vim.cmd('normal! ggV') end
  llmfe.edit(body)
  assert(vim.wait(1000, function() return llmfe.status().phase ~= 'generating' end, 5))
  assert(llmfe.status().phase == 'review', vim.inspect(llmfe.status()))
  assert(calls[i].instruction == body and calls[i].targets[1].text == 'source')
end
print('ok - multiline JSON instruction · visual selection · refinement')
