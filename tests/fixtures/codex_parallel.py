"""Offline Codex app-server. Barriers require two active threads in one process."""

import json
import os
import sys


def send(**message):
    print(json.dumps(message), flush=True)


def event(method, thread, **params):
    send(method=method, params={"threadId": thread, **params})


def complete(thread, status="completed"):
    turn, prompt = active.pop(thread)
    if status == "completed":
        if prompt.startswith("{"):
            request = json.loads(prompt)
            target = request["targets"][0]
            if request["stage"] == "self_review":
                assert threads[thread] == 2
                assert request["files"][0]["scoped"]
                assert request["files"][0]["after"] == request["instruction"]
                text = json.dumps({"edits": [], "findings": []})
            else:
                assert request["stage"] == "generate"
                text = json.dumps({"edits": [dict(
                    target=target["id"], before=target["text"], after=request["instruction"]
                )]})
        else:
            text = json.dumps(dict(pid=os.getpid(), prompt=prompt, thread=thread))
        event("item/agentMessage/delta", thread, turnId="old", itemId="stale", delta="ignored")
        event("item/reasoning/textDelta", thread, turnId=turn, itemId="hidden", delta="private")
        for item, phase, content in [("1", "commentary", "working"), ("2", "final_answer", text)]:
            start = dict(type="agentMessage", id=item, phase=phase)
            event("item/started", thread, turnId=turn, item=start)
            for part in (content[:2], content[2:]):
                event("item/agentMessage/delta", thread, turnId=turn, itemId=item, delta=part)
            event("item/completed", thread, turnId=turn, item=dict(start, text=content))
    else:
        event("item/agentMessage/delta", thread, turnId=turn, itemId="late", delta="ignored")
    event("turn/completed", thread, turn=dict(id=turn, status=status))


features = {sys.argv[i + 1]: False for i, arg in enumerate(sys.argv) if arg == "--disable"}
assert "shell_tool" in features and "hooks" in features
assert "multi_agent" not in features and "multi_agent_v2" in features
assert "agents.enabled=false" in {sys.argv[i + 1] for i, arg in enumerate(sys.argv) if arg == "-c"}
initialized = False
threads, active, ids = {}, {}, set()
for line in sys.stdin:
    msg = json.loads(line)
    method, params = msg["method"], msg["params"]
    if method == "initialized":
        initialized = True
        continue
    assert msg["id"] not in ids
    ids.add(msg["id"])

    def reply(**result):
        send(id=msg["id"], result=result)

    thread = params.get("threadId")
    if method == "initialize":
        assert not initialized
        reply()
    elif method == "config/read":
        assert initialized
        reply(config=dict(features=features, agents={"enabled": False}, sandbox_mode="read-only",
                          approval_policy="never", web_search="disabled", project_doc_max_bytes=0,
                          mcp_servers={"denied": {}}))
    elif method == "model/list":
        reply(data=[dict(id="example", model="example", serviceTiers=[dict(id="priority")],
                         supportedReasoningEfforts=[dict(reasoningEffort="low")])])
    elif method in ("thread/start", "thread/resume"):
        assert params["sandbox"] == "read-only" and params["approvalPolicy"] == "never"
        assert params["config"]["mcp_servers.denied.enabled"] is False
        assert params["serviceTier"] == "priority"
        if method == "thread/start":
            thread = f"{os.getpid()}-{len(threads)}"
        assert thread and thread not in active
        threads[thread] = 0
        reply(thread=dict(id=thread), cwd=params["cwd"], model="example", serviceTier="priority",
              approvalPolicy="never", sandbox=dict(type="readOnly", networkAccess=False))
    elif method == "turn/start":
        assert params["model"] == "example" and params["effort"] == "low"
        assert params["serviceTier"] == "priority" and params["approvalPolicy"] == "never"
        assert params["sandboxPolicy"] == {"type": "readOnly", "networkAccess": False}
        assert thread not in active
        # Turn IDs intentionally collide across threads.
        threads[thread] += 1
        turn = str(threads[thread])
        prompt = params["input"][0]["text"]
        targets = [t["id"] for t in json.loads(prompt)["targets"]] if prompt.startswith("{") else [prompt]
        fields = params["outputSchema"]["properties"]
        assert fields["edits"]["items"]["properties"]["target"]["enum"] == targets
        criteria = fields["verification"]["items"]["properties"]["target"]["enum"]
        assert sorted(criteria) == sorted(["", *targets])
        active[thread] = turn, prompt
        reply(turn=dict(id=turn))
        event("turn/started", thread, turn=dict(id=turn))
        if prompt == "crash":
            break
        if prompt.startswith("{"):
            if len(active) == 4:
                for tid in reversed(list(active)):
                    complete(tid)
        elif prompt in ("first", "second"):
            by_name = {name: tid for tid, (_, name) in active.items()}
            if "first" in by_name and "second" in by_name:
                complete(by_name["second"])
                complete(by_name["first"])
        elif prompt not in ("hold", "stall", "sibling"):
            complete(thread)
    elif method == "turn/interrupt":
        turn, prompt = active[thread]
        assert params["turnId"] == turn
        if prompt == "stall":
            continue
        assert prompt == "hold"
        reply()
        complete(thread, "interrupted")
        for tid, (_, name) in list(active.items()):
            if name == "sibling":
                complete(tid)
    elif method == "thread/inject_items":
        assert thread not in active
        reply()
    elif method == "thread/compact/start":
        reply()
        event("turn/started", thread, turn=dict(id="compact"))
        event("item/completed", thread, turnId="compact", item=dict(type="contextCompaction"))
        event("turn/completed", thread, turn=dict(id="compact", status="completed"))
    else:
        raise ValueError(method)
