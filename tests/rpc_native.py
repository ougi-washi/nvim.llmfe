"""Opt in with python3 -I tests/rpc_native.py [codex|opencode|claude|acp|pi].

Real local CLIs and transports, private temporary homes, synthetic SSE only.
"""

import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REPO = Path(__file__).resolve().parents[1]


def response(queries, edits, verification=(), *, required_targets=(), status="unverified"):
    # Native structured-output clients validate the entire session schema.
    return json.dumps(
        dict(
            queries=queries,
            edits=edits,
            status=status,
            risk="low",
            findings=[],
            required_targets=required_targets,
            assumptions=[],
            questions=[],
            verification=verification,
        )
    )


ANSWER = response([], [dict(target="file_1", before="41", after="42")])


def responses_api(index, answer):
    item = {
        "id": f"msg_{index}",
        "type": "message",
        "role": "assistant",
        "phase": "final_answer",
        "status": "completed",
        "content": [{"type": "output_text", "text": answer}],
    }
    response = {
        "id": f"resp_{index}",
        "status": "completed",
        "output": [item],
        "usage": {"input_tokens": 50, "output_tokens": 5, "total_tokens": 55},
    }
    events = [
        (
            "response.created",
            {"response": dict(response, status="in_progress", output=[])},
        ),
        (
            "response.output_item.added",
            {"item": dict(item, status="in_progress", content=[]), "output_index": 0},
        ),
        (
            "response.output_text.delta",
            {
                "item_id": item["id"],
                "content_index": 0,
                "output_index": 0,
                "delta": answer,
            },
        ),
        ("response.output_item.done", {"item": item, "output_index": 0}),
        ("response.completed", {"response": response}),
    ]
    return "".join(
        f"event: {kind}\ndata: {json.dumps(dict(body, type=kind, sequence_number=i))}\n\n"
        for i, (kind, body) in enumerate(events)
    )


def chat_completions(index, payload, answer, compact):
    reply = answer
    if compact:
        # OpenCode validates section headings in its internal compaction reply.
        text = "\n".join(str(m["content"]) for m in payload["messages"])
        headings = re.findall(r"^#{2,3} .+", text, re.MULTILINE)
        reply = "\n".join(f"{heading}\n- ok" for heading in headings) or "Preserve offline.lua."
    events = [
        {"delta": {"role": "assistant", "content": reply}, "finish_reason": None},
        {"delta": {}, "finish_reason": "stop"},
    ]
    parts = []
    for choice in events:
        data = {
            "id": f"chatcmpl-{index}",
            "created": 12345678,
            "model": "stub",
            "object": "chat.completion.chunk",
            "choices": [dict(choice, index=0)],
        }
        parts.append(f"data: {json.dumps(data)}\n\n")
    return "".join(parts) + "data: [DONE]\n\n"


def messages_api(index, payload, answer):
    usage = {"input_tokens": 45, "output_tokens": 5}
    message = dict(
        id=f"msg_{index}",
        type="message",
        role="assistant",
        model=payload["model"],
        content=[],
        stop_reason=None,
        stop_sequence=None,
        usage=usage,
    )
    structured = any(tool.get("name") == "StructuredOutput" for tool in payload.get("tools", []))
    if structured and index != 3:
        block = dict(type="tool_use", id=f"toolu_{index}", name="StructuredOutput", input={})
        delta = dict(type="input_json_delta", partial_json=answer)
        stop = "tool_use"
    else:
        block = dict(type="text", text="")
        delta = dict(
            type="text_delta",
            text="<summary>Preserve offline.lua.</summary>" if index == 3 else answer,
        )
        stop = "end_turn"
    events = [
        dict(type="message_start", message=message),
        dict(type="content_block_start", index=0, content_block=block),
        dict(type="content_block_delta", index=0, delta=delta),
        dict(type="content_block_stop", index=0),
        dict(
            type="message_delta",
            delta=dict(stop_reason=stop, stop_sequence=None),
            usage=usage,
        ),
        dict(type="message_stop"),
    ]
    return "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events)


def tool_names(tools):
    for tool in tools:
        yield tool.get("name")
        yield from tool_names(tool.get("tools", ()))


class FakeAPI(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        gemini = self.server.route == "/v1beta/models/"
        if (
            not (gemini and self.path.startswith(self.server.route))
            and self.path.partition("?")[0] != self.server.route
        ):
            return self.send_error(404)
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        payload = json.loads(raw)
        tools = payload.get("tools", [])
        if self.server.route == "/v1/responses":
            for item in payload.get("input", []):
                if item.get("type") == "additional_tools":
                    agents = {"collaboration", "spawn_agent", "list_agent_models"}
                    tools.extend(agents.intersection(tool_names(item["tools"])))
        if self.server.route == "/v1/messages":
            tools = [
                t for t in tools if t.get("name") not in ("StructuredOutput", "DeferredToolPlaceholder")
            ]
        if gemini:
            tools = [t for t in tools if t != {"functionDeclarations": []}]
            if ":streamGenerateContent" not in self.path:
                return self.send_error(400)
        self.server.instructions.append(b"targets[].text" in raw)
        if self.server.route == "/v1/responses" and b"targets[].text" in raw:
            self.server.tiers.append(payload.get("service_tier"))
        self.server.projects.append((b"project_alpha" in raw, b"project_beta" in raw))
        self.server.calls.append((bool(tools), b"offline.lua" in raw))
        index = len(self.server.calls)
        answer = self.server.answers.get(index, ANSWER)
        if index in (1, 2):
            self.server.found.append(self.server.value.encode() in raw)
        if gemini:
            data = {
                "candidates": [
                    {
                        "index": 0,
                        "content": {"parts": [{"text": answer}], "role": "model"},
                        "finishReason": "STOP",
                    }
                ],
                "usageMetadata": {
                    "promptTokenCount": 12,
                    "candidatesTokenCount": 4,
                    "totalTokenCount": 16,
                },
            }
            body = "data: " + json.dumps(data) + "\n\n"
        elif self.path == "/v1/responses":
            body = responses_api(index, answer)
        elif self.server.route == "/v1/messages":
            body = messages_api(index, payload, answer)
        else:
            body = chat_completions(index, payload, answer, index == len(self.server.answers) + 1)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(body.encode())))
        self.end_headers()
        self.wfile.write(body.encode())


def test(name):
    binary = shutil.which(os.getenv("LLMFE_" + name.upper() + "_BIN", "gemini" if name == "acp" else name))
    if not binary:
        raise SystemExit(f"missing {name}")
    with (
        tempfile.TemporaryDirectory(prefix="llmfe-native-") as root,
        ThreadingHTTPServer(("127.0.0.1", 0), FakeAPI) as server,
    ):
        source, path, value = [secrets.token_hex(10) for _ in range(3)]
        server.value, server.found = value, []
        query = dict(op="read", path=path, query="", line=1, count=0, offset=0)
        server.answers = {1: response([query], [])}
        if name in ("codex", "opencode"):
            extra = "shared"
            grant = dict(path=extra, line=2, last=2, evidence=source,
                         dependency="shared setting", correction="match dependency")
            server.answers[2] = response([], [], required_targets=[grant], status="blocked")
            # A provider can still send paths despite an ID-constrained schema.
            criteria = [
                dict(target=extra, kind="invariant", requirement="update shared setting",
                     condition="matches dependency", example=source, expected=value),
                dict(target=path, kind="regression", requirement="preserve dependency",
                     condition="dependency stays unchanged", example=value, expected=value),
            ]
            proposal = dict(target="file_2", before=source, after=value)
            server.answers[3] = response([], [proposal], criteria, status="complete")
        else:
            extra = None
            server.answers[2] = response([], [dict(target="file_1", before=source, after=value)])
        turns = len(server.answers)
        server.calls = []
        server.instructions = []
        server.tiers = []
        server.projects = []
        url = f"http://127.0.0.1:{server.server_port}/v1"
        # No inherited authentication, provider configuration or project hooks.
        env = {
            "PATH": os.pathsep.join([str(Path(binary).parent), os.defpath]),
            "LANG": "C.UTF-8",
            "HOME": root,
            "CODEX_HOME": root,
            "XDG_DATA_HOME": root + "/data",
            "XDG_CONFIG_HOME": root + "/config",
            "XDG_CACHE_HOME": root + "/cache",
            "XDG_STATE_HOME": root + "/state",
            "NVIM_LOG_FILE": os.devnull,
            "FIXTURE_API_KEY": "offline",
            "OPENCODE_DISABLE_MODELS_FETCH": "1",
            "ADAPTER": name,
            "GRAPH_SOURCE": source,
            "GRAPH_PATH": path,
            "GRAPH_VALUE": value,
            "NO_PROXY": "127.0.0.1,localhost",
        }
        if extra:
            env["GRAPH_EXTRA"] = extra
        for key in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"):
            env[key] = "http://127.0.0.1:1"
        if os.getenv("LLMFE_NATIVE_DEFAULTS"):
            env["LLMFE_NATIVE_DEFAULTS"] = "1"
        if name == "codex":
            server.route = "/v1/responses"
            Path(root, "config.toml").write_text(
                'model_provider = "fixture"\n[agents]\nenabled = true\n[features]\nmulti_agent_v2 = true\n'
                '[model_providers.fixture]\n'
                f'name = "fixture"\nbase_url = "{url}"\nenv_key = "FIXTURE_API_KEY"\n'
                'wire_api = "responses"\nsupports_websockets = false\n'
            )
        elif name == "pi":
            server.route = "/v1/chat/completions"
            agent = Path(root, ".pi", "agent")
            agent.mkdir(parents=True)
            provider = dict(
                baseUrl=url,
                apiKey="offline",
                api="openai-completions",
                models=[
                    dict(
                        id="stub",
                        name="Stub",
                        contextWindow=32768,
                        maxTokens=2048,
                        reasoning=True,
                    )
                ],
            )
            (agent / "settings.json").write_text(
                json.dumps(
                    {
                        "defaultProvider": "fixture",
                        "defaultModel": "stub",
                        "compaction": {"keepRecentTokens": 1},
                    }
                )
            )
            (agent / "models.json").write_text(json.dumps({"providers": {"fixture": provider}}))
        elif name == "acp":
            server.route = "/v1beta/models/"
            env.update(
                GOOGLE_GEMINI_BASE_URL=url[:-3],
                GEMINI_API_KEY="offline",
                GEMINI_TELEMETRY_ENABLED="false",
            )
            config = Path(root, ".gemini", "settings.json")
            config.parent.mkdir(parents=True)
            settings = {"security": {"auth": {"selectedType": "gemini-api-key"}}}
            if env.get("LLMFE_NATIVE_DEFAULTS"):
                settings["model"] = {"name": "gemini-2.5-flash"}
            config.write_text(json.dumps(settings))
        elif name == "claude":
            server.route = "/v1/messages"
            env.update(
                ANTHROPIC_BASE_URL=url[:-3],
                ANTHROPIC_API_KEY="offline",
                CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
                DISABLE_AUTOUPDATER="1",
                DISABLE_TELEMETRY="1",
                CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY="1",
            )
        else:
            server.route = "/v1/chat/completions"
            provider = {
                "name": "Fixture",
                "env": ["FIXTURE_API_KEY"],
                "package": "@opencode/ai/providers/openai-compatible",
                "settings": {"baseURL": url},
                "models": {"stub": {"name": "Stub", "variants": [{"id": "high"}]}},
            }
            config = Path(root, "config", "opencode", "opencode.json")
            config.parent.mkdir(parents=True)
            config.write_text(json.dumps({"providers": {"fixture": provider}, "model": "fixture/stub"}))
            env["OPENCODE_CONFIG"] = str(config)
        script = REPO / "tests" / "fixtures" / "native.lua"
        env["TEST_REPO"] = str(REPO)
        cmd = [
            shutil.which("nvim"),
            "--headless",
            "-u",
            "NONE",
            "-n",
            "-i",
            "NONE",
            "--cmd",
            "lua vim.opt.rtp:prepend(vim.env.TEST_REPO)",
            "-l",
            str(script),
        ]
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run(cmd, env=env, cwd=root, timeout=55, check=True)
        finally:
            server.shutdown()
        assert server.found == [False, True], server.found
        assert all(server.instructions[:turns]) and server.instructions[-1], (
            name,
            server.instructions,
        )
        if name == "codex" and not env.get("LLMFE_NATIVE_DEFAULTS"):
            assert server.tiers and set(server.tiers) == {"priority"}, server.tiers
        fresh = 2 if name == "acp" else 1
        assert server.projects[-fresh:] == [(False, False)] * fresh, server.projects
        assert server.calls[-fresh:] == [(False, False)] * fresh
        if name != "claude":
            assert all(server.instructions[-3 - fresh :]), (name, server.instructions)
            assert server.projects[-3 - fresh : -fresh] == [
                (False, True),
                (True, False),
                (True, False),
            ], server.projects
            assert not server.calls[-3 - fresh][1], server.calls
        if name == "acp":
            assert server.calls == [(False, False)] * 7, server.calls
            print(
                "ok - Gemini ACP native, 2 turns, A/B/A on one process, restart/resume, missing ID, 0 tools"
            )
            return
        # Pi may split compaction into a prior-turn summary and the active turn.
        counts = {"codex": (8,), "opencode": (8,), "pi": (7, 8), "claude": (5,)}
        assert len(server.calls) in counts[name], server.calls
        assert not any(tools for tools, _ in server.calls), server.calls
        assert server.calls[turns + (2 if name == "opencode" else 0)][1], server.calls
        switching = ", A/B/A on one process" if name != "claude" else ""
        isolation = "no delegation" if name == "codex" else "0 tools"
        print(f"ok - {name} native, {turns} turns + compact{switching}, restart/resume, missing ID, {isolation}")


if __name__ == "__main__":
    for adapter in sys.argv[1:] or ("codex", "opencode"):
        if adapter not in ("codex", "opencode", "claude", "acp", "pi"):
            raise SystemExit("expected codex, opencode, claude, acp or pi")
        test(adapter)
