# nvim.llmfe

Run Codex or OpenCode in Neovim. Review changes across files without autosaving.

## Install

Native mode requires Neovim 0.12+, Linux user namespaces, `/usr/bin/bwrap` and a configured Codex or OpenCode 2.x CLI.

```lua
-- lazy.nvim
{
  "ougi-washi/nvim.llmfe",
  main = "llmfe",
  opts = {
    provider = "codex", -- or "opencode"
    memory = { instructions = { "Only add comments when asked." } },
  },
}
```

## Make an edit

1. Open a file or select code with `v` / `V`.
2. Press `<leader>a`, type a request and press Enter.
3. In the diff, press **Enter** to keep or **Backspace** to undo.

**Review before `:w`.** Native edits appear immediately. Saving writes the whole buffer, including pending edits.

## Controls

`<leader>a` is `\a` by default. Examples use `,a` for a comma leader.
Press `,a` anywhere in the project to resume a request. A selection always starts a new one.

| Where | Key | Action |
|---|---|---|
| Empty prompt | ↑ | Recall a prompt or draft, then browse with ↑ / ↓ |
| Prompt | Ctrl-J | Insert a newline |
| Several requests | `,a` | Pick one, or use a marked line to go straight to it |
| Requests | ↑ / ↓ · Enter | Choose a request or **+ New prompt** |
| Requests or Output | `i` | New prompt at your original cursor |
| Live Output | Enter | Jump to the next pending edit in this request. Stay in Output if none are pending. |
| Output showing `↵ retry` | Enter | Restore the prompt without sending |
| Waiting change ◆ | `,a` | Jump to the diff |
| Focused diff | ↑ / ↓ | Previous / next edit across files |
| Diff, Changes or Output | ← / → | Changes / Output and evidence |
| Changes or Output | ↑ / ↓ · Tab | Move through rows · switch panels |
| Changes | Enter | Jump to the selected edit |
| Focused edit after completion | `,a` / Tab | Refine / compare versions |
| Prompt or panel | Esc | Close and return to the source or diff |
| Focused diff | Esc | Pause review and restore normal arrows |

`●` pending · `✓` kept · `✗` declined · `+` outside the original focus · `!` conflict or error

## Commands

| Command | Action |
|---|---|
| `:LLMFE simplify this function` | Send a request directly |
| `:LLMFE` | Jump to the oldest waiting review |
| `:LLMFEChanges` | Revisit edits and reverse decisions |
| `:LLMFEHistory` | Search project requests and replies |
| `:LLMFEReport` | Inspect checks and review findings |
| `:LLMFE!` / `:LLMFE! all` | Cancel one request / all requests |
| `:LLMFERollback` | Undo the latest edit group across buffers |

Native agents can edit beyond the selection. Set `discovery = false` to restrict edits to approved ranges and disable agent tools.

[:help llmfe](doc/llmfe.txt) · [Configuration and providers](doc/configuration.md) · [Verification](doc/verification.md) · [Custom adapters](doc/adapters.md) · [Development](doc/development.md)
