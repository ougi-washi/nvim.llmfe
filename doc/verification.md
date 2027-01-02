# Local checks

The runner is off by default. Add trusted commands to your
[Neovim config](configuration.md). Native agent permissions apply separately.

```lua
require("llmfe").setup({
  verification = {
    checks = {
      { name = "lint", command = { "make", "lint" } },
      {
        name = "tests",
        command = { "make", "test" },
        paths = { "src/**", "tests/**" },
        depends_on = { "lint" },
      },
    },
  },
})
```

Run `:llmfe report` for results or `:lua =require("llmfe").report().verification`
for details. LLMFE checks the baseline, proposal and accepted text.
Native edits stay visible. Isolated previews wait for required checks to pass.

## Choose checks

| Check field | Behavior |
|---|---|
| `name`, `command` | Unique name and argument list. Run a command from `/usr/bin` or `/bin`, or an executable `./path`. |
| `paths`, `symbols` | Match any path glob or symbol in edits or references. Omit both to check every edit. |
| `depends_on` | Run prerequisites first, even outside their filters. Each gets a fresh filesystem. |
| `required` | Default `true`. Set `false` for advisory checks. |
| `timeout` | Override the runner timeout in milliseconds. |
| `toolchain` | Additional executables required in `/usr/bin`. |
| `cache` | Reuse successful runs by default. Uncached prerequisites disable reuse. `:llmfe forget` clears project state. |

| `mode` | Pass condition |
|---|---|
| `"check"` (default) | Proposal exits successfully. |
| `"regression"` | Baseline reproduces a test failure and the proposal passes. |
| `"differential"` | Both pass with identical stdout. |
| `"benchmark"` | All runs pass within the configured median ratios. No cache. |

For benchmarks, set `warmup` (1–5, default 1) and `samples` (3–20, default 5)
per version. `max_ratio = 1.10` allows a 10% increase in elapsed time.
`max_allocation_ratio` requires a line of stdout like `LLMFE_ALLOCATIONS=42`.

## Map a test to an edit

Native `✓ verified` requires a passing check and current reviewer evidence
for this version. Map only the `path:line` criteria your test exercises.

```lua
-- One entry in verification.checks
{
  name = "slug",
  command = { "./checks/slug" },
  cases = function(files, criteria)
    local covered = {}
    for i, item in ipairs(criteria) do
      if item.condition == "src/slug.lua:12" then
        covered[#covered + 1] = i
      end
    end
    return { { input = "Hello World", expected = "hello-world" } }, covered
  end,
}
```

The trusted callback returns cases and one-based criterion indexes.
Read JSON from `$LLMFE_CASES` on both runs. Assert behavior independently
and exit nonzero on failure. Fixed lists and `cases = "suggested"` supply
data only. Treat model suggestions as untrusted.

## Runner limits

| Setting | Default | Range |
|---|---|---|
| `verification.checks` | No commands | Up to 32 |
| `verification.parallel` | 2 per request | 1–8 |
| `verification.timeout` | 10,000 ms per invocation | 1–600,000 ms |
| `verification.max_bytes` | 16 MiB per snapshot | 1 byte–64 MiB |

| Sandbox | Requirements and limits |
|---|---|
| Host | Linux user namespaces and `/usr/bin/{bwrap,prlimit,python3}` |
| Project | Root cannot be `/` or lie in the `/usr`, `/bin`, `/lib`, `/lib64` trees |
| Snapshot | Permitted text files with unsaved buffers overlaid |
| Environment | Private home, clean environment, isolated network |
| Storage | 256 MiB temporary space, 64 MiB per file, 256 KiB cases, 64 KiB combined output |
| Process | 2 GiB address space, 128 processes, 256 descriptors |
| `timed_out` | Timeout or exit 124 |
| `unavailable` | Sandbox failure, exit 126 or 127, or a signal other than CPU timeout |
| `preexisting` flag | Identical failure on both versions. Still fails a required check. |
