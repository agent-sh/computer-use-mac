# computer-use-mac

An MCP server that lets an agent see and use the windows of a Mac. It is the Mac sibling of [computer-use-linux](https://github.com/agent-sh/computer-use-linux), with the same tool names, parameter names and result shapes, so one client can drive both.

## Tools

| Tool | Does |
|---|---|
| `list_windows`, `list_apps` | windows on screen and which one is focused, running apps |
| `get_app_state` | the controls of a window with their actions, and `typing`: the field text belongs in |
| `screenshot` | a picture of a window, or of a whole screen when no window is named |
| `activate_window` | bring a window to the front and give it the focus |
| `move_window`, `resize_window` | place a window, and tell where it ended up |
| `click` | an element, or a place on the screen, with `button` and `click_count` |
| `drag` | from one place to another |
| `perform_action` | any action an element offers, or focus it, without the pointer |
| `set_value` | the text of a field or the number of a slider, read back afterwards |
| `type_text`, `press_key`, `scroll` | keyboard and wheel |
| `run_batch` | several steps in order, up to the first error |
| `doctor` | the permissions it has |

A window is named by `window_id`, `pid`, `app_id` or a part of its title (`title`, or `window_title` for the pointer and element tools); a window with exactly that title comes first. It can be read and pictured while other windows cover it. The menus come along only for the focused one.

Input needs the focus. When a call names a window, or an element of one, the focus is checked right before anything goes out. If it is elsewhere, the call is refused and nothing is sent. The server never raises a window by itself: use `activate_window`. `perform_action` and `set_value` do not need the focus.

`press_key` goes by characters: `cmd+a` is cmd and the key that gives `a` on the keyboard layout in use, and `+` takes shift where it needs to. A number with cmd, ctrl or option is its number key alone, also on layouts where numbers take shift. Layouts without Latin letters give them while cmd or ctrl is held, as they do for a person. A sign that the layout does not have is refused when another key's shortcut would go out in its place.

A new web page leaves the caret in the address bar. `typing.target` names the page's own field instead, and is left out when the page has several, so the agent chooses from `typing.page_fields`. It is never the address bar or an unused password field. A browser window that shows no page has no `target`, because the address bar cannot be told then. Fields scrolled out of sight are listed only with `visible_only`, and are the `target` only while they have the focus.

`visible_only` makes `get_app_state` ask the browser for the page's controls and headings on screen and for all its text fields, instead of walking the page. It is much faster on a long page. The page's text is left to the screenshot.

A field's text longer than 2,000 characters comes as its end only, and a name longer than 200 as its beginning. `truncated` and `name_truncated` tell, `character_count` is the length of the whole text, and `full_text` makes `get_app_state` give them whole. `set_value` replaces all of a text, so it refuses one that was shown truncated, unless the new value is empty.

`type_text` and `set_value` refuse password fields. An empty text only checks for one. A click or a drag puts the pointer back where it was.

The focus is checked again and again while a long text is typed. When the window loses it, or a password field takes it, typing stops, and the error tells how many characters went out.

The pointer goes to the part of an element that shows. When none does, the element is scrolled into view first, or the call is refused if its app does not offer that.

A client can stop a call with `notifications/cancelled`, or by closing the input. That ends a batch before its next step or in a pause, and a long text within about 50 characters. A click, a drag or a scroll that has begun is finished, so no button stays pressed. A cancelled call gets no answer. Once the input is closed, waiting calls are still answered, but nothing more is done on the desktop.

## Differences from Linux

- Places are screen points, not pixels of a full screenshot. `x` in a picture is `bounds.x + x / scale` on the screen. `relative` counts from the corner of the window's picture.
- `screenshot` returns JPEG unless `format` is `png`, and raises the window only with `raise_window`.
- `get_app_state` without a window reads the focused one, and adds a picture only with `include_screenshot`.
- Browsers and Electron apps are always asked for their pages, so there is no `wake_page`.
- A long text comes as its last 2,000 characters, not its first 4,096, and `full_text` is only here.
- `perform_action` with an action the element does not offer returns `ok` false, not an error.
- `press_key` finds letters and digits on the layout in use, not at their US places.
- An argument a tool does not know is refused. These are not here: `screenshot_after`, `include_tree`, `delivery`, finding an element by `role`, `name`, `text` or `states`, and the terminal selectors.

## Build

macOS 15 or later on Apple silicon, with Xcode's command line tools.

```sh
./build.sh                        # SIGN="Apple Development: ..." for a lasting signature
build/computer-use-mac mcp
```

## Permissions

macOS gives Accessibility and Screen Recording to the app that starts the server, such as your terminal, or an app that carries it inside.

## For apps that carry it

- `COMPUTER_USE_MAC_HIDE` is the bundle id of your app. Its windows are never a target and never in a picture. While it has the focus, also in a panel over another app, the app before it is still read as the focused one. But keys are refused, and so is a click, a drag or a scroll that names a window, until `activate_window` has moved the focus. A click, a drag or a scroll is also refused at a place where one of its windows would take it. A window that lets clicks through does not count.
- Every event it sends has the source user data `0x46524545`, so your app can tell it from the person's own input.

## Checks

`tests/run.sh` tests the rules and the events that input is made of, without sending any, and talks to the server, reading only.
