# nvim.llmfe

```text
v / V  →  ,a  →  ❯ simplify  ↵  →  ↵ ✓ / ⌫ ✗  →  next
          ↑                        │
          └──────── refine ────────┘

1 shortcut     1 prompt     0 panels     0 chat
```

```diff
    1 local function get_user(id)
    2     local user = db.find(id)
-   3     if user ~= nil then
-   4         return user.name
-   5     else
-   6         return "Guest"
-   7     end
+         if not user then return "Guest" end
+         return user.name
      1/3   ↵ ✓   ⌫ ✗   ,a ↻   Esc ⏸
    8 end
    9
   10 local function save_user(user)
●  11     local saved = db.save(user)
   12     return saved
   13 end
```

```sh
make demo     # Neovim 0.12+ · offline · deterministic edits
```

## lazy.nvim

```lua
-- vim.g.mapleader = ","
{
  "ougi-washi/nvim.llmfe",
  main = "llmfe",
  opts = {
    provider = "codex",
    model = "gpt-6.3-astra",  -- optional
    effort = "low",           -- optional
    -- fast = true,           -- optional · Codex Fast
  },
}
```

| Codex speed | Behavior · independent of `effort` |
|---|---|
| Omit `fast` / `nil` | Inherit Codex settings |
| `fast = true` | [Fast](https://learn.chatgpt.com/docs/agent-configuration/speed) · higher usage · `! fast` if unavailable |
| `fast = false` | Request Standard for edit turns |

## Keys

```text
╭ ❯ ────────────────────────────────────────────────╮
│ Simplify the selected function                    │
│ Keep the public signature                         │
│ Use these examples …                              │
╰────────── ↵ send   ⇧↵ / ^J ↲   ^V paste   Esc × ─╯
```

3 rows → grow to 10 → scroll · paste keeps line breaks · Enter sends

| Input | Action |
|---|---|
| `,a` | Whole live file → instruction |
| `v` / `V` → `,a` | Exact characters / lines → instruction |
| `Shift-Enter` / `Ctrl-J` | New line · use `Ctrl-J` if your terminal sends Enter for both |
| `Ctrl-V` / terminal paste | System clipboard / terminal paste shortcut, usually `Ctrl-Shift-V` |
| `Ctrl-R` then register | Paste a Neovim register |
| `Esc` in prompt | Cancel draft · keep existing review |
| `Enter` in prompt | Submit · confirm inferred scope |
| `Enter` ↵ ✓ | Apply whole change → next |
| `Backspace` ⌫ ✗ | Reject whole change → next |
| `,a` during review | Refine current change |
| `Tab` | Cycle proposals and their context |
| `PgDn` / `PgUp` | Same change · accept or reject from any page |
| `Esc` / leave change / insert | Pause · restore keys |
| `,a` on `◆` | Jump from request line or resume at the proposed change |
| `,a` elsewhere | Start another request |
| Click `◆` in the statusline / `:LLMFE` | Open oldest waiting review in this window |
| `! stale` → `,a` | Rebuild against live text |
| `🔒` | Read-only · existing checkout mapping unchanged |
| `u` / `:w` | Native undo / save |
| `:LLMFE simplify` / `:'<,'>LLMFE simplify` | Instruction · optional range |
| `:LLMFEContext` | Inspect retrieved paths and line ranges |
| `:LLMFE!` | Cancel current request · discard its remaining proposals |
| `:LLMFE! all` | Cancel all requests · discard all remaining proposals |
| `:LLMFEForget` | Clear project record, retrieved ranges and cache · detach provider session |

```text
2/5   ↵ ✓   ⌫ ✗   ,a ↻   Pg↑↓ 1/4   Esc ⏸
 ↑                             ↑
 change                        page

preview / reject    extmarks only
↵                   buffer only · 1 undo step
:w                  disk
```

## Parallel edits

```text
⠹  12   …  generating
◆  36   …  → 80   ,a
   37   …  ▌
────────────────────────────────────────────────────
⠹ 1   ◆ 3  cache.lua:80 ↗    cache.lua          37,1
       └─ click / :LLMFE

◆  80   …  ◆ 3   ,a
```

| Indicator | Lifetime |
|---|---|
| `⠹ 1` · blue tint | Running requests · `LlmfeProgress` |
| `◆ 3` · green tint | Waiting changes · `LlmfeReady` · origin and destination |
| `●` | Later change in the expanded review |
| `∅ 0` | No changes · until next request |
| `! timeout` | Retry at the marked line with `,a` · dismiss with `:LLMFE!` |
| `✓ 3   ✗ 1` | Reviewed · 3 seconds |

```text
stay put    → open inline
move away   → keep cursor · highlight request and proposed change
Esc         → pause · restore both markers
```

| Provider | Overlapping requests |
|---|---|
| Codex · OpenCode · Gemini ACP | One process · independent threads or sessions |
| Local HTTP | Independent requests |
| Pi · Claude Code | Parallel discovery · queued turns on one stream |

```text
requests    no plugin cap · provider capacity and rate limits apply
review      one expanded change · background replies stay inline
memory      shared project decisions · primary session saved for restart
conflict    unrelated changes move anchors · overlapping edits rechecked
```

## Project context · on by default

```text
,a  →  ❯ instruction  ↵
          │
       ⠋ searching     selection + instruction + previous references
          │
       ⠙ generating ◄─────────────────────────┐
          │                                  │
          ├─ missing context → ⠹ reading ────┘
          │                    same session
          ▼
       inline diff  →  ↵ ✓ / ⌫ ✗
```

| Read | Edit |
|---|---|
| Permitted project text · any extension | Selection or whole current file |
| Unsaved buffers take precedence | Explicit files / confirmed scope |
| Ranked matches · multiple regions · dependencies | Named new file after confirmation |
| `rg` or Lua fallback · optional LSP / Tree-sitter | Lookups never expand edit scope |

```text
! context   unresolved lookup or changed permissions → ,a retry
! timeout   investigation deadline reached           → ,a retry
```

Model-selected follow-up reads · coverage varies · extra rounds cost time and tokens

## Scope

```text
❯ remove allocations                                  selection / whole file
❯ remove allocations in this file                     whole buffer
❯ remove allocations in C files, skip tests           editable filter + count → ↵
❯ @src/**/*.{c,h} !src/vendor/** remove allocations    explicit globs → generate
❯ #src/types.h align signatures                        extra read-only context
❯ @"src/my file.c" simplify                            quoted path
❯ create src/cache.h for these declarations            + src/cache.h → ↵
❯ + src/cache.h declare get_user                       new buffer → ↵ → :w
```

| Boundary | Rule |
|---|---|
| Root | `root` override → Git / Perforce → LSP → working directory / file directory |
| Paths | Root-relative · no symlinks · existing parent for new files |
| Editable globs | `rg` or Git · ignored files skipped |
| Multiline | Scope on line 1 · later lines stay literal · quote a standalone bare path, e.g. `@"Makefile"` |
| `#path` | Read-only literal · counts toward context budget |
| `!glob` / `exclude` | Wins over editable targets and new context |
| Inferred scope | Recognized file-type suffixes · editable confirmation |
| Unsupported | Blockwise selection · file deletion / rename · auto-checkout · auto-save |

## Defaults

```lua
require("llmfe").setup({
  key = "<leader>a", -- false → commands only
  provider = "codex",
  model = nil,       -- provider default
  effort = nil,      -- provider default
  fast = nil,        -- Codex · inherit speed
  root = nil,        -- path or function(bufnr) → path
  exclude = { "**/vendor/**", "**/generated/**", "**/.env*" },
  max_files = 50,
  max_bytes = 262144,
  context_bytes = 32768, -- retrieved text per round · 0 disables discovery and lookups
  timeout = 120000,      -- ms · one deadline across all investigation rounds
  memory = {
    persist = true,
    compact = "after_review", -- false → local record only
    instructions = {},        -- string or list
    conventions = {},         -- string or list
  },
})
```

## Providers

| `provider` | Transport | Model example | Compaction |
|---|---|---|---|
| `codex` | Codex app-server · stdio | `gpt-6.3-astra` | Native |
| `opencode` | OpenCode 2.x · authenticated loopback | `provider/model` | Native |
| `claude` | Claude Code · stream-json | `sonnet` | Native |
| `pi` | Pi · RPC | `provider/model` | Native · small sessions retained |
| `acp` | Gemini CLI · `command = { "gemini", "--acp" }` | `gemini-2.5-flash` | Local · effort unsupported |
| `local` | HTTP · `/v1/chat/completions` · `url = "http://127.0.0.1:8012/v1"` | Server model ID | Local |

```text
CLI        native authentication · neutral working directory · tools disabled
ACP        Gemini only · deny-all policy required
HTTP       existing loopback server · /models + /chat/completions · JSON schema
effort     advertised model levels only
session    lazy start → reuse → VimLeave → stop → resume when available
projects   Codex / OpenCode / Pi / Gemini → one process · separate sessions
           Claude → process restart on project switch
memory     stdpath("state")/llmfe/ · private project JSON · 32 recent decisions
           instructions + edit excerpts + file references + fingerprints + session IDs
review     ≥1 acceptance → reconcile live edits → compact once
cache      in-memory source cache · 8 MiB / 512 files · recheck before reuse
           stable prompt prefix · provider dependent
```

**Privacy**

| Boundary | Behavior |
|---|---|
| Configured provider | Instructions, targets, recent decisions, permitted paths and excerpts |
| Project reads | Skip ignored / excluded paths, symlinks, binary files and common credential files |
| Embedded secrets | Best-effort detection · add sensitive paths to `exclude` |
| Local records | `memory.persist = false` → no plugin decision file |
| Provider history | Provider retention settings apply · exclusions affect new input |
| Native compaction | May use additional model tokens |

## Custom Lua adapter

```lua
require("llmfe").setup({
  provider = {
    start = function(config) end,
    capabilities = function()
      return { isolated = true, model = false, effort = false, compact = false }
    end,
    resume = function(session_id) end,
    -- Optional fork() → independent adapter sharing this transport
    request = function(req, done)
      -- req.id · req.round · req.system · req.schema · req.prompt · req.targets · req.instruction
      local t = req.targets[1]
      done(nil, { edits = { { target = t.id, before = t.text, after = t.text:upper() } } })
      -- done(error_code, proposal_or_json, session_id)
    end,
    cancel = function(request_id) end,
    -- Optional native compaction
    -- compact = function(decisions_json, done) done(nil) end,
    stop = function() end,
  },
})
```

```text
Trusted Lua only · no file writes, shell or model tools
before    unique exact match · empty only for empty target
insert    include an unchanged anchor in before and after
response  all edits validated before preview · no overlapping matches
```

### Optional read-only queries

```json
{
  "queries": [
    {"op":"list","path":"","query":"","line":0,"count":0,"offset":0}
  ],
  "edits": []
}
```

| Operation | Input |
|---|---|
| `list` | Directory `path` · `""` for root |
| `find` | Filename fragment or glob in `query` |
| `search` | Literal text in `query` |
| `references` | Whole identifier in `query` |
| `read` | File `path` · one-based `line` · `count` lines, 0 to end |
| `expand` | File `path` · center `line` · `count` lines either side, default 50 |

```text
batch       ≤8 parallel queries · shared context_bytes · duplicates skipped
round       same req.id → next req.round → results in decoded req.prompt
paths       root-relative · optional subtree for find / search / references
pages       20 results by default · ≤64 per page → offset = next_offset
file pages  read from next_line · next_offset in bytes within that line
proposal    queries = [] · edits only · earlier edits-only adapters supported
```

## Verification

```sh
make test                                        # headless · Python 3 · Git · rg
make native ADAPTERS="codex opencode pi claude acp"  # installed CLIs · local synthetic APIs
LLMFE_NATIVE_DEFAULTS=1 make native ADAPTERS="codex opencode pi claude acp"
make live MODEL=/path/to/model.gguf              # local llama-server · CPU
make live MODEL=/path/to/model.gguf LIVE_PROVIDER=pi
```

```vim
:lua =require("llmfe").status()
:lua =require("llmfe").context()
```
