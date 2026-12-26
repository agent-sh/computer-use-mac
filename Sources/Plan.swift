import ApplicationServices
import Foundation

// What a call means, decided without touching the desktop, so tests/plan_test.swift can check it anywhere.

typealias J = [String: Any]

struct Refused: Error { let why: String; init(_ why: String) { self.why = why } }

func isTrue(_ v: Any?) -> Bool { v as? Bool == true }

// ---- arguments

private func fits(_ v: Any, _ kind: String) -> Bool {
    let flag = CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID()
    switch kind {
    case "string": return v is String
    case "boolean": return flag
    case "array": return v is [Any]
    case "object": return v is J
    default:
        guard !flag, let n = (v as? NSNumber)?.doubleValue, n.isFinite else { return false }
        return kind == "number" || (n == n.rounded() && abs(n) < 1e15)
    }
}

/// Null is the same as left out.
func given(_ a: J) -> J { a.filter { !($0.value is NSNull) } }

/// Why these arguments cannot be used, if so.
func wrong(_ a: J, props: J, needs: [String]) -> String? {
    for (k, v) in a {
        guard let prop = props[k] as? J, let kind = prop["type"] as? String else { return "Unknown argument: \(k)." }
        if !fits(v, kind) { return "\(k) must be \("aio".contains(kind.first!) ? "an" : "a") \(kind)." }
        if let all = prop["enum"] as? [String], !all.contains((v as! String).lowercased()) { return "\(k) must be \(all.joined(separator: ", "))." }
    }
    return needs.first { a[$0] == nil }.map { "\($0) is missing." }
}

// ---- windows

/// The window a call names by window_id, pid, app_id or title, in that order, or nil when it names none.
func named(_ a: J, in list: @autoclosure () -> [J]) throws -> Int? {
    if let id = a["window_id"] as? Int { return id }
    guard ["pid", "app_id", "title", "window_title"].contains(where: { a[$0] != nil }) else { return nil }
    let windows = list()
    func first(_ what: String, _ fits: (J) -> Bool) throws -> Int {
        guard let w = windows.first(where: fits) else { throw Refused("No window matches \(what).") }
        return w["window_id"] as! Int
    }
    if let pid = a["pid"] as? Int {
        guard windows.filter({ $0["pid"] as? Int == pid }).count < 2 else { throw Refused("pid \(pid) has several windows. Use window_id.") }
        return try first("pid \(pid)") { $0["pid"] as? Int == pid }
    }
    // list_windows gives an empty app_id to every app without a bundle id, so it names none of them.
    if let app = (a["app_id"] as? String)?.lowercased(), !app.isEmpty {
        let all = Set(windows.compactMap { ($0["app_id"] as? String)?.lowercased() })
        if all.contains(app) { return try first("app_id \(app)") { ($0["app_id"] as? String)?.lowercased() == app } }
        let ends = app.contains(".") ? [] : all.filter { $0.split(separator: ".").last.map(String.init) == app }
        guard ends.count < 2 else { throw Refused("app_id \(app) matches several apps. Use the full app_id.") }
        return try first("app_id \(app)") { ends.contains(($0["app_id"] as? String ?? "").lowercased()) }
    }
    if let title = (a["title"] ?? a["window_title"]) as? String {
        guard !title.isEmpty else { throw Refused("The title is empty.") }
        // "Notes" is the window called that, even while "Meeting notes" is in front of it.
        let exact = windows.contains { ($0["title"] as? String)?.caseInsensitiveCompare(title) == .orderedSame }
        return try first("the title") {
            let its = $0["title"] as? String ?? ""
            return exact ? its.caseInsensitiveCompare(title) == .orderedSame : its.range(of: title, options: .caseInsensitive) != nil
        }
    }
    throw Refused("The app_id is empty. Use window_id.")
}

/// What a picture of the focused window takes in: the window with its sheets and its app's open menus. `list` is the system's, front to back,
/// and those are in front of the window. What comes after it is behind it.
func pictured(_ frame: CGRect, id: Int, pid: Int, in list: [J]) -> CGRect {
    var area = frame
    for w in list.prefix(while: { $0[kCGWindowNumber as String] as? Int != id }) {
        guard w[kCGWindowOwnerPID as String] as? Int == pid, let layer = w[kCGWindowLayer as String] as? Int, layer == 0 || layer == 101 || layer == 3,
              let b = w[kCGWindowBounds as String] as? [String: Double] else { continue }
        let f = CGRect(x: b["X"]!, y: b["Y"]!, width: b["Width"]!, height: b["Height"]!)
        if layer != 0 || frame.contains(CGPoint(x: f.midX, y: f.midY)) { area = area.union(f) }
    }
    return area
}

/// Input for a window goes out only while that window has the focus, and none while the hidden app has it.
/// When the window is not known, `app` is the one that had the focus when the call began, and `now` the one that has it.
func hold(_ meant: Int?, focused: Int?, hidden: Bool = false, app: pid_t? = nil, now: pid_t? = nil) throws {
    if hidden { throw Refused("An app that is never a target has the focus. Nothing was sent. Use activate_window first.") }
    if let meant, meant != focused { throw Refused("That window is not focused. Nothing was sent. Use activate_window first.") }
    if meant == nil, let app, app != now { throw Refused("Another app has the focus now. Nothing was sent.") }
}

typealias App = (pid: pid_t, app: String, bundle: String)

/// The app to read. While the hidden one is in front, the app before it still counts.
func leading(_ now: App?, before: App?, hidden: String) -> App? {
    if let now, now.bundle != hidden || hidden.isEmpty { return now }
    return before
}

/// Would keys go to the hidden app? `keys` is the app that takes them, if known. A panel can take them while another app is in front.
func taken(front: String?, keys: String?, hidden: String) -> Bool { !hidden.isEmpty && (front == hidden || keys == hidden) }

/// The pointer acts on whatever window lies at its place, so it goes nowhere the hidden app would take it. `owner` tells whose window a click hits.
func avoid(_ hidden: String, at places: [CGPoint], owner: (CGPoint) -> String?) throws {
    if !hidden.isEmpty, places.contains(where: { owner($0) == hidden }) { throw Refused("A window of an app that is never a target lies there. Nothing was sent.") }
}

/// Why typing ended after `typed` characters. A call that sent nothing keeps its own words.
func cut(_ typed: Int, of all: Int, _ why: String) -> String {
    if typed == 0 { return why }
    return "Typed \(typed) of \(all) characters, then stopped: \(why.replacingOccurrences(of: "Nothing was sent.", with: "The last ones may have gone elsewhere."))"
}

/// Screens in reading order: rows from top to bottom, each from left to right.
func reading(_ frames: [CGRect]) -> [Int] {
    var rows: [(end: CGFloat, items: [Int])] = []
    for i in frames.indices.sorted(by: { frames[$0].minY < frames[$1].minY }) {
        if let last = rows.last, frames[i].minY < last.end {
            rows[rows.count - 1] = (max(last.end, frames[i].maxY), last.items + [i])
        } else { rows.append((frames[i].maxY, [i])) }
    }
    return rows.flatMap { $0.items.sorted { frames[$0].minX < frames[$1].minX } }
}

// ---- controls

/// What a text field holds, as a snapshot tells it. Of a long text that is only the end, unless `full` asks for all of it, and it says so.
func fieldText(_ value: String, full: Bool = false) -> J {
    let shown = full ? value : String(value.suffix(2000)), all = value.unicodeScalars.count
    return ["content": shown, "character_count": all, "truncated": shown.unicodeScalars.count < all]
}

/// The name of a control, or the words of a label. Of a long one that is only the beginning, unless `full` asks for all of it, and it says so.
func nameText(_ name: String, full: Bool = false) -> J {
    let shown = full ? name : String(name.prefix(200))
    return shown.unicodeScalars.count < name.unicodeScalars.count ? ["name": shown, "name_truncated": true] : ["name": shown]
}

/// The texts of a snapshot, and which of them it shows only a part of. Elements go by their index.
struct Texts {
    private var cut = Set<Int>()

    mutating func show(_ n: Int, _ value: String, full: Bool) -> J {
        let text = fieldText(value, full: full)
        if isTrue(text["truncated"]) { cut.insert(n) }
        return text
    }

    /// A new value takes the place of the whole text. Whoever saw only a part of that text would lose the rest without knowing, so it is refused.
    func replace(_ n: Int, with value: String) throws {
        guard cut.contains(n), !value.isEmpty else { return }
        throw Refused("The snapshot shows only the end of this text, and set_value replaces all of it. Nothing was set. Call get_app_state with full_text to see all of it, or set an empty value first to drop it.")
    }

    /// Once a value was set and read back, all of it is known.
    mutating func replaced(_ n: Int) { cut.remove(n) }
}

// ---- actions

/// "AXShowMenu" is "show menu". An app's own action goes by the name the app gave it.
func actionName(_ raw: String) -> String {
    if raw.hasPrefix("Name:") { return String(raw.dropFirst(5).prefix { !$0.isNewline }) }
    guard raw.hasPrefix("AX") else { return raw }
    return raw.dropFirst(2).reduce(into: "") { $0 += ($1.isUppercase && !$0.isEmpty ? " " : "") + $1.lowercased() }
}

/// The action asked for by name or by its place in the list. Without one: press, or else the first.
func action(_ asked: String?, of all: [String]) -> String? {
    guard let asked else { return all.contains("AXPress") ? "AXPress" : all.first }
    if let n = Int(asked) { return all.indices.contains(n) ? all[n] : nil }
    func plain(_ s: String) -> String { s.lowercased().filter { !" _-".contains($0) } }
    return all.first { [plain($0), plain(actionName($0))].contains(plain(asked)) }
}

/// Did the element take the action? A button that opens a menu answers only after the menu closes, so a late answer is fine.
/// An app that has quit gives the same error, and its answer never comes.
func took(_ got: AXError, alive: Bool) -> Bool { got == .success || got == .cannotComplete && alive }

/// Does this process still run?
func runs(_ pid: pid_t) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }

// ---- scrolling

/// How far to scroll, in points right and down. A page is five notches of 100 points.
func distance(_ a: J) throws -> (dx: Double, dy: Double) {
    let pixels = (a["pixels"] as? NSNumber)?.doubleValue, way = (a["direction"] as? String)?.lowercased()
    if let pixels {
        guard way == nil, a["pages"] == nil else { throw Refused("Give pixels, or direction and pages, not both.") }
        return (0, max(-1e6, min(1e6, pixels)))
    }
    guard let way else { throw Refused("Give direction, or pixels.") }
    let pages = abs((a["pages"] as? NSNumber)?.doubleValue ?? 1)
    guard pages <= 100 else { throw Refused("pages must be at most 100.") }
    let far = max(1, (pages * 5).rounded()) * 100
    return ["up": (0, -far), "down": (0, far), "left": (-far, 0), "right": (far, 0)][way]!
}

// ---- places

/// Where the pointer goes for an element: the middle of the part that shows, or nil when none does.
/// `clip` is what it can show in, such as its window. Of a part that lies across two screens the bigger one counts.
/// Chrome gives an element out of sight a strip of one point at the edge of the page, so a part thinner than `least` does not count.
func aim(at f: CGRect, in clip: CGRect, on screens: [CGRect] = [.infinite], least: CGFloat = 2) -> CGPoint? {
    let parts = screens.map { f.intersection(clip).intersection($0) }.filter { $0.width >= least && $0.height >= least }
    return parts.max { $0.width * $0.height < $1.width * $1.height }.map { CGPoint(x: $0.midX, y: $0.midY) }
}

/// What an element can show in: its window, and each scroll area around it. `above` is what lies around it, the nearest first.
/// A popover, a sheet or an open menu lies over its window, so what is around that does not hide it. A web page has menus too, but those scroll with it.
/// Without the `whole` way up to the window it is not known which kind a menu is, so the window counts.
func sight(through above: [(role: String, frame: CGRect)], in window: CGRect, whole: Bool = true) -> CGRect {
    let page = whole ? above.lastIndex { $0.role == "AXWebArea" } ?? -1 : above.count
    var area = CGRect.infinite
    for (i, (role, frame)) in above.enumerated() {
        let over = i > page && ["AXPopover", "AXSheet", "AXMenu"].contains(role)
        if over || role == "AXScrollArea", frame.width > 0, frame.height > 0 { area = area.intersection(frame) }
        if over { return area.isInfinite ? window : area }
    }
    return area.intersection(window)
}

// ---- requests

/// The lines of the client in their order, and whether it still wants the call that runs. One thread puts lines in, another takes them out.
final class Inbox {
    private let turn = NSCondition()
    private var waiting: [(line: String, id: NSObject?)] = [], running: NSObject?, cancelled = false, closed = false

    /// notifications/cancelled ends the request it names, or drops it when it has not begun. One that names no such request is ignored, as MCP asks.
    func put(_ line: String) {
        let m = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? J
        turn.lock()
        defer { turn.unlock() }
        if m?["method"] as? String == "notifications/cancelled" {
            guard let id = (m?["params"] as? J)?["requestId"] as? NSObject else { return }
            waiting.removeAll { $0.id == id }
            if running == id { cancelled = true }
        } else { waiting.append((line, m?["id"] as? NSObject)) }
        turn.broadcast()
    }

    /// The client closed its end, which is how it shuts a server down.
    func close() {
        turn.lock()
        defer { turn.unlock() }
        closed = true
        turn.broadcast()
    }

    /// The next line, once there is one, or nil when the client has closed its end and none is left.
    func next() -> String? {
        turn.lock()
        defer { turn.unlock() }
        while waiting.isEmpty, !closed { turn.wait() }
        guard !waiting.isEmpty else { return nil }
        let first = waiting.removeFirst()
        running = first.id
        cancelled = false
        return first.line
    }

    /// Should the call that runs end?
    var stopped: Bool {
        turn.lock()
        defer { turn.unlock() }
        return cancelled || closed
    }

    /// The call is over. Does the client still want its answer? A cancelled request must get none.
    func ended() -> Bool {
        turn.lock()
        defer { turn.unlock() }
        running = nil
        return !cancelled
    }

    /// Wait, but not longer than the call may run.
    func pause(_ ms: Int) {
        let end = Date().addingTimeInterval(Double(ms) / 1000)
        turn.lock()
        defer { turn.unlock() }
        while !cancelled, !closed, turn.wait(until: end) {}
    }
}

// ---- batches

let STEP: J = ["tool": ["type": "string"], "args": ["type": "object"], "sleep_ms": ["type": "integer"]]

/// Run steps strictly in order and stop at the first that fails, or once `stopped` is true. `run` answers like tools/call does.
func batch(_ a: J, pause: (Int) -> Void, stopped: () -> Bool = { false }, run: (String, J) -> J) throws -> (J, [J]) {
    guard let steps = (a["steps"] as? [J])?.map(given), (1...100).contains(steps.count) else { throw Refused("steps must be 1 to 100 objects.") }
    for (i, s) in steps.enumerated() {
        if let why = wrong(s, props: STEP, needs: []) { throw Refused("Step \(i): \(why) Nothing was run.") }
    }
    let delay = max(0, min(a["delay_ms"] as? Int ?? 0, 5000)), stops = a["stop_on_error"] as? Bool ?? true, passes = a["auto_snapshot_id"] as? Bool ?? true
    let began = Date()
    var results: [J] = [], images: [J] = [], latest: String?, allOK = true
    for (i, s) in steps.enumerated() {
        let tool = s["tool"] as? String ?? "", ms = s["sleep_ms"] as? Int
        if stopped() {
            results.append(["step": i, "action": tool.isEmpty ? "sleep" : tool, "ok": false, "error": "The client ended the call."])
            allOK = false
            break
        }
        if tool.isEmpty, let ms {
            let ms = max(0, min(ms, 30000))
            pause(ms)
            results.append(["step": i, "action": "sleep(\(ms)ms)", "ok": true])
            continue
        }
        var step: J = ["step": i, "action": tool.isEmpty ? "invalid" : tool], why: String?
        if tool.isEmpty { why = "step must set either tool or sleep_ms" }
        else if ms != nil { why = "step cannot set both tool and sleep_ms" }
        else if tool == "run_batch" { why = "run_batch is not callable from run_batch" }
        else {
            var args = s["args"] as? J ?? [:]
            if passes, let latest, args["element_index"] != nil, args["snapshot_id"] == nil { args["snapshot_id"] = latest }
            let got = run(tool, args), facts = got["structuredContent"] as? J, content = got["content"] as? [J] ?? []
            latest = facts?["snapshot_id"] as? String ?? latest
            images += content.filter { $0["type"] as? String == "image" }
            step["result"] = facts
            if isTrue(got["isError"]) || facts?["ok"] as? Bool == false {
                why = facts?["error"] as? String ?? facts?["message"] as? String ?? content.compactMap { $0["text"] as? String }.first ?? "failed"
            }
        }
        step["ok"] = why == nil
        step["error"] = why
        results.append(step)
        if why != nil {
            allOK = false
            if stops { break }
        }
        if delay > 0, i + 1 < steps.count { pause(delay) }
    }
    // A tree that a later step replaced cannot be acted on any more, so only its size is told.
    for i in results.indices {
        guard var facts = results[i]["result"] as? J, let tree = facts["accessibility_tree"] as? [Any], facts["snapshot_id"] as? String != latest else { continue }
        facts["accessibility_tree"] = nil
        facts["accessibility_tree_omitted_nodes"] = tree.count
        results[i]["result"] = facts
    }
    var got: J = ["ok": allOK, "completed_steps": results.count, "total_steps": steps.count, "elapsed_ms": Int(Date().timeIntervalSince(began) * 1000), "results": results]
    got["snapshot_id"] = latest
    return (got, images.suffix(2))
}

// ---- answers

/// An answer as JSON. An app may report what JSON cannot hold: a title cut inside an emoji, or a number without an end. Those are replaced, so the rest still arrives.
func text(_ v: Any) -> String {
    func clean(_ v: Any) -> Any {
        switch v {
        case let v as J: return v.mapValues(clean)
        case let v as [Any]: return v.map(clean)
        case let v as String: return String(decoding: v.utf16, as: UTF16.self)
        default: return JSONSerialization.isValidJSONObject([v]) ? v : NSNull()
        }
    }
    // It ends the process when asked to write what it cannot.
    func written(_ v: Any) -> Data? { JSONSerialization.isValidJSONObject(v) ? try? JSONSerialization.data(withJSONObject: v) : nil }
    return String(data: written(v) ?? written(clean(v)) ?? Data("{}".utf8), encoding: .utf8)!
}

/// The answer to a line that cannot be read as a request, or nil when none is due. Without one its client would wait for nothing.
func unread(_ line: String) -> J? {
    struct Head: Decodable {
        enum Key: CodingKey { case id }
        var id: Any?
        init(from decoder: Decoder) throws {
            let all = try decoder.container(keyedBy: Key.self)
            guard all.contains(.id) else { return }
            id = try (try? all.decode(Int.self, forKey: .id)) ?? all.decode(String.self, forKey: .id)
        }
    }
    if line.allSatisfy(\.isWhitespace) { return nil }
    var id: Any = NSNull()
    // This reads only the id, so what is wrong elsewhere in the line does not matter.
    if let head = try? JSONDecoder().decode(Head.self, from: Data(line.utf8)) {
        guard let its = head.id else { return nil }
        id = its
    }
    let other = (try? JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed)) != nil
    let error: J = other ? ["code": -32600, "message": "A request is one JSON object. Nothing was done."] : ["code": -32700, "message": "The request is not JSON that can be read. Nothing was done."]
    return ["jsonrpc": "2.0", "id": id, "error": error]
}
