"""Native Codex tools in a private workspace against a synthetic Responses API."""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, str(Path(__file__).resolve().parent))
from rpc_native import REPO, responses_api


def call(index, name, args):
    item = {
        "id": f"fc_{index}",
        "type": "function_call",
        "name": name,
        "call_id": f"call_{index}",
        "arguments": json.dumps(args),
        "status": "completed",
    }
    if name in ("spawn_agent", "wait_agent"):
        item["namespace"] = "collaboration"
    if name == "apply_patch":
        item.update(type="custom_tool_call", input=args)
        del item["arguments"]
    response = {
        "id": f"resp_{index}",
        "status": "completed",
        "output": [item],
        "usage": {"input_tokens": 50, "output_tokens": 5, "total_tokens": 55},
    }
    events = [
        ("response.created", {"response": dict(response, status="in_progress", output=[])}),
        ("response.output_item.added", {"item": dict(item, status="in_progress"), "output_index": 0}),
        ("response.output_item.done", {"item": item, "output_index": 0}),
        ("response.completed", {"response": response}),
    ]
    return "".join(
        f"event: {kind}\ndata: {json.dumps(dict(body, type=kind, sequence_number=i))}\n\n"
        for i, (kind, body) in enumerate(events)
    )


class Local(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        if self.path != "/v1/responses":
            return self.send_error(404)
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.calls.append(payload)
        index = len(self.server.calls)
        last = payload["input"][-1]
        current = json.dumps(last) if last["type"] == "message" else ""
        patch = re.search(r"/tmp/llmfe-native-\w+\.patch", current)
        if index == 1:
            body = call(index, "exec_command", {
                "cmd": "cat example.txt", "sandbox_permissions": "require_escalated",
                "justification": "Allow reading the fixture file?",
            })
        elif index == 2:
            body = call(index, "apply_patch", (
                "*** Begin Patch\n*** Update File: example.txt\n@@\n-fixture-text\n+changed\n*** End Patch\n"
            ))
        elif index == 3:
            body = call(index, "spawn_agent", {"message": "Inspect the result", "task_name": "peer"})
        elif last.get("call_id") == "call_3":
            body = call(index, "wait_agent", {"timeout_ms": 10000})
        elif last["type"] == "agent_message" and "Inspect the result" in json.dumps(last):
            body = call(index, "exec_command", {"cmd": "cat example.txt"})
        elif last.get("type") == "function_call_output" and last.get("output", "").endswith("changed\n"):
            body = responses_api(index, "Peer")
        elif patch and "Bump live value" in current:
            body = call(index, "exec_command", {"cmd": "cat " + patch[0]})
        elif "Bump live value" in current:
            body = call(index, "apply_patch", (
                "*** Begin Patch\n*** Update File: live.lua\n@@\n-return 42\n+return 43\n*** End Patch\n"
            ))
        elif "diff --git a/live.lua" in last.get("output", ""):
            self.server.live_review = "-return 42" in last["output"] and "+return 43" in last["output"]
            body = responses_api(index, "WHY live.lua:1 | stale result → increment | live.lua:1\nPASS")
        elif patch and "Test review" in current:
            body = call(index, "exec_command", {"cmd": "cat " + patch[0] + "; printf blocked > example.txt"})
        elif "diff --git a/example.txt" in last.get("output", ""):
            self.server.patch_verified = "+changed" in last["output"]
            body = responses_api(index, "Ready")
        elif "Delegate without waiting" in current:
            body = call(index, "spawn_agent", {"message": "Late file write", "task_name": "late"})
        elif last["type"] == "agent_message" and "Late file write" in json.dumps(last):
            body = call(index, "exec_command", {"cmd": "sleep 0.3 && printf delegated > late.txt"})
        elif "Long job" in current:
            body = call(index, "exec_command", {
                "cmd": "printf running > started.txt && sleep 60", "yield_time_ms": 30000
            })
        else:
            body = responses_api(index, "Ready")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body.encode())))
        self.end_headers()
        self.wfile.write(body.encode())


def test():
    binary = shutil.which(os.getenv("LLMFE_CODEX_BIN", "codex"))
    if not binary:
        raise SystemExit("missing codex")
    with (
        tempfile.TemporaryDirectory(prefix="llmfe-agent-") as base,
        ThreadingHTTPServer(("127.0.0.1", 0), Local) as server,
    ):
        home, root = Path(base, "home"), Path(base, "project")
        codex = home / ".codex"
        codex.mkdir(parents=True)
        root.mkdir()
        (root / "example.txt").write_text("fixture-text\n")
        (root / "live.lua").write_text("return 41\n")
        env = {
            "PATH": os.pathsep.join([str(Path(binary).parent), os.defpath]),
            "LANG": "C.UTF-8",
            "HOME": str(home),
            "CODEX_HOME": str(codex),
            "NVIM_LOG_FILE": os.devnull,
            "OPENAI_API_KEY": "offline",
            "NO_PROXY": "127.0.0.1,localhost",
            "PROVIDER": binary,
            "TEST_REPO": str(REPO),
        }
        for key in ("DATA", "STATE", "CONFIG", "CACHE"):
            env["XDG_" + key + "_HOME"] = str(home / key.lower())
        for key in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"):
            env[key] = "http://127.0.0.1:1"
        (codex / "config.toml").write_text(
            'model_provider = "fixture"\nmodel = "gpt-6.3-astra"\n'
            'model_reasoning_effort = "low"\nsandbox_mode = "workspace-write"\n'
            'approval_policy = "on-request"\n'
            f'[projects."{root}"]\ntrust_level = "trusted"\n'
            '[model_providers.fixture]\nname = "fixture"\n'
            f'base_url = "http://127.0.0.1:{server.server_port}/v1"\n'
            'env_key = "OPENAI_API_KEY"\nwire_api = "responses"\nsupports_websockets = false\n'
        )
        server.calls = []
        server.patch_verified = False
        server.live_review = False
        cmd = [
            shutil.which(os.getenv("NVIM", "nvim")), "--headless", "-u", "NONE", "-i", "NONE", "-n",
            "--cmd", "lua vim.opt.rtp:prepend(vim.env.TEST_REPO)",
            "-l", str(REPO / "tests/fixtures/native_codex.lua"),
        ]
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run(cmd, env=env, cwd=root, timeout=50, check=True)
        finally:
            server.shutdown()
        assert server.patch_verified, "missing reviewer diff"
        assert server.live_review, "reviewer did not see the unsaved source and native edit"
        assert (root / "live.lua").read_text() == "return 41\n"
        assert (root / "example.txt").read_text() == "fixture-text\n"
        assert not (root / "started.txt").exists()
        assert not (root / "late.txt").exists()
        assert "fixture-text" in server.calls[1]["input"][-1]["output"]
        assert not server.calls[0].get("text", {}).get("format")
        assert server.calls[0]["reasoning"]["effort"] == "low"
        assert any("changed" in x.get("output", "") for p in server.calls for x in p["input"])
        assert any(p["reasoning"]["effort"] == "high" for p in server.calls)
        print("✓ native Codex approval, tools, delegated read, resume, concurrent cancellation, :LLMFE review")


if __name__ == "__main__":
    test()
