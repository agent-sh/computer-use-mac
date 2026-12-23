import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

typealias J = [String: Any]

struct Refused: Error { let why: String; init(_ why: String) { self.why = why } }

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

func element(_ v: CFTypeRef?) -> AXUIElement? {
    guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
}

func box(_ r: CGRect) -> J { ["x": r.minX, "y": r.minY, "width": r.width, "height": r.height] }

/// The windows, what is in one of them, and what it looks like. Requests come one at a time.
final class Desk {
    /// An app that must never be a target or in a picture, such as the one that shows an overlay for this server.
    private let hidden = ProcessInfo.processInfo.environment["COMPUTER_USE_MAC_HIDE"] ?? ""
    private var elements: [AXUIElement] = [], snapshot = 0, owner: pid_t = 0, prepared = Set<pid_t>()
    private var front: (pid: pid_t, app: String, bundle: String)?

    init() { AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.6) }

    // ---- windows

    /// The app in front. While the hidden one is in front, the app before it still counts.
    private func lead() -> (pid: pid_t, app: String, bundle: String)? {
        let app = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication }
        if let app, app.bundleIdentifier != hidden || hidden.isEmpty { front = (app.processIdentifier, app.localizedName ?? "", app.bundleIdentifier ?? "") }
        return front
    }

    private func prepare(_ pid: pid_t, _ bundle: String) {
        guard prepared.insert(pid).inserted else { return }
        // Browsers and Electron apps describe their pages only once somebody asks.
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if Self.chromium.contains(bundle) { AXUIElementSetAttributeValue(ax, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
    }

    private static let chromium: Set = ["com.google.Chrome", "org.chromium.Chromium", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser"]
    private static let browsers = chromium.union(["com.apple.Safari", "org.mozilla.firefox", "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "com.kagi.kagimacOS", "app.zen-browser.zen", "ai.perplexity.comet", "com.openai.atlas"])

    private static func frame(_ e: AXUIElement) -> CGRect {
        var p = CGPoint.zero, z = CGSize.zero
        if let v = attr(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
        if let v = attr(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &z) }
        return CGRect(origin: p, size: z)
    }

    private func focused(_ pid: pid_t) -> (AXUIElement, Int)? {
        let ax = AXUIElementCreateApplication(pid)
        guard let win = element(attr(ax, kAXFocusedWindowAttribute)) ?? element(attr(ax, kAXMainWindowAttribute)) else { return nil }
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(win, &id) == .success ? (win, Int(id)) : nil
    }

    func windows() -> J {
        let lead = lead()
        if let lead { prepare(lead.pid, lead.bundle) }
        let top = lead.flatMap { focused($0.pid) }
        var list: [J] = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [J] ?? []).compactMap { w in
            guard w[kCGWindowLayer as String] as? Int == 0, let pid = w[kCGWindowOwnerPID as String] as? Int, let id = w[kCGWindowNumber as String] as? Int, id != top?.1,
                  let b = w[kCGWindowBounds as String] as? [String: Double], b["Width"]! > 60, b["Height"]! > 40 else { return nil }
            let bundle = NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier ?? ""
            if !hidden.isEmpty, bundle == hidden { return nil }
            let app = w[kCGWindowOwnerName as String] as? String ?? "", title = w[kCGWindowName as String] as? String ?? ""
            return ["window_id": id, "title": title.isEmpty ? app : title, "app": app, "app_id": bundle, "pid": pid, "focused": false,
                    "bounds": ["x": b["X"]!, "y": b["Y"]!, "width": b["Width"]!, "height": b["Height"]!]]
        }
        if let lead, let (win, id) = top {
            let f = Self.frame(win)
            if f.width > 0 {
                list.insert(["window_id": id, "title": attr(win, kAXTitleAttribute) as? String ?? "", "app": lead.app, "app_id": lead.bundle, "pid": Int(lead.pid), "focused": true, "bounds": box(f)], at: 0)
            }
        }
        return ["windows": list]
    }

    /// The window asked for, if it is the one in use. Other windows cannot take keys or clicks without a surprise.
    private func current(_ id: Int?) throws -> (AXUIElement, Int) {
        guard let lead = lead(), let got = focused(lead.pid) else { throw Refused("No window is focused.") }
        guard id == nil || id == got.1 else { throw Refused("That window is not focused.") }
        prepare(lead.pid, lead.bundle)
        owner = lead.pid
        return got
    }

    // ---- controls

    private static let wanted = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXPositionAttribute,
                                 kAXSizeAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXSelectedAttribute, kAXChildrenAttribute, kAXPlaceholderValueAttribute, kAXExpandedAttribute]
    // The names AT-SPI uses, so one client reads both desktops.
    private static let roles = [
        "AXButton": "button", "AXCheckBox": "check box", "AXRadioButton": "radio button", "AXPopUpButton": "combo box", "AXMenuButton": "menu button", "AXLink": "link",
        "AXTextField": "text box", "AXTextArea": "text box", "AXComboBox": "text box", "AXMenuItem": "menu item", "AXMenuBarItem": "menu", "AXRow": "list item", "AXCell": "table cell",
        "AXStaticText": "label", "AXHeading": "heading", "AXImage": "image", "AXSlider": "slider", "AXDisclosureTriangle": "toggle button", "AXIncrementor": "spin button", "AXTab": "tab",
        "AXWebArea": "document web",
    ]
    private static let subroles = ["AXSecureTextField": "password text", "AXSearchField": "search box", "AXSwitch": "switch", "AXToggle": "toggle button", "AXTabButton": "tab"]
    private static let buttons = ["AXCloseButton": "Close", "AXMinimizeButton": "Minimize", "AXFullScreenButton": "Full screen", "AXZoomButton": "Zoom"]

    private struct Item { var text: [Any?]; var frame: CGRect; var children: [AXUIElement] }

    private func item(_ e: AXUIElement) -> Item? {
        var got: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, Self.wanted as CFArray, [], &got) == .success, let values = got as? [AnyObject], values.count == Self.wanted.count else { return nil }
        var p = CGPoint.zero, z = CGSize.zero
        let clean: [Any?] = values.map { v in
            guard CFGetTypeID(v) == AXValueGetTypeID() else { return v is NSNull ? nil : v }
            let a = v as! AXValue
            if AXValueGetType(a) == .cgPoint { AXValueGetValue(a, .cgPoint, &p) } else if AXValueGetType(a) == .cgSize { AXValueGetValue(a, .cgSize, &z) }
            return nil
        }
        return Item(text: clean, frame: CGRect(origin: p, size: z), children: clean[10] as? [AXUIElement] ?? [])
    }

    /// The words inside a row or a link that has no name of its own.
    private func words(_ e: AXUIElement, _ depth: Int = 0) -> String {
        guard depth < 4 else { return "" }
        for child in (attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(6) {
            for name in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                if let s = attr(child, name) as? String, !s.isEmpty { return s }
            }
            let inner = words(child, depth + 1)
            if !inner.isEmpty { return inner }
        }
        return ""
    }

    func state(_ id: Int?) throws -> J {
        let (win, wid) = try current(id)
        elements = []
        snapshot += 1
        var nodes: [J] = [], fields: [Field] = [], pages = Set<Int>()
        // What to read: the element, what it is clipped by, and its nearest listed ancestor.
        var waiting: [(AXUIElement, CGRect, Int?)] = [(win, Self.frame(win), nil)], at = 0
        let end = Date().addingTimeInterval(0.8)
        // The menu bar comes along, with the items of a menu that is open.
        if let bar = element(attr(AXUIElementCreateApplication(owner), kAXMenuBarAttribute)) {
            for top in (attr(bar, kAXChildrenAttribute) as? [AXUIElement] ?? []).dropFirst() { waiting.append((top, .infinite, nil)) }
        }
        while at < waiting.count, at < 4000, Date() < end {
            let (e, clip, up) = waiting[at]
            at += 1
            guard let i = item(e) else { continue }
            let role = i.text[0] as? String ?? "", sub = i.text[1] as? String ?? ""
            let empty = i.frame.width <= 0 || i.frame.height <= 0
            if !empty, !clip.isInfinite, !i.frame.intersects(clip) { continue }  // scrolled out of sight, with everything in it
            let kind = empty ? nil : Self.subroles[sub] ?? Self.roles[role], me = kind == nil ? up : elements.count
            let open = i.text[9] as? Bool == true
            if role == "AXMenuBarItem" || role == "AXMenuItem" ? open : true {
                waiting += i.children.map { ($0, role == "AXMenuBarItem" ? .infinite : clip, me) }
            }
            guard let kind, let me else { continue }
            if kind == "document web" || up.map(pages.contains) == true { pages.insert(me) }
            let value = i.text[4] as? String ?? "", edits = ["text box", "search box", "password text"].contains(kind)
            var name = [i.text[2], i.text[3]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? Self.buttons[sub] ?? ""
            if name.isEmpty, kind != "document web" { name = kind == "label" || kind == "heading" ? value : edits ? i.text[11] as? String ?? "" : words(e) }
            let on = i.text[8] as? Bool == true
            var states = ["showing"]
            if i.text[7] as? Bool ?? true {
                states.append("sensitive")
                if edits { states.append("editable"); fields.append(Field(index: me, inPage: pages.contains(me), focused: on, password: kind == "password text", y: i.frame.minY)) }
            }
            if on { states.append("focused") }
            if open { states.append("selected") }
            if i.text[12] as? Bool == true { states.append("expanded") }
            if i.text[4] as? Int == 1, ["check box", "radio button", "switch", "toggle button", "tab"].contains(kind) { states.append("checked") }
            var node: J = ["index": me, "role": kind, "name": String(name.prefix(200)), "states": states, "bounds": box(i.frame)]
            if let up { node["parent_index"] = up }
            if edits, kind != "password text" { node["text"] = ["content": String(value.suffix(2000))] }
            nodes.append(node)
            elements.append(e)
        }
        var got: J = ["snapshot_id": String(snapshot), "window_id": wid, "accessibility_tree": nodes, "accessibility_tree_truncated": at < waiting.count]
        if let t = typing(fields, page: !pages.isEmpty, browser: Self.browsers.contains(front?.bundle ?? ""), whole: at >= waiting.count) { got["typing"] = t }
        return got
    }

    private func pick(_ shot: String?, _ n: Int) throws -> AXUIElement {
        guard shot == nil || shot == String(snapshot) else { throw Refused("A later snapshot replaced this one.") }
        guard elements.indices.contains(n) else { throw Refused("There is no such element.") }
        return elements[n]
    }

    func press(_ shot: String?, _ n: Int) throws -> Bool {
        // A button that opens a menu answers only after the menu closes, so a late answer is fine.
        let got = AXUIElementPerformAction(try pick(shot, n), kAXPressAction as CFString)
        return got == .success || got == .cannotComplete
    }

    func center(_ shot: String?, _ n: Int) throws -> CGPoint {
        let f = Self.frame(try pick(shot, n))
        guard f.width > 0, f.height > 0 else { throw Refused("The element has no place on the screen.") }
        return CGPoint(x: f.midX, y: f.midY)
    }

    func focus(_ shot: String?, _ n: Int) throws -> Bool {
        let e = try pick(shot, n)
        AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        return attr(e, kAXFocusedAttribute) as? Bool ?? false
    }

    /// Would typing go into a password field?
    func secret() -> Bool {
        if IsSecureEventInputEnabled() { return true }
        guard let lead = lead(), let e = element(attr(AXUIElementCreateApplication(lead.pid), kAXFocusedUIElementAttribute)) else { return false }
        return attr(e, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
    }

    // ---- pictures

    /// The focused window with its open menus, without the hidden app.
    func picture(_ id: Int?, _ long: Double, _ quality: Double) throws -> (Data, J) {
        let (win, _) = try current(id), frame = Self.frame(win), hidden = hidden, pid = Int(owner)
        var area = frame
        for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [J] ?? [] {
            guard w[kCGWindowOwnerPID as String] as? Int == pid, let layer = w[kCGWindowLayer as String] as? Int, layer == 0 || layer == 101 || layer == 3,
                  let b = w[kCGWindowBounds as String] as? [String: Double] else { continue }
            let f = CGRect(x: b["X"]!, y: b["Y"]!, width: b["Width"]!, height: b["Height"]!)
            if layer != 0 || frame.contains(CGPoint(x: f.midX, y: f.midY)) { area = area.union(f) }
        }
        let done = DispatchSemaphore(value: 0)
        var got: Result<(Data, J), Error> = .failure(Refused("The picture took too long."))
        Task.detached {
            do {
                let all = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                func shared(_ s: SCDisplay) -> CGFloat { let r = s.frame.intersection(area); return r.isNull ? 0 : r.width * r.height }
                guard let screen = all.displays.max(by: { shared($0) < shared($1) }) else { throw Refused("There is no display.") }
                let part = area.intersection(screen.frame)
                guard !part.isEmpty else { throw Refused("The window is off the screen.") }
                let filter = SCContentFilter(display: screen, excludingApplications: all.applications.filter { !hidden.isEmpty && $0.bundleIdentifier == hidden }, exceptingWindows: [])
                let conf = SCStreamConfiguration(), shrink = min(Double(filter.pointPixelScale), long / max(part.width, part.height))
                conf.sourceRect = part.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
                conf.width = Int(part.width * shrink)
                conf.height = Int(part.height * shrink)
                conf.showsCursor = false
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: conf)
                guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: quality]) else { throw Refused("The picture could not be made.") }
                got = .success((data, ["width": conf.width, "height": conf.height, "bounds": box(part)]))
            } catch { got = .failure(error) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
        return try got.get()
    }
}
