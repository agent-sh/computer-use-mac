"""Talk to the server as an agent would. Reads only: it prints what kinds of things are in the focused window, not their words."""

import collections
import json
import subprocess
import sys
import time

p = subprocess.Popen([sys.argv[1], "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
seq = 0


def rpc(method, params):
    global seq
    seq += 1
    print(json.dumps({"jsonrpc": "2.0", "id": seq, "method": method, "params": params}), file=p.stdin, flush=True)
    got = json.loads(p.stdout.readline())
    assert got["id"] == seq, got
    return got


def call(name, **args):
    return rpc("tools/call", {"name": name, "arguments": args})["result"]


def check(ok, what):
    print("ok  " if ok else "FAIL", what)
    if not ok:
        sys.exit(1)


check(rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})["result"]["serverInfo"]["name"] == "computer-use-mac", "initialize")
tools = rpc("tools/list", {})["result"]["tools"]
check({t["name"] for t in tools} == {
    "doctor", "list_apps", "list_windows", "get_app_state", "screenshot", "activate_window", "move_window", "resize_window", "click", "drag",
    "perform_action", "set_value", "type_text", "press_key", "scroll", "run_batch",
}, f"{len(tools)} tools")
check("error" in rpc("nothing", {}), "an unknown method is an error")


def pause(server, n):
    params = {"name": "run_batch", "arguments": {"steps": [{"sleep_ms": 30000}]}}
    print(json.dumps({"jsonrpc": "2.0", "id": n, "method": "tools/call", "params": params}), file=server.stdin, flush=True)
    time.sleep(0.2)


# A client can stop a call. These only wait, so there is nothing to undo.
pause(p, "wait")
print(json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": "wait"}}), file=p.stdin, flush=True)
began = time.monotonic()
rpc("ping", {})
check(time.monotonic() - began < 5, "a cancelled batch ends at once and gets no answer")
left = subprocess.Popen([sys.argv[1], "mcp"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
pause(left, 1)
left.stdin.close()
check(left.wait(5) == 0, "a batch ends with its client, and so does the server")
check(call("nothing").get("isError"), "an unknown tool is an error")
check(call("click", element_index=0, snapshot_id="old").get("isError"), "an old snapshot is refused")


gone = subprocess.Popen([sys.argv[1], "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
gone.stdout.close()
print(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}), file=gone.stdin, flush=True)
check(gone.wait(5) == 0, "it ends quietly when nobody reads its answers")


def refused(what, name, **args):
    got = call(name, **args)
    check(got.get("isError") and what in got["content"][0]["text"], f"{name} {args} is refused: {got['content'][0]['text']}")


# None of these can send anything, whatever the permissions are.
refused("button must be", "click", x=1, y=1, button="side")
refused("Unknown argument", "click", x=1, y=1, title="a")
refused("start_x is missing", "drag", start_y=1, end_x=1, end_y=1)
refused("value is missing", "set_value", element_index=0)
refused("value must be a string", "set_value", element_index=0, value=5)
refused("above 0", "resize_window", window_id=1, width=0, height=5)
refused("height must be an integer", "resize_window", window_id=1, width=5, height=1.5)
refused("Give direction", "scroll", x=1, y=1)
refused("not both", "scroll", pixels=1, direction="up")
refused("1 to 100", "run_batch", steps=[])
refused("Nothing was run", "run_batch", steps=[{"sleep_ms": 1}, {"tool": "doctor", "args": 1}])
got = call("run_batch", steps=[{"tool": "doctor"}, {"sleep_ms": 20}, {"tool": "nothing"}, {"tool": "doctor"}])
batch = got["structuredContent"]
check(got["isError"] and batch["completed_steps"] == 3 and batch["total_steps"] == 4 and batch["elapsed_ms"] >= 20, "a batch stops at the first error")
check([(r["action"], r["ok"]) for r in batch["results"]] == [("doctor", True), ("sleep(20ms)", True), ("nothing", False)], "and tells every step")
check(call("run_batch", steps=[{"tool": "list_apps"}], delay_ms=None)["structuredContent"]["ok"], "null is the same as left out")
check(all({"name", "pid", "command"} <= a.keys() for a in call("list_apps")["structuredContent"]["apps"]), "apps have a name, a pid and a command")

allowed = call("doctor")["structuredContent"]
print("    ", allowed)
if not allowed["screen_recording"]:
    refused("Screen Recording is not allowed", "screenshot")
if not allowed["accessibility"]:
    for name, args in {
        "list_windows": {}, "get_app_state": {}, "activate_window": {"window_id": 1}, "move_window": {"window_id": 1, "x": 0, "y": 0}, "resize_window": {"window_id": 1, "width": 9, "height": 9},
        "click": {"element_index": 0}, "drag": {"start_x": 0, "start_y": 0, "end_x": 0, "end_y": 0}, "perform_action": {"element_index": 0}, "set_value": {"element_index": 0, "value": ""},
        "type_text": {"text": ""}, "press_key": {"key": "nothing"}, "scroll": {"pixels": 0},
    }.items():
        refused("Accessibility is not allowed", name, **args)
    p.stdin.close()
    check(p.wait(5) == 0, "it ends with its client")
    print("     Accessibility is not allowed here, so no window was read")
    sys.exit(0)

refused("Nothing was sent", "type_text", text="", window_id=1)
refused("Nothing was sent", "press_key", key="nothing", window_id=1)
time.sleep(0.5)
began = time.monotonic()
windows = call("list_windows")["structuredContent"]["windows"]
print("    ", len(windows), "windows in", round((time.monotonic() - began) * 1000), "ms")
front = next((w for w in windows if w["focused"]), None)
behind = next((w for w in windows if not w["focused"]), None)
if front:
    for _ in range(2):  # the first look wakes a browser's page
        began = time.monotonic()
        got = call("get_app_state")
        check("structuredContent" in got, f"the focused window can be read {got['content'][0]['text'] if got.get('isError') else ''}")
        state = got["structuredContent"]
        took = time.monotonic() - began
        time.sleep(1)
    tree = state["accessibility_tree"]
    print("    ", front["app"], round(took * 1000), "ms", dict(collections.Counter(n["role"] for n in tree)), "typing:", state.get("typing"))
    check(any("press" in n.get("actions", []) for n in tree), "controls tell their actions")
if behind:
    state = call("get_app_state", window_id=behind["window_id"])["structuredContent"]
    check(state["window_id"] == behind["window_id"] and not state["window_context"]["focused"], "a window behind can be read")
    refused("Nothing was sent", "type_text", text="", window_id=behind["window_id"])
if allowed["screen_recording"]:
    for args, cropped in [({}, False)] + [({"window_id": w["window_id"], "max_size": 400}, True) for w in (front, behind) if w]:
        shot = call("screenshot", **args)
        facts = shot["structuredContent"]
        check(shot["content"][0]["type"] == "image" and facts["cropped_to_window"] == cropped and facts["width"] > 0, f"a picture, {facts['width']}x{facts['height']}")
p.stdin.close()
check(p.wait(5) == 0, "it ends with its client")
