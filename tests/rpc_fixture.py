"""Local NDJSON fixtures. No installed agents, API credentials or network."""

import json
import os
import sys


def send(message):
    print(json.dumps(message, ensure_ascii=False), flush=True)


mode = sys.argv[1]
if mode == "echo":
    for line in sys.stdin:
        send(json.loads(line))
elif mode == "malformed":
    print("bad frame", flush=True)
elif mode == "opencode":
    assert sys.argv[-5:] == ["--stdio", "--hostname", "127.0.0.1", "--port", "0"]
    assert os.environ["OPENCODE_PASSWORD"] not in sys.argv
    assert json.loads(os.environ["OPENCODE_CONFIG_CONTENT"])["permissions"][-1]["effect"] == "deny"
    send({"url": "http://127.0.0.1:45551"})
    sys.stdin.read()
elif mode == "codex":
    features = {sys.argv[i + 1]: False for i, arg in enumerate(sys.argv) if arg == "--disable"}
    assert "hooks" in features and "shell_tool" in features and "plugins" in features
    assert "multi_agent" not in features and "multi_agent_v2" in features
    assert "agents.enabled=false" in {sys.argv[i + 1] for i, arg in enumerate(sys.argv) if arg == "-c"}
    initialized = False
    tid = "codex-test"
    sequence = 0
    injected = 0
    scenario = sys.argv[2]
    defaults = scenario in ("inherit", "standard", "fast-default")
    priority = scenario in ("priority", "mismatch", "fast-default")
    tiers = [{"id": "priority", "name": "Fast"}] if priority else []
    if scenario == "conflicting":
        tiers = [{"id": "default", "name": "Standard"}]
    tier = "priority" if priority or scenario == "additionalSpeedTiers" else None
    returned = "default" if scenario == "mismatch" else "priority" if defaults else tier

    def event(method, **params):
        send({"method": method, "params": {"threadId": tid, **params}})

    def complete(turn, status="completed"):
        event("turn/completed", turn={"id": turn, "status": status, "items": []})

    for line in sys.stdin:
        msg = json.loads(line)
        method, p = msg["method"], msg["params"]

        def reply(**result):
            send({"id": msg["id"], "result": result})

        if method == "initialize":
            assert not initialized
            reply()
        elif method == "initialized":
            initialized = True
        elif method == "config/read":
            assert initialized
            if scenario == "agents-v2":
                features["multi_agent_v2"] = True
            reply(
                config={
                    "features": features,
                    "agents": {} if scenario == "agents-missing" else {"enabled": scenario == "agents-enabled"},
                    "sandbox_mode": "read-only",
                    "approval_policy": "never",
                    "web_search": "disabled",
                    "mcp_servers": {"test": {}},
                    "project_doc_max_bytes": 0,
                }
            )
        elif method == "account/read":
            assert p == {"refreshToken": False}
            reply(account={"type": "apiKey"}, requiresOpenaiAuth=True)
        elif method == "model/list":
            assert scenario not in ("inherit", "standard")
            if "cursor" not in p:
                reply(data=[], nextCursor="next")
            else:
                reply(
                    data=[
                        {
                            "id": "fixture",
                            "model": "fixture",
                            "isDefault": True,
                            "serviceTiers": tiers,
                            "additionalSpeedTiers": ["fast"]
                            if scenario in ("additionalSpeedTiers", "conflicting")
                            else [],
                            "supportedReasoningEfforts": [{"reasoningEffort": "high"}],
                        }
                    ]
                )
        elif method in ("thread/start", "thread/resume"):
            assert p.get("serviceTier") == tier
            assert p["sandbox"] == "read-only" and p["approvalPolicy"] == "never"
            assert p["config"]["mcp_servers.test.enabled"] is False
            assert p["developerInstructions"] == "json" and p["cwd"] == os.getcwd()
            if p.get("threadId") == "missing":
                send({"id": msg["id"], "error": {"message": "Thread not found"}})
                continue
            if method == "thread/resume":
                assert p["threadId"] == tid
                sequence = 10
            reply(
                thread={"id": tid},
                model="fixture",
                modelProvider="openai",
                serviceTier=returned,
                cwd=os.getcwd(),
                approvalPolicy="never",
                sandbox={"type": "readOnly", "networkAccess": "unsafe" in sys.argv},
            )
        elif method == "turn/start":
            assert p.get("serviceTier") == tier
            assert p.get("serviceTierForTurn") == ("default" if scenario == "standard" else None)
            assert p.get("model") == (None if scenario in ("inherit", "standard") else "fixture")
            assert p["threadId"] == tid and p.get("effort") == (None if defaults else "high")
            assert p["outputSchema"]["type"] == "object" and p["sandboxPolicy"]["type"] == "readOnly"
            sequence += 1
            turn = str(sequence)
            reply(turn={"id": turn})
            event("turn/started", turn={"id": turn})
            complete("stale")
            if p["input"][0]["text"] == "wait":
                continue
            if p["input"][0]["text"] == "reroute":
                event("model/rerouted", turnId=turn, fromModel="fixture", toModel="alternate")
                continue
            if p["input"][0]["text"] == "rate-limit":
                info = {"httpConnectionFailed": {"httpStatusCode": 429}}
                error = {"message": "private", "codexErrorInfo": info}
                event("error", turnId=turn, error=error, willRetry=True)
                event("turn/completed", turn={"id": turn, "status": "failed", "items": [], "error": error})
                continue
            if p["input"][0]["text"] == "approval":
                send(
                    {
                        "method": "item/commandExecution/requestApproval",
                        "id": 9001,
                        "params": {},
                    }
                )
                continue
            event(
                "item/completed",
                turnId=turn,
                item={"type": "agentMessage", "phase": "commentary", "text": "ignore"},
            )
            output = json.dumps({"sequence": sequence, "pid": os.getpid()})
            event(
                "item/completed",
                turnId=turn,
                item={"type": "agentMessage", "phase": "final_answer", "text": output},
            )
            complete(turn)
            complete(turn)
        elif method == "turn/interrupt":
            reply()
            complete(p["turnId"], "interrupted")
        elif method == "thread/inject_items":
            assert p["items"][0]["content"][0]["text"] == "decisions"
            injected += 1
            reply()
        elif method == "thread/compact/start":
            assert injected == 1
            reply()
            event("turn/started", turn={"id": "c"})
            event("item/completed", item={"type": "contextCompaction"}, turnId="c")
            complete("c")
        else:
            raise ValueError(method)
