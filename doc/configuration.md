# Configuration

Pass overrides to `setup` or lazy.nvim's `opts`. Unknown keys raise an error.

```lua
require("llmfe").setup({
  key = "<leader>e",
  memory = {
    instructions = {
      "Only add comments when asked.",
      "Run tests only in /tmp/.",
      "Check runtime and memory costs.",
    },
  },
})
```

Put standing rules in `opts.memory.instructions` in your Lazy config.
Plain text works. LLMFE sends it on every edit, refinement, correction and
review. Prompt history stores what you typed. Provider permissions and
sandbox settings control which commands can actually run.

## Choose a model

Open **`:llmfe model`** or press **Tab** in a new prompt. First use opens the picker automatically. Nothing is selected until you confirm.

- Type to filter each list. Press Enter to choose a provider, then search models by name, ID or route. You can type while the list loads.
- Try `open` → Enter → `go flash` or `api flash`. **OpenCode Go** and **OpenCode API** can offer the same model. Check the highlighted row and its ID.
- Move with ↑ / ↓. Ctrl-U clears the search. ← restores the previous list and its search. Esc cancels.
- Choose Fast or Standard for supported Codex models, then a reasoning level if offered.
- The prompt shows the selection. A switch applies to drafts, retries and new tasks. Running requests, reviews and refinements keep their original model.

LLMFE saves one choice across projects in `stdpath("state")/llmfe/model.json`, separately from project history. Configure accounts in the provider CLI. Model settings live in the picker. Remove `provider`, `model`, `effort`, `fast`, `command`, `url` and `providers` from `setup()` and Lazy `opts`.

| Provider | Requirements | Mode |
|---|---|---|
| Codex | Configured `codex app-server` | Native |
| OpenCode | OpenCode 2.x with `opencode serve` | Native |
| Pi | Pi CLI with RPC | Isolated |
| Claude | Claude Code CLI | Isolated |
| Gemini | Gemini CLI with `gemini --acp` and deny-all policy | Isolated |
| Local | Loopback server with `/models`, `/chat/completions` and JSON schema support | Isolated |

For **Local**, press Ctrl-L to change the server URL. The default is `http://127.0.0.1:8012/v1`. For a [Lua adapter](adapters.md), register it before setup.

Set `key` to change the shortcut (default `"<leader>a"`) or `false` for commands only. Existing mappings take priority.

## Choose the edit scope

| | Native | Isolated |
|---|---|---|
| Select | Codex or OpenCode with `discovery = true` (default) | Other providers or `discovery = false` |
| Files | Agent can edit across the project. `+` marks extra changes. | Extra ranges need approval. Enter at `? scope` allows one range. |
| Tools | Provider permissions, questions, skills, MCP and subagents | Provider tools disabled. LLMFE handles lookups when discovery is on. |
| Text | Appears in unsaved buffers as files change | Preview first. Enter applies the change. |
| Cancel | Keeps visible edits for review | Drops undecided proposals |

Set `discovery = false` to disable automatic lookups and `#path` references.
Use `@path` to specify targets or `+ path` for a new file. See `:help llmfe-scope`.

### Project files

- `root` accepts a directory or `function(bufnr)` returning one. Automatic order is nearest `.git` or `.p4config`, attached LSP workspace, containing working directory, then file directory.
- `exclude` replaces `{ "**/vendor/**", "**/generated/**", "**/.env*" }`. Add `!pattern` in a prompt for one request.
- Explicit paths can include ignored files. Exclusions, symlinks and credential checks still apply. Add sensitive paths to `exclude`. Embedded secret detection is best effort.

Native mode needs Linux user namespaces, `/usr/bin/bwrap`, util-linux
`/usr/bin/nsenter` and FUSE 3 (`/dev/fuse`, `/usr/bin/fusermount3`). The first
request compiles the bundled helper with `/usr/bin/cc` and caches it under
`stdpath("cache")/llmfe`; a C compiler and libfuse3 headers are needed whenever
the helper must be built. Each request gets an independent copy-on-write
workspace at the original project path, including uncommitted files and
unsaved buffers. The filtered read-only FUSE view serves untouched files on
demand and overlays unsaved buffers, while agent edits live in private
OverlayFS storage. The real `.git` directory, index, history, hooks and remotes
stay outside the workspace, and no Git repository or commits are created.

**Check permissions before approving tools.** Network and MCP actions can
affect external systems. Rollback restores buffer text only. Review renames,
deletions, permission changes and binaries separately under **Disk**.

## Review and checks

Native tasks get a fresh read-only reviewer alongside local checks. The
reviewer reads a read-only mount of the shared workspace and its live
Git-format diff. Confirmed defects go back to the agent. A failed request with
no edits skips review. Use `:llmfe report` for findings and gaps. Press → in
the diff for evidence.

| Option | Usage |
|---|---|
| `review.independent` | Isolated only. `"auto"` adds independent review for higher risk. `"always"` requests it when available. `"required"` blocks preview if unavailable. `false` skips it. Pi and Claude lack a fresh reviewer. |
| `semantic` | Trusted `function(files, phase, evidence)` returning diagnostics with `path`, `line` and `message`. Phases are `baseline`, `proposal` and `final`. |
| `verification` | Default `false`. Configure [sandboxed checks](verification.md) to run trusted commands and map results to edits. |

## History and privacy

| Option | Default | Usage |
|---|---|---|
| `memory.persist` | `true` | Save project prompts, drafts, output, decisions and session IDs under `stdpath("state")/llmfe/`. Set `false` for memory only. |
| `memory.compact` | `"after_review"` | Compact supported isolated sessions after acceptance. Set `false` to skip. Native providers manage their own context. |
| `memory.instructions` | `{}` | Rules for every LLMFE turn, as a multiline string or list of strings |
| `memory.conventions` | `{}` | Project conventions as a string or list of strings |

History can contain source code. `:llmfe forget` clears local project records
and detaches the session. Provider retention settings apply separately.

## Troubleshooting

Use `<leader>a` during a request to see the current step, elapsed time and activity. Use `:llmfe report` for the exact route, timings, workspace preparation, bytes read, privately copied bytes, changed files and checks.

The picker reads model metadata without sending your prompt. Access, quota or connection errors can still arise when you submit a task. Claude Code may run its own one-token availability check for custom models at submission.

| Symptom | Action |
|---|---|
| No shortcut | Check `:verbose nmap <leader>a` and `:verbose xmap <leader>a`. Use `:llmfe` or set a different `key`. |
| Codex warns about `multi_agent` | Remove `multi_agent` from `[features]` in `~/.codex/config.toml`. Use `enabled = true` under `[agents]` to keep subagents enabled. |
| Codex execution host or server unavailable | Check `:echo exepath('codex')`. Standalone installs need matching `codex-code-mode-host` and `codex-exec-server` next to the resolved executable. |
| Bubblewrap, FUSE or workspace error | Check Linux user namespaces, `/usr/bin/bwrap`, `/usr/bin/nsenter`, FUSE 3 access to `/dev/fuse`, `/usr/bin/fusermount3`, and a C compiler with libfuse3 headers. Choose a project directory below home or in a separate workspace. Avoid system paths, home itself and `/tmp` itself. |
| Sign-in, account change or unavailable model | Check the provider CLI, reopen `:llmfe model` and confirm the route. |
| Connection failed or interrupted | Check the provider service or local URL. Enter retries a failed lookup. Esc cancels it. |
| Failed request, stale text or conflict | See `:help llmfe-retry` for recovery and rollback. |

[Quick start](../README.md) · [Neovim help](llmfe.txt) · [Development](development.md)
