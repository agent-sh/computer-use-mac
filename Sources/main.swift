import AppKit

// computer-use-mac: see and use the focused window of a Mac, over MCP. Tool names and results follow computer-use-linux.

let VERSION = "0.1.0"
let desk = Desk()

func doctor() -> J {
    ["accessibility": AXIsProcessTrusted(), "screen_recording": CGPreflightScreenCaptureAccess(), "version": VERSION,
     "note": "macOS gives these to the app that started this server. Allow that app in System Settings, Privacy & Security."]
}

struct Tool {
    let name: String, about: String, reads: Bool, props: J, needs: [String]
    let run: (J) throws -> (J, Data?)
}

func int(_ a: J, _ k: String) -> Int? { (a[k] as? NSNumber)?.intValue }
func num(_ a: J, _ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue }
func point(_ a: J) -> CGPoint? { num(a, "x").flatMap { x in num(a, "y").map { CGPoint(x: x, y: $0) } } }
func ready() throws { if !AXIsProcessTrusted() { throw Refused("Accessibility is not allowed for the app that started this server.") } }

let N: J = ["type": "number"], I: J = ["type": "integer"], S: J = ["type": "string"]
let ELEMENT: J = ["element_index": I, "snapshot_id": S]
func with(_ a: J, _ b: J) -> J { a.merging(b) { $1 } }

let tools = [
    Tool(name: "doctor", about: "Report the macOS permissions this server has.", reads: true, props: [:], needs: []) { _ in (doctor(), nil) },
    Tool(name: "list_windows", about: "List the windows on screen, front to back, with title, app, bounds in screen points and which one is focused.", reads: true, props: [:], needs: []) { _ in try ready(); return (desk.windows(), nil) },
    Tool(name: "get_app_state", about: "List the controls of the focused window and its open menus. Pass element_index with the result's snapshot_id to act on one; a later snapshot replaces it. typing.target is the field that text belongs in when none was named: on a web page its own field, never typing.address_bar. It is absent when the page has several, so choose from typing.page_fields.", reads: true, props: ["window_id": I], needs: []) { a in try ready(); return (try desk.state(int(a, "window_id")), nil) },
    Tool(name: "screenshot", about: "A picture of the focused window with its open menus. A place x, y in it is bounds.x + x * bounds.width / width on the screen, and the same for y.", reads: true, props: ["window_id": I, "max_size": I, "quality": N], needs: []) { a in
        let (data, facts) = try desk.picture(int(a, "window_id"), num(a, "max_size") ?? 1568, num(a, "quality") ?? 0.8)
        return (facts, data)
    },
    Tool(name: "click", about: "Click an element, or a place in screen points. An element that offers a press action gets it without moving the pointer. The pointer is put back where it was.", reads: false, props: with(ELEMENT, ["x": N, "y": N, "click_count": I]), needs: []) { a in
        try ready()
        if let n = int(a, "element_index") {
            let shot = a["snapshot_id"] as? String
            if try desk.press(shot, n) { return (["ok": true, "how": "press"], nil) }
            Input.click(try desk.center(shot, n), int(a, "click_count") ?? 1)
        } else if let p = point(a) { Input.click(p, int(a, "click_count") ?? 1) } else { throw Refused("Give element_index, or x and y.") }
        return (["ok": true, "how": "pointer"], nil)
    },
    Tool(name: "perform_action", about: "Use an element without the pointer: press it, or focus it. ok is false when the element does not offer that.", reads: false, props: with(ELEMENT, ["action": ["type": "string", "enum": ["press", "focus"]]]), needs: ["element_index"]) { a in
        try ready()
        let n = int(a, "element_index")!, shot = a["snapshot_id"] as? String
        return (["ok": a["action"] as? String == "focus" ? try desk.focus(shot, n) : try desk.press(shot, n)], nil)
    },
    Tool(name: "type_text", about: "Type text where the caret is, after focusing element_index if given. Password fields are refused.", reads: false, props: with(ELEMENT, ["text": S]), needs: ["text"]) { a in
        try ready()
        if let n = int(a, "element_index"), try !desk.focus(a["snapshot_id"] as? String, n) { throw Refused("The element did not take the focus.") }
        if desk.secret() { throw Refused("password field") }
        Input.type(a["text"] as! String)
        return (["ok": true], nil)
    },
    Tool(name: "press_key", about: "Press a key or a combination, such as Return, cmd+s or cmd+shift+t.", reads: false, props: ["key": S], needs: ["key"]) { a in
        try ready()
        guard Input.key(a["key"] as! String) else { throw Refused("Unknown key.") }
        return (["ok": true], nil)
    },
    Tool(name: "scroll", about: "Scroll at a place in screen points. Positive pixels go down.", reads: false, props: ["x": N, "y": N, "pixels": N], needs: ["x", "y", "pixels"]) { a in
        try ready()
        Input.scroll(point(a)!, max(-1e6, min(1e6, num(a, "pixels")!)))
        return (["ok": true], nil)
    },
]

func text(_ v: Any) -> String { String(data: (try? JSONSerialization.data(withJSONObject: v)) ?? Data("{}".utf8), encoding: .utf8)! }
func send(_ m: J) { FileHandle.standardOutput.write(Data((text(m) + "\n").utf8)) }
func failed(_ why: String) -> J { ["content": [["type": "text", "text": why]], "isError": true] }

func call(_ params: J) -> J {
    let a = params["arguments"] as? J ?? [:]
    guard let tool = tools.first(where: { $0.name == params["name"] as? String }) else { return failed("Unknown tool.") }
    for (k, v) in a {
        guard let kind = (tool.props[k] as? J)?["type"] as? String else { return failed("Unknown argument: \(k).") }
        if kind == "string" ? !(v is String) : !(v is NSNumber) || !(v as! NSNumber).doubleValue.isFinite { return failed("\(k) must be a \(kind).") }
    }
    if let k = tool.needs.first(where: { a[$0] == nil }) { return failed("\(k) is missing.") }
    do {
        let (facts, image) = try tool.run(a)
        var content: [J] = [["type": "text", "text": text(facts)]]
        if let image { content.insert(["type": "image", "mimeType": "image/jpeg", "data": image.base64EncodedString()], at: 0) }
        return ["content": content, "structuredContent": facts]
    } catch { return failed((error as? Refused)?.why ?? error.localizedDescription) }
}

func serve() {
    while let line = readLine() {
        guard let m = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? J else { continue }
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
        send(answer)
    }
    exit(0)
}

switch CommandLine.arguments.dropFirst().first {
case "mcp":
    signal(SIGPIPE, SIG_IGN)
    Thread.detachNewThread { serve() }
    RunLoop.main.add(Port(), forMode: .default)  // the list of running apps stays current only while this runs
    while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
case "doctor": print(text(doctor()))
default: print("computer-use-mac \(VERSION)\nusage: computer-use-mac mcp | doctor")
}
