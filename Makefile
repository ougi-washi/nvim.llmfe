NVIM ?= nvim
PYTHON ?= python3
ADAPTERS ?= codex opencode
LIVE_PROVIDER ?= local

.PHONY: test isolated demo native live bench

test:
	NVIM="$(NVIM)" $(PYTHON) -I tests/run.py

isolated:
	NVIM="$(NVIM)" $(PYTHON) -I tests/run.py --isolated

demo:
	NVIM_LOG_FILE=/dev/null $(NVIM) -u NONE -n -i NONE --cmd 'set rtp^=.' -c 'luafile tests/demo.lua'

bench:
	NVIM_LOG_FILE=/dev/null $(NVIM) -u NONE -i NONE -n --headless --cmd 'set rtp^=.' -l tests/fixtures/measure.lua
	NVIM_LOG_FILE=/dev/null $(NVIM) -u NONE -i NONE -n --headless --cmd 'set rtp^=.' -l tests/fixtures/native_measure.lua

native:
	$(PYTHON) -I tests/rpc_native.py $(ADAPTERS)
ifneq ($(filter codex,$(ADAPTERS)),)
	$(PYTHON) -I tests/native_codex.py
endif
ifneq ($(filter opencode,$(ADAPTERS)),)
	$(PYTHON) -I tests/native_opencode.py
endif

live:
	$(PYTHON) -I tests/live.py "$(MODEL)" "$(LIVE_PROVIDER)"
