# Development

Run from the repository root. Use Neovim 0.12+, Python 3, Git, ripgrep and
GNU Make. The native workspace and [sandbox tests](verification.md) need Linux
user namespaces, `/usr/bin/{bwrap,nsenter,fusermount3,prlimit,python3}`,
`/dev/fuse`, and `/usr/bin/cc` with libfuse3 headers to build the bundled
helper.

| Command | What it runs |
|---|---|
| `make demo` | Interactive review with offline sample edits. Try ↑ / ↓ to navigate and ← for Changes. |
| `make test` | Headless regression suites |
| `make isolated` | Required sandbox tests. Fails if isolation is unavailable. |
| `make bench` | Offline retrieval, workspace, streaming and navigation benchmarks |
| `make native` | Installed Codex and OpenCode CLIs with temporary homes and scripted loopback responses |
| `make native ADAPTERS="codex opencode pi claude acp"` | All CLI integrations. `acp` uses Gemini CLI. |

Set `LLMFE_NATIVE_DEFAULTS=1` to exercise inherited provider settings.
For an executable outside `PATH`, set `LLMFE_CODEX_BIN`, `LLMFE_OPENCODE_BIN`,
`LLMFE_PI_BIN`, `LLMFE_CLAUDE_BIN` or `LLMFE_ACP_BIN` (Gemini).
The Codex fixture needs the standalone executable and both matching helpers.

The native benchmark prepares 8,700 files with Git metadata and a 1 GiB sparse
asset. It reports preparation time, first request and first visible edit,
bytes read through the filtered view, privately copied bytes, changed files,
unchanged checkpoints and parallel preparation. It checks zero untouched file
copies, preparation below 250 ms, unchanged checkpoints below 2 ms, constant
initial instruction size across source sizes and navigation p95 below 16 ms
with redraw.

## Local model

Install `llama-server` and supply a GGUF file for a live CPU run.

```sh
make live MODEL=/path/to/model.gguf
make live MODEL=/path/to/model.gguf LIVE_PROVIDER=pi
```

[Quick start](../README.md) · [Adapter API](adapters.md)
