#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path

argv = sys.argv
assert "NVIM" not in os.environ and "NVIM_LISTEN_ADDRESS" not in os.environ
kind = os.path.basename(argv[0]).split(".")[0]
sid = "bbbbbbbb-1234-1234-1234-bbbbbbbbbbbb"
answer = {"edits": [{"target": "file_1", "before": "hi", "after": "bye"}]}
payload = json.dumps(answer)
catalog = os.getenv("LLMFE_CATALOG") == "1"
failure = os.getenv("LLMFE_FAILURE")
if kind in ("pi", "claude") and catalog:
    assert "--system-prompt" not in argv and "--system-prompt-file" not in argv
    assert "--no-session" in argv or "--no-session-persistence" in argv
elif kind in ("pi", "claude"):
    flag = "--system-prompt" if kind == "pi" else "--system-prompt-file"
    instructions = Path(argv[argv.index(flag) + 1]).read_text()
    assert instructions == "edits" or instructions.endswith("end of instructions")
if kind == "pi":
    assert all(flag in argv for flag in ("--no-mcp", "--no-tools", "--no-extensions", "--no-context-files"))
    assert argv[argv.index("--mode") + 1] == "rpc"
    if catalog:
        assert "--provider" not in argv and "--model" not in argv
    elif failure:
        assert argv[argv.index("--provider") + 1] == "example"
        assert argv[argv.index("--model") + 1] == "test"
        assert argv[argv.index("--thinking") + 1] == "low"
elif kind == "claude":
    assert "--model" not in argv
    assert "--include-partial-messages" in argv
    assert "--tools=" in argv and "--strict-mcp-config" in argv and "--safe-mode" in argv
    assert ("--json-schema" in argv) != catalog and "--input-format" in argv and "--output-format" in argv
elif kind == "gemini":
    assert "--acp" in argv and "--admin-policy" in argv and "--allowed-mcp-server-names" in argv
    assert 'decision = "deny"' in open(argv[argv.index("--admin-policy") + 1]).read()
else:
    sys.exit(2)


def send(**obj):
    print(json.dumps(obj), flush=True)


def rpc(result):
    send(id=m["id"], jsonrpc="2.0", result=result)


def acp_chunk(sender, text):
    send(
        jsonrpc="2.0",
        method="session/update",
        params={
            "sessionId": sid,
            "update": {
                "sessionUpdate": sender + "_message_chunk",
                "content": {"type": "text", "text": text},
            },
        },
    )


replaying = False
selected = False
history = Path("synthetic-prompt.txt")
for line in sys.stdin:
    m = json.loads(line)
    if catalog:
        assert m.get("type") in (
            "control_request", "get_state", "get_available_models", "get_available_thinking_levels",
        ) or m.get("method") in ("initialize", "session/new")
        if failure == "auth" and kind == "pi":
            send(type="response", command=m["type"], id=m["id"], success=False, error="401 hidden")
            continue
        if failure and kind == "claude":
            send(type="control_response", response={
                "subtype": "error", "request_id": m["request_id"], "error": "authentication_failed",
            })
            continue
        if failure and m.get("method") == "session/new":
            send(id=m["id"], jsonrpc="2.0", error={"code": -32000, "message": "hidden"})
            continue
    if kind == "pi":
        command = m["type"]
        if command == "compact" and m.get("customInstructions", "").endswith("[]"):
            send(
                type="response",
                command=command,
                success=False,
                error="Nothing to compact (session too small)",
                id=m["id"],
            )
            continue
        data = {
            "get_state": {
                "sessionId": sid,
                "model": {"provider": "example", "id": "test"},
                "thinkingLevel": "low",
            },
            "get_available_thinking_levels": {"levels": ["low", "high"]},
            "get_available_models": {"models": [
                {"provider": "example", "id": "test", "name": "Model", "reasoning": True,
                 "thinkingLevelMap": {"medium": None, "xhigh": "xhigh"}, "headers": {"secret": "hidden"}},
                {"provider": "other", "id": "test", "name": "Model", "reasoning": False},
                {"provider": "gateway", "id": "example/test", "reasoning": True,
                 "thinkingLevelMap": {"medium": None, "xhigh": "xhigh", "max": "max"}},
            ]},
            "compact": {"summary": "summary"},
            "prompt": {"disposition": "started"},
        }
        if failure == "empty":
            data["get_state"]["model"] = {"provider": "unknown", "id": "unknown"}
            data["get_available_models"]["models"] = []
        elif failure == "route":
            data["get_state"]["model"] = {"provider": "gateway", "id": "example/test"}
        elif failure == "signed-out":
            data["get_available_models"]["models"].pop(0)
        elif failure == "removed":
            data["get_available_models"]["models"][0]["id"] = "other"
        elif failure == "effort":
            data["get_available_thinking_levels"]["levels"] = ["high"]
        if command == "prompt":
            assert failure not in ("route", "signed-out", "removed", "effort")
            send(type="message_update", assistantMessageEvent={"type": "text_delta", "delta": "stale"})
        send(type="response", command=command, success=True, data=data.get(command, {}), id=m["id"])
        if command == "prompt":
            if failure:
                message = "401 hidden" if failure == "auth" else "Connection error. hidden"
                send(type="message_end", message={
                    "role": "assistant", "stopReason": "error", "content": [], "errorMessage": message,
                })
                send(type="agent_settled")
                continue
            for event, delta in [
                ("thinking_delta", "private"),
                ("text_delta", payload[:3]),
                ("text_delta", payload[3:]),
            ]:
                send(type="message_update", assistantMessageEvent={"type": event, "delta": delta})
            send(
                type="message_end",
                message={
                    "role": "assistant",
                    "stopReason": "stop",
                    "content": [{"type": "text", "text": payload}],
                },
            )
            send(type="agent_end", messages=[], willRetry=False)
            send(type="agent_settled")
    elif kind == "claude":
        if m["type"] == "control_request" and m["request"]["subtype"] == "set_model":
            assert not catalog and not selected and m["request"]["model"] == "sonnet"
            selected = True
            send(type="control_response", response={
                "subtype": "success",
                "request_id": m["request_id"],
                "response": {"model": "other" if failure == "changed" else "claude-sonnet-4-6"},
            })
        elif m["type"] == "control_request":
            send(
                type="control_response",
                response={
                    "subtype": "success",
                    "request_id": m["request_id"],
                    "response": {
                        "models": [
                            {
                                "value": "sonnet",
                                "resolvedModel": "claude-sonnet-4-6",
                                "supportsEffort": True,
                                "supportedEffortLevels": ["low", "high"],
                            },
                            {"value": "default", "supportsEffort": False},
                        ]
                    },
                },
            )
        elif not selected or failure == "changed":
            sys.exit(9)
        elif failure == "rerouted":
            send(type="assistant", message={"model": "claude-sonnet-4-5"}, session_id=sid)
            send(type="result", subtype="success", structured_output=answer, session_id=sid)
        elif failure:
            error = "authentication_failed" if failure == "auth" else "model_not_found"
            send(type="assistant", error=error, session_id=sid)
            send(type="result", is_error=True, errors=["hidden"], session_id=sid)
        elif m["message"]["content"].startswith("/compact"):
            send(type="system", subtype="compact_boundary", session_id=sid)
            send(type="result", subtype="success", result="summary", session_id=sid)
        else:
            send(
                type="system",
                subtype="init",
                tools=["StructuredOutput"],
                session_id=sid,
                model="claude-sonnet-4-6",
            )

            def stream(event, **extra):
                send(type="stream_event", session_id=sid, event=event, **extra)

            stream(dict(type="message_start"))
            for index, (block, deltas) in enumerate([
                (dict(type="text"), [dict(type="text_delta", text="progress")]),
                (dict(type="thinking"), [dict(type="thinking_delta", thinking="private")]),
                (dict(type="tool_use", name="unrelated"), [dict(type="input_json_delta", partial_json="private")]),
                (dict(type="tool_use", name="StructuredOutput"), [
                    dict(type="input_json_delta", partial_json=payload[:3]),
                    dict(type="input_json_delta", partial_json=payload[3:]),
                ]),
            ]):
                stream(dict(type="content_block_start", index=index, content_block=block))
                for delta in deltas:
                    send(
                        type="stream_event",
                        session_id="stale",
                        event=dict(type="content_block_delta", index=index, delta=delta),
                    )
                    stream(dict(type="content_block_delta", index=index, delta=delta), parent_tool_use_id="child")
                    stream(dict(type="content_block_delta", index=index, delta=delta))
                stream(dict(type="content_block_stop", index=index))
            send(type="result", subtype="success", structured_output=answer, session_id=sid)
    elif m["method"] == "initialize":
        assert not m["params"]["clientCapabilities"].get("terminal")
        rpc(
            {
                "protocolVersion": 1,
                "agentInfo": {"name": "gemini-cli", "version": "0.41.2"},
                "agentCapabilities": {"loadSession": True},
            }
        )
    elif m["method"] in ("session/new", "session/load"):
        replaying = m["method"] == "session/load"
        if replaying:
            acp_chunk("user", history.read_text())
        else:
            assert not history.exists()
        rpc(
            {
                "sessionId": sid,
                "models": {"currentModelId": "gemini", "availableModels": [{"modelId": "gemini"}]},
            }
        )
        if replaying:
            acp_chunk("agent", '{"edits":[]}')
    elif m["method"] == "session/set_model":
        assert replaying and m["params"]["modelId"] == "gemini"
        replaying = False
        rpc({})
    elif m["method"] == "session/prompt":
        assert not replaying
        if failure:
            code = 401 if failure == "auth" else 429
            send(id=m["id"], jsonrpc="2.0", error={"code": code, "message": "hidden"})
            continue
        prompt = m["params"]["prompt"][0]["text"]
        assert prompt.startswith("project instruction λ\n" * 8000 + "end of instructions\n")
        history.write_text(prompt)
        if prompt.endswith("large"):
            before, after = payload.split("bye")
            acp_chunk("agent", before)
            for _ in range(256):
                acp_chunk("agent", "x" * 65536)
            acp_chunk("agent", "bye" + after)
        else:
            for chunk in (payload[:2], payload[2:]):
                acp_chunk("agent", chunk)
        rpc({"stopReason": "end_turn"})
