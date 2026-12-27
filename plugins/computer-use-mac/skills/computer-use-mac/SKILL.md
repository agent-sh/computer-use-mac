---
name: computer-use-mac
description: Observe and drive the live macOS desktop via Accessibility, on-device Apple Vision OCR, Set-of-Marks screenshots, AXObserver waits, native menu bar actions, and synthetic HID over MCP or composable --json CLI. Use when automating macOS GUI apps, inspecting window trees, reading AX-blind canvases, or interacting with desktop UI.
---

# computer-use-mac

Use `computer-use-mac` to inspect and drive native macOS apps, browsers, and custom canvases reliably with minimal turns and token cost.

## Core Loop: Observe -> Ground -> Act+Verify -> Diff

1. **Observe cheaply first.**
   - Call `focused_window` (fast path, under 3ms) or `list_windows` (`include_hidden: true` to find minimized, hidden, or other-Space windows).
   - Call `get_app_state` with `interactive_only: true` and `visible_only: true` (for browsers/long views) to get a compact Accessibility tree and a `snapshot_id`.
   - Page or filter large snapshots with `get_tree_page` (`query`, `role`, `within`, `offset`, `limit`) without re-querying Accessibility.

2. **Choose the right grounding method.**
   - **Accessibility semantic selectors (preferred):** Pass `role`, `name`, `text`, or `states` directly on `perform_action`, `set_value`, `click`, `scroll`, or `press_key` (and `role`, `name`, or `states` on `type_text`, where `text` is the string to type). Stable across minor layout shifts.
   - **Snapshot refs:** Pass `element_index` + `snapshot_id` (or `element_identifier` / `object_ref`) from `get_app_state`. Up to 8 multi-window snapshots stay cached in the LRU ring.
   - **Native menu bar:** Use `invoke_menu` (`list: true` to inspect, `path: ["File", "Export..."]` to trigger silently without opening popups or stealing focus).
   - **AX-blind surfaces (canvas, Figma, PDF, Metal, custom views):** Run `ocr` (on-device Apple Vision) with optional `query` and `region`. OCR returns global top-left logical screen points (`bounds`, `center`) ready for `click(x:, y:)`.
   - **Visual grounding:** Use `screenshot` with `annotate: true` (Set-of-Marks numbered badges linked to snapshot indices) or `region: {x, y, width, height}` for 1:1 Retina DPI zoom. Keep `max_bytes` bounded (default 2 MiB, JPEG quality 80).

3. **Collapse turns with `OBSERVE_AFTER` and `wait_for`.**
   - Every mutating tool accepts `screenshot_after` (`true`, `"window"`, `"screen"`), `include_tree: true`, and `diff_against: <previous_snapshot_id>` to verify the result in the same call.
   - Prefer `diff_against` on repeat turns: it returns only added, removed, and changed nodes instead of repeating the whole tree.
   - Replace blind sleeps with `wait_for` (`condition`: `element`, `element_gone`, `window`, `window_gone`, `focused`, `value_changed`, `text`, `idle`), backed by `AXObserver` notifications.
   - Batch sequential steps with `run_batch` (`auto_snapshot_id: true`, `stop_on_error: true`).

4. **Background vs. Focus Delivery.**
   - Non-input tools (`get_app_state`, `screenshot`, `ocr`, `perform_action`, `set_value`, `invoke_menu`, `wait_for`) work in the background without stealing focus.
   - Direct HID tools (`click`, `drag`, `scroll`, `type_text`, `press_key`) default to `delivery: "focus"`, which never steals focus and verifies the named window is frontmost and unobstructed before sending events.
   - Pass `delivery: "background"` to route AX-native actions (`AXPress`, `AXSelectedText`) and `CGEvent.postToPid` without changing focus or moving the cursor; check the returned `background` object (`used`, `delivered`, `reason`, `retry_to_continue`).
   - Only call `activate_window` when the user's task requires foreground input or focus.

## Native macOS Controls

- **Apps:** `manage_app` supports `launch` (`activate: false` by default), `open_url`, `quit`, `force_quit`, `hide`, and `unhide`.
- **Windows:** `manage_window` supports `minimize`, `unminimize`, `maximize`, `fullscreen`, `restore`, `close`, `tile_left`, `tile_right`, `center`, and `set_frame` (aware of multi-display coordinates and Dock/menu bar insets).
- **Clipboard:** `clipboard` supports `read`, `write`, and `clear`. For large text or stubborn inputs, `type_text` supports `paste_fallback: true` with atomic clipboard save and restore.

## CLI Usage (Zero MCP Schema Overhead)

All core tools are also exposed as composable `--json` subcommands:

```sh
computer-use-mac doctor [--no-tcc] [--app Finder]
computer-use-mac windows [--hidden]
computer-use-mac focused
computer-use-mac state [APP_OR_TITLE] [--visible-only] [--interactive-only] [--detail compact]
computer-use-mac screenshot [APP_OR_TITLE] [--out /path/shot.png] [--region x,y,w,h] [--annotate]
computer-use-mac ocr [APP_OR_TITLE] [--query "Save"] [--fast]
computer-use-mac menu [APP_OR_TITLE] [--list | "File" "Export..."]
computer-use-mac click --window-id 123 --role button --name "Save" --delivery background
computer-use-mac type "hello" --window-id 123 --delivery background
computer-use-mac press "cmd+s" --window-id 123
computer-use-mac wait text --window-id 123 --text "Saved" --timeout-ms 5000
computer-use-mac clipboard read
```

Exit codes: `0` ok, `1` general error, `2` invalid CLI args, `3` not found or stale ref, `4` capture/OCR failed, `5` focus/bounds/occlusion changed, `6` permission or policy refused, `7` timeout.

## MCP Transports

- Stdio: `computer-use-mac mcp`
- Loopback Streamable HTTP: set `COMPUTER_USE_MAC_MCP_TOKEN_FILE` (or `COMPUTER_USE_MAC_MCP_TOKEN`) and run `computer-use-mac mcp --listen 127.0.0.1:8765 [--allowed-host NAME]`. Over HTTP, `run_shell` and `screenshot_file_path` are always refused.

## Safety Rules

- Never bypass password protections. Password fields (`AXSecureTextField`), secure input, and password managers are blocked for `type_text`, `set_value`, `press_key` (only `Escape` and `Tab` are allowed to exit a field), and `clipboard` reads.
- Never override dangerous system chords (`cmd+ctrl+q`, `cmd+shift+q`, `cmd+option+esc`) with `allow_system_chord: true` unless explicitly instructed by the user.
- Respect `COMPUTER_USE_MAC_HIDE`: never target or capture the hidden host app.
- Use `expect_bounds` on pointer clicks when window movement would cause a misclick.
- Do not overwrite truncated text fields with `set_value` unless you first read with `full_text: true` or intend to clear the field.
- On macOS 27+, if a specific app denies Accessibility, run `doctor` with `app_id` or `pid` to check per-app grants under System Settings > Privacy & Security > Device Control and Data Access.
