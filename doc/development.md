# Development

Run from the repository root. Use Neovim 0.12+, Python 3, Git, ripgrep and
GNU Make. The [sandbox tests](verification.md) need Linux user namespaces
and `/usr/bin/{bwrap,prlimit,python3}`.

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

The native benchmark reports workspace preparation, first request and first
visible edit. It checks that initial instruction size stays constant across
source sizes and navigation p95 stays below 16 ms with redraw.

## Local model

Install `llama-server` and supply a GGUF file for a live CPU run.

```sh
make live MODEL=/path/to/model.gguf
make live MODEL=/path/to/model.gguf LIVE_PROVIDER=pi
```

[Quick start](../README.md) · [Adapter API](adapters.md)
