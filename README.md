# nvim.llmfe

Use Codex, OpenCode, Pi, Claude, Gemini or a local model in Neovim. Review changes without autosaving.

## Install

Requires Neovim 0.12+ and a [configured provider](doc/configuration.md). Native Codex and OpenCode 2.x need Linux user namespaces and `/usr/bin/bwrap`.

```lua
-- lazy.nvim
{
  "ougi-washi/nvim.llmfe",
  main = "llmfe",
  opts = {
    memory = { instructions = { "Only add comments when asked." } },
  },
}
```

## Make an edit

1. Run **`:llfme model`**. Type to filter, then press Enter at each step. Try `open` → `go flash` or `api flash`. Use ↑ / ↓ to move and ← to go back.
2. Open a file or select code. Press **`<leader>a`**. Check the model above the prompt, type a request and press Enter.
3. Press **`<leader>a`** again for live progress or an error. In the diff, press **Enter** to keep or **Backspace** to undo.

**Review before `:w`.** Native edits appear immediately. Saving writes the whole buffer, including pending edits.

## Controls

`<leader>a` is `\a` by default. Examples use `,a` for a comma leader.
Press `,a` anywhere in the project to resume a request. A selection always starts a new one.

| Where | Key | Action |
|---|---|---|
| New prompt | Tab | Change model without losing your draft |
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

Type `:llfme`, a space and Tab to see the subcommands. In Lua, use `vim.cmd('Llfme model')`.

| Command | Action |
|---|---|
| `:llfme model` | Choose a model for new requests. Your choice survives restarts. |
| `:llfme simplify this function` | Send a request directly |
| `:llfme` | Jump to the oldest waiting review or open the prompt |
| `:llfme changes` | Revisit edits and reverse decisions |
| `:llfme history` | Search project requests and replies |
| `:llfme context` | Inspect referenced files and ranges |
| `:llfme report` | Inspect checks and review findings |
| `:llfme!` / `:llfme! all` | Cancel one request / all requests |
| `:llfme rollback` | Undo the latest edit group across buffers |
| `:llfme forget` | Stop this project's requests and clear its local history and rollback data |

To send a subcommand as the entire prompt, use `:llfme -- model`.

Native agents can edit beyond the selection. Set `discovery = false` to restrict edits to approved ranges and disable agent tools.

[:help llmfe](doc/llmfe.txt) · [Configuration and providers](doc/configuration.md) · [Verification](doc/verification.md) · [Custom adapters](doc/adapters.md) · [Development](doc/development.md)
