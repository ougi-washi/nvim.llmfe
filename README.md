# nvim.ai-fe

```text
v / V  →  ,a  →  ❯ simplify  ↵  →  y / n  →  next
          ↑                         │
          └──────── refine ──────────┘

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
      1/3   y ✓   n ✗   ,a ↻   Esc ⏸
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
  "ougi-washi/nvim.ai-fe",
  main = "ai_fe",
  opts = {
    provider = "codex",
    model = "gpt-6.3-astra",  -- optional
    effort = "low",           -- optional
  },
}
```

## Keys

| Input | Action |
|---|---|
| `,a` | Current line → instruction |
| `v` / `V` → `,a` | Exact characters / lines → instruction |
| `Enter` | Submit · confirm inferred scope |
| `y` / `n` | Apply / reject → next change → next file in same window |
| `,a` during review | Refine current change |
| `Tab` | Cycle earlier proposals |
| `PgDn` / `PgUp` | Oversized diff · accept on final page |
| `Esc` / leave change / insert | Pause · restore keys |
| `,a` while paused | Resume |
| `! stale` → `,a` | Rebuild against live text |
| `🔒` | Read-only · existing checkout mapping unchanged |
| `u` / `:w` | Native undo / save |
| `:AI` / `:'<,'>AI simplify` | Command alternative · optional range and instruction |
| `:AI!` | Cancel · discard remaining proposals |
| `:AIForget` | Clear current project record · detach provider session |

```text
preview / reject    extmarks only
y                   buffer only · 1 undo step
:w                  disk
```

## Scope

```text
❯ remove allocations                                  selection / line
❯ remove allocations in this file                     whole buffer
❯ remove allocations in C files, skip tests           editable filter + count → ↵
❯ @src/**/*.{c,h} !src/vendor/** remove allocations    explicit globs → generate
❯ #src/types.h align signatures                        extra read-only context
❯ @"src/my file.c" simplify                            quoted path
❯ create src/cache.h for these declarations            + src/cache.h → ↵
❯ + src/cache.h declare get_user                       new buffer → y → :w
```

| Boundary | Rule |
|---|---|
| Root | `root` override → Git / Perforce → LSP → working directory / file directory |
| Paths | Root-relative · no symlinks · existing parent for new files |
| Discovery | `rg` or Git · ignored files skipped in glob search |
| Context | Live buffers · nearby code · LSP · Tree-sitter · ripgrep |
| `#path` | Read-only literal · counts toward context budget |
| `!glob` / `exclude` | Wins over editable targets and new context |
| Inferred scope | Recognized file-type suffixes · editable confirmation |
| Unsupported | Blockwise selection · file deletion / rename · auto-checkout · auto-save |

## Defaults

```lua
require("ai_fe").setup({
  key = "<leader>a", -- false → commands only
  provider = "codex",
  model = nil,       -- provider default
  effort = nil,      -- provider default
  root = nil,        -- path or function(bufnr) → path
  exclude = { "**/vendor/**", "**/generated/**", "**/.env*" },
  max_files = 50,
  max_bytes = 262144,
  context_bytes = 32768,
  timeout = 120000,  -- ms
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
| `local` | OpenAI-compatible HTTP · `url = "http://127.0.0.1:8012/v1"` | Server model ID | Local |

```text
CLI        native authentication · neutral working directory · tools disabled
ACP        Gemini only · deny-all policy required
HTTP       existing loopback server · /models + /chat/completions · JSON schema
effort     advertised model levels only
session    lazy start → reuse → VimLeave → stop → resume when available
projects   Codex / OpenCode / Pi / Gemini → one process · separate sessions
           Claude → process restart on project switch
memory     stdpath("state")/ai_fe/ · private project JSON · 32 recent decisions
           instructions + code excerpts + source fingerprints + session IDs
review     ≥1 acceptance → reconcile live edits → compact once
cache      stable prompt prefix · provider dependent
```

**Privacy**

- Selected targets and bounded context → configured provider.
- `memory.persist = false` → no plugin decision file.
- Provider-owned history → provider settings. Exclusions apply to new input.
- Native compaction may use additional model tokens.

## Custom Lua adapter

```lua
require("ai_fe").setup({
  provider = {
    start = function(config) end,
    capabilities = function()
      return { isolated = true, model = false, effort = false, compact = false }
    end,
    resume = function(session_id) end,
    request = function(req, done)
      -- req.id · req.system · req.schema · req.prompt · req.targets · req.instruction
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

## Verification

```sh
make test                                        # headless · Python 3 · Git · rg
make native ADAPTERS="codex opencode pi claude acp"  # installed CLIs · local synthetic APIs
AI_FE_NATIVE_DEFAULTS=1 make native ADAPTERS="codex opencode pi claude acp"
make live MODEL=/path/to/model.gguf              # local llama-server · CPU
make live MODEL=/path/to/model.gguf LIVE_PROVIDER=pi
```

```vim
:lua =require("ai_fe").status()
```
