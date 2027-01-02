local project = require('llmfe.project')
local function scan(text, size)
  local scanner = project.sensitive_asset_scanner()
  for offset = 1, #text, size do
    if scanner:update(text:sub(offset, offset + size - 1)) then return true end
  end
  return scanner:finish()
end
local secret = ('z'):rep(16)
local cases = {
  '',
  'plain text\n',
  'api_key = "' .. vim.fn.sha256('dummy') .. '"',
  'service-PaSs_WoRd"\0=\127"abcdefgh1234',
  "access_token:\1'secret+_./=-'",
  'data\0BEGIN\0RSA PRIVATE KEY\0more',
  'data\0https://user:pass@example.org\0',
  'data\0ghp_' .. secret,
  'data\0github_pat_' .. secret,
  'data\0sk-' .. secret,
  'data\0xoxb-' .. secret,
  'data\0AKIA' .. secret,
  'api_key = short',
  'password: abcdefghijkl',
  'password: abcdefghijk!',
  'password\n=\nabcdefghijkl',
  'password \0 = "abcdefghijkl"',
  'password  " = abcdefghijkl',
  'sk-aaaaaaaaaaaaaaaa',
  '_sk-aaaaaaaaaaaaaaaa',
  'xsk-aaaaaaaaaaaaaaaa',
  'github_pat_aaaaaaaaaaaaaaaa',
  'https://user:@example.org',
  'https://u:p@h',
  'BEGIN \0PRIVATE KEY',
  'BEGIN\nPRIVATE KEY',
  'privatekey = "aaaaaaaaaaaa"',
  'foo=abcdefghijkl;password=zzzzzzzzzzzz',
  'x=abcdefghijkl#',
  'x=abcdefghijkl',
  'AKIAAKIA' .. ('A'):rep(20),
  ('\0'):rep(4096),
  ('a'):rep(4096),
  (' '):rep(4096),
}
for _, text in ipairs(cases) do
  local expected = project.sensitive_asset(text)
  for _, size in ipairs({ 1, 2, 3, 7, 64, 257, math.max(1, #text) }) do
    assert(scan(text, size) == expected, ('chunk size %d disagreed on %q'):format(size, text:sub(1, 80)))
  end
end
local split = 'prefix\0api_key = "abcdefghijkl"\0suffix'
for cut = 0, #split do
  local expected = project.sensitive_asset(split)
  assert(scan(split:sub(1, cut), 1) == project.sensitive_asset(split:sub(1, cut)))
  assert(scan(split:sub(1, cut) .. split, 1) == project.sensitive_asset(split:sub(1, cut) .. split))
  assert(project.sensitive_asset(split) == expected)
end
local fragments = {
  'BEGIN', 'BEGIN ', 'PRIVATE KEY', 'RSA ', '\0', ' ', '\n', '\1', '://', 'https', 'user', ':', 'pass', '@',
  'gh', 'ghp_', 'github_pat_', 'sk-', 'AKIA', 'xoxb-', 'a', 'Z', '_', '-', '=', '"', "'", ',', ';', '{', '}',
  'api_key', 'password', 'secret', 'access_token', 'abcdefghijkl', '123456789012', '+./', '\127', '\255',
}
math.randomseed(12345)
for i = 1, 500 do
  local parts = {}
  for j = 1, math.random(1, 12) do
    parts[j] = fragments[math.random(#fragments)]
  end
  local text = table.concat(parts)
  local expected = project.sensitive_asset(text)
  local size = math.random(1, math.max(1, #text))
  assert(scan(text, size) == expected, ('fuzz %d disagreed at %d on %q'):format(i, size, text))
end
print('ok - streaming sensitive asset detection matches full detection at every chunk boundary')
