# Verification

These settings authorize the separate local verification runner. Native Codex
and OpenCode can also run commands under their own permission policy in the
private workspace. Only a matching, explicitly mapped verifier result can
mark a reviewed change as verified.

Native changes remain visible while checks run. A required regression is
sent back to the editing agent. Failed or incomplete checks stay in
`:LLMFEReport`. Isolated providers wait for required checks before preview.

```text
default     verifier discovers entry points · executes nothing
opt-in      live baseline → proposed files → checks
after ↵     accepted files → recheck · partial decisions included
inspect     :LLMFEReport    :lua =require("llmfe").report().verification
```

## Trusted Neovim config

```lua
require("llmfe").setup({
  verification = {
    parallel = 2,          -- concurrent checks per request · 1–8
    timeout = 10000,       -- ms per invocation
    max_bytes = 16777216,  -- snapshot budget · 16 MiB default · 64 MiB maximum
    checks = {
      { name = "lint", command = { "make", "lint" } },
      {
        name = "tests",
        command = { "make", "test" },
        paths = { "src/**", "tests/**" },
        depends_on = { "lint" },
        required = true,
      },
    },
  },
})
```

| Check field | Rule |
|---|---|
| `name` · `command` | Unique name · fixed argv · up to 32 checks |
| `paths` · `symbols` | Any matching changed or referenced path, or matching symbol · empty or omitted filters → all changes |
| `depends_on` | Named prerequisites must pass, even outside their own path filters · fresh filesystem per invocation |
| `required` | Default `true` · unresolved failure blocks isolated preview and native verification |
| `timeout` | Per-check override · 1–600000 ms |
| `toolchain` | Extra required executable names in `/usr/bin` · included in cache identity |
| `cache` | Default `true` · successful runs only · snapshot + command + cases + mode + timeout + tools + prerequisite chain |

## Modes

| `mode` | Pass condition |
|---|---|
| `"check"` · default | Proposed check exits successfully |
| `"regression"` | Baseline reports a test failure → proposal passes · abnormal exit excluded |
| `"differential"` | Both pass · byte-identical stdout |
| `"benchmark"` | All runs pass · configured median ratios within limits · cache off |

```lua
-- Entry in verification.checks
{
  name = "speed", command = { "make", "bench" }, mode = "benchmark",
  warmup = 1, samples = 5,       -- per version · alternate order
  max_ratio = 1.10,             -- proposed / baseline elapsed time
  max_allocation_ratio = 1.00,  -- optional · harness prints LLMFE_ALLOCATIONS=<count>
}
```

## Cases and coverage

For native tasks each changed hunk supplies one criterion. Its `target` is the
project-relative file, `condition` is `path:line`, and `requirement` is the task.
A trusted `cases` callback should map only the criteria exercised by the test.
Changing files, choosing an earlier version or keeping a subset requires a
fresh check of the resulting text.

| `cases` | Harness input |
|---|---|
| Omitted | No fixture |
| Lua list | Fixed JSON cases |
| `"suggested"` | Untrusted model examples · data only · independent assertions required |
| Lua function | Trusted Neovim callback → case list + optional one-based criterion indexes |

```lua
-- Entry in verification.checks
{
  name = "contracts", command = { "./checks/contracts" },
  cases = function(files, criteria)
    local covered = {}
    for i, item in ipairs(criteria) do
      if item.condition == "Empty input preserves state" then
        covered[#covered + 1] = i
      end
    end
    return { { input = "", initial = 7, expected = 7 } }, covered
  end,
}
```

```text
LLMFE_CASES    path to temporary JSON · ≤256 KiB · identical input on both sides
assertions     trusted harness · exercise each mapped condition · fail on mismatch
coverage       passing check + explicit local mapping → report().requirements[i].checks
trust          Lua callbacks run in Neovim · never evaluate model text
```

## Isolation and limits

| Boundary | Behavior |
|---|---|
| Host | Linux · user namespaces · `/usr/bin/{bwrap,prlimit,python3}` · no unsandboxed fallback |
| Project root | Outside `/usr`, `/bin`, `/lib`, `/lib64` · filesystem root unavailable |
| Executables | System commands in `/usr/bin` or `/bin` · permitted executable scripts via `./path` |
| Authorization | Configured commands only · project discovery and provider suggestions grant no execution rights |
| Trust | A configured build or test may execute project code in the sandbox · keep credentials out of argv |
| Snapshot | Allowed text files · unsaved buffers first · no ignored files, binaries, symlinks or original checkout mount |
| Runtime | Read-only system tools · isolated network · private home · clean environment · temporary writes |
| Limits | 256 MiB tmpfs · 2 GiB address space · 64 MiB per file · 128 processes · 256 descriptors · 64 KiB combined output |
| Results | `passed` · `failed` · `skipped` · `unavailable` · `timed_out` · `stale` |
| Reserved exits | 124 / CPU timeout → `timed_out` · 126 / 127 / signal exits (129–192) → `unavailable` |
| Baseline | Identical failed exit, signal and output → `preexisting` · required failure still blocks |
| Cache | In memory · 128 entries · uncached prerequisites disable dependent reuse · `:LLMFEForget` clears this project |
