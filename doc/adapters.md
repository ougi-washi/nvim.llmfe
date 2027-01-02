# Lua adapters

Load this offline example and choose **upper** in `:llfme model`. Select a word and type
`:llfme uppercase`. Neovim adds the visual range. Enter applies, Backspace rejects.

```lua
local llmfe = require("llmfe")
llmfe.register("upper", {
  request = function(req, done)
    if req.instruction ~= "uppercase" then return done("unsupported") end
    local t = req.targets[1]
    done(nil, { edits = {
      { target = t.id, before = t.text, after = t.text:upper() },
    } })
  end,
})
llmfe.setup({ discovery = false, memory = { persist = false } })
```

Register before setup on every startup so LLMFE can resolve the saved choice.
Each name identifies a ready-to-use adapter. Built-in names are reserved.

Use trusted Lua. Adapters run in Neovim. Disable writes, shell access and model tools.

## Implement `request(req, done)`

Use `req.system`, `vim.json.decode(req.prompt)` and `req.schema`.
Call `done(nil, response, session_id)` once with the complete table or JSON
string. The session ID is optional. On failure call `done(error_code)`.

| `req.stage` | Return |
|---|---|
| `generate` | Proposed edits against `req.targets` |
| `correct` | Full replacement proposal against original targets |
| `self_review` / `independent_review` | Findings with `edits = {}` |

- Use target IDs, unique exact matches, LF separators and disjoint edits.
- Anchor insertions with unchanged text in `before` and `after`. Only empty targets allow `before = ""`.
- If available, stream via `req.on_output(text, "commentary")` or `req.on_output(json_delta)`.

## Read-only queries

Set `discovery = true`. Use project-relative paths and an empty edit list.

```json
{
  "queries": [{"op":"read","path":"src/cache.lua","line":42,"count":5,"offset":0,"query":""}],
  "edits": []
}
```

| `op` | Input |
|---|---|
| `list` | Directory `path`, `""` for root |
| `find` | Filename fragment or glob in `query` |
| `search` | Literal text in `query` |
| `references` | Whole identifier in `query` |
| `definition` / `declaration` / `implementation` | Symbol in `query` |
| `consumers` / `dependencies` | Symbol in `query` for incoming / outgoing relationships |
| `history` | File `path` and optional symbol or line |
| `read` | File `path`, one-based `line`, `count` lines (0 to end), byte `offset` in first line |
| `expand` | Enclosing syntax at `path` and `line`, otherwise `count` lines either side (0 for full file) |

The next `req.round` keeps `req.id`. Read `vim.json.decode(req.prompt).results`
in query order, duplicates skipped. Limit searches by subtree with `path`.
Resume with `offset = next_offset` or `line = next_line`.

## Review fields

Each location needs `path`, one-based `line` and `last`, verbatim `evidence` and `correction`.

| Field | Value |
|---|---|
| `status` / `risk` | `complete`, `partial`, `blocked`, `invalid`, `unverified` / `low`, `uncertain`, `high` |
| `findings` | Locations with `severity`, `cause` and `consequence` |
| `required_targets` | Locations with `dependency`. Request separately from queries. Wait for approval. |
| `assumptions` / `questions` | Lists of strings |
| `verification` | Test suggestions with `target`, `requirement`, `condition`, `kind`, `example` and `expected` |

Use target IDs or `""` for project-wide checks. Put test paths in `condition`
or `example`. See `:llfme report` for [check results](verification.md) and gaps.

## Optional hooks

| Hook | Purpose |
|---|---|
| `start(config)` / `stop()` | Open and close the transport |
| `capabilities()` | Return `{ review = true }` for staged review. Other flags include `model`, `effort`, `fast`, `structured`, `history`, `incremental`, `parallel`. |
| `resume(session_id)` | Restore the primary session if available |
| `fork()` | Return a fresh adapter for parallel work or independent review |
| `cancel(request_id)` | Stop that request |
| `compact(decisions_json, done)` | Compact after acceptance. Call `done(nil)` on success. |

In packed decisions, `instruction_from` and `references_from` point to earlier
entries in the same array, starting at 1.

[Setup](configuration.md) · [Quick start](../README.md)
