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
check({"doctor", "list_windows", "get_app_state", "screenshot", "click", "perform_action", "type_text", "press_key", "scroll"} <= {t["name"] for t in tools}, f"{len(tools)} tools")
check("error" in rpc("nothing", {}), "an unknown method is an error")
check(call("nothing").get("isError"), "an unknown tool is an error")
check(call("click", element_index=0, snapshot_id="old").get("isError"), "an old snapshot is refused")
print("    ", call("doctor")["structuredContent"])
time.sleep(0.5)
began = time.monotonic()
got = call("list_windows")["structuredContent"]
print("    ", len(got["windows"]), "windows in", round((time.monotonic() - began) * 1000), "ms")
front = next((w for w in got["windows"] if w["focused"]), None)
if front:
    for _ in range(2):  # the first look wakes a browser's page
        began = time.monotonic()
        got = call("get_app_state")
        check("structuredContent" in got, f"the focused window can be read {got['content'][0]['text'] if got.get('isError') else ''}")
        state = got["structuredContent"]
        took = time.monotonic() - began
        time.sleep(1)
    print("    ", front["app"], round(took * 1000), "ms", dict(collections.Counter(n["role"] for n in state["accessibility_tree"])), "typing:", state.get("typing"))
p.stdin.close()
check(p.wait(5) == 0, "it ends with its client")
