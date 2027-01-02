# nvim.llmfe

Use Codex, OpenCode, Pi, Claude, Gemini or a local model in Neovim. Review changes without autosaving.

## Install

Requires Neovim 0.12+ and a [configured provider](doc/configuration.md). Native Codex and OpenCode 2.x need Linux user namespaces, `/usr/bin/bwrap`, `/usr/bin/nsenter`, FUSE 3 (`/dev/fuse`, `/usr/bin/fusermount3`) and a C compiler with libfuse3 headers to build the bundled helper on first use.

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

1. Run **`:llmfe model`**. Type to filter, then press Enter at each step. Try `open` → `go flash` or `api flash`. Use ↑ / ↓ to move and ← to go back.
2. Open a file or select code. Press **`<leader>a`**. Check the model above the prompt, type a request and press Enter.
3. Press **`<leader>a`** again for live progress or an error. In the diff, press **Enter** to keep or **Backspace** to undo.

**Review before `:w`.** Native edits appear immediately in a private copy-on-write workspace at the original project path. Your checkout stays untouched until you save or confirm a Disk operation, and `.git` stays private. Saving writes the whole buffer, including pending edits.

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

Type `:llmfe`, a space and Tab to see the subcommands. In Lua, use `vim.cmd('Llmfe model')`.

| Command | Action |
|---|---|
| `:llmfe model` | Choose a model for new requests. Your choice survives restarts. |
| `:llmfe simplify this function` | Send a request directly |
| `:llmfe` | Jump to the oldest waiting review or open the prompt |
| `:llmfe changes` | Revisit edits and reverse decisions |
| `:llmfe history` | Search project requests and replies |
| `:llmfe context` | Inspect referenced files and ranges |
| `:llmfe report` | Inspect checks, review findings and workspace metrics |
| `:llmfe!` / `:llmfe! all` | Cancel one request / all requests |
| `:llmfe rollback` | Undo the latest edit group across buffers |
| `:llmfe forget` | Stop this project's requests and clear its local history and rollback data |

To send a subcommand as the entire prompt, use `:llmfe -- model`.

Native agents can edit beyond the selection. Set `discovery = false` to restrict edits to approved ranges and disable agent tools.

[:help llmfe](doc/llmfe.txt) · [Configuration and providers](doc/configuration.md) · [Verification](doc/verification.md) · [Custom adapters](doc/adapters.md) · [Development](doc/development.md)
