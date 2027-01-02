local commands = {
  codex = { 'codex', 'app-server' },
  opencode = { 'opencode', 'serve' },
  pi = { 'pi' },
  claude = { 'claude' },
  acp = { 'gemini', '--acp' },
}

return function(name) return { unpack(commands[name]) } end
