import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> Int32

/// The window a click at `place` hits, of all windows when `window` is 0 and `order` is 1.
/// NSWindow.windowNumber(at:belowWindowWithWindowNumber:) asks the same, but only in a process with an NSApplication.
/// Inside another app's bundle that would make this server a second app with the same name.
@_silgen_name("CGSFindWindowAndOwner")
func CGSFindWindowAndOwner(_ connection: Int32, _ window: Int32, _ order: Int32, _ options: Int32, _ place: UnsafePointer<CGPoint>, _ inside: UnsafeMutablePointer<CGPoint>,
                           _ found: UnsafeMutablePointer<CGWindowID>, _ owner: UnsafeMutablePointer<Int32>) -> CGError

func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

func element(_ v: CFTypeRef?) -> AXUIElement? {
    guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
}

/// The words in a field. An empty one may have no value at all, which is not the same as no answer.
func content(of e: AXUIElement) -> String? {
    var v: CFTypeRef?
    let got = AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v)
    return got == .noValue ? "" : got == .success ? v as? String : nil
}

func window(_ e: AXUIElement) -> Int? {
    var id: CGWindowID = 0
    return _AXUIElementGetWindow(e, &id) == .success ? Int(id) : nil
}

func box(_ r: CGRect) -> J { ["x": r.minX, "y": r.minY, "width": r.width, "height": r.height] }

/// The windows, what is in one of them, and what it looks like. Requests come one at a time.
final class Desk {
    /// An app that must never be a target or in a picture, such as the one that shows an overlay for this server.
    private let hidden = ProcessInfo.processInfo.environment["COMPUTER_USE_MAC_HIDE"] ?? ""
    private var elements: [AXUIElement] = [], menus = Set<Int>(), snapshot = 0, seen: Int?, around: AXUIElement?, prepared = Set<pid_t>()
    private var front: App?

    init() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.6)
        // The system tells which app takes the keys only to a process that has asked the window server for something.
        _ = CGWindowListCopyWindowInfo([.optionIncludingWindow], kCGNullWindowID)
    }

    // ---- windows

    struct Win { let ax: AXUIElement, id: Int, pid: pid_t, bundle: String, focused: Bool }

    /// The app to read, and whether the hidden one takes the keys.
    private func inFront() -> (lead: App?, hidden: Bool) {
        let now: App? = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication }.map { ($0.processIdentifier, $0.localizedName ?? "", $0.bundleIdentifier ?? "") }
        front = leading(now, before: front, hidden: hidden)
        var keys: pid_t = 0, app: CFTypeRef?
        if !hidden.isEmpty {
            // At times this comes with the error that there is no value, and names the right app all the same.
            AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &app)
            if let app = element(app) { AXUIElementGetPid(app, &keys) }
        }
        return (front, taken(front: now?.bundle, keys: keys > 0 ? NSRunningApplication(processIdentifier: keys)?.bundleIdentifier : nil, hidden: hidden))
    }

    private func lead() -> App? { inFront().lead }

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
        return window(win).map { (win, $0) }
    }

    func windows() -> [J] {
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
        return list
    }

    /// The window that takes keys and clicks at this moment. None while the hidden app has the focus.
    func focus() -> (window: Int?, hidden: Bool) {
        let now = inFront()
        return (now.hidden ? nil : now.lead.flatMap { focused($0.pid) }?.1, now.hidden)
    }

    /// Refuse places where a click would hit the hidden app, whose windows no picture shows.
    func avoidHidden(at places: [CGPoint]) throws { try avoid(hidden, at: places, owner: owner) }

    /// The app whose window a click at this place hits. The window server passes over windows that let clicks through.
    private func owner(_ p: CGPoint) -> String? {
        var p = p, inside = CGPoint.zero, id: CGWindowID = 0, connection: Int32 = 0
        guard CGSFindWindowAndOwner(CGSMainConnectionID(), 0, 1, 0, &p, &inside, &id, &connection) == .success, id != 0,
              let w = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [J])?.first, let pid = w[kCGWindowOwnerPID as String] as? Int else { return nil }
        return NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier
    }

    /// An app that is still busy with many words answers late. That is not a lost focus, so give it up to 3 seconds.
    func settle() {
        let end = Date().addingTimeInterval(3)
        while case let now = focus(), now.window == nil, !now.hidden, Date() < end { usleep(50000) }
    }

    /// The window asked for, or the focused one.
    func find(_ id: Int?) throws -> Win {
        if let lead = lead(), let (ax, top) = focused(lead.pid), id == nil || id == top {
            prepare(lead.pid, lead.bundle)
            return Win(ax: ax, id: top, pid: lead.pid, bundle: lead.bundle, focused: true)
        }
        guard let id else { throw Refused("No window is focused.") }
        guard let w = windows().first(where: { $0["window_id"] as? Int == id }) else { throw Refused("There is no such window.") }
        let pid = pid_t(w["pid"] as! Int), bundle = w["app_id"] as! String
        prepare(pid, bundle)
        let all = attr(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
        guard let ax = all.first(where: { window($0) == id }) else { throw Refused("The app does not give access to that window.") }
        return Win(ax: ax, id: id, pid: pid, bundle: bundle, focused: false)
    }

    func activate(_ id: Int) throws -> J {
        let win = try find(id), asked = windows().first { $0["window_id"] as? Int == id }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(win.pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(win.ax, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(win.ax, kAXRaiseAction as CFString)
        let end = Date().addingTimeInterval(1.5)
        while focus().window != id, Date() < end { usleep(50000) }
        let now = inFront().hidden ? nil : windows().first { isTrue($0["focused"]) }, exact = now?["window_id"] as? Int == id
        var focus: J = ["exact_window_focused": exact, "app_focused": now?["pid"] as? Int == Int(win.pid), "backend": "macos", "note": "Read back from the Accessibility API."]
        focus["requested_window"] = asked
        focus["focused_window"] = now
        var got: J = ["ok": exact, "implemented": true, "backend": "macos", "focus": focus]
        if !exact { got["error"] = "The window did not take the focus." }
        return got
    }

    /// Move or resize a window, and tell where it ended up. The app may choose another size than the one asked for.
    func place(_ id: Int, at p: CGPoint? = nil, size: CGSize? = nil) throws -> J {
        let win = try find(id), name = (p == nil ? kAXSizeAttribute : kAXPositionAttribute) as CFString
        var p = p ?? .zero, z = size ?? .zero, can: DarwinBoolean = false
        let value = size == nil ? AXValueCreate(.cgPoint, &p)! : AXValueCreate(.cgSize, &z)!
        guard AXUIElementIsAttributeSettable(win.ax, name, &can) == .success, can.boolValue, AXUIElementSetAttributeValue(win.ax, name, value) == .success else {
            throw Refused("The window does not allow that.")
        }
        func there(_ f: CGRect) -> Bool { size == nil ? abs(f.minX - p.x) < 1 && abs(f.minY - p.y) < 1 : abs(f.width - z.width) < 1 && abs(f.height - z.height) < 1 }
        let end = Date().addingTimeInterval(0.6)
        while !there(Self.frame(win.ax)), Date() < end { usleep(50000) }
        let f = Self.frame(win.ax), did = size == nil ? "Moved." : "Resized."
        var got: J = ["ok": true, "implemented": true, "backend": "macos", "message": there(f) ? did : "The window settled on other bounds than asked for."]
        if var w = windows().first(where: { $0["window_id"] as? Int == id }) {
            w["bounds"] = box(f)
            got["window"] = w
        }
        return got
    }

    func apps() -> J {
        let all: [J] = DispatchQueue.main.sync { NSWorkspace.shared.runningApplications }.compactMap { app in
            guard app.activationPolicy == .regular, hidden.isEmpty || app.bundleIdentifier != hidden else { return nil }
            return ["name": app.localizedName ?? "", "pid": Int(app.processIdentifier), "command": app.executableURL?.path ?? "", "app_id": app.bundleIdentifier ?? ""]
        }
        let allowed = AXIsProcessTrusted()
        var got: J = ["apps": all, "accessible_apps": allowed ? all.map { ["name": $0["name"]!, "pid": $0["pid"]!, "role": "application"] as J } : [J](), "note": "Running apps that have a place in the Dock."]
        if !allowed { got["accessibility_error"] = "Accessibility is not allowed for the app that started this server." }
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

    private static let prose: Set = ["AXStaticText", "AXImage"]
    private static let most = 2000

    /// The elements of these kinds in a web page, in its order. The browser looks them up at once, however long the page is. Nil when it cannot.
    private static func search(_ page: AXUIElement, _ kinds: [String], visible: Bool) -> [AXUIElement]? {
        let what: J = ["AXSearchKey": kinds, "AXDirection": "AXDirectionNext", "AXResultsLimit": most, "AXVisibleOnly": visible, "AXImmediateDescendantsOnly": false]
        var got: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(page, "AXUIElementsForSearchPredicate" as CFString, what as CFDictionary, &got) == .success else { return nil }
        return got as? [AXUIElement]
    }

    private var texts = Texts()

    /// With `visibleOnly`, a web page is asked for its controls and headings on screen and for all its text fields, instead of being walked.
    /// With `fullText`, long texts and names come whole.
    func state(_ id: Int?, visibleOnly: Bool = false, fullText: Bool = false) throws -> J {
        let win = try find(id)
        elements = []
        texts = Texts()
        snapshot += 1
        seen = win.id
        around = win.ax
        menus = []
        var nodes: [J] = [], fields: [Field] = [], pages = Set<Int>()
        // What to read: the element, what it is clipped by, its nearest listed ancestor, and whether a search in the page found it.
        var waiting: [(AXUIElement, CGRect, Int?, Bool)] = [(win.ax, Self.frame(win.ax), nil, false)], at = 0, found = Set<AXUIElement>(), owner: [AXUIElement: Int] = [:], options = Set<AXUIElement>(), whole = true
        let end = Date().addingTimeInterval(0.8)
        // The menu bar comes along, with the items of a menu that is open.
        if win.focused, let bar = element(attr(AXUIElementCreateApplication(win.pid), kAXMenuBarAttribute)) {
            for top in (attr(bar, kAXChildrenAttribute) as? [AXUIElement] ?? []).dropFirst() { waiting.append((top, .infinite, nil, false)) }
        }
        while at < waiting.count, at < 4000, Date() < end {
            let (e, clip, above, searched) = waiting[at], up = owner[e] ?? above
            at += 1
            // Most of what a page shows is text and boxes. Its role alone tells, which is a quicker question.
            if searched, let role = attr(e, kAXRoleAttribute) as? String, Self.roles[role] == nil || Self.prose.contains(role) {
                // The options of a list box are texts too. Lists that are only read have a subrole.
                if role == "AXList", attr(e, kAXSubroleAttribute) as? String ?? "" == "" { options.formUnion(attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []) }
                if !options.contains(e) { continue }
            }
            guard let i = item(e) else { continue }
            let role = i.text[0] as? String ?? "", sub = i.text[1] as? String ?? ""
            let empty = i.frame.width <= 0 || i.frame.height <= 0
            let shown = empty || clip.isInfinite || i.frame.intersects(clip)
            if !shown, !searched { continue }  // scrolled out of sight, with everything in it
            let kind = empty ? nil : Self.subroles[sub] ?? Self.roles[role], me = kind == nil ? up : elements.count
            let open = i.text[9] as? Bool == true
            if visibleOnly, role == "AXWebArea", let me, let seen = Self.search(e, ["AXAnyTypeSearchKey"], visible: true), let fields = Self.search(e, ["AXTextFieldSearchKey"], visible: false) {
                // The search enters a frame, or stops at it when the frame is a process of its own. That one is walked down to its page.
                let frames = Self.search(e, ["AXFrameSearchKey"], visible: true)
                whole = whole && frames != nil && max(seen.count, fields.count) < Self.most
                let doors = Set(frames ?? [])
                for one in seen + (frames ?? []) + fields where one != e {
                    owner[one] = me  // a page inside this one comes later and takes its own
                    if found.insert(one).inserted { waiting.append((one, clip, me, !doors.contains(one))) }
                }
            } else if searched ? ["AXPopUpButton", "AXMenuButton", "AXComboBox"].contains(role) : role == "AXMenuBarItem" || role == "AXMenuItem" ? open : true {
                waiting += i.children.filter { !visibleOnly || found.insert($0).inserted }.map { ($0, role == "AXMenuBarItem" ? .infinite : clip, me, false) }
            }
            guard let kind, let me else { continue }
            if kind == "document web" || up.map(pages.contains) == true { pages.insert(me) }
            let value = i.text[4] as? String ?? "", edits = ["text box", "search box", "password text"].contains(kind)
            var name = [i.text[2], i.text[3]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? Self.buttons[sub] ?? ""
            if name.isEmpty, kind != "document web" { name = kind == "label" || kind == "heading" ? value : edits ? i.text[11] as? String ?? "" : words(e) }
            let on = i.text[8] as? Bool == true
            var states = shown ? ["showing"] : []
            if i.text[7] as? Bool ?? true {
                states.append("sensitive")
                if edits { states.append("editable"); fields.append(Field(index: me, inPage: pages.contains(me), focused: on, password: kind == "password text", y: i.frame.minY, shown: shown)) }
            }
            if on { states.append("focused") }
            if open { states.append("selected") }
            if i.text[12] as? Bool == true { states.append("expanded") }
            if i.text[4] as? Int == 1, ["check box", "radio button", "switch", "toggle button", "tab"].contains(kind) { states.append("checked") }
            var node: J = ["index": me, "role": kind, "states": states, "bounds": box(i.frame)].merging(nameText(name, full: fullText)) { $1 }
            if let up { node["parent_index"] = up }
            if edits, kind != "password text" { node["text"] = texts.show(me, value, full: fullText) }
            if edits, i.text[7] as? Bool ?? true { node["supports_editable_text"] = true }
            if ["slider", "spin button"].contains(kind), let n = i.text[4] as? NSNumber { node["value"] = ["current": n.doubleValue] }
            nodes.append(node)
            if clip.isInfinite { menus.insert(me) }
            elements.append(e)
        }
        // Controls first, then what is mostly there to be read. Each one is a question to the app, so a big window leaves some without.
        whole = whole && at >= waiting.count
        let passive: Set = ["label", "heading", "image", "document web", "table cell"], late = Date().addingTimeInterval(0.3)
        for quiet in [false, true] {
            for n in nodes.indices where passive.contains(nodes[n]["role"] as! String) == quiet && Date() < late {
                let all = Self.actions(elements[n])
                if !all.isEmpty { nodes[n]["actions"] = all.map(actionName) }
            }
        }
        var got: J = ["snapshot_id": String(snapshot), "window_id": win.id, "accessibility_tree": nodes, "accessibility_tree_truncated": !whole]
        got["window_context"] = windows().first { $0["window_id"] as? Int == win.id }
        if let t = typing(fields, page: !pages.isEmpty, browser: Self.browsers.contains(win.bundle), whole: whole) { got["typing"] = t }
        return got
    }

    private func pick(_ shot: String?, _ n: Int) throws -> AXUIElement {
        guard shot == nil || shot == String(snapshot) else { throw Refused("A later snapshot replaced this one.") }
        guard elements.indices.contains(n) else { throw Refused("There is no such element.") }
        return elements[n]
    }

    private static func actions(_ e: AXUIElement) -> [String] {
        var all: CFArray?
        return AXUIElementCopyActionNames(e, &all) == .success ? all as? [String] ?? [] : []
    }

    /// The window this snapshot is of.
    func home(_ shot: String?) throws -> Int {
        guard let seen else { throw Refused("There is no snapshot yet. Call get_app_state first.") }
        guard shot == nil || shot == String(snapshot) else { throw Refused("A later snapshot replaced this one.") }
        return seen
    }

    func press(_ shot: String?, _ n: Int) throws -> Bool { Self.perform(try pick(shot, n), kAXPressAction) }

    private static func perform(_ e: AXUIElement, _ name: String) -> Bool {
        // A button that opens a menu answers only after the menu closes, so a late answer is fine.
        let got = AXUIElementPerformAction(e, name as CFString)
        return got == .success || got == .cannotComplete
    }

    func act(_ shot: String?, _ n: Int, _ asked: String?) throws -> (Bool, String) {
        let e = try pick(shot, n), all = Self.actions(e)
        guard let name = action(asked, of: all) else {
            return (false, all.isEmpty ? "The element offers no actions." : "The element does not offer that. It offers: \(all.map(actionName).joined(separator: ", ")).")
        }
        return Self.perform(e, name) ? (true, "\(actionName(name)) was invoked.") : (false, "\(actionName(name)) failed.")
    }

    /// Set a value and read it back.
    func set(_ shot: String?, _ n: Int, _ value: String) throws -> (Bool, String) {
        let e = try pick(shot, n)
        try texts.replace(n, with: value)
        var sub: CFTypeRef?, can: DarwinBoolean = false
        let known = AXUIElementCopyAttributeValue(e, kAXSubroleAttribute as CFString, &sub)
        guard [.success, .noValue, .attributeUnsupported].contains(known) else { throw Refused("The element does not answer. Nothing was set.") }
        if sub as? String == kAXSecureTextFieldSubrole { throw Refused("password field") }
        guard AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &can) == .success, can.boolValue else { throw Refused("The element does not take a value.") }
        var there: () -> Bool = { content(of: e) == value }, new: CFTypeRef = value as CFString
        if attr(e, kAXValueAttribute) is NSNumber {
            guard let n = Double(value), n.isFinite else { throw Refused("The element takes a number.") }
            new = n as CFNumber
            there = { (attr(e, kAXValueAttribute) as? NSNumber).map { abs($0.doubleValue - n) <= 1e-6 * max(1, abs(n)) } ?? false }
        }
        guard AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, new) == .success else { throw Refused("The element did not take the value.") }
        let end = Date().addingTimeInterval(0.6)
        while !there() {
            if Date() > end { return (false, "The value was sent, but the element now holds something else. Look at it again before another try.") }
            usleep(50000)
        }
        texts.replaced(n)
        return (true, "The value was set and read back.")
    }

    /// What an element can show in: its window, and each scroll area around it.
    private static func clip(_ e: AXUIElement, in window: AXUIElement) -> CGRect {
        var area = frame(window), at = e
        for _ in 0..<60 {
            guard let up = element(attr(at, kAXParentAttribute)), up != window else { break }
            if attr(up, kAXRoleAttribute) as? String == kAXScrollAreaRole {
                let f = frame(up)
                if f.width > 0, f.height > 0 { area = area.intersection(f) }
            }
            at = up
        }
        return area
    }

    /// Where the pointer goes for an element. One that is out of sight is scrolled into view first, and `moved` tells so.
    func center(_ shot: String?, _ n: Int) throws -> (place: CGPoint, moved: Bool) {
        let e = try pick(shot, n), screens = Self.screens().map(\.frame), window = menus.contains(n) ? nil : around  // a menu lies outside its window
        func place() -> CGPoint? { aim(at: Self.frame(e), in: window.map { Self.clip(e, in: $0) } ?? .infinite, on: screens) }
        if let p = place() { return (p, false) }
        var last: CGPoint?
        if AXUIElementPerformAction(e, "AXScrollToVisible" as CFString) == .success {
            // Some views glide there, so look until the place is the same twice.
            let end = Date().addingTimeInterval(1)
            while Date() < end {
                usleep(50000)
                let p = place()
                if p != nil, p == last { break }
                last = p
            }
        }
        guard let last else { throw Refused("The element is out of sight and could not be scrolled into view. Nothing was sent.") }
        return (last, true)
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

    struct Shape { let width: Double, height: Double, quality: Int, png: Bool }

    private static func screens() -> [(id: CGDirectDisplayID, frame: CGRect)] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        let frames = ids.prefix(Int(n)).map(CGDisplayBounds)
        return reading(frames).map { (ids[$0], frames[$0]) }
    }

    /// What a picture of a window shows: its open menus too, while it is focused. Only the part on one screen.
    private func crop(_ win: Win, _ screens: [(id: CGDirectDisplayID, frame: CGRect)]) throws -> (part: CGRect, screen: CGDirectDisplayID) {
        let frame = Self.frame(win.ax)
        var area = frame
        for w in win.focused ? CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [J] ?? [] : [] {
            guard w[kCGWindowOwnerPID as String] as? Int == Int(win.pid), let layer = w[kCGWindowLayer as String] as? Int, layer == 0 || layer == 101 || layer == 3,
                  let b = w[kCGWindowBounds as String] as? [String: Double] else { continue }
            let f = CGRect(x: b["X"]!, y: b["Y"]!, width: b["Width"]!, height: b["Height"]!)
            if layer != 0 || frame.contains(CGPoint(x: f.midX, y: f.midY)) { area = area.union(f) }
        }
        func shared(_ r: CGRect) -> CGFloat { let r = r.intersection(area); return r.isNull ? 0 : r.width * r.height }
        guard let screen = screens.max(by: { shared($0.frame) < shared($1.frame) }) else { throw Refused("There is no display.") }
        guard shared(screen.frame) > 0 else { throw Refused("The window is off the screen.") }
        return (win.focused ? area.intersection(screen.frame) : frame, screen.id)
    }

    func middle(_ id: Int) throws -> CGPoint {
        guard let p = aim(at: Self.frame(try find(id).ax), in: .infinite, on: Self.screens().map(\.frame)) else { throw Refused("The window is off the screen.") }
        return p
    }

    /// Where the picture of the focused window begins.
    func corner(_ id: Int) throws -> CGPoint { try crop(try find(id), Self.screens()).part.origin }

    /// A window, also one behind others, or a whole screen. The hidden app is in neither.
    func picture(_ win: Win?, monitor: Int?, _ shape: Shape) throws -> (J, J) {
        guard CGPreflightScreenCaptureAccess() else { throw Refused("Screen Recording is not allowed for the app that started this server.") }
        let screens = Self.screens(), hidden = hidden
        var facts: J = ["source": "screencapturekit", "cropped_to_window": win != nil], part: CGRect, screen: CGDirectDisplayID
        if let win {
            (part, screen) = try crop(win, screens)
            facts["window_title"] = attr(win.ax, kAXTitleAttribute) as? String ?? ""
        } else {
            guard let n = monitor ?? screens.firstIndex(where: { $0.id == CGMainDisplayID() }), screens.indices.contains(n) else { throw Refused("There is no such monitor. There are \(screens.count), counted from 0.") }
            (screen, part) = screens[n]
            facts.merge(["monitor": n, "monitor_count": screens.count, "monitor_x": part.minX, "monitor_y": part.minY]) { $1 }
        }
        let behind = win.flatMap { $0.focused ? nil : CGWindowID($0.id) }, origin = CGDisplayBounds(screen).origin
        let done = DispatchSemaphore(value: 0)
        var got: Result<(J, J), Error> = .failure(Refused("The picture took too long."))
        Task.detached { [part, screen, facts] in
            do {
                let all = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true), conf = SCStreamConfiguration(), filter: SCContentFilter
                if let behind {
                    guard let w = all.windows.first(where: { $0.windowID == behind }) else { throw Refused("The window is off the screen.") }
                    filter = SCContentFilter(desktopIndependentWindow: w)
                    conf.ignoreShadowsSingleWindow = true
                } else {
                    guard let display = all.displays.first(where: { $0.displayID == screen }) else { throw Refused("There is no display.") }
                    filter = SCContentFilter(display: display, excludingApplications: all.applications.filter { !hidden.isEmpty && $0.bundleIdentifier == hidden }, exceptingWindows: [])
                    conf.sourceRect = part.offsetBy(dx: -origin.x, dy: -origin.y)
                }
                let shrink = min(Double(filter.pointPixelScale), shape.width / part.width, shape.height / part.height)
                conf.width = max(1, Int(part.width * shrink))
                conf.height = max(1, Int(part.height * shrink))
                conf.showsCursor = false
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: conf), mime = shape.png ? "image/png" : "image/jpeg"
                guard let data = NSBitmapImageRep(cgImage: image).representation(using: shape.png ? .png : .jpeg, properties: shape.png ? [:] : [.compressionFactor: Double(shape.quality) / 100]) else { throw Refused("The picture could not be made.") }
                var facts = facts.merging(["mime_type": mime, "format": shape.png ? "png" : "jpeg", "width": conf.width, "height": conf.height, "coordinate_width": part.width, "coordinate_height": part.height,
                                           "scale": Double(conf.width) / part.width, "bytes": data.count, "bounds": box(part)]) { $1 }
                if !shape.png { facts["quality"] = shape.quality }
                got = .success((facts, ["type": "image", "mimeType": mime, "data": data.base64EncodedString()]))
            } catch { got = .failure(error) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
        return try got.get()
    }
}
