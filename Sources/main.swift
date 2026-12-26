import AppKit

// computer-use-mac: see and use the windows of a Mac, over MCP. Tool names and results follow computer-use-linux.

let VERSION = "0.2.0"
let desk = Desk(), inbox = Inbox()

func doctor() -> J {
    ["accessibility": AXIsProcessTrusted(), "screen_recording": CGPreflightScreenCaptureAccess(), "version": VERSION,
     "note": "macOS gives these to the app that started this server. Allow that app in System Settings, Privacy & Security."]
}

struct Tool {
    let name: String, about: String, reads: Bool, props: J, needs: [String]
    let run: (J) throws -> (J, [J])
}

func int(_ a: J, _ k: String) -> Int? { (a[k] as? NSNumber)?.intValue }
func num(_ a: J, _ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue }
func low(_ a: J, _ k: String) -> String? { (a[k] as? String)?.lowercased() }
func ready() throws { if !AXIsProcessTrusted() { throw Refused("Accessibility is not allowed for the app that started this server.") } }

func target(_ a: J) throws -> Int? { try named(a, in: desk.windows()) }

/// The window a call is for: the one it names, or the one its element was seen in.
func meant(_ a: J) throws -> Int? {
    let named = try target(a)
    guard a["element_index"] != nil else { return named }
    let seen = try desk.home(a["snapshot_id"] as? String)
    if let named, named != seen { throw Refused("The element is in another window. Nothing was sent.") }
    return seen
}

/// Call this last before input goes out. The focus may have moved since the call began.
/// `keys` holds also what names no window, because keys go wherever the focus is.
func hold(_ window: Int?, keys: Bool = false, app: pid_t? = nil) throws {
    if inbox.stopped { throw Refused("The client ended the call. Nothing was sent.") }
    guard window != nil || keys else { return }
    let now = desk.focus()
    try hold(window, focused: now.window, hidden: now.hidden, app: app, now: now.app)
}

/// The same for the pointer, which acts on whatever window lies at its place.
func hold(_ window: Int?, at places: [CGPoint]) throws {
    try desk.avoidHidden(at: places)
    try hold(window)
}

func point(_ a: J, _ window: Int?) throws -> CGPoint? {
    guard a["x"] != nil || a["y"] != nil else { return nil }
    guard let x = num(a, "x"), let y = num(a, "y") else { throw Refused("Give both x and y.") }
    guard isTrue(a["relative"]) else { return CGPoint(x: x, y: y) }
    guard let window else { throw Refused("relative needs a window.") }
    let corner = try desk.corner(window)
    return CGPoint(x: corner.x + x, y: corner.y + y)
}

/// The place of the element that a call names. It may be scrolled into view for that, so its window must have the focus already.
func center(_ a: J, _ window: Int?) throws -> (place: CGPoint, moved: Bool)? {
    guard let n = int(a, "element_index") else { return nil }
    try hold(window)
    return try desk.center(a["snapshot_id"] as? String, n)
}

func shape(_ a: J) -> Desk.Shape {
    let long = num(a, "max_size") ?? 1568
    return Desk.Shape(width: max(16, num(a, "max_width") ?? long), height: max(16, num(a, "max_height") ?? long), quality: max(1, min(95, int(a, "quality") ?? 80)), png: low(a, "format") == "png")
}

func did(_ tool: String, _ message: String, ok: Bool = true, _ more: J = [:]) -> (J, [J]) { (with(["ok": ok, "implemented": true, "action": tool, "message": message], more), []) }

let N: J = ["type": "number"], I: J = ["type": "integer"], S: J = ["type": "string"], B: J = ["type": "boolean"]
func oneOf(_ all: String...) -> J { ["type": "string", "enum": all] }
func with(_ a: J, _ b: J) -> J { a.merging(b) { $1 } }
let ELEMENT: J = ["element_index": I, "snapshot_id": S]
// A window goes by the first of these that is given. The names differ between tools as they do in computer-use-linux.
let WINDOW: J = ["window_id": I, "pid": I, "app_id": S, "title": S], ITS_WINDOW: J = ["window_id": I, "pid": I, "app_id": S, "window_title": S]
let FOCUS = " With a window named, nothing is sent unless it has the focus."

let tools: [Tool] = [
    Tool(name: "doctor", about: "Report the macOS permissions this server has.", reads: true, props: [:], needs: []) { _ in (doctor(), []) },
    Tool(name: "list_apps", about: "List the running apps.", reads: true, props: [:], needs: []) { _ in (desk.apps(), []) },
    Tool(name: "list_windows", about: "List the windows on screen, front to back, with title, app, bounds in screen points and which one is focused.", reads: true, props: [:], needs: []) { _ in try ready(); return (["windows": desk.windows(), "backend": "macos"], []) },
    Tool(name: "get_app_state", about: "List the controls of a window, or of the focused one with its open menus. Pass element_index with the result's snapshot_id to act on one; a later snapshot replaces it. actions are what perform_action can do with a control. typing.target is the field that text belongs in when none was named: on a web page its own field, never typing.address_bar. It is absent when the page has several, so choose from typing.page_fields. include_screenshot adds a picture. visible_only=true reads, of a web page, only the controls and headings on screen and all its text fields, which is much faster on a long page; its text is left to the screenshot. truncated tells that text.content is only the last 2000 characters of character_count, and name_truncated that a name is only its first 200. full_text=true gives all of them whole.", reads: true, props: with(WINDOW, ["include_screenshot": B, "visible_only": B, "full_text": B]), needs: []) { a in
        try ready()
        let id = try target(a)
        var facts = try desk.state(id, visibleOnly: isTrue(a["visible_only"]), fullText: isTrue(a["full_text"])), images: [J] = []
        if isTrue(a["include_screenshot"]) {
            do {
                let (about, image) = try desk.picture(try desk.find(facts["window_id"] as? Int), monitor: nil, shape(a))
                facts["screenshot"] = about
                images = [image]
            } catch { facts["screenshot_error"] = (error as? Refused)?.why ?? error.localizedDescription }
        }
        return (facts, images)
    },
    Tool(name: "screenshot", about: "A picture of a window, also one behind others, or of a whole screen when no window is named. monitor counts screens from 0 in reading order; without it, the main one. A place x, y in the picture is bounds.x + x / scale on the screen, and the same for y. raise_window brings the window to the front first.", reads: false,
         props: with(WINDOW, ["full_screen": B, "monitor": I, "raise_window": B, "max_size": I, "max_width": I, "max_height": I, "format": oneOf("jpeg", "png"), "quality": I]), needs: []) { a in
        guard let id = isTrue(a["full_screen"]) ? nil : try target(a) else {
            let (facts, image) = try desk.picture(nil, monitor: int(a, "monitor"), shape(a))
            return (facts, [image])
        }
        try ready()
        guard a["monitor"] == nil else { throw Refused("Give a window or a monitor, not both.") }
        if isTrue(a["raise_window"]), try !isTrue(desk.activate(id)["ok"]) { throw Refused("The window did not take the focus.") }
        let (facts, image) = try desk.picture(try desk.find(id), monitor: nil, shape(a))
        return (facts, [image])
    },
    Tool(name: "activate_window", about: "Bring a window to the front and give it the focus. Name it by window_id, pid, app_id or a part of its title. A window with exactly that title comes first.", reads: false, props: WINDOW, needs: []) { a in
        try ready()
        guard let id = try target(a) else { throw Refused("Name a window.") }
        return (try desk.activate(id), [])
    },
    Tool(name: "move_window", about: "Move a window's top left corner to a place in screen points. window in the result tells where it is now.", reads: false, props: with(WINDOW, ["x": I, "y": I]), needs: ["x", "y"]) { a in
        try ready()
        guard let id = try target(a) else { throw Refused("Name a window.") }
        return (try desk.place(id, at: CGPoint(x: num(a, "x")!, y: num(a, "y")!)), [])
    },
    Tool(name: "resize_window", about: "Resize a window, in points. Its app may keep other limits: window in the result tells its size now.", reads: false, props: with(WINDOW, ["width": I, "height": I]), needs: ["width", "height"]) { a in
        guard num(a, "width")! > 0, num(a, "height")! > 0 else { throw Refused("width and height must be above 0.") }
        try ready()
        guard let id = try target(a) else { throw Refused("Name a window.") }
        return (try desk.place(id, size: CGSize(width: num(a, "width")!, height: num(a, "height")!)), [])
    },
    Tool(name: "click", about: "Click an element, or a place in screen points. relative counts x and y from the corner of the named window's picture. A plain left click on an element that offers a press action uses that, without moving the pointer. For any other click, one that is out of sight is scrolled into view first. The pointer is put back where it was. An element's own window must have the focus." + FOCUS, reads: false,
         props: with(with(ELEMENT, ITS_WINDOW), ["x": N, "y": N, "relative": B, "button": oneOf("left", "right", "middle"), "click_count": I]), needs: []) { a in
        try ready()
        var a = a
        if a["x"] != nil || a["y"] != nil { a["element_index"] = nil }
        let window = try meant(a), button = low(a, "button") ?? "left", times = int(a, "click_count") ?? 1, shot = a["snapshot_id"] as? String
        if let n = int(a, "element_index"), button == "left", times == 1 {
            try hold(window)
            if try desk.press(shot, n) { return did("click", "Pressed.", ["how": "press"]) }
        }
        let its = try center(a, window)
        guard let p = try its?.place ?? point(a, window) else { throw Refused("Give element_index, or x and y.") }
        try hold(window, at: [p])
        Input.click(p, button, times)
        return did("click", its?.moved == true ? "Scrolled into view and clicked." : "Clicked.", ["how": "pointer"])
    },
    Tool(name: "drag", about: "Drag with the left button from one place to another, in screen points. The pointer is put back where it was." + FOCUS, reads: false,
         props: with(ITS_WINDOW, ["start_x": N, "start_y": N, "end_x": N, "end_y": N]), needs: ["start_x", "start_y", "end_x", "end_y"]) { a in
        try ready()
        let from = CGPoint(x: num(a, "start_x")!, y: num(a, "start_y")!), to = CGPoint(x: num(a, "end_x")!, y: num(a, "end_y")!)
        try hold(target(a), at: [from, to])
        Input.drag(from, to)
        return did("drag", "Dragged.")
    },
    Tool(name: "perform_action", about: "Use an element without the pointer, also in a window that is not focused. action is one of the element's actions, by name or place in the list, or focus. Without it: press, or else the first. ok is false when the element does not offer that.", reads: false, props: with(with(ELEMENT, ITS_WINDOW), ["action": S]), needs: ["element_index"]) { a in
        try ready()
        _ = try meant(a)
        let n = int(a, "element_index")!, shot = a["snapshot_id"] as? String, name = low(a, "action")
        if name == "focus" || name == "press" {
            let ok = try name == "focus" ? desk.focus(shot, n) : desk.press(shot, n)
            return did("perform_action", ok ? "\(name!) was invoked." : "The element did not take \(name!).", ok: ok)
        }
        let (ok, message) = try desk.act(shot, n, a["action"] as? String)
        return did("perform_action", message, ok: ok)
    },
    Tool(name: "set_value", about: "Replace the text of a field, or set the number of a slider, and read it back: verified tells whether it holds. Works also in a window that is not focused. Password fields are refused, and so is a text that the snapshot shows truncated, unless value is empty: this replaces all of it.", reads: false, props: with(with(ELEMENT, ITS_WINDOW), ["value": S]), needs: ["element_index", "value"]) { a in
        try ready()
        _ = try meant(a)
        let (ok, message) = try desk.set(a["snapshot_id"] as? String, int(a, "element_index")!, a["value"] as! String)
        return did("set_value", message, ok: ok, ["verified": ok])
    },
    Tool(name: "type_text", about: "Type text where the caret is, after focusing element_index if given. Password fields are refused. An empty text only checks for one. Typing stops when the window loses the focus or a password field takes it, and the error tells how many characters went out." + FOCUS, reads: false, props: with(with(ELEMENT, WINDOW), ["text": S]), needs: ["text"]) { a in
        try ready()
        // Without a name the text is for the window that has the focus now, so typing stops when that one loses it.
        // An app that is busy, or has no window, does not tell which one that is. Then typing stops when the app loses the focus.
        let named = try meant(a), start = desk.focus()
        var window = named ?? start.window
        try hold(window, keys: true, app: start.app)
        if let n = int(a, "element_index"), try !desk.focus(a["snapshot_id"] as? String, n) { throw Refused("The element did not take the focus.") }
        let text = a["text"] as! String
        try Input.type(text) { typed in
            if typed > 0, window != nil { desk.settle() }
            do {
                if desk.secret() { throw Refused("password field") }
                try hold(window, keys: true, app: start.app)
                if window == nil, case let now = desk.focus(), now.app == start.app { window = now.window }  // from here on it is known
            } catch let no as Refused { throw Refused(cut(typed, of: text.count, no.why)) }
        }
        return did("type_text", "Typed. What the field holds now was not read.")
    },
    Tool(name: "press_key", about: "Press a key or a combination, such as Return, cmd+s or cmd+shift+t. A character is the key that gives it on the keyboard layout in use." + FOCUS, reads: false, props: with(WINDOW, ["key": S]), needs: ["key"]) { a in
        try ready()
        try hold(target(a), keys: true)
        guard Input.key(a["key"] as! String) else { throw Refused("Unknown key, or not on the keyboard layout in use. Nothing was sent.") }
        return did("press_key", "Pressed.")
    },
    Tool(name: "scroll", about: "Scroll by direction and pages (1 when left out, 500 points each), or by pixels, where positive goes down. It happens at x, y in screen points, at an element, in the middle of the named window, or where the pointer is." + FOCUS, reads: false,
         props: with(with(ELEMENT, ITS_WINDOW), ["x": N, "y": N, "relative": B, "direction": oneOf("up", "down", "left", "right"), "pages": N, "pixels": N]), needs: []) { a in
        let far = try distance(a)
        try ready()
        var a = a
        if a["x"] != nil || a["y"] != nil { a["element_index"] = nil }
        let window = try meant(a)
        let place = try center(a, window)?.place ?? point(a, window) ?? window.map { try desk.middle($0) } ?? CGEvent(source: nil)?.location
        try hold(window, at: [place].compactMap { $0 })
        Input.scroll(place, far.dx, far.dy)
        return did("scroll", "Scrolled.")
    },
    Tool(name: "run_batch", about: "Run up to 100 steps strictly in order. A step is a tool with its args, or sleep_ms. It stops at the first step that fails unless stop_on_error is false, and when the client cancels the call. Steps with an element_index and no snapshot_id get the latest one unless auto_snapshot_id is false. Returns every step's result and the last 2 pictures.", reads: false,
         props: ["steps": ["type": "array", "minItems": 1, "maxItems": 100, "items": ["type": "object", "properties": STEP] as J] as J, "delay_ms": I, "stop_on_error": B, "auto_snapshot_id": B], needs: ["steps"]) { a in
        try batch(a, pause: inbox.pause, stopped: { inbox.stopped }, run: { call(["name": $0, "arguments": $1]) })
    },
]

/// Once the client is gone nobody reads the answer, so the server ends too.
func send(_ m: J) { do { try FileHandle.standardOutput.write(contentsOf: Data((text(m) + "\n").utf8)) } catch { exit(0) } }
func failed(_ why: String) -> J { ["content": [["type": "text", "text": why]], "isError": true] }

func call(_ params: J) -> J {
    let a = given(params["arguments"] as? J ?? [:])
    guard let tool = tools.first(where: { $0.name == params["name"] as? String }) else { return failed("Unknown tool.") }
    if let why = wrong(a, props: tool.props, needs: tool.needs) { return failed(why) }
    do {
        let looks = tool.reads || tool.name == "screenshot" && !isTrue(a["raise_window"])
        if !looks, inbox.stopped { throw Refused("The client ended the call. Nothing was done.") }
        let (facts, images) = try tool.run(a)
        var got: J = ["content": images + [["type": "text", "text": text(facts)]], "structuredContent": facts]
        // An element that does not offer an action is an answer, not an error.
        if facts["ok"] as? Bool == false, tool.name != "perform_action" { got["isError"] = true }
        return got
    } catch {
        let why = (error as? Refused)?.why ?? error.localizedDescription
        return tool.reads ? failed(why) : with(failed(why), ["structuredContent": ["ok": false, "implemented": true, "action": tool.name, "message": why, "error": why] as J])
    }
}

func serve() {
    while let line = inbox.next() {
        guard let m = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? J else {
            if let answer = unread(line) { send(answer) }
            continue
        }
        guard let id = m["id"] else { continue }
        var answer: J = ["jsonrpc": "2.0", "id": id]
        switch m["method"] as? String {
        case "initialize": answer["result"] = ["protocolVersion": "2025-06-18", "capabilities": ["tools": [:] as J], "serverInfo": ["name": "computer-use-mac", "version": VERSION]] as J
        case "ping": answer["result"] = [:] as J
        case "tools/list":
            answer["result"] = ["tools": tools.map { ["name": $0.name, "description": $0.about, "inputSchema": ["type": "object", "properties": $0.props, "required": $0.needs, "additionalProperties": false] as J,
                                                      "annotations": ["readOnlyHint": $0.reads, "openWorldHint": !$0.reads]] as J }]
        case "tools/call": answer["result"] = autoreleasepool { call(m["params"] as? J ?? [:]) }
        default: answer["error"] = ["code": -32601, "message": "Unknown method."] as J
        }
        if inbox.ended() { send(answer) }
    }
    exit(0)
}

switch CommandLine.arguments.dropFirst().first {
case "mcp":
    signal(SIGPIPE, SIG_IGN)
    Thread.detachNewThread {
        while let line = readLine() { autoreleasepool { inbox.put(line) } }
        inbox.close()
    }
    Thread.detachNewThread { serve() }
    RunLoop.main.add(Port(), forMode: .default)  // the list of running apps stays current only while this runs, and the system listens here for a change of keyboard layout
    while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
case "doctor": print(text(doctor()))
default: print("computer-use-mac \(VERSION)\nusage: computer-use-mac mcp | doctor")
}
