"""OpenCode v2 integration with native tools and an offline loopback model."""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REPO = Path(__file__).resolve().parents[1]


def answer(messages):
    users = [m["content"] for m in messages if m["role"] == "user"]
    tools = [m["content"] for m in messages if m["role"] == "tool"]
    if users[-1].startswith("Update target value"):
        patch = re.search(r"Read the actual diff at (/tmp/llmfe-native-\w+/changes\.patch)", users[-1])
        if patch:
            if not tools:
                return "Checking patch", ("read", {"path": patch[1]})
            if "+new" not in str(tools[-1]) or "-old" not in str(tools[-1]):
                return "BLOCKED", None
            return "WHY target.txt:1 | stale value → update | target.txt:1\nPASS", None
        if not tools:
            return "Changing", ("edit", {"path": "target.txt", "oldString": "old", "newString": "new"})
        return "Value updated", None
    if users[-1] == "Resume":
        return ("Remembered" if "Modify target" in users else "Forgot"), None
    if users[-1] == "Fresh":
        return ("Clean" if len(users) == 1 else "Leaked"), None
    if users[-1].startswith("Review "):
        if not tools:
            return "Checking", ("read", {"path": users[-1].removeprefix("Review ")})
        return ("Checked" if "+new" in str(tools[-1]) else f"Missing patch: {tools[-1]}"), None
    if users[-1] == "Pause" and tools:
        if len(tools) > 1:
            return "Unexpected completion", None
        return "Running", ("shell", {
            "command": "printf started > running.txt && sleep 1 && printf late >> running.txt",
        })
    if users[-1] == "Pause" or (len(tools) == 1 and users[0] == "Modify target"):
        return "Question", ("question", {"questions": [{
            "header": "Confirm", "question": "Proceed?",
            "options": [{"label": "Yes", "description": "Continue"}],
        }]})
    if "Inspect target independently" in users[0]:
        if not tools:
            time.sleep(0.20)  # Parent must wait for a background job.
            return "Inspecting", ("read", {"path": "target.txt"})
        return "Peer checked", None
    if "Peer checked" in json.dumps(messages):
        return "Reviewed", None
    if not tools:
        return "Reading", ("read", {"path": "target.txt"})
    if len(tools) == 2:
        return "Editing", ("edit", {"path": "target.txt", "oldString": "old", "newString": "new"})
    if len(tools) == 3:
        return "Delegating", ("subagent", {
            "agent": "explore", "prompt": "Inspect target independently", "description": "Check changed target",
        })
    return "Waiting for peer", None


class Model(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        if self.path != "/v1/chat/completions":
            return self.send_error(404)
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.calls.append(data)
        if data["messages"][-1]["content"] == "Refused":
            return self.send_error(401, "private response")
        index = len(self.server.calls)
        text, tool = answer(data["messages"])
        delta = {"role": "assistant", "content": text}
        if tool:
            name, args = tool
            delta["tool_calls"] = [{
                "index": 0, "id": f"call_{index}", "type": "function",
                "function": {"name": name, "arguments": json.dumps(args)},
            }]
        events = []
        for value, reason in ((delta, None), ({}, "tool_calls" if tool else "stop")):
            event = {
                "id": f"chatcmpl-{index}", "model": "stub", "object": "chat.completion.chunk",
                "created": 123456, "choices": [{"delta": value, "index": 0, "finish_reason": reason}],
            }
            events.append(f"data: {json.dumps(event)}\n\n")
        body = ("".join(events) + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def test():
    binary = shutil.which(os.getenv("LLMFE_OPENCODE_BIN", "opencode"))
    if not binary:
        raise SystemExit("missing opencode")
    with (
        tempfile.TemporaryDirectory(prefix="llmfe-opencode-") as base,
        ThreadingHTTPServer(("127.0.0.1", 0), Model) as server,
    ):
        home, root = (Path(base, key) for key in ("home", "project"))
        config = home / "config/opencode/opencode.json"
        config.parent.mkdir(parents=True)
        root.mkdir()
        (root / "target.txt").write_text("old\n")
        env = {
            "PATH": os.pathsep.join([str(Path(binary).parent), os.defpath]),
            "LANG": "C.UTF-8",
            "HOME": str(home),
            "NVIM_LOG_FILE": os.devnull,
            "OPENCODE_FIXTURE_KEY": "offline",
            "OPENCODE_DISABLE_MODELS_FETCH": "1",
            "OPENCODE_CONFIG": str(config),
            "NO_PROXY": "127.0.0.1,localhost",
            "PROVIDER": binary,
            "TEST_REPO": str(REPO),
        }
        for key in ("DATA", "STATE", "CONFIG", "CACHE"):
            env["XDG_" + key + "_HOME"] = str(home / key.lower())
        for key in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"):
            env[key] = "http://127.0.0.1:1"
        config.write_text(json.dumps({
            "providers": {"fixture": {
                "name": "Fixture", "env": ["OPENCODE_FIXTURE_KEY"],
                "package": "@opencode/ai/providers/openai-compatible",
                "settings": {"baseURL": f"http://127.0.0.1:{server.server_port}/v1"},
                "models": {"stub": {"name": "Stub", "variants": [{"id": "high"}]}},
            }},
            "model": "fixture/stub",
            "permissions": [
                {"action": "edit", "resource": "*", "effect": "ask"},
                {"action": "read", "resource": "/tmp/llmfe-native-*/changes.patch", "effect": "ask"},
            ],
        }))
        cmd = [
            shutil.which(os.getenv("NVIM", "nvim")), "--headless", "-u", "NONE", "-i", "NONE", "-n",
            "--cmd", "lua vim.opt.rtp:prepend(vim.env.TEST_REPO)",
            "-l", str(REPO / "tests/fixtures/native_opencode.lua"),
        ]
        server.calls = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run(cmd, env=env, cwd=root, timeout=50, check=True)
        finally:
            server.shutdown()
        assert (root / "target.txt").read_text() == "old\n"
        assert any("Peer checked" in json.dumps(call) for call in server.calls)
        assert all(call["model"] == "stub" for call in server.calls)
        print("✓ native OpenCode tools, forms, permissions, subagent, reconnect, resume, cancellation, live review")


if __name__ == "__main__":
    test()
