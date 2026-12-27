import AppKit
import ApplicationServices
import Foundation

// computer-use-mac: see and use the windows of a Mac over MCP (stdio / Streamable HTTP) or composable --json CLI.

let VERSION = "1.0.0"
let desk = Desk()
let inbox = Inbox()
let waiter = Waiter()
let auditLogResult: Result<AuditLog?, Error> = Result { try AuditLog.fromEnvironment() }
let auditLog: AuditLog? = try? auditLogResult.get()
let rpcLock = NSLock()

func envBool(_ key: String) -> Bool {
    guard let raw = ProcessInfo.processInfo.environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
        return false
    }
    return ["1", "true", "yes", "on"].contains(raw)
}

func int(_ a: J, _ k: String) -> Int? { (a[k] as? NSNumber)?.intValue }
func num(_ a: J, _ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue }
func low(_ a: J, _ k: String) -> String? { (a[k] as? String)?.lowercased() }
func ready() throws { if !AXIsProcessTrusted() { throw Refused("Accessibility is not allowed for the app that started this server.") } }

func with(_ a: J, _ b: J) -> J { a.merging(b) { $1 } }
func withAll(_ dicts: J...) -> J { dicts.reduce(into: J()) { acc, d in acc.merge(d) { $1 } } }

struct ToolAnnotations {
    let readOnly: Bool
    let destructive: Bool
    let idempotent: Bool
    let openWorld: Bool

    var json: J {
        [
            "readOnlyHint": readOnly,
            "destructiveHint": destructive,
            "idempotentHint": idempotent,
            "openWorldHint": openWorld,
        ]
    }
}

struct Tool {
    let name: String
    let about: String
    let annotations: ToolAnnotations
    let props: J
    let needs: [String]
    let run: (J, Bool) throws -> (J, [J])
}

// ---- Shared schema building blocks

let N: J = ["type": "number"], I: J = ["type": "integer"], S: J = ["type": "string"], B: J = ["type": "boolean"]
func oneOf(_ all: String...) -> J { ["type": "string", "enum": all] }
let STRING_ARRAY: J = ["type": "array", "items": S]
let RECT_SCHEMA: J = [
    "type": "object",
    "properties": ["x": N, "y": N, "width": N, "height": N] as J,
    "required": ["x", "y", "width", "height"],
    "additionalProperties": false,
]
let WINDOW: J = ["window_id": I, "pid": I, "app_id": S, "title": S, "app_name_or_bundle_identifier": S]
let ITS_WINDOW: J = ["window_id": I, "pid": I, "app_id": S, "window_title": S, "app_name_or_bundle_identifier": S]
let ELEMENT: J = ["element_index": I, "snapshot_id": S, "element_identifier": S, "object_ref": S]
let SELECTOR: J = ["role": S, "name": S, "text": S, "states": STRING_ARRAY]
let SELECTOR_NO_TEXT: J = ["role": S, "name": S, "states": STRING_ARRAY]
let TREE_DETAIL: J = oneOf("minimal", "compact", "full")
let DELIVERY: J = oneOf("focus", "background")
let MODIFIERS_SCHEMA: J = ["type": "array", "items": oneOf("cmd", "command", "ctrl", "control", "alt", "option", "shift", "super", "meta")]
let SHOT_SHAPE: J = [
    "max_size": I, "max_width": I, "max_height": I, "scale": N, "max_bytes": I,
    "format": oneOf("jpeg", "png"), "quality": I, "screenshot_file_path": S,
]
let SCREENSHOT_AFTER: J = [
    "anyOf": [
        ["type": "boolean"] as J,
        ["type": "string", "enum": ["screen", "window"]] as J,
    ]
]
let OBSERVE_AFTER: J = with(
    [
        "screenshot_after": SCREENSHOT_AFTER,
        "include_tree": B,
        "diff_against": S,
        "annotate": B,
        "visible_only": B,
        "interactive_only": B,
        "tree_detail": TREE_DETAIL,
        "max_tree_bytes": I,
    ],
    SHOT_SHAPE
)
let FOCUS = " With a window named, nothing is sent unless it has the focus (unless delivery is background)."

// ---- Target, element, bounds & screenshot helpers

func hasWindowQuery(_ a: J) -> Bool {
    ["window_id", "pid", "app_id", "app_name_or_bundle_identifier", "title", "window_title"].contains { a[$0] != nil }
}

func target(_ a: J, includeHidden: Bool = false) throws -> Int? {
    do {
        return try named(a, in: desk.windows())
    } catch let err as Refused where includeHidden && err.why.hasPrefix("No window matches") {
        return try named(a, in: desk.windows(includeHidden: true))
    }
}

func hasElementQuery(_ a: J, allowTextSelector: Bool = true) -> Bool {
    if int(a, "element_index") != nil { return true }
    if let ref = a["object_ref"] as? String, !ref.isEmpty { return true }
    if let ref = a["element_identifier"] as? String, !ref.isEmpty { return true }
    let sel = allowTextSelector
        ? ElementSelector.from(a)
        : ElementSelector(role: a["role"] as? String, name: a["name"] as? String, text: nil, states: (a["states"] as? [Any])?.compactMap { $0 as? String })
    return sel != nil && !sel!.isEmpty
}

func resolveElement(
    _ a: J,
    window: Int?,
    allowTextSelector: Bool = true
) throws -> (snapshot: Snapshot, index: Int, element: AXUIElement)? {
    let elemIdx = int(a, "element_index")
    let objRef = (a["object_ref"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let elemIdent = (a["element_identifier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let effectiveRef = objRef ?? elemIdent
    let sel: ElementSelector? = allowTextSelector
        ? ElementSelector.from(a)
        : {
            let s = ElementSelector(role: a["role"] as? String, name: a["name"] as? String, text: nil, states: (a["states"] as? [Any])?.compactMap { $0 as? String })
            return s.isEmpty ? nil : s
        }()

    guard elemIdx != nil || effectiveRef != nil || sel != nil else { return nil }

    let shot = (a["snapshot_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let resolved: (snapshot: Snapshot, index: Int, element: AXUIElement)
    if let shot {
        resolved = try desk.resolve(snapshotID: shot, elementIndex: elemIdx, objectRef: effectiveRef, selector: sel)
    } else if elemIdx != nil || effectiveRef != nil {
        let preferredShot = window.flatMap { desk.store.getForWindow($0)?.id }
        resolved = try desk.resolve(snapshotID: preferredShot, elementIndex: elemIdx, objectRef: effectiveRef, selector: sel)
    } else if let sel {
        // Semantic-only selector without snapshot_id: use cached snapshot for window (or focused window) if present, else capture fresh.
        let cachedID: String?
        if let window {
            cachedID = desk.store.getForWindow(window)?.id
        } else if let fw = desk.focus().window {
            cachedID = desk.store.getForWindow(fw)?.id
        } else {
            cachedID = desk.store.latestID
        }
        if let cachedID, let hit = try? desk.resolve(snapshotID: cachedID, selector: sel) {
            resolved = hit
        } else {
            let (_, freshSnap) = try desk.state(window, visibleOnly: false, fullText: false)
            resolved = try desk.resolve(snapshotID: freshSnap.id, selector: sel)
        }
    } else {
        return nil
    }

    if let objRef, let elemIdent, objRef != elemIdent {
        let other = try desk.resolve(snapshotID: resolved.snapshot.id, objectRef: elemIdent)
        if other.index != resolved.index {
            throw Refused("object_ref \(objRef) does not match element_identifier \(elemIdent).")
        }
    }

    if let window, resolved.snapshot.windowID != window {
        throw Refused("The element is in another window. Nothing was sent.")
    }
    return resolved
}

/// Call this last before foreground input goes out. The focus may have moved since the call began.
func hold(_ window: Int?, keys: Bool = false, app: pid_t? = nil) throws {
    if inbox.stopped { throw Refused("The client ended the call. Nothing was sent.") }
    guard window != nil || keys else { return }
    let now = desk.focus()
    try hold(window, focused: now.window, hidden: now.hidden, app: app, now: now.app)
}

func hold(_ window: Int?, at places: [CGPoint]) throws {
    try desk.avoidHidden(at: places)
    try hold(window)
    if let window { try desk.verifyTarget(window, at: places) }
}

private func strictDouble(_ v: Any?) -> Double? {
    guard let v else { return nil }
    if CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() { return nil }
    guard let d = (v as? NSNumber)?.doubleValue, d.isFinite else { return nil }
    return d
}

func parseRectArg(_ a: J, _ key: String, relativeTo window: Int? = nil, allowRelative: Bool = false) throws -> CGRect? {
    guard let dict = a[key] as? J else { return nil }
    let allowedKeys: Set<String> = ["x", "y", "width", "height"]
    for k in dict.keys where !allowedKeys.contains(k) {
        throw Refused("\(key) has unknown argument: \(k).")
    }
    guard let x = strictDouble(dict["x"]),
          let y = strictDouble(dict["y"]),
          let w = strictDouble(dict["width"]),
          let h = strictDouble(dict["height"]) else {
        throw Refused("\(key) must specify numeric x, y, width, and height.")
    }
    let origin = try validPoint(x, y, xName: "\(key).x", yName: "\(key).y")
    let cw = try validCoord(w, "\(key).width")
    let ch = try validCoord(h, "\(key).height")
    guard cw > 0, ch > 0 else { throw Refused("\(key).width and \(key).height must be above 0.") }
    if allowRelative, isTrue(a["relative"]) {
        guard let window else { throw Refused("relative needs a window.") }
        let corner = try desk.corner(window)
        let adj = try validPoint(corner.x + origin.x, corner.y + origin.y)
        return CGRect(x: adj.x, y: adj.y, width: cw, height: ch)
    }
    return CGRect(x: origin.x, y: origin.y, width: cw, height: ch)
}

func verifyExpectBounds(_ a: J, window: Int?) throws {
    guard let expected = try parseRectArg(a, "expect_bounds") else { return }
    let win = try desk.find(window)
    let actual = Desk.frame(win.ax)
    let tol: CGFloat = 2.0
    if abs(actual.minX - expected.minX) > tol || abs(actual.minY - expected.minY) > tol ||
        abs(actual.width - expected.width) > tol || abs(actual.height - expected.height) > tol {
        throw Refused("Window bounds changed (expected \(Int(expected.minX)),\(Int(expected.minY)) \(Int(expected.width))x\(Int(expected.height)), actual \(Int(actual.minX)),\(Int(actual.minY)) \(Int(actual.width))x\(Int(actual.height))). Nothing was sent.")
    }
}

func point(_ a: J, _ window: Int?) throws -> CGPoint? {
    guard a["x"] != nil || a["y"] != nil else { return nil }
    guard let rawX = num(a, "x"), let rawY = num(a, "y") else { throw Refused("Give both x and y.") }
    let p = try validPoint(rawX, rawY)
    guard isTrue(a["relative"]) else { return p }
    guard let window else { throw Refused("relative needs a window.") }
    let corner = try desk.corner(window)
    return try validPoint(corner.x + p.x, corner.y + p.y)
}

func parseModifiers(_ a: J) throws -> CGEventFlags {
    guard let raw = a["modifiers"] as? [Any] else { return [] }
    let names = raw.compactMap { $0 as? String }
    guard names.count == raw.count, let flags = Input.flags(for: names) else {
        throw Refused("Invalid modifier in modifiers.")
    }
    return flags
}

func shape(_ a: J) throws -> Desk.Shape {
    let long = num(a, "max_size") ?? 1568
    let explicitScale = num(a, "scale")
    if let s = explicitScale, (!s.isFinite || s <= 0 || s > 4) {
        throw Refused("scale must be between 0 and 4.")
    }
    let maxBytes = int(a, "max_bytes")
    if let mb = maxBytes, mb <= 0 {
        throw Refused("max_bytes must be above 0.")
    }
    return Desk.Shape(
        width: max(16, num(a, "max_width") ?? long),
        height: max(16, num(a, "max_height") ?? long),
        quality: max(1, min(95, int(a, "quality") ?? 80)),
        png: low(a, "format") == "png",
        scale: explicitScale,
        maxBytes: maxBytes ?? (a["max_bytes"] == nil ? 2 * 1024 * 1024 : nil),
        showsCursor: isTrue(a["shows_cursor"])
    )
}

func parseTreeDetail(_ a: J) -> TreeDetail {
    if let parsed = TreeDetail(parsing: a["tree_detail"] as? String) { return parsed }
    if isTrue(a["verbose"]) { return .full }
    return .compact
}

func did(_ tool: String, _ message: String, ok: Bool = true, _ more: J = [:]) -> (J, [J]) {
    (with(["ok": ok, "implemented": true, "action": tool, "message": message], more), [])
}

func backgroundInfo(used: Bool, delivered: Bool, reason: String, retryToContinue: Bool) -> J {
    [
        "requested": true,
        "used": used,
        "delivered": delivered,
        "reason": reason,
        "retry_to_continue": retryToContinue,
    ]
}

/// Central post-action observation helper shared by all mutating tools and wait_for.
/// Capture or tree failures never flip ok: true to false.
func observeAfter(
    _ a: J,
    window: Int?,
    result: J,
    existingImages: [J] = [],
    viaHTTP: Bool = false
) -> (J, [J]) {
    var out = result
    var images = existingImages

    let wantTree = isTrue(a["include_tree"]) || ((a["diff_against"] as? String)?.isEmpty == false)
    let rawShot = a["screenshot_after"]
    let shotMode: String? = {
        if let b = rawShot as? Bool { return b ? "window" : nil }
        if let s = rawShot as? String { return s.lowercased() }
        return nil
    }()

    var freshSnap: Snapshot?
    if wantTree {
        do {
            let detail = parseTreeDetail(a)
            let (treeFacts, snap) = try desk.state(
                window,
                visibleOnly: isTrue(a["visible_only"]),
                fullText: isTrue(a["full_text"]),
                interactiveOnly: isTrue(a["interactive_only"]),
                detail: detail,
                maxNodes: int(a, "max_nodes") ?? 1000,
                maxDepth: int(a, "max_depth") ?? 32,
                maxTreeBytes: int(a, "max_tree_bytes"),
                diffAgainst: a["diff_against"] as? String
            )
            freshSnap = snap
            out["snapshot_id"] = snap.id
            if let diff = treeFacts["diff"] { out["diff"] = diff }
            if let tree = treeFacts["accessibility_tree"] { out["accessibility_tree"] = tree }
            if let trunc = treeFacts["accessibility_tree_truncated"] { out["accessibility_tree_truncated"] = trunc }
            if let partial = treeFacts["accessibility_tree_partial"] { out["accessibility_tree_partial"] = partial }
            if let spill = treeFacts["accessibility_tree_spill"] { out["accessibility_tree_spill"] = spill }
            if let typing = treeFacts["typing"] { out["typing"] = typing }
        } catch {
            out["tree_error"] = (error as? Refused)?.why ?? error.localizedDescription
        }
    }

    if let shotMode {
        do {
            let filePath = (a["screenshot_file_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if viaHTTP, filePath != nil {
                throw Refused("screenshot_file_path is not allowed over HTTP transport.")
            }
            let s = try shape(a)
            let win: Desk.Win? = shotMode == "screen" ? nil : try desk.find(window)
            var annotateNodes: [J]?
            if isTrue(a["annotate"]) {
                if let snap = freshSnap {
                    annotateNodes = snap.nodes
                } else if let w = win, let (_, snap) = try? desk.state(w.id, visibleOnly: isTrue(a["visible_only"])) {
                    annotateNodes = snap.nodes
                    out["snapshot_id"] = snap.id
                }
            }
            let (about, shotImgs) = try desk.picture(win, monitor: nil, s, region: nil, annotateNodes: annotateNodes, filePath: filePath)
            out["screenshot"] = about
            images += shotImgs
            if images.count > 2 { images.removeFirst(images.count - 2) }
        } catch {
            out["screenshot_error"] = (error as? Refused)?.why ?? error.localizedDescription
        }
    }

    return (out, images)
}

func makeDoctor(_ a: J, noTCC: Bool = false) -> J {
    let probe: String?
    if let pid = int(a, "pid") {
        probe = String(pid)
    } else if let app = a["app_id"] as? String, !app.isEmpty {
        probe = app
    } else {
        probe = nil
    }
    return Diagnostics.doctorReport(
        version: VERSION,
        hideBundle: desk.hiddenBundle,
        noTCC: noTCC,
        probeApp: probe,
        indicatorState: desk.indicator.status
    )
}

// ---- Tool registry (24 default tools + 2 opt-in tools)

let baseTools: [Tool] = [
    // 1. doctor
    Tool(
        name: "doctor",
        about: "Report macOS permissions, OS version, displays, keyboard layout, indicator state, and optional per-app Accessibility health (macOS 27+).",
        annotations: ToolAnnotations(readOnly: true, destructive: false, idempotent: true, openWorld: false),
        props: ["app_id": S, "pid": I],
        needs: []
    ) { a, _ in (makeDoctor(a), []) },

    // 2. list_apps
    Tool(
        name: "list_apps",
        about: "List running apps. Pass include_background=true to include accessory / menu-bar apps.",
        annotations: ToolAnnotations(readOnly: true, destructive: false, idempotent: true, openWorld: true),
        props: ["include_background": B],
        needs: []
    ) { a, _ in (desk.apps(includeBackground: isTrue(a["include_background"])), []) },

    // 3. list_windows
    Tool(
        name: "list_windows",
        about: "List windows on screen, front to back, with title, app, state, display_index, bounds in screen points and focus. Pass include_hidden=true to include minimized, hidden-app, and other-Space windows.",
        annotations: ToolAnnotations(readOnly: true, destructive: false, idempotent: true, openWorld: true),
        props: ["include_hidden": B],
        needs: []
    ) { a, _ in
        try ready()
        return (["windows": desk.windows(includeHidden: isTrue(a["include_hidden"])), "backend": "macos"], [])
    },

    // 4. focused_window
    Tool(
        name: "focused_window",
        about: "Return the currently focused window without scanning all windows.",
        annotations: ToolAnnotations(readOnly: true, destructive: false, idempotent: true, openWorld: true),
        props: [:],
        needs: []
    ) { _, _ in
        try ready()
        let f = desk.focusedWindow()
        return (["window": f.window ?? NSNull(), "hidden_focused": f.hiddenFocused, "backend": "macos"], [])
    },

    // 5. get_app_state
    Tool(
        name: "get_app_state",
        about: "Read the accessibility tree of a window (or the focused window with open menus) and store it in an 8-slot LRU snapshot ring. Supports diff_against, interactive_only, tree_detail (minimal|compact|full), max_nodes, max_depth, max_tree_bytes spill, visible_only=true, full_text, include_screenshot, and annotate (Set-of-Marks).",
        annotations: ToolAnnotations(readOnly: true, destructive: false, idempotent: true, openWorld: true),
        props: withAll(
            WINDOW,
            [
                "visible_only": B,
                "interactive_only": B,
                "tree_detail": TREE_DETAIL,
                "verbose": B,
                "full_text": B,
                "max_nodes": I,
                "max_depth": I,
                "max_tree_bytes": I,
                "diff_against": S,
                "include_screenshot": B,
                "annotate": B,
            ],
            SHOT_SHAPE
        ),
        needs: []
    ) { a, viaHTTP in
        try ready()
        let id = try target(a)
        let detail = parseTreeDetail(a)
        let maxNodes = int(a, "max_nodes") ?? 1000
        let maxDepth = int(a, "max_depth") ?? 32
        let maxTreeBytes = int(a, "max_tree_bytes")
        var (facts, snap) = try desk.state(
            id,
            visibleOnly: isTrue(a["visible_only"]),
            fullText: isTrue(a["full_text"]),
            interactiveOnly: isTrue(a["interactive_only"]),
            detail: detail,
            maxNodes: maxNodes,
            maxDepth: maxDepth,
            maxTreeBytes: maxTreeBytes,
            diffAgainst: a["diff_against"] as? String
        )
        var images: [J] = []
        if isTrue(a["include_screenshot"]) {
            do {
                let filePath = (a["screenshot_file_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                if viaHTTP, filePath != nil { throw Refused("screenshot_file_path is not allowed over HTTP transport.") }
                let s = try shape(a)
                let annotateNodes = isTrue(a["annotate"]) ? snap.nodes : nil
                let (about, shotImgs) = try desk.picture(try desk.find(snap.windowID), monitor: nil, s, region: nil, annotateNodes: annotateNodes, filePath: filePath)
                facts["screenshot"] = about
                images = shotImgs
            } catch {
                facts["screenshot_error"] = (error as? Refused)?.why ?? error.localizedDescription
            }
        }
        return (facts, images)
    },

    // 6. get_tree_page
    Tool(
        name: "get_tree_page",
        about: "Page or filter a cached snapshot in the 8-slot LRU SnapshotStore without querying Accessibility again.",
        annotations: ToolAnnotations(readOnly: true, destructive: false, idempotent: true, openWorld: true),
        props: [
            "offset": I,
            "snapshot_id": S,
            "query": S,
            "role": S,
            "within": I,
            "interactive_only": B,
            "tree_detail": TREE_DETAIL,
            "max_tree_bytes": I,
            "limit": I,
        ],
        needs: []
    ) { a, _ in
        let res = try desk.store.page(
            snapshotID: a["snapshot_id"] as? String,
            offset: int(a, "offset") ?? 0,
            query: a["query"] as? String,
            role: a["role"] as? String,
            within: int(a, "within"),
            interactiveOnly: isTrue(a["interactive_only"]),
            detail: parseTreeDetail(a),
            maxBytes: int(a, "max_tree_bytes") ?? SnapshotStore.defaultMaxTreeBytes,
            pageLimit: int(a, "limit") ?? 200
        )
        return (res, [])
    },

    // 7. screenshot
    Tool(
        name: "screenshot",
        about: "Capture a window (including occluded windows) or a full display. Supports 1:1 DPI region zoom, Set-of-Marks annotate overlay, ImageIO max_bytes fitting, and atomic 0600 screenshot_file_path.",
        annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: true),
        props: withAll(
            WINDOW,
            [
                "full_screen": B,
                "monitor": I,
                "raise_window": B,
                "region": RECT_SCHEMA,
                "relative": B,
                "annotate": B,
                "shows_cursor": B,
            ],
            SHOT_SHAPE
        ),
        needs: []
    ) { a, viaHTTP in
        let filePath = (a["screenshot_file_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if viaHTTP, filePath != nil { throw Refused("screenshot_file_path is not allowed over HTTP transport.") }
        let s = try shape(a)
        guard let id = isTrue(a["full_screen"]) ? nil : try target(a) else {
            let region = try parseRectArg(a, "region", relativeTo: nil, allowRelative: true)
            var annotateNodes: [J]?
            if isTrue(a["annotate"]), let latest = desk.store.get(nil) { annotateNodes = latest.nodes }
            return try desk.picture(nil, monitor: int(a, "monitor"), s, region: region, annotateNodes: annotateNodes, filePath: filePath)
        }
        try ready()
        guard a["monitor"] == nil else { throw Refused("Give a window or a monitor, not both.") }
        if isTrue(a["raise_window"]), try !isTrue(desk.activate(id)["ok"]) { throw Refused("The window did not take the focus.") }
        let region = try parseRectArg(a, "region", relativeTo: id, allowRelative: true)
        var annotateNodes: [J]?
        if isTrue(a["annotate"]) {
            if let cached = desk.store.getForWindow(id) {
                annotateNodes = cached.nodes
            } else if let (_, snap) = try? desk.state(id, visibleOnly: true) {
                annotateNodes = snap.nodes
            }
        }
        return try desk.picture(try desk.find(id), monitor: nil, s, region: region, annotateNodes: annotateNodes, filePath: filePath)
    },

    // 8. ocr
    Tool(
        name: "ocr",
        about: "Run on-device Apple Vision OCR on a window, display, or region and return text lines with global top-left logical screen point bounds and centers.",
        annotations: ToolAnnotations(readOnly: true, destructive: false, idempotent: true, openWorld: true),
        props: with(
            WINDOW,
            [
                "monitor": I,
                "region": RECT_SCHEMA,
                "relative": B,
                "query": S,
                "accurate": B,
                "languages": STRING_ARRAY,
            ]
        ),
        needs: []
    ) { a, _ in
        let id = try target(a)
        let win: Desk.Win?
        if let id {
            try ready()
            guard a["monitor"] == nil else { throw Refused("Give a window or a monitor, not both.") }
            win = try desk.find(id)
        } else {
            win = nil
        }
        let region = try parseRectArg(a, "region", relativeTo: id, allowRelative: true)
        let captured = try desk.captureCGImage(win, monitor: int(a, "monitor"), shape: Desk.Shape(width: 4096, height: 4096, quality: 90, png: true), region: region, nativeResolution: true)
        let accurate = a["accurate"] as? Bool ?? true
        let langs = (a["languages"] as? [Any])?.compactMap { $0 as? String }
        var result = try VisionEngine.recognize(captured.image, in: captured.part, query: a["query"] as? String, accurate: accurate, languages: langs)
        if let id { result["window_id"] = id }
        return (result, [])
    },

    // 9. wait_for
    Tool(
        name: "wait_for",
        about: "Event-driven wait backed by AXObserver (with adaptive fallback polling and immediate cancellation wakeup) for element, element_gone, window, window_gone, focused, value_changed, text, or idle.",
        annotations: ToolAnnotations(readOnly: true, destructive: false, idempotent: true, openWorld: true),
        props: withAll(
            WINDOW,
            ELEMENT,
            SELECTOR,
            [
                "condition": oneOf("element", "element_gone", "window", "window_gone", "focused", "value_changed", "text", "idle"),
                "timeout_ms": I,
                "idle_ms": I,
            ],
            OBSERVE_AFTER
        ),
        needs: ["condition"]
    ) { a, viaHTTP in
        try ready()
        guard let cond = WaitCondition.parse(a["condition"] as! String) else {
            throw Refused("Unknown wait condition.")
        }
        let timeoutMs = int(a, "timeout_ms") ?? Waiter.defaultTimeoutMs
        let idleMs = int(a, "idle_ms") ?? Waiter.defaultIdleMs

        let hasWinFilter = hasWindowQuery(a)
        func pollWindow() throws -> Int? {
            guard hasWinFilter else { return desk.focus().window }
            do { return try target(a) }
            catch let e as Refused where e.why.hasPrefix("No window matches") { return nil }
        }
        let resolvedWinID = try pollWindow()
        let resolvedPID = resolvedWinID.flatMap { try? desk.find($0).pid }

        func value(_ e: AXUIElement) -> String? {
            content(of: e) ?? (attr(e, kAXValueAttribute) as? NSNumber)?.stringValue
        }
        var baselineValue: String?
        var trackedElement: AXUIElement?
        if cond == .valueChanged {
            if hasWinFilter && resolvedWinID == nil { throw Refused("No window matches the requested target.") }
            if let r = try resolveElement(a, window: resolvedWinID) {
                trackedElement = r.element
            } else if let e = desk.focusedElement(), !hasWinFilter || window(e) == resolvedWinID {
                if desk.secret() { throw Refused("password field") }
                trackedElement = e
            }
            guard let e = trackedElement else { throw Refused("value_changed requires an element in the requested window.") }
            if desk.elementIsSecret(e) { throw Refused("password field") }
            guard let initial = value(e) else { throw Refused("Cannot read the initial element value.") }
            baselineValue = initial
        }

        if cond == .windowGone, !hasWinFilter {
            throw Refused("condition 'window_gone' requires a window identifier (window_id, pid, app_id, app_name_or_bundle_identifier, or title).")
        }

        let sel = ElementSelector.from(a)
        let refIdent = ((a["object_ref"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            ?? ((a["element_identifier"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        let wantText = (a["text"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let pollVisibleOnly = (cond == .text) ? false : isTrue(a["visible_only"])
        let hasDiffAfter = (a["diff_against"] as? String)?.isEmpty == false

        func recordMatched(_ ephemeral: Snapshot) -> Snapshot {
            // Avoid evicting prior LRU slots when observeAfter will diff_against a cached snapshot.
            if hasDiffAfter { return ephemeral }
            return desk.store.record(
                windowID: ephemeral.windowID,
                pid: ephemeral.pid,
                bounds: ephemeral.bounds,
                capturedAt: ephemeral.capturedAt,
                elements: ephemeral.elements,
                menus: ephemeral.menus,
                nodes: ephemeral.nodes,
                texts: ephemeral.texts,
                windowElement: ephemeral.windowElement
            )
        }

        func lookupRef(_ ref: String, in snap: Snapshot) -> Int? {
            if let idx = snap.objectRefs[ref] { return idx }
            for (i, node) in snap.nodes.enumerated() {
                if (node["object_ref"] as? String) == ref || (node["element_identifier"] as? String) == ref {
                    return (node["index"] as? NSNumber)?.intValue ?? i
                }
            }
            return nil
        }

        let waited = try waiter.wait(
            pid: resolvedPID,
            windowID: resolvedWinID,
            condition: cond,
            timeoutMs: timeoutMs,
            idleMs: idleMs,
            stopped: { inbox.stopped }
        ) {
            switch cond {
            case .window:
                guard let wid = try pollWindow(),
                      let w = desk.windows().first(where: { $0["window_id"] as? Int == wid }) else { return nil }
                return ["window": w, "window_id": wid]

            case .windowGone:
                if let explicitID = int(a, "window_id") {
                    let stillOpen = desk.windows().contains(where: { $0["window_id"] as? Int == explicitID })
                    return stillOpen ? nil : ["gone": true, "window_id": explicitID]
                }
                let wid = try pollWindow()
                if wid == nil { return ["gone": true] }
                return nil

            case .focused:
                let fw = desk.focusedWindow()
                guard let winDict = fw.window, let fWid = winDict["window_id"] as? Int else { return nil }
                if hasWinFilter {
                    guard let wantID = try? target(a), wantID == fWid else { return nil }
                }
                if let sel, !sel.isEmpty {
                    guard let (_, snap) = try? desk.state(fWid, visibleOnly: pollVisibleOnly, recordInStore: false) else { return nil }
                    let focusedSel = ElementSelector(role: sel.role, name: sel.name, text: sel.text, states: (sel.states ?? []) + ["focused"])
                    let hits = SnapshotStore.matchNodes(snap.nodes, selector: focusedSel)
                    guard let idx = hits.first, snap.nodes.indices.contains(idx) else { return nil }
                    let saved = recordMatched(snap)
                    var res: J = ["window": winDict, "window_id": fWid, "element": saved.nodes[idx], "element_index": idx]
                    if !saved.id.isEmpty { res["snapshot_id"] = saved.id }
                    return res
                }
                return ["window": winDict, "window_id": fWid]

            case .element:
                guard sel != nil || refIdent != nil else {
                    throw Refused("condition 'element' requires role, name, text, states, object_ref, or element_identifier.")
                }
                guard let wid = try pollWindow() else { return nil }
                guard let (_, snap) = try? desk.state(wid, visibleOnly: pollVisibleOnly, recordInStore: false) else { return nil }
                if let refIdent, let idx = lookupRef(refIdent, in: snap), snap.nodes.indices.contains(idx) {
                    let saved = recordMatched(snap)
                    var res: J = ["element": saved.nodes[idx], "element_index": idx, "window_id": saved.windowID]
                    if !saved.id.isEmpty { res["snapshot_id"] = saved.id }
                    return res
                }
                if let sel {
                    let hits = SnapshotStore.matchNodes(snap.nodes, selector: sel)
                    if let idx = hits.first, snap.nodes.indices.contains(idx) {
                        let saved = recordMatched(snap)
                        var res: J = ["element": saved.nodes[idx], "element_index": idx, "window_id": saved.windowID]
                        if !saved.id.isEmpty { res["snapshot_id"] = saved.id }
                        return res
                    }
                }
                return nil

            case .elementGone:
                guard sel != nil || refIdent != nil else {
                    throw Refused("condition 'element_gone' requires role, name, text, states, object_ref, or element_identifier.")
                }
                guard let wid = try pollWindow() else { return nil }
                guard let (facts, snap) = try? desk.state(wid, visibleOnly: pollVisibleOnly, recordInStore: false),
                      !isTrue(facts["accessibility_tree_truncated"]), !snap.nodes.isEmpty else { return nil }
                if let refIdent {
                    if lookupRef(refIdent, in: snap) == nil {
                        let saved = recordMatched(snap)
                        var res: J = ["gone": true, "window_id": saved.windowID]
                        if !saved.id.isEmpty { res["snapshot_id"] = saved.id }
                        return res
                    }
                    return nil
                }
                if let sel {
                    let hits = SnapshotStore.matchNodes(snap.nodes, selector: sel)
                    if hits.isEmpty {
                        let saved = recordMatched(snap)
                        var res: J = ["gone": true, "window_id": saved.windowID]
                        if !saved.id.isEmpty { res["snapshot_id"] = saved.id }
                        return res
                    }
                }
                return nil

            case .text:
                guard let needle = wantText else {
                    throw Refused("condition 'text' requires text.")
                }
                guard let wid = try pollWindow() else { return nil }
                guard let (_, snap) = try? desk.state(wid, visibleOnly: false, recordInStore: false) else { return nil }
                let textSel = ElementSelector(role: sel?.role, name: sel?.name, text: needle, states: sel?.states)
                let hits = SnapshotStore.matchNodes(snap.nodes, selector: textSel)
                if let idx = hits.first, snap.nodes.indices.contains(idx) {
                    let saved = recordMatched(snap)
                    var res: J = ["element": saved.nodes[idx], "element_index": idx, "window_id": saved.windowID]
                    if !saved.id.isEmpty { res["snapshot_id"] = saved.id }
                    return res
                }
                return nil

            case .valueChanged:
                guard let elem = trackedElement else { return nil }
                if desk.elementIsSecret(elem) { throw Refused("password field") }
                guard let cur = value(elem) else { return nil }
                if cur != baselineValue {
                    return ["previous_value": baselineValue ?? "", "value": cur]
                }
                return nil

            case .idle:
                guard let wid = try pollWindow() else { return nil }
                guard let win = try? desk.find(wid) else { return nil }
                let frame = Desk.frame(win.ax)
                let title = attr(win.ax, kAXTitleAttribute) as? String ?? ""
                let focusInfo = win.focused ? desk.focusedElementInfo() ?? [:] : [:]
                return [
                    "window_id": win.id,
                    "title": title,
                    "bounds": box(frame),
                    "focused_element": focusInfo,
                ]
            }
        }
        return observeAfter(a, window: (waited["window_id"] as? Int) ?? resolvedWinID, result: waited, viaHTTP: viaHTTP)
    },

    // 10. activate_window
    Tool(
        name: "activate_window",
        about: "Bring a window to the front and give it focus, unminimizing or unhiding its app when needed.",
        annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: true),
        props: with(WINDOW, OBSERVE_AFTER),
        needs: []
    ) { a, viaHTTP in
        try ready()
        guard let id = try target(a, includeHidden: true) else { throw Refused("Name a window.") }
        let res = try desk.activate(id)
        return observeAfter(a, window: id, result: res, viaHTTP: viaHTTP)
    },

    // 11. move_window
    Tool(
        name: "move_window",
        about: "Move a window's top-left corner to a place in screen points.",
        annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: true),
        props: withAll(WINDOW, ["x": I, "y": I], OBSERVE_AFTER),
        needs: ["x", "y"]
    ) { a, viaHTTP in
        let p = try validPoint(num(a, "x")!, num(a, "y")!)
        try ready()
        guard let id = try target(a) else { throw Refused("Name a window.") }
        let res = try desk.place(id, at: p)
        return observeAfter(a, window: id, result: res, viaHTTP: viaHTTP)
    },

    // 12. resize_window
    Tool(
        name: "resize_window",
        about: "Resize a window in screen points.",
        annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: true),
        props: withAll(WINDOW, ["width": I, "height": I], OBSERVE_AFTER),
        needs: ["width", "height"]
    ) { a, viaHTTP in
        let w = try validCoord(num(a, "width")!, "width"), h = try validCoord(num(a, "height")!, "height")
        guard w > 0, h > 0 else { throw Refused("width and height must be above 0.") }
        try ready()
        guard let id = try target(a) else { throw Refused("Name a window.") }
        let res = try desk.place(id, size: CGSize(width: w, height: h))
        return observeAfter(a, window: id, result: res, viaHTTP: viaHTTP)
    },

    // 13. manage_window
    Tool(
        name: "manage_window",
        about: "Manage window lifecycle and layout: minimize, unminimize, maximize, fullscreen, restore, close, tile_left, tile_right, center, or set_frame.",
        annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: true),
        props: withAll(
            WINDOW,
            [
                "action": oneOf("minimize", "unminimize", "maximize", "fullscreen", "restore", "close", "tile_left", "tile_right", "center", "set_frame"),
                "x": N, "y": N, "width": N, "height": N, "monitor": I,
            ],
            OBSERVE_AFTER
        ),
        needs: ["action"]
    ) { a, viaHTTP in
        try ready()
        let act = low(a, "action")!
        let id = try target(a, includeHidden: true)
        let win = try desk.find(id)
        var targetRect: CGRect?
        if act == "set_frame" {
            guard let x = num(a, "x"), let y = num(a, "y"), let w = num(a, "width"), let h = num(a, "height") else {
                throw Refused("set_frame requires x, y, width, and height.")
            }
            targetRect = CGRect(x: x, y: y, width: w, height: h)
        }
        let visFrame: CGRect? = try int(a, "monitor").map { try WindowActions.visibleDisplayFrame(for: Desk.frame(win.ax), monitor: $0) }
        var res = try WindowActions.perform(ax: win.ax, pid: win.pid, action: act, frame: targetRect, displayVisibleFrame: visFrame)
        res["window_id"] = win.id
        desk.invalidateCaptureCache()
        return observeAfter(a, window: win.id, result: res, viaHTTP: viaHTTP)
    },

    // 14. manage_app
    Tool(
        name: "manage_app",
        about: "Launch an app, open a URL, quit/force_quit, or hide/unhide an application. Never targets COMPUTER_USE_MAC_HIDE.",
        annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        props: with(
            [
                "action": oneOf("launch", "open_url", "quit", "force_quit", "hide", "unhide"),
                "app": S,
                "url": S,
                "pid": I,
                "activate": B,
                "wait_ms": I,
            ],
            OBSERVE_AFTER
        ),
        needs: ["action"]
    ) { a, viaHTTP in
        let act = low(a, "action")!
        let hide = desk.hiddenBundle
        let res: J
        switch act {
        case "launch":
            guard let query = a["app"] as? String, !query.isEmpty else { throw Refused("app is required for launch.") }
            res = try Apps.launch(query: query, activate: isTrue(a["activate"]), waitMs: int(a, "wait_ms") ?? 0, hideBundle: hide)
        case "open_url":
            guard let url = a["url"] as? String, !url.isEmpty else { throw Refused("url is required for open_url.") }
            res = try Apps.openURL(url, activate: isTrue(a["activate"]), hideBundle: hide)
        case "quit", "force_quit":
            let pid = try resolveAppPID(a)
            res = try Apps.quit(pid: pid, force: act == "force_quit", hideBundle: hide)
        case "hide", "unhide":
            let pid = try resolveAppPID(a)
            res = try Apps.hide(pid: pid, hidden: act == "hide", hideBundle: hide)
        default:
            throw Refused("Unknown app action: \(act).")
        }
        desk.invalidateCaptureCache()
        return observeAfter(a, window: res["window_id"] as? Int, result: res, viaHTTP: viaHTTP)
    },

    // 15. perform_action
    Tool(
        name: "perform_action",
        about: "Invoke an Accessibility action on an element (by element_index, element_identifier, or semantic selector) without moving the pointer or requiring focus.",
        annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        props: withAll(ELEMENT, SELECTOR, ITS_WINDOW, ["action": S], OBSERVE_AFTER),
        needs: []
    ) { a, viaHTTP in
        try ready()
        let winID = try target(a)
        guard let r = try resolveElement(a, window: winID) else {
            throw Refused("Specify element_index, element_identifier, or a selector (role, name, text, states).")
        }
        let name = low(a, "action")
        let result: J
        if name == "focus" || name == "press" {
            let ok = try name == "focus" ? desk.focus(r.snapshot, r.index, stopped: { inbox.stopped }) : desk.press(r.snapshot, r.index)
            result = did("perform_action", ok ? "\(name!) was invoked." : "The element did not take \(name!).", ok: ok, ["retry_safe": !ok]).0
        } else {
            let (ok, message) = try desk.act(r.snapshot, r.index, a["action"] as? String)
            result = did("perform_action", message, ok: ok, ["retry_safe": !ok]).0
        }
        return observeAfter(a, window: r.snapshot.windowID, result: result, viaHTTP: viaHTTP)
    },

    // 16. set_value
    Tool(
        name: "set_value",
        about: "Replace the text of a field or numeric value of a slider and read it back. Refuses password fields and truncated text unless value is empty. Supports semantic selectors and select_all_fallback.",
        annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        props: withAll(ELEMENT, SELECTOR, ITS_WINDOW, ["value": S, "select_all_fallback": B], OBSERVE_AFTER),
        needs: ["value"]
    ) { a, viaHTTP in
        try ready()
        let winID = try target(a)
        guard let r = try resolveElement(a, window: winID) else {
            throw Refused("Specify element_index, element_identifier, or a selector (role, name, text, states).")
        }
        let val = a["value"] as! String
        // Never allow select_all_fallback to bypass truncated-text protection.
        try r.snapshot.texts.replace(r.index, with: val)
        var ok = false
        var message = ""
        do {
            (ok, message) = try desk.set(r.snapshot, r.index, val)
        } catch let err as Refused where isTrue(a["select_all_fallback"]) && err.why != "password field" && !err.why.contains("truncated") && !err.why.contains("only the end of this text") {
            ok = false
            message = err.why
        }
        if !ok, isTrue(a["select_all_fallback"]) {
            if desk.elementIsSecret(r.element) { throw Refused("password field") }
            try hold(r.snapshot.windowID, keys: true)
            if try desk.focus(r.snapshot, r.index, stopped: { inbox.stopped }) {
                try hold(r.snapshot.windowID, keys: true)
                if desk.secret() { throw Refused("password field") }
                _ = Input.key("cmd+a", stopped: { inbox.stopped })
                usleep(20_000)
                try hold(r.snapshot.windowID, keys: true)
                if desk.secret() { throw Refused("password field") }
                if val.isEmpty {
                    _ = Input.key("backspace", stopped: { inbox.stopped })
                } else {
                    _ = try Clipboard.pasteWithRestore(val) {
                        try hold(r.snapshot.windowID, keys: true)
                        if desk.secret() { throw Refused("password field") }
                        guard Input.key("cmd+v", stopped: { inbox.stopped }) else { throw Refused("Failed to paste value.") }
                    }
                }
                usleep(40_000)
                ok = content(of: r.element) == val
                message = ok ? "The value was set via select-all fallback and verified." : "Select-all fallback ran, but the element value did not match."
                if ok { desk.store.updateTexts(snapshotID: r.snapshot.id) { $0.replaced(r.index) } }
            }
        }
        let res = did("set_value", message, ok: ok, ["verified": ok, "retry_safe": !ok]).0
        return observeAfter(a, window: r.snapshot.windowID, result: res, viaHTTP: viaHTTP)
    },

    // 17. invoke_menu
    Tool(
        name: "invoke_menu",
        about: "List or silently invoke native macOS menu bar items via AX without opening popups or stealing focus.",
        annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        props: withAll(WINDOW, ["path": STRING_ARRAY, "list": B], OBSERVE_AFTER),
        needs: []
    ) { a, viaHTTP in
        try ready()
        let menuTarget = try resolveMenuTarget(a)
        if !desk.hiddenBundle.isEmpty && menuTarget.bundle.lowercased() == desk.hiddenBundle.lowercased() {
            throw Refused("That app is excluded by COMPUTER_USE_MAC_HIDE. Nothing was done.")
        }
        if isPasswordManager(menuTarget.bundle) {
            throw Refused("Menu access is blocked for password managers.")
        }
        if isTrue(a["list"]) || a["path"] == nil {
            let res = try Menus.list(pid: menuTarget.pid)
            return (res, [])
        }
        guard let rawPath = a["path"] as? [Any] else { throw Refused("path must be an array of strings.") }
        let path = rawPath.compactMap { $0 as? String }
        guard path.count == rawPath.count, !path.isEmpty else { throw Refused("path must be a non-empty array of strings.") }
        let res = try Menus.invoke(pid: menuTarget.pid, path: path)
        return observeAfter(a, window: menuTarget.windowID, result: res, viaHTTP: viaHTTP)
    },

    // 18. clipboard
    Tool(
        name: "clipboard",
        about: "Read, write, or clear the macOS system clipboard. Blocks reads while secure input or a password manager is active.",
        annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: false),
        props: ["action": oneOf("read", "write", "clear"), "text": S, "max_chars": I],
        needs: ["action"]
    ) { a, _ in
        let act = low(a, "action")!
        switch act {
        case "read":
            let maxChars = int(a, "max_chars") ?? 65_536
            let blocked = AXIsProcessTrusted() ? desk.secret() : false
            return (try Clipboard.read(maxChars: maxChars, blockedBySecret: blocked), [])
        case "write":
            guard let textVal = a["text"] as? String else { throw Refused("text is required for clipboard write.") }
            return (try Clipboard.write(textVal), [])
        case "clear":
            return (Clipboard.clear(), [])
        default:
            throw Refused("Unknown clipboard action: \(act).")
        }
    },

    // 19. click
    Tool(
        name: "click",
        about: "Click or hover an element (by index, identifier, or semantic selector) or screen coordinates. Supports modifiers, hover, expect_bounds precondition, and delivery (focus|background)." + FOCUS,
        annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        props: withAll(
            ELEMENT,
            SELECTOR,
            ITS_WINDOW,
            [
                "x": N, "y": N, "relative": B,
                "button": oneOf("left", "right", "middle"),
                "click_count": I,
                "modifiers": MODIFIERS_SCHEMA,
                "hover": B,
                "delivery": DELIVERY,
                "expect_bounds": RECT_SCHEMA,
            ],
            OBSERVE_AFTER
        ),
        needs: []
    ) { a, viaHTTP in
        let times = try validateClickCount(int(a, "click_count") ?? 1)
        let mods = try parseModifiers(a)
        let button = low(a, "button") ?? "left"
        let background = low(a, "delivery") == "background"
        let hoverOnly = isTrue(a["hover"])
        if a["x"] != nil || a["y"] != nil {
            guard let rx = num(a, "x"), let ry = num(a, "y") else { throw Refused("Give both x and y.") }
            _ = try validPoint(rx, ry)
        }
        try ready()

        var a = a
        let hasCoords = a["x"] != nil || a["y"] != nil
        if hasCoords {
            a["element_index"] = nil
            a["element_identifier"] = nil
            a["object_ref"] = nil
        }
        let namedWin = try target(a)
        let resolved = hasCoords ? nil : try resolveElement(a, window: namedWin)
        let window = resolved?.snapshot.windowID ?? namedWin
        try verifyExpectBounds(a, window: window)

        if background {
            if hoverOnly {
                let res = did("click", "hover requires focus delivery.", ok: false, [
                    "background": backgroundInfo(used: false, delivered: false, reason: "hover_requires_focus", retryToContinue: true),
                ]).0
                return (res, [])
            }
            if let r = resolved, button == "left", times == 1, mods.isEmpty {
                if try desk.press(r.snapshot, r.index) {
                    let res = did("click", "Pressed in background.", [
                        "how": "press",
                        "background": backgroundInfo(used: true, delivered: true, reason: "ax_press", retryToContinue: false),
                    ]).0
                    return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
                }
            }
            guard let window else {
                let res = did("click", "Background click requires a target window.", ok: false, [
                    "background": backgroundInfo(used: false, delivered: false, reason: "no_target_window", retryToContinue: true),
                ]).0
                return (res, [])
            }
            let win = try desk.find(window)
            let p: CGPoint
            if let r = resolved {
                let f = Desk.frame(r.element)
                guard f.width > 0, f.height > 0 else { throw Refused("The element has no visible bounds.") }
                p = CGPoint(x: f.midX, y: f.midY)
            } else if let coord = try point(a, window) {
                p = coord
            } else {
                throw Refused("Give element_index, selector, or x and y.")
            }
            try desk.avoidHidden(at: [p])
            Input.click(p, button, times, modifiers: mods, pid: win.pid)
            let res = did("click", "Clicked in background.", [
                "how": "post_to_pid",
                "background": backgroundInfo(used: true, delivered: true, reason: "post_to_pid", retryToContinue: false),
            ]).0
            return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
        }

        // Foreground delivery
        if !hoverOnly, let r = resolved, button == "left", times == 1, mods.isEmpty {
            try hold(window)
            desk.indicator.notifyAction(tool: "click")
            defer { desk.indicator.notifyIdle() }
            if try desk.press(r.snapshot, r.index) {
                let res = did("click", "Pressed.", ["how": "press"]).0
                return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
            }
        }
        let its: (place: CGPoint, moved: Bool)?
        if let r = resolved {
            try hold(window)
            its = try desk.center(r.snapshot, r.index)
        } else {
            its = nil
        }
        guard let p = try its?.place ?? point(a, window) else {
            throw Refused("Give element_index, selector, or x and y.")
        }
        try hold(window, at: [p])
        desk.indicator.notifyAction(tool: hoverOnly ? "hover" : "click", point: p)
        defer { desk.indicator.notifyIdle() }
        if hoverOnly {
            Input.hover(p)
            let res = did("click", "Hovered.", ["how": "hover"]).0
            return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
        }
        Input.click(p, button, times, modifiers: mods)
        let res = did("click", its?.moved == true ? "Scrolled into view and clicked." : "Clicked.", ["how": "pointer"]).0
        return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
    },

    // 20. drag
    Tool(
        name: "drag",
        about: "Drag from start to end (by coordinates or element indices) with optional button, modifiers, duration_ms, and delivery (focus|background)." + FOCUS,
        annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        props: withAll(
            ITS_WINDOW,
            [
                "start_x": N, "start_y": N, "end_x": N, "end_y": N,
                "start_element_index": I, "end_element_index": I, "snapshot_id": S,
                "relative": B,
                "button": oneOf("left", "right"),
                "modifiers": MODIFIERS_SCHEMA,
                "duration_ms": I,
                "delivery": DELIVERY,
            ],
            OBSERVE_AFTER
        ),
        needs: []
    ) { a, viaHTTP in
        let startIdx = int(a, "start_element_index")
        let endIdx = int(a, "end_element_index")
        if startIdx == nil {
            guard let sx = num(a, "start_x") else { throw Refused("start_x is missing.") }
            guard let sy = num(a, "start_y") else { throw Refused("start_y is missing.") }
            _ = try validPoint(sx, sy, xName: "start_x", yName: "start_y")
        }
        if endIdx == nil {
            guard let ex = num(a, "end_x") else { throw Refused("end_x is missing.") }
            guard let ey = num(a, "end_y") else { throw Refused("end_y is missing.") }
            _ = try validPoint(ex, ey, xName: "end_x", yName: "end_y")
        }
        let mods = try parseModifiers(a)
        let button = low(a, "button") ?? "left"
        let durationMs = int(a, "duration_ms")
        let background = low(a, "delivery") == "background"
        try ready()

        let namedWin = try target(a)
        let shot = (a["snapshot_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let preferredShot = shot ?? namedWin.flatMap { desk.store.getForWindow($0)?.id }
        let startElem = try startIdx.map { try desk.resolve(snapshotID: preferredShot, elementIndex: $0) }
        let endElem = try endIdx.map { try desk.resolve(snapshotID: preferredShot, elementIndex: $0) }
        let window = startElem?.snapshot.windowID ?? endElem?.snapshot.windowID ?? namedWin
        if let namedWin, let se = startElem, se.snapshot.windowID != namedWin { throw Refused("The element is in another window. Nothing was sent.") }
        if let namedWin, let ee = endElem, ee.snapshot.windowID != namedWin { throw Refused("The element is in another window. Nothing was sent.") }

        let corner: CGPoint? = isTrue(a["relative"]) ? try {
            guard let window else { throw Refused("relative needs a window.") }
            return try desk.corner(window)
        }() : nil

        let from: CGPoint
        if let se = startElem {
            if background {
                let f = Desk.frame(se.element)
                guard f.width > 0, f.height > 0 else { throw Refused("The start element has no visible bounds.") }
                from = CGPoint(x: f.midX, y: f.midY)
            } else {
                try hold(window)
                from = try desk.center(se.snapshot, se.index).place
            }
        } else {
            let p = try validPoint(num(a, "start_x")!, num(a, "start_y")!, xName: "start_x", yName: "start_y")
            from = try corner.map { try validPoint($0.x + p.x, $0.y + p.y, xName: "start_x", yName: "start_y") } ?? p
        }

        let to: CGPoint
        if let ee = endElem {
            if background {
                let f = Desk.frame(ee.element)
                guard f.width > 0, f.height > 0 else { throw Refused("The end element has no visible bounds.") }
                to = CGPoint(x: f.midX, y: f.midY)
            } else {
                try hold(window)
                to = try desk.center(ee.snapshot, ee.index).place
            }
        } else {
            let p = try validPoint(num(a, "end_x")!, num(a, "end_y")!, xName: "end_x", yName: "end_y")
            to = try corner.map { try validPoint($0.x + p.x, $0.y + p.y, xName: "end_x", yName: "end_y") } ?? p
        }

        if background {
            guard let window else {
                let res = did("drag", "Background drag requires a target window.", ok: false, [
                    "background": backgroundInfo(used: false, delivered: false, reason: "no_target_window", retryToContinue: true),
                ]).0
                return (res, [])
            }
            let win = try desk.find(window)
            try desk.avoidHidden(at: [from, to])
            Input.drag(from, to, button: button, modifiers: mods, durationMs: durationMs, pid: win.pid)
            let res = did("drag", "Dragged in background.", [
                "background": backgroundInfo(used: true, delivered: true, reason: "post_to_pid", retryToContinue: false),
            ]).0
            return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
        }

        // Cross-window drags legitimately end outside the source window; always guard both endpoints against COMPUTER_USE_MAC_HIDE,
        // verify focus on window, and verify hit-test on `from` (and `to` only when end_element_index targets the same window).
        try desk.avoidHidden(at: [from, to])
        try hold(window)
        if let window {
            try desk.verifyTarget(window, at: endElem != nil ? [from, to] : [from])
        }
        desk.indicator.notifyAction(tool: "drag", point: from)
        defer { desk.indicator.notifyIdle() }
        Input.drag(from, to, button: button, modifiers: mods, durationMs: durationMs)
        let res = did("drag", "Dragged.").0
        return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
    },

    // 21. scroll
    Tool(
        name: "scroll",
        about: "Scroll by direction and pages, pixels, or 2D dx/dy at an element, screen point, window middle, or pointer position." + FOCUS,
        annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        props: withAll(
            ELEMENT,
            SELECTOR,
            ITS_WINDOW,
            [
                "x": N, "y": N, "relative": B,
                "direction": oneOf("up", "down", "left", "right"),
                "pages": N, "pixels": N, "dx": N, "dy": N,
                "delivery": DELIVERY,
            ],
            OBSERVE_AFTER
        ),
        needs: []
    ) { a, viaHTTP in
        let far = try distance(a)
        let background = low(a, "delivery") == "background"
        try ready()
        var a = a
        let hasCoords = a["x"] != nil || a["y"] != nil
        if hasCoords {
            a["element_index"] = nil
            a["element_identifier"] = nil
            a["object_ref"] = nil
        }
        let namedWin = try target(a)
        let resolved = hasCoords ? nil : try resolveElement(a, window: namedWin)
        let window = resolved?.snapshot.windowID ?? namedWin

        let place: CGPoint?
        if let r = resolved {
            if background {
                let f = Desk.frame(r.element)
                guard f.width > 0, f.height > 0 else { throw Refused("The element has no visible bounds.") }
                place = CGPoint(x: f.midX, y: f.midY)
            } else {
                try hold(window)
                place = try desk.center(r.snapshot, r.index).place
            }
        } else {
            place = try point(a, window) ?? window.map { try desk.middle($0) } ?? CGEvent(source: nil)?.location
        }

        if background {
            guard let window else {
                let res = did("scroll", "Background scroll requires a target window.", ok: false, [
                    "background": backgroundInfo(used: false, delivered: false, reason: "no_target_window", retryToContinue: true),
                ]).0
                return (res, [])
            }
            let win = try desk.find(window)
            try desk.avoidHidden(at: [place].compactMap { $0 })
            Input.scroll(place, far.dx, far.dy, pid: win.pid)
            let res = did("scroll", "Scrolled in background.", [
                "background": backgroundInfo(used: true, delivered: true, reason: "post_to_pid", retryToContinue: false),
            ]).0
            return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
        }

        try hold(window, at: [place].compactMap { $0 })
        desk.indicator.notifyAction(tool: "scroll", point: place)
        defer { desk.indicator.notifyIdle() }
        Input.scroll(place, far.dx, far.dy)
        let res = did("scroll", "Scrolled.").0
        return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
    },

    // 22. type_text
    Tool(
        name: "type_text",
        about: "Type text at the caret, optionally focusing an element first (by index, identifier, or role/name/states selector). Refuses password fields and stops if focus shifts. Supports paste_fallback and delivery (focus|background)." + FOCUS,
        annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        props: withAll(
            ELEMENT,
            SELECTOR_NO_TEXT,
            WINDOW,
            [
                "text": S,
                "paste_fallback": B,
                "delivery": DELIVERY,
            ],
            OBSERVE_AFTER
        ),
        needs: ["text"]
    ) { a, viaHTTP in
        try ready()
        let textVal = a["text"] as! String
        let background = low(a, "delivery") == "background"
        let namedWin = try target(a)
        let resolved = try resolveElement(a, window: namedWin, allowTextSelector: false)
        let window = resolved?.snapshot.windowID ?? namedWin

        if background {
            if let r = resolved {
                if try desk.insertTextBackground(r.element, text: textVal) {
                    let res = did("type_text", "Inserted text in background.", [
                        "background": backgroundInfo(used: true, delivered: true, reason: "ax_selected_text", retryToContinue: false),
                    ]).0
                    return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
                }
            }
            guard let window else {
                let res = did("type_text", "Background type_text requires a target window or element.", ok: false, [
                    "background": backgroundInfo(used: false, delivered: false, reason: "no_target_window", retryToContinue: true),
                ]).0
                return (res, [])
            }
            let win = try desk.find(window)
            if desk.secretForPID(win.pid, bundle: win.bundle, element: resolved?.element) {
                throw Refused("password field")
            }
            let bgAppAX = AXUIElementCreateApplication(win.pid)
            var bgPrevFocused = element(attr(bgAppAX, kAXFocusedUIElementAttribute))
            try Input.type(textVal, pid: win.pid, onBoundary: {
                let deadline = Date().addingTimeInterval(0.04)
                while Date() < deadline, !inbox.stopped {
                    usleep(8000)
                    if desk.secretForPID(win.pid, bundle: win.bundle, element: nil) { break }
                    let nowFocused = element(attr(bgAppAX, kAXFocusedUIElementAttribute))
                    if nowFocused != bgPrevFocused {
                        bgPrevFocused = nowFocused
                        break
                    }
                }
            }) { typed in
                if inbox.stopped { throw Refused(cut(typed, of: textVal.count, "The client ended the call. Nothing was sent.")) }
                try desk.checkBackgroundTarget(win, field: resolved?.element)
                if desk.secretForPID(win.pid, bundle: win.bundle, element: typed == 0 ? resolved?.element : nil) {
                    throw Refused(cut(typed, of: textVal.count, "password field"))
                }
            }
            let res = did("type_text", "Typed in background.", [
                "background": backgroundInfo(used: true, delivered: true, reason: "post_to_pid", retryToContinue: false),
            ]).0
            return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
        }

        // Foreground delivery
        let start = desk.focus()
        var targetWin = window ?? start.window
        try hold(targetWin, keys: true, app: start.app)
        if let app = start.app, let bundle = NSRunningApplication(processIdentifier: app)?.bundleIdentifier {
            if desk.prepare(app, bundle) { usleep(50_000) }
        }
        if let r = resolved, try !desk.focus(r.snapshot, r.index, stopped: { inbox.stopped }) {
            throw Refused("The element did not take the focus.")
        }
        // Check password-field / password-manager state BEFORE sending any text preview to the indicator.
        if desk.secret() { throw Refused("password field") }
        try hold(targetWin, keys: true, app: start.app)

        desk.indicator.notifyAction(tool: "type_text", textPreview: textVal)
        defer { desk.indicator.notifyIdle() }

        if isTrue(a["paste_fallback"]) {
            if desk.secret() { throw Refused("password field") }
            try hold(targetWin, keys: true, app: start.app)
            let destination = desk.focusedElement()
            let pasteMeta = try Clipboard.pasteWithRestore(textVal) {
                try hold(targetWin, keys: true, app: start.app)
                guard let destination, desk.focusedElement() == destination else { throw Refused("Paste target changed.") }
                if desk.secret() { throw Refused("password field") }
                guard Input.key("cmd+v", stopped: { inbox.stopped }) else { throw Refused("Failed to send paste shortcut.") }
            }
            var extra: J = ["how": "paste_fallback", "clipboard_restored": pasteMeta["restored"] ?? true]
            if let fe = desk.focusedElementInfo() {
                extra["focused_element"] = fe
                if fe["editable"] as? Bool == false { extra["warning"] = "Focused element may not be editable." }
            }
            let res = did("type_text", "Pasted text.", extra).0
            return observeAfter(a, window: targetWin, result: res, viaHTTP: viaHTTP)
        }

        var prevFocused = desk.focusedElement()
        try Input.type(textVal, onBoundary: {
            let deadline = Date().addingTimeInterval(0.04)
            while Date() < deadline, !inbox.stopped {
                usleep(8000)
                if desk.secret() { break }
                let nowFocused = desk.focusedElement()
                if nowFocused != prevFocused {
                    prevFocused = nowFocused
                    break
                }
            }
        }) { typed in
            if typed > 0, targetWin != nil { desk.settle() }
            do {
                if desk.secret() { throw Refused("password field") }
                try hold(targetWin, keys: true, app: start.app)
                if targetWin == nil, case let now = desk.focus(), now.app == start.app { targetWin = now.window }
            } catch let no as Refused { throw Refused(cut(typed, of: textVal.count, no.why)) }
        }

        var extra: J = [:]
        if let fe = desk.focusedElementInfo() {
            extra["focused_element"] = fe
            if fe["editable"] as? Bool == false { extra["warning"] = "Focused element may not be editable." }
        }
        let res = did("type_text", "Typed. What the field holds now was not read.", extra).0
        return observeAfter(a, window: targetWin, result: res, viaHTTP: viaHTTP)
    },

    // 23. press_key
    Tool(
        name: "press_key",
        about: "Press a key or chord (such as Return, cmd+s, cmd+shift+t), optionally focusing an element first. Blocks password fields and dangerous system chords (cmd+ctrl+q, cmd+shift+q, cmd+option+esc) unless allow_system_chord=true." + FOCUS,
        annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        props: withAll(
            ELEMENT,
            SELECTOR,
            WINDOW,
            [
                "key": S,
                "repeat": I,
                "hold_ms": I,
                "allow_system_chord": B,
                "delivery": DELIVERY,
            ],
            OBSERVE_AFTER
        ),
        needs: ["key"]
    ) { a, viaHTTP in
        let chord = a["key"] as! String
        let rep = int(a, "repeat") ?? 1
        guard (1...100).contains(rep) else { throw Refused("repeat must be between 1 and 100.") }
        let holdMs = int(a, "hold_ms") ?? 0
        guard (0...5000).contains(holdMs) else { throw Refused("hold_ms must be between 0 and 5000.") }
        if isDangerousSystemChord(chord), !isTrue(a["allow_system_chord"]) {
            throw Refused("Refused dangerous system shortcut '\(chord)'. Pass allow_system_chord=true to override. Nothing was sent.")
        }
        let background = low(a, "delivery") == "background"
        try ready()

        let namedWin = try target(a)
        let resolved = try resolveElement(a, window: namedWin)
        let window = resolved?.snapshot.windowID ?? namedWin

        if background {
            guard let window else {
                let res = did("press_key", "Background press_key requires a target window.", ok: false, [
                    "background": backgroundInfo(used: false, delivered: false, reason: "no_target_window", retryToContinue: true),
                ]).0
                return (res, [])
            }
            let win = try desk.find(window)
            let allowInSecret = allowedInSecret(key: chord)
            let sent = try Input.keyGuarded(chord, repeat: rep, holdMs: holdMs, pid: win.pid, stopped: { inbox.stopped }) { idx in
                if inbox.stopped {
                    throw Refused(idx == 0 ? "The client ended the call. Nothing was sent." : "The client ended the call after \(idx) of \(rep) key presses.")
                }
                try desk.checkBackgroundTarget(win, field: resolved?.element)
                if !allowInSecret && desk.secretForPID(win.pid, bundle: win.bundle, element: idx == 0 ? resolved?.element : nil) {
                    throw Refused("password field")
                }
            }
            guard sent else {
                throw Refused("Unknown key, or not on the keyboard layout in use. Nothing was sent.")
            }
            let res = did("press_key", "Pressed in background.", [
                "background": backgroundInfo(used: true, delivered: true, reason: "post_to_pid", retryToContinue: false),
            ]).0
            return observeAfter(a, window: window, result: res, viaHTTP: viaHTTP)
        }

        let start = desk.focus()
        let targetWin = window ?? start.window
        try hold(targetWin, keys: true, app: start.app)
        if let r = resolved, try !desk.focus(r.snapshot, r.index, stopped: { inbox.stopped }) {
            throw Refused("The element did not take the focus.")
        }
        try hold(targetWin, keys: true, app: start.app)
        let allowInSecret = allowedInSecret(key: chord)
        if !allowInSecret, desk.secret() { throw Refused("password field") }
        desk.indicator.notifyAction(tool: "press_key", key: chord)
        defer { desk.indicator.notifyIdle() }
        let sent = try Input.keyGuarded(chord, repeat: rep, holdMs: holdMs, stopped: { inbox.stopped }) { idx in
            try hold(targetWin, keys: true, app: start.app)
            if !allowInSecret, desk.secret() { throw Refused("password field") }
        }
        guard sent else {
            throw Refused("Unknown key, or not on the keyboard layout in use. Nothing was sent.")
        }
        let res = did("press_key", "Pressed.").0
        return observeAfter(a, window: targetWin, result: res, viaHTTP: viaHTTP)
    },

    // 24. run_batch
    Tool(
        name: "run_batch",
        about: "Run up to 100 steps strictly in order. A step is a tool with its args, or sleep_ms. Stops at the first failure unless stop_on_error is false, and on cancellation. Injects latest snapshot_id when auto_snapshot_id is true. Keeps at most the last 2 images.",
        annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        props: with(
            [
                "steps": ["type": "array", "minItems": 1, "maxItems": 100, "items": ["type": "object", "properties": STEP] as J] as J,
                "delay_ms": I,
                "stop_on_error": B,
                "auto_snapshot_id": B,
            ],
            OBSERVE_AFTER
        ),
        needs: ["steps"]
    ) { a, viaHTTP in
        let (got, images) = try batch(a, pause: inbox.pause, stopped: { inbox.stopped }, run: {
            call(["name": $0, "arguments": $1], viaHTTP: viaHTTP, nested: true)
        })
        let winID = (got["snapshot_id"] as? String).flatMap { desk.store.get($0)?.windowID }
        return observeAfter(a, window: winID, result: got, existingImages: images, viaHTTP: viaHTTP)
    },
]

let optInNotifyTool = Tool(
    name: "complete_interaction",
    about: "Post a macOS desktop notification when an agent task completes (opt-in via COMPUTER_USE_MAC_NOTIFY_ON_COMPLETE=1).",
    annotations: ToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: true),
    props: ["message": S, "title": S, "subtitle": S, "sound": S],
    needs: ["message"]
) { a, _ in
    let res = try Notifier.notify(
        title: (a["title"] as? String) ?? "computer-use-mac",
        message: a["message"] as! String,
        subtitle: a["subtitle"] as? String,
        sound: a["sound"] as? String
    )
    return (res, [])
}

let optInShellTool = Tool(
    name: "run_shell",
    about: "Run a bounded shell command with timeout and output caps (stdio-only; opt-in via COMPUTER_USE_MAC_ENABLE_SHELL=1).",
    annotations: ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
    props: [
        "command": S,
        "cwd": S,
        "env": ["type": "object", "additionalProperties": S] as J,
        "timeout_seconds": N,
    ],
    needs: ["command"]
) { a, viaHTTP in
    if viaHTTP { throw Refused("run_shell is not allowed over HTTP transport.") }
    var opts = ShellRunner.Options()
    opts.cwd = a["cwd"] as? String
    if let rawEnv = a["env"] as? J {
        var envMap: [String: String] = [:]
        for (k, v) in rawEnv {
            guard let sv = v as? String else { throw Refused("env.\(k) must be a string.") }
            envMap[k] = sv
        }
        opts.env = envMap
    }
    if let t = num(a, "timeout_seconds") { opts.timeoutSeconds = t }
    let res = try ShellRunner.run(a["command"] as! String, options: opts, stopped: { inbox.stopped })
    return (res.toJSON(), [])
}

func activeTools(viaHTTP: Bool) -> [Tool] {
    var list = baseTools
    if envBool("COMPUTER_USE_MAC_NOTIFY_ON_COMPLETE") { list.append(optInNotifyTool) }
    if !viaHTTP && envBool("COMPUTER_USE_MAC_ENABLE_SHELL") { list.append(optInShellTool) }
    return list
}

func resolveAppPID(_ a: J) throws -> pid_t {
    if let raw = int(a, "pid") {
        guard let pid = pid_t(exactly: raw), pid > 1 else { throw Refused("Invalid app PID.") }
        return pid
    }
    guard let query = (a["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
        throw Refused("pid or app is required.")
    }
    let low = query.lowercased()
    let running = Thread.isMainThread ? NSWorkspace.shared.runningApplications : DispatchQueue.main.sync { NSWorkspace.shared.runningApplications }
    if let hit = running.first(where: { ($0.bundleIdentifier?.lowercased() == low) || ($0.localizedName?.lowercased() == low) })
        ?? running.first(where: { $0.bundleIdentifier?.lowercased().hasSuffix("." + low) == true }) {
        return hit.processIdentifier
    }
    throw Refused("No running application matches '\(query)'.")
}

/// Resolve a menu bar target (PID, bundle ID, optional window ID) for invoke_menu.
/// Supports running macOS apps with zero open windows when pid, app_id, or app_name_or_bundle_identifier is given.
func resolveMenuTarget(_ a: J) throws -> (pid: pid_t, bundle: String, windowID: Int?) {
    if a["window_id"] != nil || a["title"] != nil {
        let id = try target(a, includeHidden: true)
        let win = try desk.find(id)
        return (win.pid, win.bundle, win.id)
    }
    if let id = try? target(a, includeHidden: true), let win = try? desk.find(id) {
        return (win.pid, win.bundle, win.id)
    }
    let running = Thread.isMainThread ? NSWorkspace.shared.runningApplications : DispatchQueue.main.sync { NSWorkspace.shared.runningApplications }
    if let pidVal = int(a, "pid") {
        guard let pid = pid_t(exactly: pidVal), pid > 1, let app = running.first(where: { $0.processIdentifier == pid }) else {
            throw Refused("No running application matches pid \(pidVal).")
        }
        return (app.processIdentifier, app.bundleIdentifier ?? "", nil)
    }
    if let rawApp = (a["app_id"] as? String) ?? (a["app_name_or_bundle_identifier"] as? String) {
        let query = rawApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw Refused("The app_id is empty. Use window_id.") }
        let low = query.lowercased()
        if let app = running.first(where: { ($0.bundleIdentifier?.lowercased() == low) || ($0.localizedName?.lowercased() == low) })
            ?? running.first(where: { !low.contains(".") && $0.bundleIdentifier?.lowercased().split(separator: ".").last.map(String.init) == low })
            ?? running.first(where: { ($0.localizedName?.range(of: query, options: .caseInsensitive) != nil) || ($0.bundleIdentifier?.range(of: query, options: .caseInsensitive) != nil) }) {
            return (app.processIdentifier, app.bundleIdentifier ?? "", nil)
        }
        throw Refused("No running application matches '\(query)'.")
    }
    // No window or app specified: fall back to frontmost running app (even if it has zero open windows).
    if let front = (Thread.isMainThread ? NSWorkspace.shared.frontmostApplication : DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication }) {
        return (front.processIdentifier, front.bundleIdentifier ?? "", nil)
    }
    throw Refused("No window is focused.")
}

func matchesRunningAppOrWindow(_ query: String) -> Bool {
    if Int(query) != nil { return true }
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains(">") else { return false }
    if (try? target(["app_name_or_bundle_identifier": trimmed], includeHidden: true)) != nil { return true }
    let low = trimmed.lowercased()
    let running = Thread.isMainThread ? NSWorkspace.shared.runningApplications : DispatchQueue.main.sync { NSWorkspace.shared.runningApplications }
    return running.contains {
        ($0.bundleIdentifier?.lowercased() == low) ||
        ($0.localizedName?.lowercased() == low) ||
        (!low.contains(".") && $0.bundleIdentifier?.lowercased().split(separator: ".").last.map(String.init) == low)
    }
}

// ---- MCP RPC dispatch

func send(_ m: J) { do { try FileHandle.standardOutput.write(contentsOf: Data((text(m) + "\n").utf8)) } catch { desk.indicator.shutdown(); exit(0) } }
func failed(_ why: String) -> J { ["content": [["type": "text", "text": why]], "isError": true] }

func call(_ params: J, viaHTTP: Bool = false, nested: Bool = false) -> J {
    let began = Date()
    let name = params["name"] as? String ?? ""
    let a = given(params["arguments"] as? J ?? [:])
    let delivery = low(a, "delivery") ?? "focus"

    do {
        try HTTPServer.checkToolPolicy(name: name, arguments: a, viaHTTP: viaHTTP)
    } catch {
        let why = (error as? Refused)?.why ?? error.localizedDescription
        auditLog?.record(tool: name, arguments: a, delivery: delivery, ok: false, elapsedMs: 0, viaHTTP: viaHTTP, nested: nested)
        return failed(why)
    }

    let available = activeTools(viaHTTP: viaHTTP)
    guard let tool = available.first(where: { $0.name == name }) else { return failed("Unknown tool.") }
    if let why = wrong(a, props: tool.props, needs: tool.needs) {
        return failed(tool.name == "run_batch" ? "\(why) Nothing was run." : why)
    }

    do {
        let looks = tool.annotations.readOnly || (tool.name == "screenshot" && !isTrue(a["raise_window"]))
        if !looks, inbox.stopped { throw Refused("The client ended the call. Nothing was done.") }
        let (facts, images) = try tool.run(a, viaHTTP)
        var got: J = ["content": images + [["type": "text", "text": text(facts)]], "structuredContent": facts]
        let okVal = facts["ok"] as? Bool ?? true
        if !okVal, tool.name != "perform_action" { got["isError"] = true }
        let clipLen = (tool.name == "clipboard" && low(a, "action") == "read") ? (facts["character_count"] as? Int) : nil
        auditLog?.record(
            tool: tool.name,
            arguments: a,
            delivery: delivery,
            ok: okVal,
            elapsedMs: Int(Date().timeIntervalSince(began) * 1000),
            viaHTTP: viaHTTP,
            nested: nested,
            clipboardResultLength: clipLen
        )
        return got
    } catch {
        let why = (error as? Refused)?.why ?? error.localizedDescription
        auditLog?.record(
            tool: tool.name,
            arguments: a,
            delivery: delivery,
            ok: false,
            elapsedMs: Int(Date().timeIntervalSince(began) * 1000),
            viaHTTP: viaHTTP,
            nested: nested
        )
        return tool.annotations.readOnly
            ? failed(why)
            : with(failed(why), ["structuredContent": ["ok": false, "implemented": true, "action": tool.name, "message": why, "error": why] as J])
    }
}

private func isValidRequestID(_ v: Any) -> Bool {
    if v is String { return true }
    if v is NSNull { return false }
    guard CFGetTypeID(v as CFTypeRef) != CFBooleanGetTypeID(), let n = (v as? NSNumber)?.doubleValue else { return false }
    return n.isFinite && n == n.rounded() && abs(n) < 1e15
}

func handleRPC(_ m: J, viaHTTP: Bool) -> J? {
    guard let id = m["id"] else { return nil }
    if !isValidRequestID(id) {
        return ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Invalid Request: id must be a string or integer, not null."] as J]
    }
    var answer: J = ["jsonrpc": "2.0", "id": id]
    guard m["jsonrpc"] as? String == "2.0" else {
        answer["error"] = ["code": -32600, "message": "Invalid Request: jsonrpc must be \"2.0\"."] as J
        return answer
    }
    guard let method = m["method"] as? String, !method.isEmpty else {
        answer["error"] = ["code": -32600, "message": "Invalid Request: method must be a non-empty string."] as J
        return answer
    }
    if let rawParams = m["params"], !(rawParams is NSNull), !(rawParams is J) {
        answer["error"] = ["code": -32602, "message": "Invalid params: params must be an object."] as J
        return answer
    }
    let params = m["params"] as? J ?? [:]
    switch method {
    case "initialize":
        answer["result"] = [
            "protocolVersion": "2025-06-18",
            "capabilities": ["tools": [:] as J],
            "serverInfo": ["name": "computer-use-mac", "version": VERSION],
        ] as J
    case "ping":
        answer["result"] = [:] as J
    case "tools/list":
        let listed = activeTools(viaHTTP: viaHTTP)
        answer["result"] = ["tools": listed.map {
            [
                "name": $0.name,
                "description": $0.about,
                "inputSchema": ["type": "object", "properties": $0.props, "required": $0.needs, "additionalProperties": false] as J,
                "annotations": $0.annotations.json,
            ] as J
        }]
    case "tools/call":
        if !(params["name"] is String) {
            answer["error"] = ["code": -32602, "message": "Invalid params: name must be a string."] as J
        } else if let rawArgs = params["arguments"], !(rawArgs is NSNull), !(rawArgs is J) {
            answer["error"] = ["code": -32602, "message": "Invalid params: arguments must be an object."] as J
        } else {
            answer["result"] = autoreleasepool { call(params, viaHTTP: viaHTTP) }
        }
    default:
        answer["error"] = ["code": -32601, "message": "Unknown method."] as J
    }
    return answer
}

func serveStdio() {
    while let line = inbox.next() {
        guard let m = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? J else {
            if let answer = unread(line), inbox.ended() { send(answer) }
            continue
        }
        guard m["id"] != nil else {
            _ = inbox.ended()
            continue
        }
        let answer = handleRPC(m, viaHTTP: false)
        if let answer, inbox.ended() { send(answer) }
    }
    desk.indicator.shutdown()
    exit(0)
}

// ---- Composable CLI

struct CLIError: Error {
    let message: String
    let code: Int32
    init(_ message: String, code: Int32 = 2) {
        self.message = message
        self.code = code
    }
}

func writeStderr(_ s: String) {
    try? FileHandle.standardError.write(contentsOf: Data((s + "\n").utf8))
}

func exitCodeForError(_ why: String) -> Int32 {
    let low = why.lowercased()
    if low.contains("timed out") { return 7 }
    if low.contains("accessibility is not allowed") || low.contains("screen recording is not allowed") ||
        low.contains("password") || low.contains("never a target") || low.contains("computer_use_mac_hide") ||
        low.contains("dangerous system") || low.contains("not allowed") || low.contains("audit log") { return 6 }
    if low.contains("not focused") || low.contains("another app") || low.contains("covers that point") ||
        low.contains("bounds changed") || low.contains("another window") { return 5 }
    if low.contains("picture") || low.contains("encoded") || low.contains("ocr failed") { return 4 }
    if low.contains("no window") || low.contains("no such") || low.contains("not found") ||
        low.contains("replaced") || low.contains("no snapshot") || low.contains("no element") ||
        low.contains("no running application") { return 3 }
    if low.contains("unknown argument") || low.contains("is missing") || low.contains("must be ") ||
        low.contains("is required") || low.contains("give direction") || low.contains("give both") ||
        low.contains("not both") || low.contains("not a mix") || low.contains("give a window or a monitor") ||
        low.contains("invalid listen") || low.contains("listen address") || low.contains("unknown wait condition") ||
        low.contains("unknown clipboard action") || low.contains("unknown window action") ||
        low.contains("unknown app action") || low.contains("relative needs a window") ||
        low.contains("specify element_index") || low.contains("requires role, name") ||
        low.contains("requires text") || low.contains("requires a window") ||
        low.contains("requires x, y") || low.contains("cannot set both") ||
        low.contains("invalid modifier") || low.contains("must specify numeric") { return 2 }
    return 1
}

func nextArg(_ args: [String], _ i: inout Int, flag: String) throws -> String {
    guard i + 1 < args.count else { throw CLIError("\(flag) requires a value.") }
    i += 1
    return args[i]
}

func nextIntArg(_ args: [String], _ i: inout Int, flag: String) throws -> Int {
    let raw = try nextArg(args, &i, flag: flag)
    guard let v = Int(raw) else { throw CLIError("\(flag) must be an integer: \(raw)") }
    return v
}

func nextDoubleArg(_ args: [String], _ i: inout Int, flag: String) throws -> Double {
    let raw = try nextArg(args, &i, flag: flag)
    guard let v = Double(raw), v.isFinite else { throw CLIError("\(flag) must be a number: \(raw)") }
    return v
}

func parseRegionCSV(_ raw: String, flag: String) throws -> J {
    let parts = raw.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
    guard parts.count == 4, let x = parts[0], let y = parts[1], let w = parts[2], let h = parts[3] else {
        throw CLIError("\(flag) must be x,y,width,height")
    }
    return ["x": x, "y": y, "width": w, "height": h]
}

func parsePairCSV(_ raw: String, flag: String) throws -> (Double, Double) {
    let parts = raw.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
    guard parts.count == 2, let x = parts[0], let y = parts[1], x.isFinite, y.isFinite else {
        throw CLIError("\(flag) must be x,y")
    }
    return (x, y)
}

func consumeWindowFlag(_ args: [String], _ i: inout Int, into dict: inout J, titleKey: String = "title") throws -> Bool {
    switch args[i] {
    case "--window-id":
        dict["window_id"] = try nextIntArg(args, &i, flag: "--window-id")
        return true
    case "--pid":
        dict["pid"] = try nextIntArg(args, &i, flag: "--pid")
        return true
    case "--app", "--app-id":
        dict["app_name_or_bundle_identifier"] = try nextArg(args, &i, flag: args[i])
        return true
    case "--title":
        dict[titleKey] = try nextArg(args, &i, flag: "--title")
        return true
    default:
        return false
    }
}

func applyPositionalWindow(_ raw: String, into dict: inout J) {
    if let wid = Int(raw) {
        dict["window_id"] = wid
    } else {
        dict["app_name_or_bundle_identifier"] = raw
    }
}

func requireValidAuditLog() {
    if case .failure(let err) = auditLogResult {
        let why = (err as? Refused)?.why ?? err.localizedDescription
        writeStderr("error: \(why)")
        desk.indicator.shutdown()
        exit(6)
    }
}

func runCLITool(_ name: String, _ args: J) -> Never {
    requireValidAuditLog()
    if args["snapshot_id"] != nil || args["diff_against"] != nil {
        writeStderr("Snapshot IDs are scoped to one MCP session. Use mcp for saved snapshots and diffs.")
        exit(2)
    }
    _ = inbox.beginExternalCall(id: nil)
    var arguments = args
    if args["element_index"] != nil || args["element_identifier"] != nil {
        let query = args.filter { WINDOW[$0.key] != nil }
        let state = call(["name": "get_app_state", "arguments": query])
        guard let id = (state["structuredContent"] as? J)?["snapshot_id"] as? String else {
            print(text(state))
            exit(3)
        }
        arguments["snapshot_id"] = id
    }
    let got = call(["name": name, "arguments": arguments], viaHTTP: false)
    _ = inbox.endExternalCall()
    desk.indicator.shutdown()
    if isTrue(got["isError"]) {
        if let sc = got["structuredContent"] as? J {
            print(text(sc))
            let why = (sc["error"] as? String) ?? (sc["message"] as? String) ?? "failed"
            exit(exitCodeForError(why))
        }
        let msg = ((got["content"] as? [J])?.first?["text"] as? String) ?? "failed"
        print(text(["ok": false, "error": msg]))
        exit(exitCodeForError(msg))
    }
    if var sc = got["structuredContent"] as? J {
        let images = (got["content"] as? [J] ?? []).filter { $0["type"] as? String == "image" }
        if !images.isEmpty { sc["images"] = images }
        print(text(sc))
    } else {
        print(text(got))
    }
    exit(0)
}

let USAGE = """
computer-use-mac \(VERSION)

Usage:
  computer-use-mac mcp [--listen ADDR:PORT [--allowed-host NAME]...]
  computer-use-mac doctor [--no-tcc] [--app QUERY] [--json]
  computer-use-mac apps [--background] [--json]
  computer-use-mac windows [--hidden] [--json]
  computer-use-mac focused [--json]
  computer-use-mac state [APP_OR_TITLE] [--visible-only] [--interactive-only] [--detail minimal|compact|full] [--screenshot] [--annotate] [--json]
  computer-use-mac screenshot [APP_OR_TITLE] [--out PATH] [--full-screen] [--monitor N] [--region x,y,w,h] [--annotate] [--format jpeg|png] [--json]
  computer-use-mac ocr [APP_OR_TITLE] [--region x,y,w,h] [--query TEXT] [--fast] [--json]
  computer-use-mac menu [APP_OR_TITLE] [--list | PATH...] [--json]
  computer-use-mac click [--x N --y N | --element N | --role R --name N] [--button left|right|middle] [--count N] [--delivery focus|background] [--json]
  computer-use-mac drag (--from x,y --to x,y | --start-x X --start-y Y --end-x X --end-y Y) [--delivery focus|background] [--json]
  computer-use-mac scroll (--direction up|down|left|right [--pages N] | --pixels N | --dx N --dy N) [--json]
  computer-use-mac type <TEXT> [--paste] [--delivery focus|background] [--json]
  computer-use-mac press <KEY> [--repeat N] [--hold-ms N] [--allow-system-chord] [--delivery focus|background] [--json]
  computer-use-mac wait <CONDITION> [--role R] [--name N] [--text T] [--timeout-ms N] [--idle-ms N] [--json]
  computer-use-mac clipboard <read|write|clear> [TEXT] [--max-chars N] [--json]
  computer-use-mac --version | --help
"""

func runCLI() {
    inbox.onCancel = { waiter.wake() }
    desk.indicator.onCancel = { inbox.cancelRunning() }

    let rawArgs = Array(CommandLine.arguments.dropFirst())
    guard let cmd = rawArgs.first else {
        print(USAGE)
        exit(0)
    }
    let rest = Array(rawArgs.dropFirst())

    do {
        switch cmd {
        case "-h", "--help", "help":
            print(USAGE)
            exit(0)

        case "-V", "--version", "version":
            var jsonOut = false
            for arg in rest {
                if arg == "--json" {
                    jsonOut = true
                } else {
                    throw CLIError("Unknown flag for --version: \(arg)")
                }
            }
            if jsonOut {
                print(text(["name": "computer-use-mac", "version": VERSION]))
            } else {
                print("computer-use-mac \(VERSION)")
            }
            exit(0)

        case "mcp":
            var listenSpec: String?
            var allowedHosts: [String] = []
            var i = 0
            while i < rest.count {
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac mcp [--listen ADDR:PORT [--allowed-host NAME]...]")
                    exit(0)
                case "--listen":
                    listenSpec = try nextArg(rest, &i, flag: "--listen")
                case "--allowed-host":
                    allowedHosts.append(try nextArg(rest, &i, flag: "--allowed-host"))
                default:
                    throw CLIError("Unknown flag for mcp: \(rest[i])")
                }
                i += 1
            }
            requireValidAuditLog()
            signal(SIGPIPE, SIG_IGN)
            desk.indicator.startIfEnabled()
            if let listenSpec {
                let host: String
                let port: UInt16
                do {
                    (host, port) = try HTTPServer.parseListenAddress(listenSpec)
                } catch let err as Refused {
                    throw CLIError(err.why, code: 2)
                }
                let token = try HTTPServer.loadToken()
                let cfg = HTTPServer.Config(host: host, port: port, token: token, allowedHosts: allowedHosts)
                let server = HTTPServer(config: cfg) { message, session in
                    // Handle notifications/cancelled immediately without blocking behind rpcLock.
                    if message["method"] as? String == "notifications/cancelled" {
                        if let reqID = (message["params"] as? J)?["requestId"] as? NSObject {
                            inbox.cancelRequest(session.requestKey(reqID))
                        }
                        return nil
                    }
                    rpcLock.lock()
                    let previous = desk.store
                    desk.store = session.snapshots
                    defer { desk.store = previous; rpcLock.unlock() }
                    let reqID = (message["id"] as? NSObject).map(session.requestKey)
                    guard inbox.beginExternalCall(id: reqID) else {
                        _ = inbox.endExternalCall()
                        return nil
                    }
                    defer { _ = inbox.endExternalCall() }
                    return handleRPC(message, viaHTTP: true)
                }
                try server.start()
                writeStderr("computer-use-mac \(VERSION) listening on http://\(server.boundHost):\(server.boundPort)/mcp")
                RunLoop.main.add(Port(), forMode: .default)
                while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
            } else {
                Thread.detachNewThread {
                    while let line = readLine() { autoreleasepool { inbox.put(line) } }
                    inbox.close()
                }
                Thread.detachNewThread { serveStdio() }
                RunLoop.main.add(Port(), forMode: .default)
                while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
            }

        case "doctor":
            var noTCC = false
            var appQuery: String?
            var i = 0
            while i < rest.count {
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac doctor [--no-tcc] [--app QUERY] [--json]")
                    exit(0)
                case "--no-tcc": noTCC = true
                case "--app": appQuery = try nextArg(rest, &i, flag: "--app")
                case "--json": break
                default: throw CLIError("Unknown flag for doctor: \(rest[i])")
                }
                i += 1
            }
            var a: J = [:]
            if let appQuery { a["app_id"] = appQuery }
            print(text(makeDoctor(a, noTCC: noTCC)))
            exit(0)

        case "apps":
            var a: J = [:]
            var i = 0
            while i < rest.count {
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac apps [--background] [--json]")
                    exit(0)
                case "--background": a["include_background"] = true
                case "--json": break
                default: throw CLIError("Unknown flag for apps: \(rest[i])")
                }
                i += 1
            }
            runCLITool("list_apps", a)

        case "windows":
            var a: J = [:]
            var i = 0
            while i < rest.count {
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac windows [--hidden] [--json]")
                    exit(0)
                case "--hidden": a["include_hidden"] = true
                case "--json": break
                default: throw CLIError("Unknown flag for windows: \(rest[i])")
                }
                i += 1
            }
            runCLITool("list_windows", a)

        case "focused":
            var i = 0
            while i < rest.count {
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac focused [--json]")
                    exit(0)
                case "--json": break
                default: throw CLIError("Unknown flag for focused: \(rest[i])")
                }
                i += 1
            }
            runCLITool("focused_window", [:])

        case "state":
            var a: J = [:]
            var positional: [String] = []
            var i = 0
            while i < rest.count {
                if try consumeWindowFlag(rest, &i, into: &a) { i += 1; continue }
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac state [APP_OR_TITLE] [--window-id N] [--visible-only] [--interactive-only] [--detail minimal|compact|full] [--verbose] [--full-text] [--max-nodes N] [--max-depth N] [--max-tree-bytes N] [--screenshot] [--annotate] [--out PATH] [--format jpeg|png] [--quality N] [--json]")
                    exit(0)
                case "--visible-only": a["visible_only"] = true
                case "--interactive-only": a["interactive_only"] = true
                case "--detail": a["tree_detail"] = try nextArg(rest, &i, flag: "--detail")
                case "--verbose": a["verbose"] = true
                case "--full-text": a["full_text"] = true
                case "--max-nodes": a["max_nodes"] = try nextIntArg(rest, &i, flag: "--max-nodes")
                case "--max-depth": a["max_depth"] = try nextIntArg(rest, &i, flag: "--max-depth")
                case "--max-tree-bytes": a["max_tree_bytes"] = try nextIntArg(rest, &i, flag: "--max-tree-bytes")
                case "--diff-against": a["diff_against"] = try nextArg(rest, &i, flag: "--diff-against")
                case "--screenshot": a["include_screenshot"] = true
                case "--annotate": a["annotate"] = true
                case "--out": a["screenshot_file_path"] = try nextArg(rest, &i, flag: "--out")
                case "--format": a["format"] = try nextArg(rest, &i, flag: "--format")
                case "--quality": a["quality"] = try nextIntArg(rest, &i, flag: "--quality")
                case "--json": break
                default:
                    if rest[i].hasPrefix("-") { throw CLIError("Unknown flag for state: \(rest[i])") }
                    positional.append(rest[i])
                }
                i += 1
            }
            if positional.count > 1 { throw CLIError("Unexpected argument for state: \(positional[1])") }
            if let first = positional.first { applyPositionalWindow(first, into: &a) }
            runCLITool("get_app_state", a)

        case "screenshot":
            var a: J = [:]
            var positional: [String] = []
            var i = 0
            while i < rest.count {
                if try consumeWindowFlag(rest, &i, into: &a) { i += 1; continue }
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac screenshot [APP_OR_TITLE] [--out PATH] [--full-screen] [--monitor N] [--raise] [--region x,y,w,h] [--relative] [--annotate] [--shows-cursor] [--format jpeg|png] [--quality N] [--max-size N] [--max-width N] [--max-height N] [--scale F] [--max-bytes N] [--json]")
                    exit(0)
                case "--out": a["screenshot_file_path"] = try nextArg(rest, &i, flag: "--out")
                case "--full-screen": a["full_screen"] = true
                case "--monitor": a["monitor"] = try nextIntArg(rest, &i, flag: "--monitor")
                case "--raise": a["raise_window"] = true
                case "--region": a["region"] = try parseRegionCSV(try nextArg(rest, &i, flag: "--region"), flag: "--region")
                case "--relative": a["relative"] = true
                case "--annotate": a["annotate"] = true
                case "--shows-cursor": a["shows_cursor"] = true
                case "--format": a["format"] = try nextArg(rest, &i, flag: "--format")
                case "--quality": a["quality"] = try nextIntArg(rest, &i, flag: "--quality")
                case "--max-size": a["max_size"] = try nextIntArg(rest, &i, flag: "--max-size")
                case "--max-width": a["max_width"] = try nextIntArg(rest, &i, flag: "--max-width")
                case "--max-height": a["max_height"] = try nextIntArg(rest, &i, flag: "--max-height")
                case "--scale": a["scale"] = try nextDoubleArg(rest, &i, flag: "--scale")
                case "--max-bytes": a["max_bytes"] = try nextIntArg(rest, &i, flag: "--max-bytes")
                case "--json": break
                default:
                    if rest[i].hasPrefix("-") { throw CLIError("Unknown flag for screenshot: \(rest[i])") }
                    positional.append(rest[i])
                }
                i += 1
            }
            if positional.count > 1 { throw CLIError("Unexpected argument for screenshot: \(positional[1])") }
            if let first = positional.first { applyPositionalWindow(first, into: &a) }
            runCLITool("screenshot", a)

        case "ocr":
            var a: J = [:]
            var positional: [String] = []
            var langs: [String] = []
            var i = 0
            while i < rest.count {
                if try consumeWindowFlag(rest, &i, into: &a) { i += 1; continue }
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac ocr [APP_OR_TITLE] [--monitor N] [--region x,y,w,h] [--relative] [--query TEXT] [--fast] [--accurate] [--lang CODE]... [--json]")
                    exit(0)
                case "--monitor": a["monitor"] = try nextIntArg(rest, &i, flag: "--monitor")
                case "--region": a["region"] = try parseRegionCSV(try nextArg(rest, &i, flag: "--region"), flag: "--region")
                case "--relative": a["relative"] = true
                case "--query": a["query"] = try nextArg(rest, &i, flag: "--query")
                case "--fast": a["accurate"] = false
                case "--accurate": a["accurate"] = true
                case "--lang": langs.append(try nextArg(rest, &i, flag: "--lang"))
                case "--json": break
                default:
                    if rest[i].hasPrefix("-") { throw CLIError("Unknown flag for ocr: \(rest[i])") }
                    positional.append(rest[i])
                }
                i += 1
            }
            if positional.count > 1 { throw CLIError("Unexpected argument for ocr: \(positional[1])") }
            if let first = positional.first { applyPositionalWindow(first, into: &a) }
            if !langs.isEmpty { a["languages"] = langs }
            runCLITool("ocr", a)

        case "menu":
            var a: J = [:]
            var positional: [String] = []
            var i = 0
            while i < rest.count {
                if try consumeWindowFlag(rest, &i, into: &a) { i += 1; continue }
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac menu [APP_OR_TITLE] [--list | PATH...] [--window-id N] [--json]")
                    exit(0)
                case "--list": a["list"] = true
                case "--json": break
                default:
                    if rest[i].hasPrefix("-") { throw CLIError("Unknown flag for menu: \(rest[i])") }
                    positional.append(rest[i])
                }
                i += 1
            }
            let hasExplicitWindow = a["window_id"] != nil || a["pid"] != nil || a["app_name_or_bundle_identifier"] != nil || a["title"] != nil
            var pathArgs = positional
            if !hasExplicitWindow, !pathArgs.isEmpty {
                if isTrue(a["list"]) {
                    if pathArgs.count > 1 { throw CLIError("Unexpected argument for menu --list: \(pathArgs[1])") }
                    applyPositionalWindow(pathArgs.removeFirst(), into: &a)
                } else if pathArgs.count == 1 {
                    if !pathArgs[0].contains(">") {
                        applyPositionalWindow(pathArgs.removeFirst(), into: &a)
                    }
                } else if matchesRunningAppOrWindow(pathArgs[0]) {
                    applyPositionalWindow(pathArgs.removeFirst(), into: &a)
                }
            }
            if !pathArgs.isEmpty {
                if pathArgs.count == 1, pathArgs[0].contains(">") {
                    a["path"] = pathArgs[0].split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }
                } else {
                    a["path"] = pathArgs
                }
            }
            runCLITool("invoke_menu", a)

        case "click":
            var a: J = [:]
            var states: [String] = []
            var mods: [String] = []
            var i = 0
            while i < rest.count {
                if try consumeWindowFlag(rest, &i, into: &a, titleKey: "window_title") { i += 1; continue }
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac click [--x N --y N | --element N | --ref STR | --role R --name N] [--button left|right|middle] [--count N] [--mod M]... [--hover] [--delivery focus|background] [--json]")
                    exit(0)
                case "--x": a["x"] = try nextDoubleArg(rest, &i, flag: "--x")
                case "--y": a["y"] = try nextDoubleArg(rest, &i, flag: "--y")
                case "--relative": a["relative"] = true
                case "--element": a["element_index"] = try nextIntArg(rest, &i, flag: "--element")
                case "--snapshot": a["snapshot_id"] = try nextArg(rest, &i, flag: "--snapshot")
                case "--ref": a["element_identifier"] = try nextArg(rest, &i, flag: "--ref")
                case "--role": a["role"] = try nextArg(rest, &i, flag: "--role")
                case "--name": a["name"] = try nextArg(rest, &i, flag: "--name")
                case "--text": a["text"] = try nextArg(rest, &i, flag: "--text")
                case "--state": states.append(try nextArg(rest, &i, flag: "--state"))
                case "--button": a["button"] = try nextArg(rest, &i, flag: "--button")
                case "--count": a["click_count"] = try nextIntArg(rest, &i, flag: "--count")
                case "--mod": mods.append(try nextArg(rest, &i, flag: "--mod"))
                case "--hover": a["hover"] = true
                case "--delivery": a["delivery"] = try nextArg(rest, &i, flag: "--delivery")
                case "--json": break
                default: throw CLIError("Unknown flag for click: \(rest[i])")
                }
                i += 1
            }
            if !states.isEmpty { a["states"] = states }
            if !mods.isEmpty { a["modifiers"] = mods }
            runCLITool("click", a)

        case "drag":
            var a: J = [:]
            var mods: [String] = []
            var i = 0
            while i < rest.count {
                if try consumeWindowFlag(rest, &i, into: &a, titleKey: "window_title") { i += 1; continue }
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac drag (--from x,y --to x,y | --start-x X --start-y Y --end-x X --end-y Y) [--relative] [--button left|right] [--mod M]... [--duration-ms N] [--delivery focus|background] [--json]")
                    exit(0)
                case "--from":
                    let (x, y) = try parsePairCSV(try nextArg(rest, &i, flag: "--from"), flag: "--from")
                    a["start_x"] = x; a["start_y"] = y
                case "--to":
                    let (x, y) = try parsePairCSV(try nextArg(rest, &i, flag: "--to"), flag: "--to")
                    a["end_x"] = x; a["end_y"] = y
                case "--start-x": a["start_x"] = try nextDoubleArg(rest, &i, flag: "--start-x")
                case "--start-y": a["start_y"] = try nextDoubleArg(rest, &i, flag: "--start-y")
                case "--end-x": a["end_x"] = try nextDoubleArg(rest, &i, flag: "--end-x")
                case "--end-y": a["end_y"] = try nextDoubleArg(rest, &i, flag: "--end-y")
                case "--relative": a["relative"] = true
                case "--button": a["button"] = try nextArg(rest, &i, flag: "--button")
                case "--mod": mods.append(try nextArg(rest, &i, flag: "--mod"))
                case "--duration-ms": a["duration_ms"] = try nextIntArg(rest, &i, flag: "--duration-ms")
                case "--delivery": a["delivery"] = try nextArg(rest, &i, flag: "--delivery")
                case "--json": break
                default: throw CLIError("Unknown flag for drag: \(rest[i])")
                }
                i += 1
            }
            if !mods.isEmpty { a["modifiers"] = mods }
            runCLITool("drag", a)

        case "scroll":
            var a: J = [:]
            var i = 0
            while i < rest.count {
                if try consumeWindowFlag(rest, &i, into: &a, titleKey: "window_title") { i += 1; continue }
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac scroll (--direction up|down|left|right [--pages N] | --pixels N | --dx N --dy N) [--x N --y N] [--delivery focus|background] [--json]")
                    exit(0)
                case "--x": a["x"] = try nextDoubleArg(rest, &i, flag: "--x")
                case "--y": a["y"] = try nextDoubleArg(rest, &i, flag: "--y")
                case "--relative": a["relative"] = true
                case "--element": a["element_index"] = try nextIntArg(rest, &i, flag: "--element")
                case "--snapshot": a["snapshot_id"] = try nextArg(rest, &i, flag: "--snapshot")
                case "--role": a["role"] = try nextArg(rest, &i, flag: "--role")
                case "--name": a["name"] = try nextArg(rest, &i, flag: "--name")
                case "--direction": a["direction"] = try nextArg(rest, &i, flag: "--direction")
                case "--pages": a["pages"] = try nextDoubleArg(rest, &i, flag: "--pages")
                case "--pixels": a["pixels"] = try nextDoubleArg(rest, &i, flag: "--pixels")
                case "--dx": a["dx"] = try nextDoubleArg(rest, &i, flag: "--dx")
                case "--dy": a["dy"] = try nextDoubleArg(rest, &i, flag: "--dy")
                case "--delivery": a["delivery"] = try nextArg(rest, &i, flag: "--delivery")
                case "--json": break
                default: throw CLIError("Unknown flag for scroll: \(rest[i])")
                }
                i += 1
            }
            runCLITool("scroll", a)

        case "type":
            var a: J = [:]
            var positional: [String] = []
            var i = 0
            while i < rest.count {
                if try consumeWindowFlag(rest, &i, into: &a) { i += 1; continue }
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac type <TEXT> [--window-id N] [--element N] [--role R --name N] [--paste] [--delivery focus|background] [--json]")
                    exit(0)
                case "--text": a["text"] = try nextArg(rest, &i, flag: "--text")
                case "--element": a["element_index"] = try nextIntArg(rest, &i, flag: "--element")
                case "--snapshot": a["snapshot_id"] = try nextArg(rest, &i, flag: "--snapshot")
                case "--ref": a["element_identifier"] = try nextArg(rest, &i, flag: "--ref")
                case "--role": a["role"] = try nextArg(rest, &i, flag: "--role")
                case "--name": a["name"] = try nextArg(rest, &i, flag: "--name")
                case "--paste": a["paste_fallback"] = true
                case "--delivery": a["delivery"] = try nextArg(rest, &i, flag: "--delivery")
                case "--json": break
                default:
                    if rest[i].hasPrefix("-") { throw CLIError("Unknown flag for type: \(rest[i])") }
                    positional.append(rest[i])
                }
                i += 1
            }
            if a["text"] == nil {
                guard let first = positional.first, positional.count == 1 else {
                    throw CLIError("type requires a text argument.")
                }
                a["text"] = first
            } else if !positional.isEmpty {
                throw CLIError("Unexpected argument for type: \(positional[0])")
            }
            runCLITool("type_text", a)

        case "press":
            var a: J = [:]
            var positional: [String] = []
            var i = 0
            while i < rest.count {
                if try consumeWindowFlag(rest, &i, into: &a) { i += 1; continue }
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac press <KEY> [--window-id N] [--repeat N] [--hold-ms N] [--allow-system-chord] [--delivery focus|background] [--json]")
                    exit(0)
                case "--key": a["key"] = try nextArg(rest, &i, flag: "--key")
                case "--element": a["element_index"] = try nextIntArg(rest, &i, flag: "--element")
                case "--snapshot": a["snapshot_id"] = try nextArg(rest, &i, flag: "--snapshot")
                case "--repeat": a["repeat"] = try nextIntArg(rest, &i, flag: "--repeat")
                case "--hold-ms": a["hold_ms"] = try nextIntArg(rest, &i, flag: "--hold-ms")
                case "--allow-system-chord": a["allow_system_chord"] = true
                case "--delivery": a["delivery"] = try nextArg(rest, &i, flag: "--delivery")
                case "--json": break
                default:
                    if rest[i].hasPrefix("-") { throw CLIError("Unknown flag for press: \(rest[i])") }
                    positional.append(rest[i])
                }
                i += 1
            }
            if a["key"] == nil {
                guard let first = positional.first, positional.count == 1 else {
                    throw CLIError("press requires a key argument.")
                }
                a["key"] = first
            } else if !positional.isEmpty {
                throw CLIError("Unexpected argument for press: \(positional[0])")
            }
            runCLITool("press_key", a)

        case "wait":
            var a: J = [:]
            var states: [String] = []
            var positional: [String] = []
            var i = 0
            while i < rest.count {
                if try consumeWindowFlag(rest, &i, into: &a) { i += 1; continue }
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac wait <CONDITION> [--role R] [--name N] [--text T] [--state S]... [--timeout-ms N] [--idle-ms N] [--json]")
                    exit(0)
                case "--condition": a["condition"] = try nextArg(rest, &i, flag: "--condition")
                case "--role": a["role"] = try nextArg(rest, &i, flag: "--role")
                case "--name": a["name"] = try nextArg(rest, &i, flag: "--name")
                case "--text": a["text"] = try nextArg(rest, &i, flag: "--text")
                case "--state": states.append(try nextArg(rest, &i, flag: "--state"))
                case "--timeout-ms": a["timeout_ms"] = try nextIntArg(rest, &i, flag: "--timeout-ms")
                case "--idle-ms": a["idle_ms"] = try nextIntArg(rest, &i, flag: "--idle-ms")
                case "--json": break
                default:
                    if rest[i].hasPrefix("-") { throw CLIError("Unknown flag for wait: \(rest[i])") }
                    positional.append(rest[i])
                }
                i += 1
            }
            if a["condition"] == nil {
                guard let first = positional.first, positional.count == 1 else {
                    throw CLIError("wait requires a condition (element, element_gone, window, window_gone, focused, value_changed, text, idle).")
                }
                a["condition"] = first
            } else if !positional.isEmpty {
                throw CLIError("Unexpected argument for wait: \(positional[0])")
            }
            if !states.isEmpty { a["states"] = states }
            runCLITool("wait_for", a)

        case "clipboard":
            var a: J = [:]
            var positional: [String] = []
            var i = 0
            while i < rest.count {
                switch rest[i] {
                case "-h", "--help":
                    print("Usage: computer-use-mac clipboard <read|write|clear> [TEXT] [--max-chars N] [--json]")
                    exit(0)
                case "--text": a["text"] = try nextArg(rest, &i, flag: "--text")
                case "--max-chars": a["max_chars"] = try nextIntArg(rest, &i, flag: "--max-chars")
                case "--json": break
                default:
                    if rest[i].hasPrefix("-") { throw CLIError("Unknown flag for clipboard: \(rest[i])") }
                    positional.append(rest[i])
                }
                i += 1
            }
            guard !positional.isEmpty else { throw CLIError("clipboard requires an action: read, write, or clear.") }
            a["action"] = positional[0]
            if positional.count > 1 {
                if a["text"] != nil {
                    throw CLIError("Unexpected argument for clipboard: \(positional[1])")
                }
                if positional.count > 2 {
                    throw CLIError("Unexpected argument for clipboard: \(positional[2])")
                }
                a["text"] = positional[1]
            }
            runCLITool("clipboard", a)

        default:
            throw CLIError("Unknown command: \(cmd). Run 'computer-use-mac --help'.")
        }
    } catch let err as CLIError {
        writeStderr("error: \(err.message)")
        exit(err.code)
    } catch let err as Refused {
        writeStderr("error: \(err.why)")
        exit(exitCodeForError(err.why))
    } catch {
        writeStderr("error: \(error.localizedDescription)")
        exit(1)
    }
}

runCLI()
