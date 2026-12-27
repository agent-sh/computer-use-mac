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


init_res = rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})["result"]
check(init_res["serverInfo"]["name"] == "computer-use-mac" and init_res["serverInfo"]["version"] == "1.0.0", "initialize")
tools = rpc("tools/list", {})["result"]["tools"]
expected_tools = {
    "doctor", "list_apps", "list_windows", "focused_window", "get_app_state", "get_tree_page",
    "screenshot", "ocr", "wait_for", "activate_window", "move_window", "resize_window",
    "manage_window", "manage_app", "perform_action", "set_value", "invoke_menu", "clipboard",
    "click", "drag", "scroll", "type_text", "press_key", "run_batch",
}
check({t["name"] for t in tools} == expected_tools and len(tools) == 24, f"{len(tools)} tools")
annotation_keys = {"readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"}
check(all(annotation_keys <= set(t.get("annotations", {})) for t in tools), "every tool declares all 4 MCP ToolAnnotations")
tools_by_name = {t["name"]: t for t in tools}
state_props = tools_by_name["get_app_state"]["inputSchema"]["properties"]
check(
    {"max_size", "max_width", "max_height", "format", "quality", "diff_against", "interactive_only", "tree_detail", "max_nodes", "max_depth", "max_tree_bytes", "annotate", "screenshot_file_path"} <= set(state_props),
    "get_app_state schema includes tree, diff, annotation, and screenshot params",
)
check("include_hidden" in tools_by_name["list_windows"]["inputSchema"]["properties"], "list_windows schema includes include_hidden")
check({"delivery", "expect_bounds", "modifiers", "hover", "role", "name", "text", "states", "element_identifier", "screenshot_after", "include_tree"} <= set(tools_by_name["click"]["inputSchema"]["properties"]), "click schema includes delivery, expect_bounds, selectors, and observeAfter")
check({"paste_fallback", "delivery", "role", "name", "states", "screenshot_after", "include_tree"} <= set(tools_by_name["type_text"]["inputSchema"]["properties"]), "type_text schema includes paste_fallback, delivery, and selectors")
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
refused("click_count must be between 1 and 10", "click", x=1, y=1, click_count=0)
refused("click_count must be between 1 and 10", "click", x=1, y=1, click_count=11)
refused("between -1000000 and 1000000", "click", x=2000000, y=1)
refused("start_x is missing", "drag", start_y=1, end_x=1, end_y=1)
refused("between -1000000 and 1000000", "drag", start_x=2000000, start_y=0, end_x=0, end_y=0)
refused("must be a number", "drag", start_x=-1e308, start_y=0, end_x=1e308, end_y=0)
refused("value is missing", "set_value", element_index=0)
refused("value must be a string", "set_value", element_index=0, value=5)
refused("above 0", "resize_window", window_id=1, width=0, height=5)
refused("height must be an integer", "resize_window", window_id=1, width=5, height=1.5)
refused("Give direction", "scroll", x=1, y=1)
refused("not both", "scroll", pixels=1, direction="up")
refused("dangerous system shortcut", "press_key", key="cmd+ctrl+q")
refused("dangerous system shortcut", "press_key", key="cmd+shift+q")
refused("dangerous system shortcut", "press_key", key="cmd+option+esc")
refused("dangerous system shortcut", "press_key", key="cmd++ctrl+q")
refused("dangerous system shortcut", "press_key", key="cmd+alt+shift+esc")
refused("must be a number", "screenshot", full_screen=True, region={"x": True, "y": 0, "width": 10, "height": 10})
refused("unknown argument", "screenshot", full_screen=True, region={"x": 0, "y": 0, "width": 10, "height": 10, "extra": 1})
refused("relative needs a window", "screenshot", full_screen=True, region={"x": 0, "y": 0, "width": 10, "height": 10}, relative=True)
refused("1 to 100", "run_batch", steps=[])
refused("Nothing was run", "run_batch", steps=[{"sleep_ms": 1}, {"tool": "doctor", "args": 1}])
got = call("run_batch", steps=[{"tool": "doctor"}, {"sleep_ms": 20}, {"tool": "nothing"}, {"tool": "doctor"}])
batch = got["structuredContent"]
check(got["isError"] and batch["completed_steps"] == 3 and batch["total_steps"] == 4 and batch["elapsed_ms"] >= 20, "a batch stops at the first error")
check([(r["action"], r["ok"]) for r in batch["results"]] == [("doctor", True), ("sleep(20ms)", True), ("nothing", False)], "and tells every step")
check(call("run_batch", steps=[{"tool": "list_apps"}], delay_ms=None)["structuredContent"]["ok"], "null is the same as left out")
check(call("run_batch", steps=[{"tool": "doctor"}, {"tool": "list_apps", "args": {"element_index": None}}])["structuredContent"]["ok"], "NSNull element_index in batch does not inject snapshot_id")
check(all({"name", "pid", "command"} <= a.keys() for a in call("list_apps")["structuredContent"]["apps"]), "apps have a name, a pid and a command")

# CLI contract checks (TCC-free)
ver_run = subprocess.run([sys.argv[1], "--version"], capture_output=True, text=True, timeout=5)
check(ver_run.returncode == 0 and "1.0.0" in ver_run.stdout, "CLI --version reports 1.0.0")
help_run = subprocess.run([sys.argv[1], "--help"], capture_output=True, text=True, timeout=5)
check(help_run.returncode == 0 and "doctor" in help_run.stdout and "screenshot" in help_run.stdout, "CLI --help prints usage")
doc_run = subprocess.run([sys.argv[1], "doctor", "--no-tcc"], capture_output=True, text=True, timeout=5)
doc_json = json.loads(doc_run.stdout)
check(doc_run.returncode == 0 and doc_json.get("version") == "1.0.0" and doc_json.get("readiness") == "tcc_skipped", "CLI doctor --no-tcc succeeds without TCC")
bad_cli = subprocess.run([sys.argv[1], "doctor", "--unknown-flag"], capture_output=True, text=True, timeout=5)
check(bad_cli.returncode == 2, "CLI exits with code 2 on unknown flag")
bad_cmd = subprocess.run([sys.argv[1], "not-a-command"], capture_output=True, text=True, timeout=5)
check(bad_cmd.returncode == 2, "CLI exits with code 2 on unknown subcommand")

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
check(all("state" in w for w in windows), "list_windows entries report state")
all_windows = call("list_windows", include_hidden=True)["structuredContent"]["windows"]
check(len(all_windows) >= len(windows), "list_windows include_hidden=True includes at least all on-screen windows")
front = next((w for w in windows if w["focused"]), None)
behind = next((w for w in windows if not w["focused"]), None)
if front:
    refused("Nothing was sent", "click", window_id=front["window_id"], x=-99999, y=-99999)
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
    full_state = call("get_app_state", window_id=front["window_id"], tree_detail="full")["structuredContent"]
    full_tree = full_state["accessibility_tree"]
    if full_tree:
        check(all({"object_ref", "depth", "description", "child_count"} <= set(n) for n in full_tree), "full tree nodes include object_ref, depth, description, and child_count")
    page_res = call("get_tree_page", snapshot_id=full_state["snapshot_id"], offset=0, limit=5)["structuredContent"]
    check(page_res["snapshot_id"] == full_state["snapshot_id"] and len(page_res["nodes"]) <= 5, "get_tree_page pages cached snapshot")
    diff_res = call("get_app_state", window_id=front["window_id"], diff_against=full_state["snapshot_id"])["structuredContent"]
    check("diff" in diff_res and diff_res["diff"]["from_snapshot_id"] == full_state["snapshot_id"], "get_app_state diff_against returns structural delta")
    fw_res = call("focused_window")["structuredContent"]
    check(fw_res["backend"] == "macos" and fw_res["window"] is not None, "focused_window returns focused window")
behind_windows = [w for w in call("list_windows")["structuredContent"]["windows"] if not w["focused"]]
behind = None
for cand in behind_windows:
    got_behind = call("get_app_state", window_id=cand["window_id"])
    if "structuredContent" in got_behind:
        behind = cand
        state = got_behind["structuredContent"]
        check(state["window_id"] == behind["window_id"] and not state["window_context"]["focused"], "a window behind can be read")
        refused("Nothing was sent", "type_text", text="", window_id=behind["window_id"])
        break
if allowed["screen_recording"]:
    for args, cropped in [({}, False)] + [({"window_id": w["window_id"], "max_size": 400}, True) for w in (front, behind) if w]:
        shot = call("screenshot", **args)
        facts = shot["structuredContent"]
        check(shot["content"][0]["type"] == "image" and facts["cropped_to_window"] == cropped and facts["width"] > 0, f"a picture, {facts['width']}x{facts['height']}")
    if front:
        state_shot = call("get_app_state", window_id=front["window_id"], include_screenshot=True, format="png", max_size=200)
        ss = state_shot["structuredContent"].get("screenshot", {})
        check(not state_shot.get("isError") and ss.get("format") == "png" and ss.get("width", 999) <= 200, "get_app_state accepts screenshot sizing params")
p.stdin.close()
check(p.wait(5) == 0, "it ends with its client")
