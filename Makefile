NVIM ?= nvim
PYTHON ?= python3
ADAPTERS ?= codex opencode
LIVE_PROVIDER ?= local

.PHONY: test demo native live bench

test:
	NVIM="$(NVIM)" $(PYTHON) -I tests/run.py

demo:
	NVIM_LOG_FILE=/dev/null $(NVIM) -u NONE -n -i NONE --cmd 'set rtp^=.' -c 'luafile tests/demo.lua'

bench:
	NVIM_LOG_FILE=/dev/null $(NVIM) -u NONE -i NONE -n --headless --cmd 'set rtp^=.' -l tests/fixtures/measure.lua

native:
	$(PYTHON) -I tests/rpc_native.py $(ADAPTERS)

live:
	$(PYTHON) -I tests/live.py "$(MODEL)" "$(LIVE_PROVIDER)"
