"""Live end-to-end verification of computer-use-mac against tests/fixture_app.swift.

Runs entirely in background mode (no focus stealing, lossless clipboard save/restore)
and verifies AX tree, diffing, paging, semantic selectors, actions, set_value guards,
menu bar invocation, wait_for, screenshots (region, SoM, max_bytes, file path),
Apple Vision OCR on an AX-blind canvas, manage_window, clipboard, and Streamable HTTP.
"""

from __future__ import annotations

import base64
import json
import os
import socket
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path


def check(ok: bool, msg: str) -> None:
    print(("ok   " if ok else "FAIL ") + msg)
    if not ok:
        raise SystemExit(1)


class MCPClient:
    def __init__(self, binary: str) -> None:
        self.proc = subprocess.Popen(
            [binary, "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.seq = 0

    def rpc(self, method: str, params: dict) -> dict:
        self.seq += 1
        req = {"jsonrpc": "2.0", "id": self.seq, "method": method, "params": params}
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            stderr = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"MCP server closed unexpectedly: {stderr}")
        got = json.loads(line)
        assert got.get("id") == self.seq, got
        return got

    def call(self, _tool: str, **args) -> dict:
        resp = self.rpc("tools/call", {"name": _tool, "arguments": args})
        assert "result" in resp, resp
        return resp["result"]

    def close(self) -> None:
        if self.proc.stdin:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=2)


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def http_req(url: str, method: str = "GET", headers: dict | None = None, body: bytes | None = None) -> tuple[int, dict, bytes]:
    req = urllib.request.Request(url, data=body, headers=headers or {}, method=method)
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status, {k.lower(): v for k, v in resp.headers.items()}, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, {k.lower(): v for k, v in exc.headers.items()}, exc.read()


def wait_for_http(port: int, timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            status, _, _ = http_req(f"http://127.0.0.1:{port}/health")
            if status == 200:
                return
        except Exception:
            pass
        time.sleep(0.05)
    raise TimeoutError(f"HTTP server on port {port} did not become healthy")


def test_streamable_http(binary: str, wid: int, tmpdir: Path) -> None:
    port = free_port()
    token = "e2e-streamable-http-token-42"
    env = os.environ.copy()
    env["COMPUTER_USE_MAC_MCP_TOKEN"] = token
    env.pop("COMPUTER_USE_MAC_MCP_TOKEN_FILE", None)

    http_proc = subprocess.Popen(
        [binary, "mcp", "--listen", f"127.0.0.1:{port}"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    try:
        wait_for_http(port)
        base = f"http://127.0.0.1:{port}"

        st, _, _ = http_req(f"{base}/health")
        check(st == 200, "HTTP GET /health returns 200")

        init_body = json.dumps({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "e2e", "version": "1"}},
        }).encode("utf-8")

        st, _, _ = http_req(f"{base}/mcp", method="POST", headers={"Content-Type": "application/json"}, body=init_body)
        check(st == 401, f"HTTP rejects missing bearer token with 401 (got {st})")

        st, _, _ = http_req(
            f"{base}/mcp",
            method="POST",
            headers={
                "Content-Type": "application/json",
                "Authorization": f"Bearer {token}",
                "Origin": "https://untrusted.example",
            },
            body=init_body,
        )
        check(st == 403, f"HTTP rejects browser Origin header with 403 (got {st})")

        auth_headers = {
            "Content-Type": "application/json",
            "Authorization": f"Bearer {token}",
        }
        st, hdrs, raw = http_req(f"{base}/mcp", method="POST", headers=auth_headers, body=init_body)
        session_id = hdrs.get("mcp-session-id", "")
        init_json = json.loads(raw.decode("utf-8"))
        check(st == 200 and bool(session_id) and init_json["result"]["serverInfo"]["name"] == "computer-use-mac",
              "HTTP initialize succeeds and issues Mcp-Session-Id")

        sess_headers = dict(auth_headers)
        sess_headers["Mcp-Session-Id"] = session_id

        list_body = json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}).encode("utf-8")
        st, _, raw = http_req(f"{base}/mcp", method="POST", headers=sess_headers, body=list_body)
        tools = json.loads(raw.decode("utf-8"))["result"]["tools"]
        check(st == 200 and len(tools) == 24, f"HTTP tools/list returns 24 tools (got {len(tools)})")

        state_body = json.dumps({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {"name": "get_app_state", "arguments": {"window_id": wid, "interactive_only": True}},
        }).encode("utf-8")
        st, _, raw = http_req(f"{base}/mcp", method="POST", headers=sess_headers, body=state_body)
        state_res = json.loads(raw.decode("utf-8"))["result"]
        check(st == 200 and not state_res.get("isError") and state_res["structuredContent"]["window_id"] == wid,
              "HTTP tools/call get_app_state succeeds on fixture window")

        blocked_path = str(tmpdir / "http-blocked.jpg")
        shot_body = json.dumps({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {"name": "screenshot", "arguments": {"window_id": wid, "screenshot_file_path": blocked_path}},
        }).encode("utf-8")
        st, _, raw = http_req(f"{base}/mcp", method="POST", headers=sess_headers, body=shot_body)
        shot_res = json.loads(raw.decode("utf-8"))["result"]
        check(st == 200 and shot_res.get("isError") and "HTTP" in shot_res["content"][0]["text"],
              "HTTP refuses screenshot_file_path")

        st, _, _ = http_req(f"{base}/mcp", method="DELETE", headers=sess_headers)
        check(st in (200, 204), f"HTTP DELETE /mcp closes session (got {st})")
    finally:
        http_proc.terminate()
        try:
            http_proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            http_proc.kill()
            http_proc.wait(timeout=2)


def main() -> None:
    if len(sys.argv) < 3:
        print("Usage: live_e2e.py <computer-use-mac-bin> <fixture-app-bin>", file=sys.stderr)
        raise SystemExit(2)

    binary = str(Path(sys.argv[1]).resolve())
    fixture_bin = str(Path(sys.argv[2]).resolve())

    client = MCPClient(binary)
    fixture_proc: subprocess.Popen | None = None
    with tempfile.TemporaryDirectory(prefix="cu-e2e-") as td:
        tmpdir = Path(td)
        clip_backup = tmpdir / "clipboard.plist"
        clip_saved = False

        try:
            init = client.rpc("initialize", {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "live-e2e", "version": "1"},
            })
            check(init["result"]["serverInfo"]["name"] == "computer-use-mac", "MCP initialize")

            doc = client.call("doctor")["structuredContent"]
            has_ax = bool(doc.get("accessibility"))
            has_sr = bool(doc.get("screen_recording"))
            if not has_ax:
                print("SKIP live_e2e: Accessibility permission is not granted in this session")
                return

            # Start the .accessory AppKit fixture (never steals focus)
            fixture_proc = subprocess.Popen(
                [fixture_bin, "--timeout", "120"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            assert fixture_proc.stdout is not None
            ready_line = fixture_proc.stdout.readline()
            check(bool(ready_line), "fixture_app emitted ready info")
            fixture_info = json.loads(ready_line)
            wid = int(fixture_info["window_id"])
            fpid = int(fixture_info["pid"])
            canvas_bounds = fixture_info["canvas_bounds"]
            print(f"     fixture ready pid={fpid} window_id={wid}")

            # Wait briefly for window server registration
            time.sleep(0.25)

            # 1. list_windows & focused_window
            windows = client.call("list_windows")["structuredContent"]["windows"]
            fix_win = next((w for w in windows if w["window_id"] == wid), None)
            check(fix_win is not None and fix_win["title"] == "CUFixture" and fix_win["state"] == "on_screen",
                  "list_windows sees CUFixture on_screen")

            fw = client.call("focused_window")["structuredContent"]
            check(fw["backend"] == "macos", "focused_window returns backend=macos")
            if fw["window"] is not None:
                check(fw["window"]["window_id"] != wid, "fixture_app did not steal focus")

            # 2. get_app_state (full, visible_only, interactive_only, tree_detail)
            st_full = client.call("get_app_state", window_id=wid, tree_detail="full")["structuredContent"]
            snap1 = st_full["snapshot_id"]
            tree1 = st_full["accessibility_tree"]
            check(bool(snap1) and len(tree1) >= 10, f"get_app_state reads fixture tree ({len(tree1)} nodes)")

            def find_node(nodes: list[dict], **pred) -> dict | None:
                for n in nodes:
                    if all(
                        (pred_val.lower() in str(n.get(k, "")).lower()) if isinstance(pred_val, str) else (n.get(k) == pred_val)
                        for k, pred_val in pred.items()
                    ):
                        return n
                return None

            editable_node = find_node(tree1, name="Editable Field")
            readonly_node = find_node(tree1, name="ReadOnly Field")
            password_node = find_node(tree1, name="Password Field")
            slider_node = find_node(tree1, name="Volume Slider")
            click_btn = find_node(tree1, role="button", name="Click Me")
            offscreen_btn = find_node(tree1, role="button", name="Offscreen Button")
            top_btn = find_node(tree1, role="button", name="Top Row Button")

            check(editable_node is not None and "editable" in editable_node.get("states", []) and editable_node.get("supports_editable_text") is True,
                  "Editable Field is marked editable and supports_editable_text")
            check(readonly_node is not None and "editable" not in readonly_node.get("states", []) and not readonly_node.get("supports_editable_text"),
                  "ReadOnly Field is NOT marked editable (CU-021)")
            check(password_node is not None and password_node.get("role") == "password text",
                  "Password Field is detected as password text")
            check(slider_node is not None and slider_node.get("role") == "slider",
                  "Volume Slider is detected as slider")
            check(click_btn is not None and "press" in click_btn.get("actions", []),
                  "Click Me button exposes press action")
            check(top_btn is not None and "showing" in top_btn.get("states", []),
                  "Top Row Button is showing")
            check(offscreen_btn is None,
                  "Offscreen Button outside window bounds is clipped out of tree")
            all_text_in_ax = json.dumps(tree1)
            check("CANVAS OCR TARGET" not in all_text_in_ax,
                  "AX-blind canvas text is absent from AX tree")

            st_vis = client.call("get_app_state", window_id=wid, visible_only=True)["structuredContent"]
            vis_names = {n.get("name", "") for n in st_vis["accessibility_tree"]}
            check("Top Row Button" in vis_names and "Offscreen Button" not in vis_names,
                  "visible_only includes Top Row Button and excludes off-screen scrolled button")

            st_int = client.call("get_app_state", window_id=wid, interactive_only=True)["structuredContent"]
            check(len(st_int["accessibility_tree"]) < len(tree1) and any(n.get("name") == "Click Me" for n in st_int["accessibility_tree"]),
                  f"interactive_only shrinks tree ({len(st_int['accessibility_tree'])} < {len(tree1)})")

            # 3. get_tree_page
            page1 = client.call("get_tree_page", snapshot_id=snap1, offset=0, limit=5)["structuredContent"]
            check(page1["snapshot_id"] == snap1 and len(page1["nodes"]) == 5 and page1["next_offset"] == 5,
                  "get_tree_page paginates cached snapshot")
            page_btn = client.call("get_tree_page", snapshot_id=snap1, role="button", query="Click")["structuredContent"]
            check(any(n.get("name") == "Click Me" for n in page_btn["nodes"]),
                  "get_tree_page filters by role and query")

            # 4. perform_action via semantic selector + diff_against
            act_res = client.call("perform_action", window_id=wid, role="button", name="Click Me", action="press")
            check(not act_res.get("isError") and act_res["structuredContent"].get("ok") is True,
                  "perform_action presses Click Me via semantic selector in background")
            time.sleep(0.1)

            diff_res = client.call("get_app_state", window_id=wid, diff_against=snap1)["structuredContent"]
            diff = diff_res.get("diff", {})
            changed_blob = json.dumps(diff)
            check(diff.get("from_snapshot_id") == snap1 and ("Clicks: 1" in changed_blob or "Clicked 1" in changed_blob),
                  "diff_against detects counter/status mutation")

            # 5. NSPopover unclipping (CU-005)
            pop_open = client.call("perform_action", window_id=wid, role="button", name="Show Popover", action="press")
            check(not pop_open.get("isError") and pop_open["structuredContent"].get("ok") is True,
                  "perform_action opens NSPopover extending past window edge")
            time.sleep(0.15)
            st_pop = client.call("get_app_state", window_id=wid)["structuredContent"]
            pop_confirm = find_node(st_pop["accessibility_tree"], role="button", name="Popover Confirm")
            check(pop_confirm is not None, "AX tree captures Popover Confirm outside window frame (CU-005)")
            pop_click = client.call("perform_action", window_id=wid, role="button", name="Popover Confirm", action="press")
            check(not pop_click.get("isError") and pop_click["structuredContent"].get("ok") is True,
                  "perform_action presses Popover Confirm inside NSPopover")

            # 6. set_value on editable, read-only, password, and slider
            sv_edit = client.call("set_value", window_id=wid, role="text", name="Editable Field", value="updated e2e value")
            check(not sv_edit.get("isError") and sv_edit["structuredContent"].get("ok") is True and sv_edit["structuredContent"].get("verified") is True,
                  "set_value updates Editable Field and verifies readback")

            sv_ro = client.call("set_value", window_id=wid, role="text", name="ReadOnly Field", value="should fail")
            ro_ok = sv_ro.get("structuredContent", {}).get("ok", False)
            check(bool(sv_ro.get("isError")) or ro_ok is False,
                  "set_value refuses/fails on ReadOnly Field")

            sv_pw = client.call("set_value", window_id=wid, role="password text", name="Password Field", value="nope")
            check(bool(sv_pw.get("isError")) and "password" in sv_pw["content"][0]["text"].lower(),
                  "set_value refuses Password Field")

            sv_slider = client.call("set_value", window_id=wid, role="slider", name="Volume Slider", value="75")
            check(not sv_slider.get("isError") and sv_slider["structuredContent"].get("ok") is True,
                  "set_value updates Volume Slider")

            # 7. invoke_menu
            menu_list = client.call("invoke_menu", window_id=wid, list=True)
            check(not menu_list.get("isError"), f"invoke_menu list=True succeeds ({menu_list['content'][0]['text'][:120]})")
            menus_json = json.dumps(menu_list["structuredContent"])
            check("File" in menus_json and "Trigger Action" in menus_json,
                  "invoke_menu list=True discovers File > Trigger Action")
            menu_inv = client.call("invoke_menu", window_id=wid, path=["File", "Trigger Action"], include_tree=True)
            check(not menu_inv.get("isError") and menu_inv["structuredContent"].get("ok") is True,
                  "invoke_menu triggers File > Trigger Action silently")
            time.sleep(0.1)

            # 8. wait_for
            wf_text = client.call("wait_for", window_id=wid, condition="text", text="Menu Triggered", timeout_ms=2000)
            check(not wf_text.get("isError") and wf_text["structuredContent"].get("matched") is True,
                  "wait_for condition=text confirms Menu Triggered status")

            wf_elem = client.call("wait_for", window_id=wid, condition="element", role="button", name="Click Me", timeout_ms=2000)
            check(not wf_elem.get("isError") and wf_elem["structuredContent"].get("matched") is True,
                  "wait_for condition=element matches Click Me")

            wf_idle = client.call("wait_for", window_id=wid, condition="idle", idle_ms=120, timeout_ms=2000)
            check(not wf_idle.get("isError") and wf_idle["structuredContent"].get("matched") is True,
                  "wait_for condition=idle completes cleanly")

            wf_to = client.call("wait_for", window_id=wid, condition="element", role="button", name="DoesNotExistXYZ", timeout_ms=250)
            check(bool(wf_to.get("isError")) and "timed out" in wf_to["content"][0]["text"].lower(),
                  "wait_for times out cleanly on missing element")

            # 9. screenshot (region, annotate SoM, max_bytes, screenshot_file_path) + OCR
            if has_sr:
                shot_region = client.call(
                    "screenshot",
                    window_id=wid,
                    region={"x": 20, "y": 40, "width": 260, "height": 120},
                    relative=True,
                    format="png",
                )
                sr_sc = shot_region["structuredContent"]
                check(not shot_region.get("isError") and sr_sc.get("width", 0) > 0 and sr_sc.get("height", 0) > 0,
                      f"screenshot region capture succeeds ({sr_sc.get('width')}x{sr_sc.get('height')})")

                shot_som = client.call("screenshot", window_id=wid, annotate=True, format="jpeg", quality=80)
                som_sc = shot_som["structuredContent"]
                check(not shot_som.get("isError") and len(som_sc.get("annotations", [])) >= 3,
                      f"screenshot annotate=True produces SoM annotations ({len(som_sc.get('annotations', []))} marks)")

                shot_cap = client.call("screenshot", window_id=wid, format="jpeg", max_bytes=20000)
                check(not shot_cap.get("isError"), "screenshot max_bytes=20000 succeeds")
                img_b64 = next((c["data"] for c in shot_cap["content"] if c.get("type") == "image"), "")
                raw_bytes = base64.b64decode(img_b64)
                check(0 < len(raw_bytes) <= 20000, f"screenshot respects max_bytes ({len(raw_bytes)} <= 20000 bytes)")

                shot_path = tmpdir / "e2e-shot.png"
                shot_file = client.call(
                    "screenshot",
                    window_id=wid,
                    format="png",
                    screenshot_file_path=str(shot_path),
                )
                check(not shot_file.get("isError") and shot_path.is_file(), "screenshot_file_path writes file")
                file_mode = stat.S_IMODE(os.lstat(shot_path).st_mode)
                magic = shot_path.read_bytes()[:8]
                check(file_mode == 0o600 and magic == b"\x89PNG\r\n\x1a\n",
                      f"screenshot_file_path has 0600 mode and valid PNG header (mode={oct(file_mode)})")

                # 10. OCR on AX-blind canvas
                ocr_res = client.call("ocr", window_id=wid)
                ocr_sc = ocr_res["structuredContent"]
                ocr_text = ocr_sc.get("text", "")
                check(not ocr_res.get("isError") and ("CANVAS" in ocr_text.upper() or "4291" in ocr_text),
                      f"ocr reads AX-blind canvas text ({ocr_sc.get('elapsed_ms')}ms)")

                ocr_q = client.call("ocr", window_id=wid, query="4291")
                ocr_q_sc = ocr_q["structuredContent"]
                lines_q = ocr_q_sc.get("lines", [])
                check(not ocr_q.get("isError") and len(lines_q) >= 1, "ocr query='4291' filters matching line")
                hit_center = lines_q[0]["center"]
                # Verify returned logical point center lies inside canvas_bounds (with small tolerance for window titlebar)
                check(
                    canvas_bounds["x"] - 10 <= hit_center["x"] <= canvas_bounds["x"] + canvas_bounds["width"] + 10
                    and canvas_bounds["y"] - 10 <= hit_center["y"] <= canvas_bounds["y"] + canvas_bounds["height"] + 10,
                    f"ocr hit center ({hit_center['x']:.1f},{hit_center['y']:.1f}) lands inside canvas bounds",
                )
            else:
                print("SKIP screenshot/ocr checks: Screen Recording permission not granted")

            # 11. manage_window (set_frame, minimize, unminimize)
            mw_frame = client.call("manage_window", window_id=wid, action="set_frame", x=140, y=140, width=580, height=530)
            check(not mw_frame.get("isError") and mw_frame["structuredContent"].get("ok") is True,
                  "manage_window set_frame succeeds")

            mw_min = client.call("manage_window", window_id=wid, action="minimize")
            check(not mw_min.get("isError") and mw_min["structuredContent"].get("ok") is True,
                  "manage_window minimize succeeds")
            time.sleep(0.25)
            all_wins = client.call("list_windows", include_hidden=True)["structuredContent"]["windows"]
            min_entry = next((w for w in all_wins if w["window_id"] == wid), None)
            check(min_entry is not None and min_entry.get("state") == "minimized",
                  f"list_windows(include_hidden=True) reports minimized state (got {min_entry.get('state') if min_entry else None})")

            mw_unmin = client.call("manage_window", window_id=wid, action="unminimize")
            check(not mw_unmin.get("isError") and mw_unmin["structuredContent"].get("ok") is True,
                  "manage_window unminimize succeeds")
            time.sleep(0.25)

            # 12. clipboard round-trip with lossless save/restore
            save_rc = subprocess.run([fixture_bin, "--save-clipboard", str(clip_backup)], check=False).returncode
            check(save_rc == 0, "saved user clipboard losslessly before test")
            clip_saved = True

            token_text = "computer-use-mac-e2e-clipboard-roundtrip-7331"
            cw = client.call("clipboard", action="write", text=token_text)
            check(not cw.get("isError") and cw["structuredContent"].get("ok") is True, "clipboard write succeeds")
            cr = client.call("clipboard", action="read")
            check(not cr.get("isError") and cr["structuredContent"].get("text") == token_text,
                  "clipboard read round-trips written text")
            cc = client.call("clipboard", action="clear")
            check(not cc.get("isError") and cc["structuredContent"].get("ok") is True, "clipboard clear succeeds")
            cr2 = client.call("clipboard", action="read")
            check(not cr2.get("isError") and cr2["structuredContent"].get("text") == "",
                  "clipboard read is empty after clear")

            # Restore immediately after clipboard subtest
            rest_rc = subprocess.run([fixture_bin, "--restore-clipboard", str(clip_backup)], check=False).returncode
            check(rest_rc == 0, "restored user clipboard losslessly")
            clip_saved = False

            # 13. Streamable HTTP transport
            test_streamable_http(binary, wid, tmpdir)

            print("ALL LIVE E2E TESTS PASSED")
        finally:
            if clip_saved and clip_backup.exists():
                subprocess.run([fixture_bin, "--restore-clipboard", str(clip_backup)], check=False)
            if fixture_proc is not None and fixture_proc.poll() is None:
                fixture_proc.terminate()
                try:
                    fixture_proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    fixture_proc.kill()
                    fixture_proc.wait(timeout=2)
            client.close()


if __name__ == "__main__":
    main()
