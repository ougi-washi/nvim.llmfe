"""Headless integration suite. Catch premature exits and scheduled Lua errors too."""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

REPO = Path(__file__).resolve().parents[1]
suites = sorted(p for p in (REPO / "tests").glob("*.lua") if p.stem not in {"demo", "live"})
required = sys.argv[1:] == ["--isolated"]
if required:
    isolated = (
        "verification", "check_pipeline", "recheck", "native_verification",
        "native_executable", "native_workspace", "native_workspace_cow",
        "native_workspace_scale", "native_workspace_shutdown",
    )
    suites = [REPO / "tests" / f"{name}.lua" for name in isolated]
elif sys.argv[1:]:
    sys.exit("usage: run.py [--isolated]")
failures = []
with tempfile.TemporaryDirectory(prefix="llmfe-tests-") as tmp:
    wrapper = Path(tmp, "run.lua")
    wrapper.write_text("dofile(table.remove(arg, 1))\nvim.wait(10)\nprint('LLMFE_DONE')\n")
    env = dict(os.environ, HOME=tmp, NVIM_LOG_FILE=os.devnull)
    for key in ("DATA", "STATE", "CONFIG", "CACHE"):
        env[f"XDG_{key}_HOME"] = str(Path(tmp, key.lower()))
    for suite in suites:
        cmd = [
            env.get("NVIM", "nvim"),
            "--headless",
            "-u",
            "NONE",
            "-i",
            "NONE",
            "-n",
            "--cmd",
            "set rtp^=.",
            "-l",
            str(wrapper),
            str(suite),
        ]
        if required:
            cmd.append("required")
        result = subprocess.run(cmd, cwd=REPO, env=env, capture_output=True, timeout=90)
        log = (result.stdout + result.stderr).decode(errors="replace")
        if (
            result.returncode
            or "LLMFE_DONE" not in log
            or re.search(r"(?:E\d{2,5}: |[Ee]rror (?:in|executing|detected)|stack traceback:)", log)
        ):
            failures.append(suite.stem)
            print("✗", suite.stem, log, file=sys.stderr, flush=True)
        else:
            stats = re.search(r"\d+ decisions, p50 .*?max .*? ms", log)
            print("✓", stats[0] if stats else suite.stem, flush=True)
if failures:
    sys.exit("✗ " + ", ".join(failures))
print(f"✓ {len(suites)} suites")
