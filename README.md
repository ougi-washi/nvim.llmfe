# nvim.llmfe

Run Codex or OpenCode from a Neovim buffer. Follow the agent's public
activity, see each completed edit immediately and keep or undo it in place.
**Text stays unsaved.** You control `:w`.

```text
v / V  →  ,a  →  ❯ simplify  ↵  →  ↵ ✓ / ⌫ ✗  →  next
          ↑                        │
          └──────── refine ────────┘

1 shortcut     inline review     Alt← changes     Alt→ output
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

## Native Codex and OpenCode

Requires Neovim 0.12+, Linux user namespaces, `/usr/bin/bwrap` and a configured
[Codex app-server](https://learn.chatgpt.com/docs/app-server) or
[OpenCode v2](https://opencode.ai/docs/build/api) CLI. Use a project directory
outside system paths and below your home directory or in another workspace.
LLMFE resolves launcher symlinks before starting either agent. Standalone
Codex needs `codex-code-mode-host` and `codex-exec-server` alongside its
installed executable. A missing helper or unavailable sandbox stops the request.

1. Press `<leader>a` (shown as `,a`) in a file or selection. Enter your request.
   LLMFE sends the task, focus, explicit targets, read-only references and
   configured conventions. The initial instruction has no source dump or JSON schema.
2. The agent uses its own tools, instructions, skills, MCP servers and subagents.
   Neovim overrides only settings you specify. Answer permission requests and
   questions in Neovim. The agent may work across files. A `+` marks extra scope.
3. Each request gets a fresh private project at the original path inside
   Bubblewrap. A background worker copies allowed files, cloning when possible,
   and overlays unsaved buffers. It watches completed writes, checks at tool
   boundaries and reconciles the whole tree before review.
4. Text appears in modified buffers with a blue ●. Use Enter to keep it or
   Backspace to undo it. Independent typing merges automatically. Overlap shows
   `!` and keeps your text visible. Enter asks before replacing it. Backspace
   keeps your version. A later scan cannot silently reapply a rejected change.
5. A fresh read-only reviewer inspects the task and actual diff while local
   checks run. Confirmed defects go back to the editing session. Changed revisions
   get a new review until completion, cancellation, failure or a repeated revision.
   Missing explanations leave the diff available. A failed turn with no changes
   skips review. If a tool already changed files, those edits stay reviewable
   and the original error stays in Output.

```text
⠹ codex     reading    src/cache.lua                   2s   ,a output
⠹ agent     searching  get_user
⠹ opencode  running    make test
⠹ reviewer  checking   src/cache.lua

╭─────────────────────────────────────────────╮
│ Cache key omits tenant → include tenant ID  │
│ ↳ cache_spec.lua:84              ✓ verified │
╰─────────────────────────────────────────────╯
- return cache[id]
+ return cache[tenant][id]
                       2/7   ↵ ✓   ⌫ ✗   ,a ↻
```

The hint belongs to the selected version. `?` signals missing evidence or
verification. A verified badge requires a mapped, passing local check for the
same revision and current evidence. An agent's test claim alone cannot earn it.
Use Alt-→ for the public transcript, focused diff and cited source line.
`:LLMFEReport` shows checks, findings and gaps.

### Files and side effects

- The working copy includes allowed dotfiles and uncommitted changes. Ignore
  rules, exclusions, symlink checks and credential screening apply. Explicit
  targets and `#path` can include ignored files. Exclusions still win.
  With Git installed, a Git project gets a clean private baseline of that copy.
  The real index, history, hooks and remotes stay outside the mount.
- The agent gets a private home and temporary directory with access to its own
  provider configuration, installation and persistent state. Provider network
  access remains available. Native permissions still govern external actions,
  including MCP calls. Text rollback cannot reverse external actions or
  writes you explicitly authorized.
- Save text yourself with `:w` (`:w ++p` for new directories). Use Alt-← for
  the separate **Disk** rows. Enter opens a confirmation for one rename,
  deletion, binary file or permission change. Backspace declines it. Dirty or
  changed sources block unsafe operations. Identical moves with unchanged modes
  can appear as renames. Moves with edits can appear as creation plus deletion.
  Save a new script or confirm its binary content before approving its mode.
- Cancellation keeps mirrored text and prior decisions. Open `:LLMFEChanges`
  to revisit them or `:LLMFERollback` to restore the latest matching group.
  Unconfirmed disk operations from the cancelled run are discarded.

## Keys

```text
╭ ❯ ────────────────────────────────────────────────────────────╮
│ Simplify the selected function                                │
│ Keep the public signature                                     │
│ Use these examples …                                          │
╰────────── ↵ send   ⇧↵ / ^J ↲   ↑↓ history   ^V paste   Esc × ─╯
```

3 rows → grow to 10 → scroll · paste keeps line breaks · Enter sends

| Input | Action |
|---|---|
| `,a` | Focus the current file → instruction |
| `v` / `V` → `,a` | Focus the selected characters / lines → instruction |
| `↑` / `↓` in prompt | Move through text, including wrapped rows · Up in an empty prompt recalls sent prompts and unsent drafts |
| Switch buffers | Keep a separate open draft per buffer · return to resume at the same cursor and selection |
| `Shift-Enter` / `Ctrl-J` | New line · use `Ctrl-J` if your terminal sends Enter for both |
| `Ctrl-V` / terminal paste | System clipboard / terminal paste shortcut, usually `Ctrl-Shift-V` |
| `Ctrl-R` then register | Paste a Neovim register |
| `Esc` in prompt | Close without sending · keep draft in history and preserve any review |
| `Enter` in prompt | Submit · confirm inferred scope for isolated providers |
| `,a` or `g` on the blue running line | Open live output for this request |
| `,a` on a native failure | Open this request, its public output and the failure |
| `Enter` in failed Output | Restore the original prompt and focus · edit it before sending |
| `g` or `G` in Output | Jump to the latest line and follow new output |
| `Enter` in focused Output | Jump to the waiting diff or scope request without approving it |
| `,a` / `Esc` in Output | Return to the source |
| `? scope` · highlighted source | Enter allows this range · Backspace stops · Esc pauses |
| `Alt-↑` / `Alt-↓` during review | Previous / next change in this request · wraps across files and includes decided changes |
| `Alt-←` / `Alt-→` during review | Changes including prior decisions / full output and evidence |
| `Enter` ↵ ✓ | Keep this version → next undecided |
| `Backspace` ⌫ ✗ | Reject this change or undo its acceptance → next undecided |
| `,a` during review | Refine the current change, including a previous ✓ or ✗ |
| `Tab` during review | Cycle versions before choosing |
| `PgDn` / `PgUp` | Same change · accept or reject from any page |
| `Esc` / leave change / insert | Pause · restore keys |
| `,a` on `◆` | Jump from request line or resume at the proposed change |
| `,a` elsewhere | Start another request |
| Click `◆` in the statusline / `:LLMFE` | Open oldest waiting review in this window |
| `! stale` | Changed source · refine an unapplied proposal against live text · a stale ✓ stays protected |
| `🔒` | Read-only · existing checkout mapping unchanged |
| `u` / `:w` | Native undo / save |
| `:LLMFE simplify` / `:'<,'>LLMFE simplify` | Instruction · optional range |
| `:LLMFEChanges` | Reopen any change from this project in this Neovim session |
| `:LLMFEHistory` | Search project requests and public model output, including live work |
| `:LLMFEContext` | Inspect retrieved paths, ranges and reasons |
| `:LLMFEReport` | Inspect evidence, diagnostics, review and checks |
| `:LLMFERollback` | Revert the last reviewed group across buffers · refuses changed or locked sources |
| `:LLMFE!` | Cancel the current request · keep visible native edits |
| `:LLMFE! all` | Stop all requests and queued work |
| `:LLMFEForget` | Clear local project memory, prompts, output, reviews and cache · detach provider session |

Prompts and unsent drafts follow the project across files, selections and restarts.
Browsing restores only the text. Press Enter to send it for the current selection or review.
When you switch buffers, the open draft stays with its source, including the cursor
and selection. A refinement opened on the same file keeps the earlier draft intact.

- **Codex and other providers** — Up and Down browse history in an empty prompt
  or at either end of an unchanged history entry. Once you edit it, the arrows move within the text.
- **OpenCode** — Up browses older entries at the start of the prompt. Down browses
  newer entries at the end and returns to the draft you started with. Editing a recalled
  entry keeps the arrows inside that text.

```text
╭ Changes ──────────────────────────────────────────────╮
│ ✓ src/render/camera.c:2  int a = 0; → int a = START;  │
│ ✗ src/render/camera.c:4  return a; → return a + 1;    │
│ ● src/render/camera.c:8  return x+2; → return x+3;    │
╰──────────────────────────── ↵ jump   Tab output   Esc ╯
```

**In the list** use `j` / `k` or arrows, `/` to search, `Enter` to jump to the
full inline diff, `Tab` to switch between changes and output, and `Esc` or `q` to return.
Opening a change leaves the buffer untouched. Green ✓ marks kept edits, red ✗
marks declined edits and blue ● marks pending ones. The same signs appear in the gutter.

**In the diff** `Enter` applies the selected version. `Backspace` on ✓ restores
that change's original text. Each write to a buffer gets a native undo step.
Only `:w` saves text to disk. Reopening relies on live buffer positions, so decisions
can be changed during this session while the relevant text still matches.
The project transcript remains readable after restart.

## Parallel edits

```text
⠹  12   …  + cache.lua  return cache[id]   3s   ,a output
◆  36   …  → 80   ,a
   37   …  ▌
────────────────────────────────────────────────────
⠹ 1 active   ◆ 3  cache.lua:80 ↗    cache.lua   37,1
              └─ click / :LLMFE

◆  80   …  ◆ 3   ,a
```

| Indicator | Lifetime |
|---|---|
| `⠹ 1 active` | Running requests · blue tint marks each source line |
| `+ path  code` / `− path  code` | Latest streamed addition / removal · `3s` is elapsed time |
| `◆ 3` · green tint | Waiting changes · `LlmfeReady` · origin and destination |
| `∅ 0` | No changes · until next request |
| `! codex  execution host unavailable` | `,a` for the missing helper · Enter to prepare a retry · Esc keeps the marker |
| `! review incomplete` | The reviewer could not finish · `,a` for details if there are no edits |
| `! provider` | Isolated providers retry at the marked line with `,a` · dismiss with `:LLMFE!` |
| `✓ 3   ✗ 1` | Review totals · reopen with `:LLMFEChanges` |

The inline row follows public commentary, lookups and the code being edited.
While the provider is silent, it shows the provider or current step and path.
Press `,a` on that row to see the instruction, replies and proposed changes.
The panel stays on that request when other jobs finish. `:LLMFE!` inside it
cancels that request. `:LLMFEHistory` shows the whole project instead.
If a waiting change shares the running line, use `:LLMFE` to open the oldest review.
For a failed native request, Esc closes Output or the retry prompt without
clearing the error. `:LLMFE!` dismisses it. If selected text changed, make a
fresh selection before retrying. A failed refinement keeps the previous
decision. On that version, `,a` opens the failure and Enter restores the
refinement prompt. Tab still shows each version's own evidence.

Use `,a` for immediate access. Lowercase `g` waits for Neovim's `timeoutlen`
so `gg`, `gd` and other longer commands still work. Existing `g` mappings take
priority. With `notimeout`, use `,a`. Scroll up to pause following output.
During silence the last public action stays visible with elapsed time. A focused
diff takes over `,a` for refinement once the task finishes.

```text
stay put    → open inline
move away   → keep cursor · highlight request and proposed change
Esc         → pause · restore both markers
```

| Provider | Overlapping requests |
|---|---|
| Native Codex · OpenCode | Separate private projects and processes · primary session resumes |
| Isolated Codex · OpenCode · Gemini ACP | One process · separate threads or sessions |
| Local HTTP | Independent requests |
| Pi · Claude Code | Parallel request preparation · queued turns on one stream |

```text
requests    no plugin cap · provider capacity and rate limits apply
review      one expanded change · background replies stay inline
memory      project prompts and drafts · primary session saved for restart
conflict    unrelated changes move anchors · overlapping edits rechecked
```

## Isolated providers and discovery disabled

This section and the isolated review rules below cover custom adapters,
Claude, Pi, Gemini ACP, local HTTP and any provider with `discovery = false`.
Codex and OpenCode use this tool-disabled path only with discovery disabled
or a custom adapter override. Here a selection is a strict edit boundary.
Additional ranges require approval before generation. Cancelling discards
undecided proposals and keeps previous decisions.


LLMFE checks the project file list against ignore rules and permissions, then
sends the full editable text, explicit `#path` references and applicable project
guidance. For a selection it also includes the enclosing declaration when
available. A whole-file edit can go straight to the model without searching
the project for every identifier in the file.

The model can request files, symbols, dependencies and Git history as needed.
Related queries share searches. Refinements refresh evidence for the active
change. A new edit starts without replaying lookups from earlier tasks.

The provider's context window and service limits still apply. Investigation
and correction can continue while the model makes progress. Use `:LLMFE!` to
cancel the current request or `:LLMFE! all` to stop all requests, including
queued work.

Set `discovery = false` to disable automatic context, `#path` references and
model lookups. The plugin still checks permissions and validates edits against
the full local file. Reviewers receive only the editable ranges in this mode.
The plugin reuses a selection's previous decisions only when that selection matches.

```text
,a  →  ❯ instruction  ↵
          │
       ⠋ searching     scope · #references · project instructions
          │
       ⠙ model output ◄───────────────────────┐
          │                                  │
          ├─ missing context → ⠹ reading ────┘
          │                    same session
          ▼
       reconstruct all files  →  syntax · semantics · configured checks
          │                              │
          ├── self-review · fresh review ─┴── defect → correct → recheck
          ▼
       inline diff  →  ↵ ✓ / ⌫ ✗  →  recheck accepted result
```

| Read | Edit |
|---|---|
| Permitted project text · any extension | Selection or whole current file |
| Unsaved buffers take precedence | Explicit files / confirmed scope |
| Definitions · implementations · callers · dependencies | Named new file after confirmation |
| `rg` or Lua · optional LSP / Tree-sitter | Lookups alone grant zero edit access |
| Applicable project instructions · conventions · architecture · validation hints | Extra literal ranges require individual approval |
| Working copy · staged and HEAD before-images | No automatic write, checkout or tool approval |

```text
! context   unresolved lookup or changed permissions → ,a retry
! ↔ 2       linked changes                            → review both
! stale     source changed                           → ,a refresh
! failed    required check failed                     → :LLMFEReport
```

| Evidence | Behavior |
|---|---|
| Project search | On request · ranked by identity, frequency, active edits, dependency distance, syntax and language-service evidence |
| LSP | Attached servers · operations selected for the requested symbol relationship |
| Fallback | Inferred lexical matches · dependency traversal with cycle detection · no claim of complete symbol resolution |
| Git | On request for permitted current files · ordinary local `.git` directory · no deleted paths, alternates or external diff drivers |
| Provenance | `require("llmfe").context()` → path, range, source revision, digest, retrieval reason |
| Resume | Replay interrupted lookups through current permissions · changed sources invalidate retained evidence |

### Isolated review and verification

```text
low risk       reconstruct → local checks → self-review
higher risk    + fresh review on an isolated conversation when supported
defect         evidence → revised proposal → repeat checks and reviews
stop           completed review / failure / repeated cycle / cancellation
approval       ? scope  path:line–last   Enter allow   ⌫ stop   Esc ⏸
```

| Stage | Behavior |
|---|---|
| Before preview | Unique source matches · full files reconstructed together · baseline syntax comparison with installed parsers |
| Additional scope | Existing, permitted, non-overlapping lines only · confirm each range before editing · refinements stay on one change |
| Scope preview | Jump to the highlighted range or show numbered source inline for unopened files · Enter advances one range · accept edits separately |
| Linked changes | `↔` marks likely dependencies · revalidate remaining changes after a different choice |
| Semantic checks | Check callers of removed or changed declarations and signatures · optional trusted `semantic(files, phase, evidence)` → diagnostics · phases `baseline`, `proposal`, `final` |
| Execution | Discovery only by default · [authorized checks, cases, performance and isolation](doc/verification.md) |
| Independent review | Codex, OpenCode, Gemini ACP, local HTTP · original request, constraints, evidence, before/after · no generator rationale |
| Single-stream providers | Pi and Claude report fresh review unavailable · `"required"` blocks preview |
| Selections | Complete files for review with discovery enabled · only approved ranges are editable |
| After decisions | Recheck actual accepted text · failed final checks stay visible · manual rollback available when sources still match |
| Cost | Extra review and correction turns consume time and model tokens |

```text
:LLMFEReport
  complete      passed checks mapped to conditions · no recorded gaps
  partial       partial proposal or subset of changes
  blocked       required evidence, review or checks missing / failed
  invalid       invalid proposal, scope, evidence or syntax
  unverified    skipped checks, untested conditions or assumptions

report().requirements     behavior → hunk locations → passing checks
report().coverage         inspected evidence · dependencies · gaps
report().verification     entry points · commands · baseline · results
report().metrics          retrieval / model / check time · queries · cache hits
                          corrections · serialized prompt + schema bytes
report().totals           first-pass previews · regressions · user decisions
```

Coverage reflects observed evidence and explicitly mapped checks. Model assumptions,
inferred relationships and passing tests carry no formal correctness guarantee.

## Scope

With native agents these paths and ranges describe the focus. Extra edits
receive a `+` in review. With isolated providers they define the editable scope.

```text
❯ remove allocations                                  selection / whole file
❯ remove allocations in this file                     whole buffer
❯ remove allocations in C files, skip tests           inferred file filter
❯ @src/**/*.{c,h} !src/vendor/** remove allocations    explicit globs
❯ #src/types.h align signatures                        extra read-only context
❯ @"src/my file.c" simplify                            quoted path
❯ create src/cache.h for these declarations            + src/cache.h
❯ + src/cache.h declare get_user                       new buffer → ↵ → :w
```

| Boundary | Rule |
|---|---|
| Root | `root` override → Git / Perforce → LSP → working directory / file directory |
| Paths | Root-relative · no symlinks · isolated creation requires an existing parent |
| Editable globs | `rg` or Git · ignored files skipped |
| Multiline | Scope on line 1 · later lines stay literal · quote a standalone bare path, e.g. `@"Makefile"` |
| `#path` | Complete read-only file · requires discovery · read-only mount for native providers |
| `!glob` / `exclude` | Wins over editable targets and new context |
| Inferred scope | Recognized file-type suffixes · isolated providers ask for confirmation |
| Unsupported | Blockwise selection · auto-checkout · auto-save · disk operations on isolated providers |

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
  discovery = true,
  review = {
    independent = "auto", -- isolated review policy · native always gets a fresh reviewer
  },
  verification = false,  -- opt in with trusted verification.checks
  memory = {
    persist = true,
    compact = "after_review", -- isolated conversations · native agents manage their own context
    instructions = {},        -- string or list
    conventions = {},         -- string or list
  },
})
```

Unsupported setup options raise an error. The optional sandboxed verification
commands have their own [resource protections](doc/verification.md).
Native sessions start fresh when switching from the isolated protocol.
Subsequent restarts can resume sessions with the same provider settings and permissions.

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
native     own provider settings · private project · native tools and permissions
isolated   neutral working directory · tools disabled
ACP        Gemini only · deny-all policy required
HTTP       existing loopback server · /models + /chat/completions · JSON schema
effort     advertised model levels only
session    lazy start → reuse → VimLeave → stop → resume when available
projects   isolated Codex / OpenCode / Pi / Gemini → one process · separate sessions
           Claude → process restart on project switch
isolated   stdpath("state")/llmfe/ · private project JSON · 32 recent decisions
           reviewed edits · conditions · verified checks · unresolved findings
           file references · fingerprints · session IDs · 5 interrupted query plans
           ≥1 acceptance → reconcile live edits → compact once
cache      in-memory source cache · 8 MiB / 512 files · recheck before reuse
           stable prompt prefix · provider dependent
```

**Privacy**

| Boundary | Behavior |
|---|---|
| Native agent | Compact instruction and permitted workspace · its tools choose the material sent to the provider |
| Isolated provider | Instructions, targets, recent decisions, permitted paths and excerpts |
| Project reads | Skip excluded paths, symlinks and common credentials · binary assets available only in the native copy |
| Embedded secrets | Best-effort detection · add sensitive paths to `exclude` |
| Local records | `memory.persist = false` keeps decisions, prompt recall and output in memory only |
| Prompt and output history | Private per-project `.prompts` and `.activity` files under `stdpath("state")/llmfe/` · can include source code · never attached automatically to requests |
| Public output | Assistant text, public activity and reviewed results · private reasoning, raw tool payloads and transport envelopes excluded |
| Pi and Claude | A private temporary file holds system instructions for the lifetime of the CLI process |
| Provider history | Provider retention settings apply · exclusions affect new input |
| Isolated compaction | Rechecks decision and reference permissions before sending · may use additional model tokens |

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
      -- req.id · req.round · req.stage · req.system · req.schema · req.prompt · req.targets
      -- Optional public updates via req.on_output(text, "commentary")
      -- For structured responses, pass each JSON delta to req.on_output(delta).
      -- Always supply the complete response to done.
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
features  review=true opts into staged review · edits-only callbacks remain unverified
          history · incremental · structured · parallel · cancellation · effort
stage     generate | correct | self_review | independent_review
before    unique exact match · empty only for empty target
insert    include an unchanged anchor in before and after
response  all edits validated before preview · no overlapping matches
```

Decisions that share an instruction or reference list store it once.
`instruction_from` and `references_from` point to the earlier decision containing
the full value, numbered from 1 within the same array.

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
| `definition` / `declaration` / `implementation` | Symbol in `query` · optional subtree in `path` |
| `consumers` / `dependencies` | Incoming / outgoing relationships for `query` |
| `history` | Permitted file `path` · optional symbol or line |
| `read` | File `path` · one-based `line` · `count` lines, 0 to end |
| `expand` | File `path` · enclosing syntax at `line`, otherwise `count` lines either side or the full file for 0 |

```text
batch       parallel queries · duplicates skipped · results in request order
round       same req.id → next req.round → results in decoded req.prompt
paths       root-relative · optional subtree for find / search / references
pages       all matches by default · explicit count → offset = next_offset
file pages  optional line count → resume from next_line · offset in bytes within the first line
proposal    edits or queries · additional fields below · req.schema contains exact enums
status      complete | partial | blocked | invalid | unverified
risk        low | uncertain | high
findings    path · line · last · evidence · severity · cause · consequence · correction
required_targets   path · line · last · evidence · dependency · correction
assumptions / questions   string arrays
verification       target · requirement · condition · kind · example · expected
                   suggested test data only · successful execution comes from the runner
```

`edits[].target` must match an approved `targets[].id`. For `verification[].target`,
use an approved ID or `""` for a project-wide check. Put paths to tests or callers
in `condition` or `example`. A path returned as a test target can only match a
single approved range with that exact project-relative path. Unknown or ambiguous
references stay unverified. Malformed test entries leave a gap in `:LLMFEReport`.
Neither grants access to files or prevents review of an otherwise valid proposal.

## Verification

The offline native benchmark measures workspace preparation, initial request
size and latency, first visible edit, streaming and navigation with redraw.
It asserts a constant initial instruction across source sizes and a navigation
p95 below 16 ms. The native integration fixtures invoke installed CLIs using
temporary homes and scripted loopback model responses. The Codex fixture
tests direct tools and Code Mode through a standalone launcher symlink.
Set `LLMFE_CODEX_BIN` to a complete standalone installation's executable
if it is outside your PATH.

```sh
make test                                        # headless · Linux · Bubblewrap · Python 3 · Git · rg
make isolated                                    # fail if any required sandbox test cannot run
make bench                                       # 8,689 files · isolated and native · offline timings
make native                                      # installed Codex and OpenCode · loopback model fixtures
make native ADAPTERS="codex opencode pi claude acp"  # installed CLIs · local synthetic APIs
LLMFE_NATIVE_DEFAULTS=1 make native ADAPTERS="codex opencode pi claude acp"
make live MODEL=/path/to/model.gguf              # local llama-server · CPU
make live MODEL=/path/to/model.gguf LIVE_PROVIDER=pi
```

```vim
:lua =require("llmfe").status()
:lua =require("llmfe").context()
:lua =require("llmfe").report()
```
