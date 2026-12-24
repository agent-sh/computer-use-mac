"""Read a long page both ways. Its window is beyond the edge of the screen."""

import json
import subprocess
import sys
import time

page = subprocess.Popen([sys.argv[2]], stdout=subprocess.PIPE, text=True)
server = subprocess.Popen([sys.argv[1], "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def look(**args):
    began = time.monotonic()
    print(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "get_app_state", "arguments": args}}), file=server.stdin, flush=True)
    got = json.loads(server.stdout.readline())["result"]
    assert "structuredContent" in got, got["content"][0]["text"]
    return got["structuredContent"], round((time.monotonic() - began) * 1000)


def check(ok, what):
    print("ok  " if ok else "FAIL", what)
    if not ok:
        raise SystemExit(1)


try:
    wid = int(page.stdout.readline())
    until = time.monotonic() + 10
    while len(look(window_id=wid)[0]["accessibility_tree"]) < 10 and time.monotonic() < until:
        time.sleep(0.2)  # WebKit describes a page only a while after somebody asks
    all_, slow = min((look(window_id=wid) for _ in range(3)), key=lambda got: got[1])
    seen, fast = min((look(window_id=wid, visible_only=True) for _ in range(3)), key=lambda got: got[1])
    print("     walked", len(all_["accessibility_tree"]), "in", slow, "ms, asked", len(seen["accessibility_tree"]), "in", fast, "ms")
    tree = seen["accessibility_tree"]
    names = [n["name"] for n in tree]
    shown = {n["name"] for n in tree if "showing" in n["states"]}
    print("    ", [(n["role"], n["name"], n["states"], n.get("parent_index")) for n in tree if n["role"] not in ("link", "button", "heading")])
    check({"Top", "Search", "link 1", "button 1", "Part 1"} <= shown, "what is on screen is there")
    check({"Tab one", "Tab two", "Red", "Copy", "Ruler", "Folder"} <= shown, "tabs, options, menus and trees too")
    inner = next((n for n in tree if n["name"] == "Inner"), {})
    check(inner.get("parent_index", 0) != 0 and tree[inner["parent_index"]]["role"] == "document web", "and what is in a frame, below its own page")
    listed = {n["name"] for n in all_["accessibility_tree"] if n["role"] not in ("label", "image", "document web")}
    check(listed <= shown, f"nothing on screen is missing {listed - shown}")
    typing = {k: tree[v]["name"] for k, v in seen["typing"].items() if k == "target"}
    check(typing == {"target": "Search"}, f"words go to the field on screen {typing}")
    check("link 1400" not in names, "what is out of sight is not")
    check({"Comment", "Editor", "Secret"} <= set(names) and not {"Comment", "Editor", "Secret"} & shown, "but its text fields are, and say so")
    check(len(names) == len({(n["role"], n["name"], json.dumps(n["bounds"])) for n in tree}), "nothing is listed twice")
    check(not seen["accessibility_tree_truncated"], "nothing was cut")
    check(all("press" in n["actions"] for n in tree if n["role"] == "button"), "buttons tell their actions")
finally:
    page.kill()
    server.kill()
