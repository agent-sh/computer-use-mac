# computer-use-mac

Native zero-dependency Swift MCP server and `--json` CLI for observing and driving the macOS desktop. Built as the macOS sibling of [computer-use-linux](https://github.com/agent-sh/computer-use-linux) with aligned tool names, parameters, annotations, and result envelopes.

## Tools

24 default MCP tools are exposed, each with all four MCP `ToolAnnotations` (`readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint`). Two additional tools are opt-in behind environment variables.

### Observation and Grounding

| Tool | Purpose |
|---|---|
| `doctor` | Report macOS version, architecture, displays, keyboard layout, Accessibility and Screen Recording status, optional per-app Accessibility probe (`app_id` or `pid`), indicator status, and Settings guidance |
| `list_apps` | List running apps (`include_background=true` includes accessory / menu-bar apps) |
| `list_windows` | List windows front to back with `state`, `display_index`, and bounds (`include_hidden=true` merges minimized, hidden, and other-Space windows) |
| `focused_window` | Fast-path lookup of the focused window without scanning all windows |
| `get_app_state` | Read a window's accessibility tree into an 8-slot LRU snapshot ring; supports `diff_against`, `interactive_only`, `tree_detail` (`minimal`, `compact`, `full`), `max_nodes`, `max_depth`, `max_tree_bytes` spill, `visible_only`, `full_text`, `include_screenshot`, and `annotate` (Set-of-Marks) |
| `get_tree_page` | Page and filter (`query`, `role`, `within`, `interactive_only`, `tree_detail`) any cached snapshot without touching Accessibility |
| `screenshot` | Capture a window (even when covered) or display via ScreenCaptureKit with ImageIO `max_bytes` fitting, 1:1 DPI `region` zoom, Set-of-Marks `annotate`, and atomic `0600` `screenshot_file_path` |
| `ocr` | On-device Apple Vision OCR returning lines with global top-left logical screen-point bounds and centers for AX-blind canvases, PDFs, and custom views |

### Event-Driven Waits

| Tool | Purpose |
|---|---|
| `wait_for` | `AXObserver`-backed wait (with adaptive fallback polling and instant cancellation wakeup) for `element`, `element_gone`, `window`, `window_gone`, `focused`, `value_changed`, `text`, or `idle` |

### Window and App Control

| Tool | Purpose |
|---|---|
| `activate_window` | Bring a window to the front and focus it, unminimizing or unhiding its app when needed |
| `move_window` | Move a window's top-left corner in screen points |
| `resize_window` | Resize a window in screen points |
| `manage_window` | Window lifecycle and layout: `minimize`, `unminimize`, `maximize`, `fullscreen`, `restore`, `close`, `tile_left`, `tile_right`, `center`, `set_frame` |
| `manage_app` | App lifecycle: `launch`, `open_url`, `quit`, `force_quit`, `hide`, `unhide` |

### Semantic, Native macOS, and Input Actions

| Tool | Purpose |
|---|---|
| `perform_action` | Invoke an element's AX action (`press`, `focus`, etc.) by `element_index`, `element_identifier`, or semantic selector without moving the pointer |
| `set_value` | Set a text field or slider value via AX and read it back (`select_all_fallback` optional) |
| `invoke_menu` | List (`list=true`) or silently invoke (`path: ["File", "Export..."]`) native menu bar items via AX without opening popups or stealing focus |
| `clipboard` | `read`, `write`, or `clear` the system clipboard (`read` blocked while secure input or a password manager is active) |
| `click` | Click or `hover` an element or coordinates with `button`, `click_count`, `modifiers`, `expect_bounds`, and `delivery` (`focus` or `background`) |
| `drag` | Drag between coordinates or elements with `button`, `modifiers`, `duration_ms`, and `delivery` |
| `scroll` | Scroll by `direction` + `pages`, `pixels`, or 2D `dx`/`dy` at an element, point, window center, or pointer |
| `type_text` | Type text (or `paste_fallback` with atomic clipboard save/restore) with continuous focus and password checks, focused-element feedback, and `delivery` |
| `press_key` | Press a key or chord on the active keyboard layout with `repeat`, `hold_ms`, dangerous system chord guard, and `delivery` |
| `run_batch` | Run up to 100 steps strictly in order with `auto_snapshot_id`, rolling 2-image cap, and cancellation support |

### Opt-In Tools

- `complete_interaction` (`COMPUTER_USE_MAC_NOTIFY_ON_COMPLETE=1`): post a macOS desktop notification via argv-only `osascript`.
- `run_shell` (`COMPUTER_USE_MAC_ENABLE_SHELL=1`, stdio-only; refused over HTTP): bounded `/bin/sh -c` execution with process-group cleanup, timeout, and output caps.

## Post-Action Observation and Targeting

Every mutating tool supports `screenshot_after` (`true`, `"window"`, `"screen"`), `include_tree`, `diff_against`, `annotate`, `screenshot_file_path`, and sizing/format options in a single turn. Capture failures never flip an action's `ok: true` to `false`; they populate `screenshot_error`.

Elements can be targeted by `element_index` + `snapshot_id`, stable `element_identifier` (`object_ref`), or semantic selectors (`role`, `name`, `text`, `states`). A selector without a snapshot reads the current interface. An indexed element wait follows the original element if its position changes. Window waits include minimized, hidden, and other-Space windows. Windows can be targeted by `window_id`, `pid`, `app_id`, `app_name_or_bundle_identifier`, or `title`/`window_title`.

## Safety and Focus Discipline

- Default `delivery: "focus"` never steals focus. When a call names a window or element, focus is verified right before input goes out; window-targeted pointer actions also verify via `CGSFindWindowAndOwner` that coordinates hit the target window rather than an occluding overlay.
- Opt-in `delivery: "background"` routes AX-native actions (`AXPress`, `AXSelectedText`, `AXMenuBar`) and `CGEvent.postToPid` without changing focus or moving the cursor, reporting `background: {requested, used, delivered, reason, retry_to_continue}`.
- Password fields (`AXSecureTextField`), secure event input, and known password managers are blocked for `type_text`, `set_value`, `press_key` (except Escape and Tab to leave a field), and `clipboard` reads. AX IPC errors fail closed.
- Dangerous system chords (`cmd+ctrl+q`, `cmd+shift+q`, `cmd+option+esc`) are refused by `press_key` unless `allow_system_chord: true` is passed.
- `set_value` refuses to overwrite fields whose text was shown truncated in the snapshot unless `full_text` was read or the new value is empty.
- `COMPUTER_USE_MAC_HIDE` names a host bundle identifier whose windows are never targeted, never clicked, and excluded from screenshots.
- Synthetic `CGEvent`s carry source user data `0x46524545`.
- Optional `COMPUTER_USE_MAC_AUDIT_LOG=1` (or a file path) writes `0600` JSONL audit entries recording character lengths only for `text`, `value`, and `clipboard` (never plaintext).
- Optional `COMPUTER_USE_MAC_INDICATOR=1` connects to the companion activity indicator over a user-private Unix datagram socket for action updates, `capture_begin`/`capture_ack`/`capture_end` handshakes, and Escape kill-switch cancellation.

## CLI and Streamable HTTP

Every core capability is available as a composable `--json` CLI subcommand (exit code `2` on invalid flags or arguments):

```sh
build/computer-use-mac --version
build/computer-use-mac doctor [--no-tcc] [--app Finder]
build/computer-use-mac apps [--background]
build/computer-use-mac windows [--hidden]
build/computer-use-mac focused
build/computer-use-mac state [APP_OR_TITLE] [--visible-only] [--interactive-only] [--detail minimal|compact|full]
build/computer-use-mac screenshot [APP_OR_TITLE] [--out /path/to/shot.png] [--region x,y,w,h] [--annotate] [--format png]
build/computer-use-mac ocr [APP_OR_TITLE] [--query "Save"] [--fast]
build/computer-use-mac menu [APP_OR_TITLE] [--list | "File > Export..."]
build/computer-use-mac click|drag|scroll|type|press|wait|clipboard ...
```

Without `--out`, screenshot data is returned in the JSON `images` array. CLI element indices and references resolve against a fresh tree. Use a persistent MCP session for snapshot IDs, paging and diffs.

MCP server transports:

```sh
# Stdio (default)
build/computer-use-mac mcp

# Loopback Streamable HTTP (requires bearer token)
COMPUTER_USE_MAC_MCP_TOKEN_FILE=/path/to/token \
  build/computer-use-mac mcp --listen 127.0.0.1:8765 [--allowed-host example.local]
```

Over HTTP, requests require `Authorization: Bearer <token>`, pass a strict `Host` allowlist, reject browser `Origin` headers (`403`), use `Mcp-Session-Id` sessions, and automatically refuse `run_shell` and `screenshot_file_path`.

## Alignment with computer-use-linux

- Shared tool names, parameter names, `ToolAnnotations`, `OBSERVE_AFTER`, semantic selectors, `delivery` modes, `get_tree_page`, `diff_against`, `max_tree_bytes` spill, and HTTP security contract match `computer-use-linux`.
- Coordinates on macOS are logical screen points (not screenshot pixels); `x` in an image maps to `bounds.x + x / scale` on screen.
- `screenshot` defaults to JPEG (`quality: 80`, `max_bytes: 2097152`) unless `format: "png"` is set, and raises a window only with `raise_window: true`.
- `press_key` resolves keys against the active macOS keyboard layout (cached per `TISInputSource`). A digit with `cmd`, `ctrl`, or `option` sends the number key without adding Shift, even when typing that digit normally requires Shift.
- Browsers and Electron apps automatically receive `AXManualAccessibility` and `AXEnhancedUserInterface`.

## Build

Requires macOS 15.0 or later with Xcode Command Line Tools. Zero external dependencies.

```sh
./build.sh
```

Set `SIGN="Apple Development: ..."` for a lasting code signature so macOS preserves TCC grants across rebuilds.

## Permissions and macOS 27 Guidance

macOS grants Accessibility and Screen Recording to the host application that launches `computer-use-mac` (such as your terminal or host IDE):

- System Settings > Privacy & Security > Accessibility
- System Settings > Privacy & Security > Screen & System Audio Recording
- On macOS 27 and later, Apple splits per-app automation permissions under System Settings > Privacy & Security > Device Control and Data Access > System & App Protection Override (including per-app "Ask Every Time" grants). Run `computer-use-mac doctor --app <AppNameOrBundleID>` to test per-app Accessibility health directly.

## Tests

```sh
tests/run.sh
```
