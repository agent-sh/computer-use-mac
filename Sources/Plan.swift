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
        return (kind == "number" && abs(n) <= 1e15) || (n == n.rounded() && abs(n) < 1e15)
    }
}

let MAX_COORD: Double = 1_000_000

func validCoord(_ n: Double, _ name: String) throws -> Double {
    guard n.isFinite, abs(n) <= MAX_COORD else { throw Refused("\(name) must be between -\(Int(MAX_COORD)) and \(Int(MAX_COORD)).") }
    return n
}

func validPoint(_ x: Double, _ y: Double, xName: String = "x", yName: String = "y") throws -> CGPoint {
    CGPoint(x: try validCoord(x, xName), y: try validCoord(y, yName))
}

func validateClickCount(_ times: Int) throws -> Int {
    guard (1...10).contains(times) else { throw Refused("click_count must be between 1 and 10.") }
    return times
}

/// Null is the same as left out.
func given(_ a: J) -> J { a.filter { !($0.value is NSNull) } }

private func matchesSchema(_ v: Any, _ prop: J) -> String? {
    if let branches = (prop["anyOf"] ?? prop["oneOf"]) as? [J] {
        for branch in branches {
            if matchesSchema(v, branch) == nil { return nil }
        }
        let kinds = branches.compactMap { b -> String? in
            if let all = b["enum"] as? [String] { return all.joined(separator: ", ") }
            return b["type"] as? String
        }
        return "must be \(kinds.joined(separator: " or "))."
    }
    guard let kind = prop["type"] as? String else { return nil }
    if !fits(v, kind) { return "must be \("aio".contains(kind.first!) ? "an" : "a") \(kind)." }
    if let all = prop["enum"] as? [String], !all.contains((v as! String).lowercased()) {
        return "must be \(all.joined(separator: ", "))."
    }
    if kind == "array", let itemSchema = prop["items"] as? J, let arr = v as? [Any] {
        for (idx, item) in arr.enumerated() {
            if let why = matchesSchema(item, itemSchema) { return "item \(idx) \(why)" }
        }
    }
    if kind == "object", let obj = v as? J {
        if let nestedProps = prop["properties"] as? J {
            let rejectExtra = (prop["additionalProperties"] as? Bool) == false
            let reqKeys = prop["required"] as? [String] ?? []
            for (k, val) in obj {
                if val is NSNull {
                    if reqKeys.contains(k) { return "is missing \(k)." }
                    continue
                }
                if let subProp = nestedProps[k] as? J {
                    if let why = matchesSchema(val, subProp) { return "\(k) \(why)" }
                } else if rejectExtra {
                    return "has unknown argument: \(k)."
                }
            }
            if let missing = reqKeys.first(where: { obj[$0] == nil || obj[$0] is NSNull }) {
                return "is missing \(missing)."
            }
        } else if let addProp = prop["additionalProperties"] as? J {
            for (k, val) in obj {
                if let why = matchesSchema(val, addProp) { return "\(k) \(why)" }
            }
        }
    }
    return nil
}

/// Why these arguments cannot be used, if so.
func wrong(_ a: J, props: J, needs: [String]) -> String? {
    for (k, v) in a {
        guard let prop = props[k] as? J,
              (prop["type"] is String || prop["anyOf"] is [J] || prop["oneOf"] is [J]) else {
            return "Unknown argument: \(k)."
        }
        if let why = matchesSchema(v, prop) { return "\(k) \(why)" }
        if k == "pid", let pid = v as? Int, pid <= 0 || pid_t(exactly: pid) == nil {
            return "pid must be a positive 32-bit process ID."
        }
    }
    return needs.first { a[$0] == nil }.map { "\($0) is missing." }
}

// ---- windows

/// An explicit id in named() is a request, not evidence that a window exists.
func windowForWait(_ a: J, focused: @autoclosure () -> Int?, windows: (Bool) -> [J]) throws -> J? {
    let all = windows(true)
    do {
        guard let id = try named(a, in: all) ?? focused() else { return nil }
        return all.first { $0["window_id"] as? Int == id }
    } catch let error as Refused where error.why.hasPrefix("No window matches") {
        return nil
    }
}

/// The window a call names by window_id, pid, app_id, app_name_or_bundle_identifier or title, in that order, or nil when it names none.
func named(_ a: J, in list: @autoclosure () -> [J]) throws -> Int? {
    if let id = a["window_id"] as? Int { return id }
    guard ["pid", "app_id", "app_name_or_bundle_identifier", "title", "window_title"].contains(where: { a[$0] != nil }) else { return nil }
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
    if let query = (a["app_name_or_bundle_identifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
        let low = query.lowercased()
        let exactBundle = windows.first { ($0["app_id"] as? String)?.lowercased() == low }
        if let wid = exactBundle?["window_id"] as? Int { return wid }
        let exactName = windows.first { ($0["app"] as? String)?.caseInsensitiveCompare(query) == .orderedSame }
        if let wid = exactName?["window_id"] as? Int { return wid }
        let ends = low.contains(".") ? [] : Set(windows.compactMap { ($0["app_id"] as? String)?.lowercased() }).filter { $0.split(separator: ".").last.map(String.init) == low }
        if ends.count == 1 {
            return try first("app \(query)") { ends.contains(($0["app_id"] as? String ?? "").lowercased()) }
        }
        return try first("app \(query)") {
            ($0["app"] as? String)?.range(of: query, options: .caseInsensitive) != nil ||
            ($0["app_id"] as? String)?.range(of: query, options: .caseInsensitive) != nil
        }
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

/// What a picture of the focused window takes in: the window with its attached sheets/popovers and its app's open menus. `list` is the system's, front to back,
/// and those are in front of the window. What comes after it is behind it.
func pictured(_ frame: CGRect, id: Int, pid: Int, in list: [J]) -> CGRect {
    guard let idx = list.firstIndex(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == id }) else { return frame }
    var area = frame
    let nearby = frame.insetBy(dx: -16, dy: -16)
    for w in list[..<idx] {
        guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.intValue == pid,
              let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0 || layer == 101 || layer == 3 else { continue }
        let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
        guard alpha > 0 else { continue }
        guard let b = w[kCGWindowBounds as String] as? J,
              let x = (b["X"] as? NSNumber)?.doubleValue, let y = (b["Y"] as? NSNumber)?.doubleValue,
              let width = (b["Width"] as? NSNumber)?.doubleValue, let height = (b["Height"] as? NSNumber)?.doubleValue,
              x.isFinite, y.isFinite, width.isFinite, height.isFinite, width >= 2, height >= 2 else { continue }
        let f = CGRect(x: x, y: y, width: width, height: height)
        if layer == 101 || nearby.intersects(f) { area = area.union(f) }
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
    let h = hidden.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let now, h.isEmpty || now.bundle.lowercased() != h { return now }
    return before
}

/// Would keys go to the hidden app? `keys` is the app that takes them, if known. A panel can take them while another app is in front.
func taken(front: String?, keys: String?, hidden: String) -> Bool {
    let h = hidden.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !h.isEmpty else { return false }
    return front?.lowercased() == h || keys?.lowercased() == h
}

/// The pointer acts on whatever window lies at its place, so it goes nowhere the hidden app would take it. `owner` tells whose window a click hits.
func avoid(_ hidden: String, at places: [CGPoint], owner: (CGPoint) -> String?) throws {
    let h = hidden.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if !h.isEmpty, places.contains(where: { owner($0)?.lowercased() == h }) { throw Refused("A window of an app that is never a target lies there. Nothing was sent.") }
}

struct Hit {
    let windowID: Int
    let pid: pid_t
    let bundle: String
    let layer: Int
    let bounds: CGRect
    let ownerName: String

    init(windowID: Int, pid: pid_t, bundle: String, layer: Int, bounds: CGRect, ownerName: String = "") {
        self.windowID = windowID
        self.pid = pid
        self.bundle = bundle
        self.layer = layer
        self.bounds = bounds
        self.ownerName = ownerName
    }
}

/// Verify every window-targeted pointer coordinate lands on the named window, a same-PID overlay/menu/sheet/popover,
/// the focused app's global macOS menu bar, or a sandboxed XPC Open/Save panel.
func verifyHit(_ places: [CGPoint], targetWindow: Int, targetPID: pid_t, targetFrame: CGRect, hit: (CGPoint) -> Hit?) throws {
    let nearby = targetFrame.isEmpty ? CGRect.null : targetFrame.insetBy(dx: -16, dy: -16)
    let menuBarLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
    for p in places {
        guard let h = hit(p) else {
            throw Refused("That point is outside the target window. Nothing was sent.")
        }
        if h.windowID == targetWindow { continue }
        if h.pid == targetPID {
            if h.layer > 0 { continue }
            if !nearby.isNull, !h.bounds.isEmpty, nearby.intersects(h.bounds) { continue }
            throw Refused("That point hits another window instead of the target window. Nothing was sent.")
        }
        let bLow = h.bundle.lowercased()
        // Global macOS menu bar window belongs to the focused app (verified by hold() before verifyHit).
        if h.layer == menuBarLayer && (h.ownerName == "Window Server" || bLow == "com.apple.windowserver" || bLow.isEmpty) {
            continue
        }
        // Sandboxed NSOpenPanel / NSSavePanel sheets run in an XPC service owned by the focused app.
        if bLow == "com.apple.appkit.xpc.openandsavepanelservice" {
            continue
        }
        throw Refused("Another app's window covers that point. Nothing was sent.")
    }
}

/// Known password managers and system credential dialogs where typing/keystrokes must always be blocked.
func isPasswordManager(_ bundle: String) -> Bool {
    let b = bundle.lowercased()
    guard !b.isEmpty else { return false }
    if b == "com.apple.keychainaccess" || b == "com.apple.passwords" || b == "com.apple.securityagent" { return true }
    let prefixes = [
        "com.1password.",
        "com.agilebits.onepassword",
        "com.bitwarden.",
        "org.keepassxc.",
    ]
    return prefixes.contains { b.hasPrefix($0) }
}

/// While a password field has focus, only Escape and Tab (or Shift+Tab) are allowed to leave it.
func allowedInSecret(key chord: String) -> Bool {
    let trimmed = chord.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty || trimmed.hasSuffix("+") { return false }
    let parts = trimmed.lowercased().split(separator: "+", omittingEmptySubsequences: false).map {
        $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "")
    }
    guard let last = parts.last, !last.isEmpty else { return false }
    let held = Array(parts.dropLast())
    if last == "escape" || last == "esc" { return held.isEmpty }
    if last == "tab" { return held.isEmpty || held == ["shift"] }
    return false
}

/// Dangerous macOS system chords (Lock Screen, Log Out, Force Quit) blocked unless allow_system_chord is true.
func isDangerousSystemChord(_ chord: String) -> Bool {
    let trimmed = chord.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty || trimmed.hasSuffix("+") { return false }
    let parts = trimmed.lowercased().split(separator: "+", omittingEmptySubsequences: true).map {
        $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "")
    }.filter { !$0.isEmpty }
    guard let rawKey = parts.last, !rawKey.isEmpty else { return false }
    let key = rawKey == "escape" ? "esc" : rawKey
    var mods = Set<String>()
    for rawMod in parts.dropLast() {
        switch rawMod {
        case "cmd", "command", "super", "meta": mods.insert("cmd")
        case "ctrl", "control": mods.insert("ctrl")
        case "alt", "option": mods.insert("alt")
        case "shift": mods.insert("shift")
        default: mods.insert(rawMod)
        }
    }
    if key == "q" && mods == ["cmd", "ctrl"] { return true }
    if key == "q" && mods == ["cmd", "shift"] { return true }
    if key == "q" && mods == ["cmd", "shift", "alt"] { return true }
    if key == "esc" && (mods == ["cmd", "alt"] || mods == ["cmd", "alt", "shift"]) { return true }
    return false
}

/// Chromium-based browsers and Electron apps that require AXEnhancedUserInterface / AXManualAccessibility.
func isChromiumBundle(_ bundle: String) -> Bool {
    let b = bundle.lowercased()
    guard !b.isEmpty else { return false }
    let prefixes = [
        "com.google.chrome",
        "org.chromium.chromium",
        "com.brave.browser",
        "com.microsoft.edgemac",
        "company.thebrowser.browser",
        "com.operasoftware.opera",
        "com.vivaldi.vivaldi",
        "ai.perplexity.comet",
        "com.openai.atlas",
        "com.github.electron",
    ]
    return prefixes.contains { b == $0 || b.hasPrefix($0 + ".") || b.hasPrefix($0 + "-") } || b.contains(".electron")
}

func isBrowserBundle(_ bundle: String) -> Bool {
    let b = bundle.lowercased()
    if isChromiumBundle(b) { return true }
    let others = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        "org.mozilla.firefox",
        "org.mozilla.nightly",
        "org.mozilla.firefoxdeveloperedition",
        "com.kagi.kagimacos",
        "app.zen-browser.zen",
    ]
    return others.contains { b == $0 || b.hasPrefix($0 + ".") }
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

    /// Record a tail-only read of a huge text field without transferring the full string.
    mutating func showTail(_ n: Int, tail: String, total: Int) -> J {
        let truncated = tail.unicodeScalars.count < total
        if truncated { cut.insert(n) }
        return ["content": tail, "character_count": total, "truncated": truncated]
    }

    /// A new value takes the place of the whole text. Whoever saw only a part of that text would lose the rest without knowing, so it is refused.
    func replace(_ n: Int, with value: String) throws {
        guard cut.contains(n), !value.isEmpty else { return }
        throw Refused("The snapshot shows only the end of this text, and set_value replaces all of it. Nothing was set. Call get_app_state with full_text to see all of it, or set an empty value first to drop it.")
    }

    /// Whether element `n` was truncated in this snapshot.
    func isTruncated(_ n: Int) -> Bool { cut.contains(n) }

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
    let dx = (a["dx"] as? NSNumber)?.doubleValue
    let dy = (a["dy"] as? NSNumber)?.doubleValue
    let pixels = (a["pixels"] as? NSNumber)?.doubleValue, way = (a["direction"] as? String)?.lowercased()
    if dx != nil || dy != nil {
        guard pixels == nil, way == nil, a["pages"] == nil else {
            throw Refused("Give dx/dy, pixels, or direction and pages, not a mix.")
        }
        return (max(-1e6, min(1e6, dx ?? 0)), max(-1e6, min(1e6, dy ?? 0)))
    }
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
    private var waiting: [(line: String, id: NSObject?)] = []
    private var running: NSObject?
    private var activeCall = false
    private var clientCancelled = false
    private var userCancelled = false
    private var closed = false
    private var pendingCancelIDs: [NSObject] = []
    private var _onCancel: (() -> Void)?

    var onCancel: (() -> Void)? {
        get {
            turn.lock()
            defer { turn.unlock() }
            return _onCancel
        }
        set {
            turn.lock()
            _onCancel = newValue
            turn.unlock()
        }
    }

    /// notifications/cancelled ends the request it names, or drops it when it has not begun. One that names no such request is ignored, as MCP asks.
    func put(_ line: String) {
        let m = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? J
        var fireCancel: (() -> Void)?
        turn.lock()
        if m?["method"] as? String == "notifications/cancelled" {
            guard let id = (m?["params"] as? J)?["requestId"] as? NSObject else {
                turn.unlock()
                return
            }
            waiting.removeAll { $0.id == id }
            if activeCall && running == id {
                clientCancelled = true
                fireCancel = _onCancel
            }
        } else { waiting.append((line, m?["id"] as? NSObject)) }
        turn.broadcast()
        turn.unlock()
        fireCancel?()
    }

    /// Cancel a specific request ID (used by Streamable HTTP notifications/cancelled without blocking on rpcLock).
    func cancelRequest(_ id: NSObject) {
        var fireCancel: (() -> Void)?
        turn.lock()
        waiting.removeAll { $0.id == id }
        if activeCall && running == id {
            clientCancelled = true
            fireCancel = _onCancel
        } else {
            if !pendingCancelIDs.contains(where: { $0 == id }) {
                pendingCancelIDs.append(id)
                if pendingCancelIDs.count > 64 {
                    pendingCancelIDs.removeFirst(pendingCancelIDs.count - 64)
                }
            }
        }
        turn.broadcast()
        turn.unlock()
        fireCancel?()
    }

    /// Begin tracking a call executed outside Inbox.next() (Streamable HTTP or CLI).
    /// Returns false if a prior notifications/cancelled already cancelled this request ID.
    @discardableResult
    func beginExternalCall(id: NSObject? = nil) -> Bool {
        turn.lock()
        defer { turn.unlock() }
        running = id
        activeCall = true
        userCancelled = false
        if let id, let idx = pendingCancelIDs.firstIndex(where: { $0 == id }) {
            pendingCancelIDs.remove(at: idx)
            clientCancelled = true
            return false
        }
        clientCancelled = false
        return true
    }

    /// Finish tracking an external call and reset cancellation flags so future calls are unaffected.
    /// Returns true if the client did not cancel this request via notifications/cancelled.
    @discardableResult
    func endExternalCall() -> Bool {
        turn.lock()
        defer { turn.unlock() }
        let shouldReply = !clientCancelled
        running = nil
        activeCall = false
        clientCancelled = false
        userCancelled = false
        return shouldReply
    }

    /// Cancel the currently running call immediately (used by indicator Escape kill-switch).
    /// Does not poison future calls when idle and does not suppress stdio JSON-RPC replies.
    func cancelRunning() {
        var fireCancel: (() -> Void)?
        turn.lock()
        if activeCall {
            userCancelled = true
            fireCancel = _onCancel
            turn.broadcast()
        }
        turn.unlock()
        fireCancel?()
    }

    /// The client closed its end, which is how it shuts a server down.
    func close() {
        turn.lock()
        closed = true
        let fireCancel = _onCancel
        turn.broadcast()
        turn.unlock()
        fireCancel?()
    }

    /// The next line, once there is one, or nil when the client has closed its end and none is left.
    func next() -> String? {
        turn.lock()
        defer { turn.unlock() }
        while waiting.isEmpty, !closed { turn.wait() }
        guard !waiting.isEmpty else { return nil }
        let first = waiting.removeFirst()
        running = first.id
        activeCall = true
        clientCancelled = false
        userCancelled = false
        return first.line
    }

    /// Should the call that runs end?
    var stopped: Bool {
        turn.lock()
        defer { turn.unlock() }
        return clientCancelled || userCancelled || closed
    }

    /// The call is over. Does the client still want its answer? A client-cancelled request must get none,
    /// whereas an indicator Escape cancel still returns its JSON-RPC error response so the client does not hang.
    func ended() -> Bool {
        turn.lock()
        defer { turn.unlock() }
        let shouldReply = !clientCancelled
        running = nil
        activeCall = false
        clientCancelled = false
        userCancelled = false
        return shouldReply
    }

    /// Wait, but not longer than the call may run.
    func pause(_ ms: Int) {
        let end = Date().addingTimeInterval(Double(ms) / 1000)
        turn.lock()
        defer { turn.unlock() }
        while !clientCancelled, !userCancelled, !closed, turn.wait(until: end) {}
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
    var results: [J] = [], images: [J] = [], latest: String?, lastWindow: Int?, allOK = true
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
            if stopped() {
                results.append(["step": i, "action": "sleep(\(ms)ms)", "ok": false, "error": "The client ended the call."])
                allOK = false
                break
            }
            results.append(["step": i, "action": "sleep(\(ms)ms)", "ok": true])
            continue
        }
        var step: J = ["step": i, "action": tool.isEmpty ? "invalid" : tool], why: String?
        if tool.isEmpty { why = "step must set either tool or sleep_ms" }
        else if ms != nil { why = "step cannot set both tool and sleep_ms" }
        else if tool == "run_batch" { why = "run_batch is not callable from run_batch" }
        else {
            var args = given(s["args"] as? J ?? [:])
            let needsShot = args["element_index"] != nil || args["element_identifier"] != nil || args["object_ref"] != nil || args["start_element_index"] != nil || args["end_element_index"] != nil
            if passes, let latest, needsShot, args["snapshot_id"] == nil { args["snapshot_id"] = latest }
            let got = run(tool, args), facts = got["structuredContent"] as? J, content = got["content"] as? [J] ?? []
            images += content.filter { $0["type"] as? String == "image" }
            if images.count > 2 { images.removeFirst(images.count - 2) }
            step["result"] = facts
            if isTrue(got["isError"]) || facts?["ok"] as? Bool == false {
                why = facts?["error"] as? String ?? facts?["message"] as? String ?? content.compactMap { $0["text"] as? String }.first ?? "failed"
            } else {
                let id = facts?["window_id"] as? Int ?? args["window_id"] as? Int
                if let id, id != lastWindow {
                    lastWindow = id
                    latest = nil
                }
                latest = facts?["snapshot_id"] as? String ?? latest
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
    got["window_id"] = lastWindow
    return (got, images)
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
