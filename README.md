# computer-use-mac

An MCP server that lets an agent see and use the focused window of a Mac. It is the Mac sibling of [computer-use-linux](https://github.com/agent-sh/computer-use-linux), with the same tool names and result shapes, so one client can drive both.

## Tools

| Tool | Does |
|---|---|
| `list_windows` | windows on screen, and which one is focused |
| `get_app_state` | the controls of the focused window and its open menus, and `typing`: the field text belongs in |
| `screenshot` | a picture of the focused window with its open menus |
| `click` | an element, or a place on the screen |
| `perform_action` | press or focus an element without the pointer |
| `type_text`, `press_key`, `scroll` | keyboard and wheel |
| `doctor` | the permissions it has |

A new web page leaves the caret in the address bar. `typing.target` names the page's own field instead, and is left out when the page has several, so the agent chooses from `typing.page_fields`. It is never the address bar or an unused password field. Fields scrolled out of sight are not listed.

`type_text` refuses password fields. An empty text only checks for one. A click puts the pointer back where it was.

## Build

macOS 15 or later on Apple silicon, with Xcode's command line tools.

```sh
./build.sh                        # SIGN="Apple Development: ..." for a lasting signature
build/computer-use-mac mcp
```

## Permissions

macOS gives Accessibility and Screen Recording to the app that starts the server, such as your terminal, or an app that carries it inside.

## For apps that carry it

- `COMPUTER_USE_MAC_HIDE` is the bundle id of your app. Its windows are never a target and never in a picture.
- Every event it sends has the source user data `0x46524545`, so your app can tell it from the person's own input.

## Checks

`tests/run.sh` tests the typing rule and talks to the server, reading only.
