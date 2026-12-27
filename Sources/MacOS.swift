import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin
import Foundation

// Native macOS desktop capabilities: menu bar traversal and silent invocation, app lifecycle,
// window management actions with multi-display coordinate math, safe clipboard operations with
// multi-representation snapshot/restore, and macOS 27 per-app Accessibility diagnostics.

private func onMain<T>(_ work: () -> T) -> T {
    Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
}

private func axAttrStatus(_ e: AXUIElement, _ name: String) -> (AXError, CFTypeRef?) {
    var v: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(e, name as CFString, &v)
    return (err, err == .success ? v : nil)
}

private func axAttr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    axAttrStatus(e, name).1
}

private func axElement(_ v: CFTypeRef?) -> AXUIElement? {
    guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
}

private func axInt(_ v: AnyObject?) -> Int? {
    guard let v, CFGetTypeID(v) != CFBooleanGetTypeID(), CFGetTypeID(v) != AXValueGetTypeID() else { return nil }
    return (v as? NSNumber)?.intValue
}

private func axBool(_ v: AnyObject?) -> Bool? {
    guard let v, CFGetTypeID(v) == CFBooleanGetTypeID() else { return nil }
    return (v as? NSNumber)?.boolValue
}

private func axSetTimeout(_ pid: pid_t, _ seconds: Float) {
    guard pid > 0 else { return }
    AXUIElementSetMessagingTimeout(AXUIElementCreateApplication(pid), seconds)
}

private let macosFrameAttrs = [kAXPositionAttribute, kAXSizeAttribute]

private func axFrame(_ e: AXUIElement) -> CGRect {
    var got: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(e, macosFrameAttrs as CFArray, [], &got) == .success,
          let values = got as? [AnyObject], values.count == 2 else { return .zero }
    var p = CGPoint.zero, z = CGSize.zero
    if CFGetTypeID(values[0]) == AXValueGetTypeID() {
        let a = values[0] as! AXValue
        if AXValueGetType(a) == .cgPoint { AXValueGetValue(a, .cgPoint, &p) }
    }
    if CFGetTypeID(values[1]) == AXValueGetTypeID() {
        let a = values[1] as! AXValue
        if AXValueGetType(a) == .cgSize { AXValueGetValue(a, .cgSize, &z) }
    }
    return CGRect(origin: p, size: z)
}

private func rectDict(_ r: CGRect) -> J {
    ["x": r.minX, "y": r.minY, "width": r.width, "height": r.height]
}

private func processStartTime(_ pid: pid_t) -> UInt64? {
    guard pid > 0 else { return nil }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return UInt64(info.pbi_start_tvsec) &* 1_000_000 &+ UInt64(info.pbi_start_tvusec)
}

private final class SyncBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var result: Result<T, Error>?
    private var timedOut = false

    func finish(_ value: Result<T, Error>) {
        lock.lock()
        let shouldSignal = !timedOut && result == nil
        if shouldSignal { result = value }
        lock.unlock()
        if shouldSignal { sem.signal() }
    }

    func wait(timeout seconds: Double, timeoutMessage: String) -> Result<T, Error> {
        let status = sem.wait(timeout: .now() + seconds)
        lock.lock()
        defer { lock.unlock() }
        if status == .timedOut, result == nil {
            timedOut = true
            return .failure(Refused(timeoutMessage))
        }
        return result ?? .failure(Refused(timeoutMessage))
    }
}

// MARK: - Menus

enum Menus {
    private static let itemAttrs = [
        kAXRoleAttribute,
        kAXTitleAttribute,
        kAXEnabledAttribute,
        "AXMenuItemCmdChar",
        "AXMenuItemCmdModifiers",
        "AXMenuItemCmdGlyph",
        kAXChildrenAttribute,
    ]

    private static let glyphNames: [Int: String] = [
        0x02: "Tab",
        0x03: "Backtab",
        0x04: "Enter",
        0x09: "Space",
        0x0A: "ForwardDelete",
        0x0B: "Return",
        0x0C: "Return",
        0x0D: "Return",
        0x17: "Delete",
        0x1B: "Escape",
        0x1C: "Clear",
        0x62: "PageUp",
        0x64: "Left",
        0x65: "Right",
        0x66: "Home",
        0x67: "Help",
        0x68: "Up",
        0x69: "End",
        0x6A: "Down",
        0x6B: "PageDown",
        0x6F: "F1",
        0x70: "F2",
        0x71: "F3",
        0x72: "F4",
        0x73: "F5",
        0x74: "F6",
        0x75: "F7",
        0x76: "F8",
        0x77: "F9",
        0x78: "F10",
        0x79: "F11",
        0x7A: "F12",
        0x87: "F13",
        0x88: "F14",
        0x89: "F15",
        0x8F: "F16",
        0x90: "F17",
        0x91: "F18",
        0x92: "F19",
    ]

    /// Normalize a menu title for matching: trim whitespace, replace Unicode ellipsis with "...",
    /// collapse repeated spaces, and lowercase.
    static func normalizeTitle(_ raw: String) -> String {
        let replaced = raw
            .replacingOccurrences(of: "\u{2026}", with: "...")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = replaced.split(whereSeparator: { $0.isWhitespace })
        return parts.joined(separator: " ").lowercased()
    }

    private static func stripEllipsis(_ normalized: String) -> String {
        var s = normalized
        while s.hasSuffix("...") { s = String(s.dropLast(3)).trimmingCharacters(in: .whitespaces) }
        return s
    }

    /// Match a query component against candidate menu titles:
    /// 1. Exact normalized match ("..." and "…" equivalent).
    /// 2. Exact match ignoring trailing ellipsis (so "Export" matches "Export..." over "Export as PDF...").
    /// 3. Unambiguous prefix match (throws Refused if multiple items match).
    static func matchIndex(_ query: String, in titles: [String]) throws -> Int {
        let q = normalizeTitle(query)
        guard !q.isEmpty else { throw Refused("Menu path component is empty.") }

        let norm = titles.map(normalizeTitle)
        if let exact = norm.firstIndex(of: q) { return exact }

        let qBare = stripEllipsis(q)
        let bareMatches = norm.indices.filter { stripEllipsis(norm[$0]) == qBare }
        if bareMatches.count == 1 { return bareMatches[0] }
        if bareMatches.count > 1 {
            let names = bareMatches.prefix(5).map { "'\(titles[$0])'" }.joined(separator: ", ")
            throw Refused("Menu item '\(query)' is ambiguous: matches \(names).")
        }

        let prefixMatches = norm.indices.filter { norm[$0].hasPrefix(q) || (!qBare.isEmpty && norm[$0].hasPrefix(qBare)) }
        if prefixMatches.count == 1 { return prefixMatches[0] }
        if prefixMatches.count > 1 {
            let names = prefixMatches.prefix(5).map { "'\(titles[$0])'" }.joined(separator: ", ")
            throw Refused("Menu item '\(query)' is ambiguous: matches \(names).")
        }

        let available = titles.filter { !$0.isEmpty }.prefix(12).joined(separator: ", ")
        let hint = available.isEmpty ? "" : " Available: \(available)."
        throw Refused("Menu item '\(query)' not found.\(hint)")
    }

    /// Decode Carbon AXMenuItemCmdChar + AXMenuItemCmdModifiers (and optional AXMenuItemCmdGlyph)
    /// into a human-readable shortcut string such as "Cmd+Shift+S" or "Ctrl+Tab".
    static func decodeShortcut(cmdChar: String?, modifiers: Int?, glyph: Int? = nil) -> String? {
        let trimmedChar = cmdChar?.trimmingCharacters(in: .newlines) ?? ""
        let keyLabel: String
        if !trimmedChar.isEmpty {
            keyLabel = trimmedChar == " " ? "Space" : trimmedChar.uppercased()
        } else if let glyph, let mapped = glyphNames[glyph] {
            keyLabel = mapped
        } else {
            return nil
        }

        let mask = modifiers ?? 0
        var parts: [String] = []
        // Carbon kMenuNoCommandModifier = 1 << 3 (8). Command is implicit unless bit 3 is set.
        if (mask & (1 << 3)) == 0 { parts.append("Cmd") }
        if (mask & (1 << 2)) != 0 { parts.append("Ctrl") }
        if (mask & (1 << 1)) != 0 { parts.append("Option") }
        if (mask & (1 << 0)) != 0 { parts.append("Shift") }
        parts.append(keyLabel)
        return parts.joined(separator: "+")
    }

    private static func menuBar(for pid: pid_t) throws -> AXUIElement {
        guard pid > 0, runs(pid) else { throw Refused("Process \(pid) is not running.") }
        axSetTimeout(pid, 1.0)
        let appAX = AXUIElementCreateApplication(pid)
        let (err, ref) = axAttrStatus(appAX, kAXMenuBarAttribute)
        if err == .apiDisabled {
            throw Refused("Accessibility is not allowed for the app that started this server.")
        }
        if err == .cannotComplete {
            throw Refused("The app did not answer for its menu bar (denied per-app Accessibility or busy).")
        }
        guard let bar = axElement(ref) else {
            throw Refused("The application has no accessible menu bar.")
        }
        return bar
    }

    /// Unwrap intermediate AXMenu containers to return the selectable menu items beneath an item or bar.
    private static func childMenuItems(of container: AXUIElement, skipApple: Bool = false) -> [AXUIElement] {
        guard let rawChildren = axAttr(container, kAXChildrenAttribute) as? [AXUIElement] else { return [] }
        var out: [AXUIElement] = []
        for (idx, child) in rawChildren.enumerated() {
            let role = axAttr(child, kAXRoleAttribute) as? String ?? ""
            if role == "AXMenu" {
                if let sub = axAttr(child, kAXChildrenAttribute) as? [AXUIElement] {
                    for s in sub {
                        let sTitle = axAttr(s, kAXTitleAttribute) as? String ?? ""
                        let sRole = axAttr(s, kAXRoleAttribute) as? String ?? ""
                        if sRole == "AXMenuItem", sTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                        out.append(s)
                    }
                }
            } else {
                let title = axAttr(child, kAXTitleAttribute) as? String ?? ""
                if skipApple, idx == 0, title == "Apple" || title == "\u{F8FF}" { continue }
                if role == "AXMenuItem", title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                out.append(child)
            }
        }
        return out
    }

    /// Inspect an app's menu bar tree via AX without opening popups or stealing focus.
    static func list(pid: pid_t, maxDepth: Int = 4, maxItems: Int = 500) throws -> J {
        let bar = try menuBar(for: pid)
        let depthLimit = max(1, min(maxDepth, 8))
        let itemLimit = max(10, min(maxItems, 2000))
        let deadline = Date().addingTimeInterval(1.5)
        var totalCount = 0
        var truncated = false

        func walk(_ element: AXUIElement, pathPrefix: [String], depth: Int) -> J? {
            guard Date() < deadline, totalCount < itemLimit else {
                truncated = true
                return nil
            }
            var got: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, itemAttrs as CFArray, [], &got) == .success,
                  let vals = got as? [AnyObject], vals.count == itemAttrs.count else { return nil }
            let role = vals[0] as? String ?? ""
            let title = (vals[1] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if role == "AXMenuItem", title.isEmpty { return nil }
            let enabled = axBool(vals[2]) ?? true
            let shortcut = decodeShortcut(cmdChar: vals[3] as? String, modifiers: axInt(vals[4]), glyph: axInt(vals[5]))
            let currentPath = title.isEmpty ? pathPrefix : pathPrefix + [title]

            totalCount += 1
            var node: J = [
                "title": title,
                "enabled": enabled,
                "path": currentPath,
            ]
            if let shortcut { node["shortcut"] = shortcut }

            if depth < depthLimit, let kids = vals[6] as? [AXUIElement], !kids.isEmpty {
                var unwrapped: [AXUIElement] = []
                for kid in kids {
                    let kidRole = axAttr(kid, kAXRoleAttribute) as? String ?? ""
                    if kidRole == "AXMenu" {
                        unwrapped.append(contentsOf: axAttr(kid, kAXChildrenAttribute) as? [AXUIElement] ?? [])
                    } else {
                        unwrapped.append(kid)
                    }
                }
                var subNodes: [J] = []
                for sub in unwrapped {
                    if Date() >= deadline || totalCount >= itemLimit {
                        truncated = true
                        break
                    }
                    if let childNode = walk(sub, pathPrefix: currentPath, depth: depth + 1) {
                        subNodes.append(childNode)
                    }
                }
                if !subNodes.isEmpty { node["children"] = subNodes }
            }
            return node
        }

        let topItems = childMenuItems(of: bar, skipApple: true)
        var menus: [J] = []
        for top in topItems {
            if Date() >= deadline || totalCount >= itemLimit {
                truncated = true
                break
            }
            if let entry = walk(top, pathPrefix: [], depth: 1) {
                menus.append(entry)
            }
        }
        return [
            "ok": true,
            "implemented": true,
            "pid": Int(pid),
            "menus": menus,
            "item_count": totalCount,
            "truncated": truncated,
        ]
    }

    /// Invoke a menu item silently via kAXPressAction without opening popups or stealing focus.
    static func invoke(pid: pid_t, path: [String]) throws -> J {
        guard !path.isEmpty else { throw Refused("Menu path must contain at least one item.") }
        let bar = try menuBar(for: pid)

        var currentContainer = bar
        var matchedPath: [String] = []
        var target: AXUIElement?

        for (stepIdx, component) in path.enumerated() {
            let candidates = childMenuItems(of: currentContainer, skipApple: stepIdx == 0)
            guard !candidates.isEmpty else {
                let prefix = matchedPath.isEmpty ? "menu bar" : matchedPath.joined(separator: " > ")
                throw Refused("No menu items found under '\(prefix)'.")
            }
            let titles = candidates.map { (axAttr($0, kAXTitleAttribute) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            let idx = try matchIndex(component, in: titles)
            let chosen = candidates[idx]
            let chosenTitle = titles[idx]
            matchedPath.append(chosenTitle)

            if axBool(axAttr(chosen, kAXEnabledAttribute) as AnyObject?) == false {
                throw Refused("Menu item '\(matchedPath.joined(separator: " > "))' is disabled.")
            }

            if stepIdx + 1 == path.count {
                target = chosen
            } else {
                currentContainer = chosen
            }
        }

        guard let leaf = target else { throw Refused("Menu item not found.") }
        let shortcut = decodeShortcut(
            cmdChar: axAttr(leaf, "AXMenuItemCmdChar") as? String,
            modifiers: axInt(axAttr(leaf, "AXMenuItemCmdModifiers") as AnyObject?),
            glyph: axInt(axAttr(leaf, "AXMenuItemCmdGlyph") as AnyObject?)
        )

        let err = AXUIElementPerformAction(leaf, kAXPressAction as CFString)
        if err == .invalidUIElement || err == .actionUnsupported || err == .attributeUnsupported {
            throw Refused("Menu item '\(matchedPath.joined(separator: " > "))' cannot be invoked.")
        }
        guard took(err, alive: runs(pid)) else {
            throw Refused("Failed to invoke menu item '\(matchedPath.joined(separator: " > "))' (AXError \(err.rawValue)).")
        }

        var got: J = [
            "ok": true,
            "implemented": true,
            "action": "invoke_menu",
            "pid": Int(pid),
            "path": matchedPath,
            "message": "Invoked menu item: \(matchedPath.joined(separator: " > ")).",
        ]
        if let shortcut { got["shortcut"] = shortcut }
        return got
    }
}

// MARK: - Apps

enum Apps {
    private static func checkNotHidden(bundleID: String?, query: String? = nil, hideBundle: String) throws {
        guard !hideBundle.isEmpty else { return }
        let hideLow = hideBundle.lowercased()
        if let b = bundleID?.lowercased(), !b.isEmpty, b == hideLow {
            throw Refused("That app is excluded by COMPUTER_USE_MAC_HIDE. Nothing was done.")
        }
        if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !q.isEmpty, q == hideLow {
            throw Refused("That app is excluded by COMPUTER_USE_MAC_HIDE. Nothing was done.")
        }
    }

    private static func matchAppInDirectory(_ dir: URL, targetLower: String, maxSubdirDepth: Int) -> URL? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return nil
        }

        // First pass: direct .app bundles matching filename stem.
        var subdirs: [URL] = []
        var bundleFallback: URL?
        for entry in entries {
            let name = entry.lastPathComponent
            if name.lowercased().hasSuffix(".app") {
                let stem = String(name.dropLast(4)).lowercased()
                if stem == targetLower { return entry.resolvingSymlinksInPath() }
                if bundleFallback == nil, let b = Bundle(url: entry) {
                    let display = (b.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)?.lowercased()
                    let cfName = (b.object(forInfoDictionaryKey: "CFBundleName") as? String)?.lowercased()
                    let bid = b.bundleIdentifier?.lowercased()
                    if display == targetLower || cfName == targetLower || bid == targetLower {
                        bundleFallback = entry.resolvingSymlinksInPath()
                    }
                }
            } else if maxSubdirDepth > 0 {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir { subdirs.append(entry) }
            }
        }
        if let bundleFallback { return bundleFallback }

        // Second pass: 1-level subdirectories.
        if maxSubdirDepth > 0 {
            for sub in subdirs {
                if let hit = matchAppInDirectory(sub, targetLower: targetLower, maxSubdirDepth: maxSubdirDepth - 1) {
                    return hit
                }
            }
        }
        return nil
    }

    private static func spotlightFindApp(_ name: String) -> URL? {
        let sanitized = name
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "?", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { return nil }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        proc.arguments = [
            "kMDItemContentType == 'com.apple.application-bundle' && (kMDItemDisplayName == '\(sanitized)'cd || kMDItemFSName == '\(sanitized).app'cd)",
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        // Drain stdout incrementally using non-blocking poll/read so mdfind can never deadlock on pipe buffer fill.
        let rfd = outPipe.fileHandleForReading.fileDescriptor
        let oldFlags = fcntl(rfd, F_GETFL)
        if oldFlags >= 0 { _ = fcntl(rfd, F_SETFL, oldFlags | O_NONBLOCK) }

        var data = Data()
        let maxBytes = 256 * 1024
        var buf = [UInt8](repeating: 0, count: 8192)
        let deadline = Date().addingTimeInterval(2.0)
        var timedOut = false
        var eof = false

        while !eof {
            let rem = deadline.timeIntervalSinceNow
            if rem <= 0 {
                timedOut = true
                break
            }
            var pfd = pollfd(fd: rfd, events: Int16(POLLIN), revents: 0)
            let prc = Darwin.poll(&pfd, 1, Int32(max(1, min(100, Int(ceil(rem * 1000.0))))))
            if prc < 0 {
                if errno == EINTR { continue }
                break
            }
            if prc == 0 { continue }
            while true {
                let n = Darwin.read(rfd, &buf, buf.count)
                if n > 0 {
                    let take = min(n, max(0, maxBytes - data.count))
                    if take > 0 { data.append(buf, count: take) }
                    if data.count >= maxBytes {
                        eof = true
                        break
                    }
                } else if n == 0 {
                    eof = true
                    break
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    eof = true
                    break
                }
            }
        }

        if timedOut || data.count >= maxBytes {
            if proc.isRunning { proc.terminate() }
        }
        try? outPipe.fileHandleForReading.close()
        let reapDeadline = Date().addingTimeInterval(0.3)
        while proc.isRunning && Date() < reapDeadline { usleep(10_000) }
        if proc.isRunning {
            _ = Darwin.kill(proc.processIdentifier, SIGKILL)
        }
        if timedOut { return nil }
        guard let output = String(data: data, encoding: .utf8) else { return nil }
        let paths = output.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        guard !paths.isEmpty else { return nil }

        // Prefer standard application locations over build artifacts.
        let priorityPrefixes = ["/Applications/", "/System/Applications/", "\(NSHomeDirectory())/Applications/", "/System/Library/CoreServices/"]
        let ranked = paths.sorted { a, b in
            let ia = priorityPrefixes.firstIndex { a.hasPrefix($0) } ?? priorityPrefixes.count
            let ib = priorityPrefixes.firstIndex { b.hasPrefix($0) } ?? priorityPrefixes.count
            if ia != ib { return ia < ib }
            return a.count < b.count
        }
        for p in ranked {
            if FileManager.default.fileExists(atPath: p) {
                return URL(fileURLWithPath: p).resolvingSymlinksInPath()
            }
        }
        return nil
    }

    /// Resolve an application query (bundle ID, absolute path, app name) to its .app bundle URL.
    /// Order: bundle ID -> absolute path -> /Applications & ~/Applications (+1 subdir) ->
    /// /System/Applications (+1 subdir) -> /System/Library/CoreServices -> Spotlight mdfind fallback.
    static func resolveURL(_ query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Bundle identifier (via non-deprecated NSWorkspace API).
        if trimmed.contains("."), !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~"), !trimmed.lowercased().hasSuffix(".app") {
            if let url = onMain({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) }) {
                return url.resolvingSymlinksInPath()
            }
        }

        // 2. Absolute or tilde path: accept only .app bundles, never arbitrary binaries or scripts.
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
               isDir.boolValue,
               url.pathExtension.lowercased() == "app" {
                return url
            }
            return nil
        }

        // Also allow bundle IDs that do not look like paths even if they did not hit above (case variations).
        if let url = onMain({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) }) {
            return url.resolvingSymlinksInPath()
        }

        let targetLower = trimmed.lowercased().hasSuffix(".app")
            ? String(trimmed.dropLast(4)).lowercased()
            : trimmed.lowercased()

        // 3. Standard application directories in priority order.
        let searchDirs: [(URL, Int)] = [
            (URL(fileURLWithPath: "/Applications"), 1),
            (URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Applications"), 1),
            (URL(fileURLWithPath: "/System/Applications"), 1),
            (URL(fileURLWithPath: "/System/Library/CoreServices"), 1),
        ]
        for (dir, depth) in searchDirs {
            if let found = matchAppInDirectory(dir, targetLower: targetLower, maxSubdirDepth: depth) {
                return found
            }
        }

        // 4. Spotlight mdfind fallback.
        return spotlightFindApp(trimmed.lowercased().hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed)
    }

    private static func firstWindowID(for pid: pid_t) -> Int? {
        let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [J] ?? []
        for w in rawList {
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.intValue == Int(pid),
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (w[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let b = w[kCGWindowBounds as String] as? J,
                  let width = (b["Width"] as? NSNumber)?.doubleValue,
                  let height = (b["Height"] as? NSNumber)?.doubleValue,
                  width > 60, height > 40 else { continue }
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if alpha > 0 { return id }
        }
        return nil
    }

    /// Launch an application by name, bundle ID, or .app path. Never launches COMPUTER_USE_MAC_HIDE.
    static func launch(query: String, activate: Bool = false, waitMs: Int = 0, hideBundle: String = "") throws -> J {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Refused("Application name, bundle ID, or path is required.") }
        try checkNotHidden(bundleID: nil, query: trimmed, hideBundle: hideBundle)

        guard let url = resolveURL(trimmed) else {
            throw Refused("Application not found: \(trimmed).")
        }
        let resolvedBundle = Bundle(url: url)?.bundleIdentifier ?? ""
        try checkNotHidden(bundleID: resolvedBundle, query: trimmed, hideBundle: hideBundle)

        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate
        config.addsToRecentItems = false

        let box = SyncBox<NSRunningApplication>()
        NSWorkspace.shared.openApplication(at: url, configuration: config) { app, err in
            if let err {
                box.finish(.failure(Refused("Failed to launch \(trimmed): \(err.localizedDescription)")))
            } else if let app {
                box.finish(.success(app))
            } else {
                box.finish(.failure(Refused("Failed to launch \(trimmed).")))
            }
        }
        let app = try box.wait(timeout: 10.0, timeoutMessage: "Timed out launching \(trimmed).").get()
        let pid = app.processIdentifier
        let appName = app.localizedName ?? url.deletingPathExtension().lastPathComponent
        let bundleID = app.bundleIdentifier ?? resolvedBundle

        var windowID: Int?
        let clampedWait = max(0, min(waitMs, 30_000))
        if clampedWait > 0 {
            let deadline = Date().addingTimeInterval(Double(clampedWait) / 1000.0)
            while Date() < deadline {
                if let wid = firstWindowID(for: pid) {
                    windowID = wid
                    break
                }
                usleep(50_000)
            }
        } else {
            windowID = firstWindowID(for: pid)
        }

        var got: J = [
            "ok": true,
            "implemented": true,
            "action": "launch",
            "app": appName,
            "app_id": bundleID,
            "pid": Int(pid),
            "path": url.path,
            "activated": activate,
            "window_ready": windowID != nil,
            "message": "Launched \(appName).",
        ]
        if let windowID { got["window_id"] = windowID }
        if let start = processStartTime(pid) { got["start_time"] = start }
        return got
    }

    /// Walk a file URL's path components to find any enclosing .app bundle identifier.
    private static func enclosingAppBundleID(for fileURL: URL) -> String? {
        var cur = fileURL.resolvingSymlinksInPath()
        while cur.path != "/" && !cur.path.isEmpty {
            if cur.pathExtension.lowercased() == "app", let bid = Bundle(url: cur)?.bundleIdentifier, !bid.isEmpty {
                return bid
            }
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }
        return nil
    }

    private static let blockedFileOpenExtensions: Set<String> = [
        "command", "tool", "sh", "zsh", "bash", "csh", "ksh", "scpt", "scptd", "applescript", "action", "workflow", "pkg", "mpkg", "dmg",
    ]

    /// Open a URL with its default macOS handler.
    static func openURL(_ urlString: String, activate: Bool = false, hideBundle: String = "") throws -> J {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme, !scheme.isEmpty else {
            throw Refused("Invalid URL: \(urlString).")
        }
        if url.isFileURL {
            let resolved = url.resolvingSymlinksInPath()
            if let encBundle = enclosingAppBundleID(for: resolved) {
                try checkNotHidden(bundleID: encBundle, hideBundle: hideBundle)
            }
            let ext = resolved.pathExtension.lowercased()
            if blockedFileOpenExtensions.contains(ext) {
                throw Refused("Refusing to open executable or script file URL.")
            }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir),
               !isDir.boolValue,
               Darwin.access(resolved.path, X_OK) == 0 {
                throw Refused("Refusing to open executable file URL.")
            }
        }
        if !hideBundle.isEmpty {
            guard let handlerURL = onMain({ NSWorkspace.shared.urlForApplication(toOpen: url) }),
                  let handlerBundle = Bundle(url: handlerURL)?.bundleIdentifier, !handlerBundle.isEmpty else {
                throw Refused("Cannot verify URL handler against COMPUTER_USE_MAC_HIDE. Nothing was done.")
            }
            try checkNotHidden(bundleID: handlerBundle, hideBundle: hideBundle)
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate

        let box = SyncBox<NSRunningApplication>()
        NSWorkspace.shared.open(url, configuration: config) { app, err in
            if let err {
                box.finish(.failure(Refused("Failed to open URL: \(err.localizedDescription)")))
            } else if let app {
                box.finish(.success(app))
            } else {
                box.finish(.failure(Refused("Failed to open URL.")))
            }
        }
        let app = try box.wait(timeout: 10.0, timeoutMessage: "Timed out opening URL.").get()
        return [
            "ok": true,
            "implemented": true,
            "action": "open_url",
            "url": url.absoluteString,
            "activated": activate,
            "app": app.localizedName ?? "",
            "app_id": app.bundleIdentifier ?? "",
            "pid": Int(app.processIdentifier),
            "message": "Opened URL.",
        ]
    }

    /// Quit or force-quit an application by PID, optionally verifying process start time against PID reuse.
    /// Always refuses COMPUTER_USE_MAC_HIDE and the current server process.
    static func quit(pid: pid_t, startTime: UInt64? = nil, force: Bool = false, hideBundle: String = "") throws -> J {
        guard pid > 1 else { throw Refused("Invalid pid \(pid).") }
        guard pid != getpid() else { throw Refused("Refusing to terminate the computer-use server itself.") }

        if let expected = startTime {
            guard let actual = processStartTime(pid), actual == expected else {
                throw Refused("Process \(pid) no longer matches the expected start time. Nothing was done.")
            }
        }

        guard let app = onMain({ NSRunningApplication(processIdentifier: pid) }) else {
            throw Refused("No running application with pid \(pid).")
        }
        let bundleID = app.bundleIdentifier ?? ""
        let appName = app.localizedName ?? ""
        try checkNotHidden(bundleID: bundleID, hideBundle: hideBundle)

        let initiated = onMain { force ? app.forceTerminate() : app.terminate() }
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if app.isTerminated || !runs(pid) { break }
            usleep(30_000)
        }
        let terminated = app.isTerminated || !runs(pid)
        return [
            "ok": terminated || initiated,
            "implemented": true,
            "action": force ? "force_quit" : "quit",
            "pid": Int(pid),
            "app": appName,
            "app_id": bundleID,
            "terminated": terminated,
            "message": terminated ? "Quit \(appName)." : "Sent quit signal to \(appName); it may be prompting to save.",
        ]
    }

    /// Hide or unhide a running application by PID. Always refuses COMPUTER_USE_MAC_HIDE.
    static func hide(pid: pid_t, hidden: Bool, hideBundle: String = "") throws -> J {
        guard pid > 1 else { throw Refused("Invalid pid \(pid).") }
        guard let app = onMain({ NSRunningApplication(processIdentifier: pid) }) else {
            throw Refused("No running application with pid \(pid).")
        }
        let bundleID = app.bundleIdentifier ?? ""
        let appName = app.localizedName ?? ""
        try checkNotHidden(bundleID: bundleID, hideBundle: hideBundle)

        let ok = onMain { hidden ? app.hide() : app.unhide() }
        return [
            "ok": ok,
            "implemented": true,
            "action": hidden ? "hide" : "unhide",
            "pid": Int(pid),
            "app": appName,
            "app_id": bundleID,
            "hidden": app.isHidden,
            "message": ok ? (hidden ? "Hid \(appName)." : "Unhid \(appName).") : "Failed to \(hidden ? "hide" : "unhide") \(appName).",
        ]
    }
}

// MARK: - WindowActions

enum WindowActions {
    static let supportedActions: Set<String> = [
        "minimize", "unminimize", "maximize", "fullscreen", "restore",
        "close", "tile_left", "tile_right", "center", "set_frame",
    ]

    /// Convert a Cocoa bottom-left coordinate rect (such as NSScreen.visibleFrame) to CoreGraphics / AX
    /// top-left global screen coordinates using the primary display's height.
    /// Works identically for primary, negative-X (left), negative-Y (above), and below-primary displays.
    static func cocoaToCG(rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryScreenHeight - rect.maxY,
            width: rect.size.width,
            height: rect.size.height
        )
    }

    /// Pure geometry calculator for frame-based window actions on any display visibleFrame (in CG top-left coordinates).
    static func computeFrame(action: String, current: CGRect, visibleFrame: CGRect, targetFrame: CGRect? = nil) throws -> CGRect {
        let act = action.lowercased()
        guard visibleFrame.width > 0, visibleFrame.height > 0,
              visibleFrame.minX.isFinite, visibleFrame.minY.isFinite,
              visibleFrame.width.isFinite, visibleFrame.height.isFinite else {
            throw Refused("Display visible frame is invalid.")
        }

        switch act {
        case "maximize":
            return visibleFrame

        case "tile_left":
            let leftWidth = floor(visibleFrame.width / 2.0)
            return CGRect(x: visibleFrame.minX, y: visibleFrame.minY, width: leftWidth, height: visibleFrame.height)

        case "tile_right":
            let leftWidth = floor(visibleFrame.width / 2.0)
            let rightWidth = visibleFrame.width - leftWidth
            return CGRect(x: visibleFrame.minX + leftWidth, y: visibleFrame.minY, width: rightWidth, height: visibleFrame.height)

        case "center":
            let baseW = current.width > 0 ? current.width : floor(visibleFrame.width * 0.7)
            let baseH = current.height > 0 ? current.height : floor(visibleFrame.height * 0.7)
            let w = min(baseW, visibleFrame.width)
            let h = min(baseH, visibleFrame.height)
            let x = visibleFrame.minX + floor((visibleFrame.width - w) / 2.0)
            let y = visibleFrame.minY + floor((visibleFrame.height - h) / 2.0)
            return CGRect(x: x, y: y, width: w, height: h)

        case "set_frame":
            guard let f = targetFrame else { throw Refused("set_frame requires x, y, width, and height.") }
            _ = try validPoint(Double(f.minX), Double(f.minY))
            let w = try validCoord(Double(f.width), "width")
            let h = try validCoord(Double(f.height), "height")
            guard w > 0, h > 0 else { throw Refused("width and height must be above 0.") }
            return CGRect(x: f.minX, y: f.minY, width: f.width, height: f.height)

        default:
            throw Refused("Action '\(action)' does not compute a target frame.")
        }
    }

    /// Resolve the visible display frame (in CG top-left coordinates) for a window frame or monitor index.
    static func visibleDisplayFrame(for windowFrame: CGRect, monitor: Int? = nil) throws -> CGRect {
        let displayRects: [(id: CGDirectDisplayID, bounds: CGRect, visible: CGRect)] = onMain {
            let screens = NSScreen.screens
            let primaryH = screens.first(where: { $0.frame.origin == .zero })?.frame.height
                ?? screens.first?.frame.height
                ?? CGDisplayBounds(CGMainDisplayID()).height
            return screens.map { s in
                let num = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
                let cgBounds = cocoaToCG(rect: s.frame, primaryScreenHeight: primaryH)
                let cgVisible = cocoaToCG(rect: s.visibleFrame, primaryScreenHeight: primaryH)
                return (CGDirectDisplayID(num), cgBounds, cgVisible)
            }
        }
        guard !displayRects.isEmpty else {
            if monitor != nil {
                throw Refused("There is no such monitor. There are 0, counted from 0.")
            }
            return CGDisplayBounds(CGMainDisplayID())
        }

        if let monitor {
            let order = reading(displayRects.map(\.bounds))
            guard order.indices.contains(monitor) else {
                throw Refused("There is no such monitor. There are \(order.count), counted from 0.")
            }
            return displayRects[order[monitor]].visible
        }

        func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
            let inter = a.intersection(b)
            return inter.isNull ? 0 : inter.width * inter.height
        }
        if let best = displayRects.max(by: { overlap($0.bounds, windowFrame) < overlap($1.bounds, windowFrame) }),
           overlap(best.bounds, windowFrame) > 0 {
            return best.visible
        }
        let mainID = CGMainDisplayID()
        return displayRects.first(where: { $0.id == mainID })?.visible ?? displayRects[0].visible
    }

    private static func setAXFrame(_ ax: AXUIElement, to desired: CGRect) throws -> CGRect {
        var pos = desired.origin
        var size = desired.size
        var canPos: DarwinBoolean = false
        var canSize: DarwinBoolean = false
        let posOK = AXUIElementIsAttributeSettable(ax, kAXPositionAttribute as CFString, &canPos) == .success && canPos.boolValue
        let sizeOK = AXUIElementIsAttributeSettable(ax, kAXSizeAttribute as CFString, &canSize) == .success && canSize.boolValue
        guard posOK || sizeOK else { throw Refused("The window does not allow moving or resizing.") }

        if posOK, let posVal = AXValueCreate(.cgPoint, &pos) {
            AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, posVal)
        }
        if sizeOK, let sizeVal = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(ax, kAXSizeAttribute as CFString, sizeVal)
        }

        // Re-apply position once if moving across displays or resizing caused initial clamping.
        let mid = axFrame(ax)
        if posOK, (abs(mid.minX - desired.minX) > 2 || abs(mid.minY - desired.minY) > 2),
           let posVal = AXValueCreate(.cgPoint, &pos) {
            AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, posVal)
        }

        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            let now = axFrame(ax)
            if abs(now.minX - desired.minX) <= 2, abs(now.minY - desired.minY) <= 2,
               abs(now.width - desired.width) <= 2, abs(now.height - desired.height) <= 2 {
                return now
            }
            usleep(25_000)
        }
        return axFrame(ax)
    }

    /// Perform a window lifecycle or layout action via AX.
    static func perform(ax: AXUIElement, pid: pid_t, action: String, frame: CGRect? = nil, displayVisibleFrame: CGRect? = nil) throws -> J {
        let act = action.lowercased()
        guard supportedActions.contains(act) else {
            throw Refused("Unknown window action '\(action)'. Supported: \(supportedActions.sorted().joined(separator: ", ")).")
        }
        axSetTimeout(pid, 1.0)

        switch act {
        case "minimize":
            var can: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(ax, kAXMinimizedAttribute as CFString, &can) == .success, can.boolValue {
                let err = AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                guard err == .success else { throw Refused("Failed to minimize window (AXError \(err.rawValue)).") }
            } else if let btn = axElement(axAttr(ax, kAXMinimizeButtonAttribute)) {
                let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
                guard took(err, alive: runs(pid)) else { throw Refused("Failed to press minimize button.") }
            } else {
                throw Refused("The window cannot be minimized.")
            }
            let deadline = Date().addingTimeInterval(0.4)
            while Date() < deadline, axBool(axAttr(ax, kAXMinimizedAttribute) as AnyObject?) != true { usleep(25_000) }
            let minimized = axBool(axAttr(ax, kAXMinimizedAttribute) as AnyObject?) == true
            return ["ok": minimized, "implemented": true, "action": act, "minimized": minimized, "message": minimized ? "Minimized window." : "Minimize requested."]

        case "unminimize":
            if let app = onMain({ NSRunningApplication(processIdentifier: pid) }), app.isHidden {
                _ = onMain { app.unhide() }
            }
            let err = AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            guard err == .success || err == .attributeUnsupported else {
                throw Refused("Failed to unminimize window (AXError \(err.rawValue)).")
            }
            let deadline = Date().addingTimeInterval(0.4)
            while Date() < deadline, axBool(axAttr(ax, kAXMinimizedAttribute) as AnyObject?) == true { usleep(25_000) }
            AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
            let actual = axFrame(ax)
            return ["ok": true, "implemented": true, "action": act, "bounds": rectDict(actual), "message": "Unminimized window."]

        case "fullscreen":
            var can: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(ax, "AXFullScreen" as CFString, &can) == .success, can.boolValue {
                let err = AXUIElementSetAttributeValue(ax, "AXFullScreen" as CFString, kCFBooleanTrue)
                guard err == .success else { throw Refused("Failed to enter fullscreen (AXError \(err.rawValue)).") }
            } else if let btn = axElement(axAttr(ax, kAXFullScreenButtonAttribute)) {
                let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
                guard took(err, alive: runs(pid)) else { throw Refused("Failed to press fullscreen button.") }
            } else {
                throw Refused("The window does not support fullscreen.")
            }
            let deadline = Date().addingTimeInterval(0.8)
            while Date() < deadline, axBool(axAttr(ax, "AXFullScreen") as AnyObject?) != true { usleep(40_000) }
            let isFull = axBool(axAttr(ax, "AXFullScreen") as AnyObject?) == true
            return ["ok": true, "implemented": true, "action": act, "fullscreen": isFull, "bounds": rectDict(axFrame(ax)), "message": isFull ? "Entered fullscreen." : "Fullscreen requested."]

        case "restore":
            if axBool(axAttr(ax, "AXFullScreen") as AnyObject?) == true {
                AXUIElementSetAttributeValue(ax, "AXFullScreen" as CFString, kCFBooleanFalse)
                let deadline = Date().addingTimeInterval(0.8)
                while Date() < deadline, axBool(axAttr(ax, "AXFullScreen") as AnyObject?) == true { usleep(40_000) }
            }
            if axBool(axAttr(ax, kAXMinimizedAttribute) as AnyObject?) == true {
                AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                let deadline = Date().addingTimeInterval(0.4)
                while Date() < deadline, axBool(axAttr(ax, kAXMinimizedAttribute) as AnyObject?) == true { usleep(25_000) }
            }
            if let app = onMain({ NSRunningApplication(processIdentifier: pid) }), app.isHidden {
                _ = onMain { app.unhide() }
            }
            AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
            return ["ok": true, "implemented": true, "action": act, "bounds": rectDict(axFrame(ax)), "message": "Restored window."]

        case "close":
            guard let btn = axElement(axAttr(ax, kAXCloseButtonAttribute)) else {
                throw Refused("The window does not have a close button.")
            }
            let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
            guard took(err, alive: runs(pid)) else {
                throw Refused("Failed to close window (AXError \(err.rawValue)).")
            }
            return ["ok": true, "implemented": true, "action": act, "message": "Closed window."]

        default:
            // Frame-based actions: maximize, tile_left, tile_right, center, set_frame.
            if axBool(axAttr(ax, kAXMinimizedAttribute) as AnyObject?) == true {
                AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                usleep(80_000)
            }
            if axBool(axAttr(ax, "AXFullScreen") as AnyObject?) == true {
                AXUIElementSetAttributeValue(ax, "AXFullScreen" as CFString, kCFBooleanFalse)
                let deadline = Date().addingTimeInterval(0.8)
                while Date() < deadline, axBool(axAttr(ax, "AXFullScreen") as AnyObject?) == true { usleep(40_000) }
            }
            let current = axFrame(ax)
            let vis = try displayVisibleFrame ?? visibleDisplayFrame(for: current)
            let desired = try computeFrame(action: act, current: current, visibleFrame: vis, targetFrame: frame)
            let actual = try setAXFrame(ax, to: desired)
            return [
                "ok": true,
                "implemented": true,
                "action": act,
                "bounds": rectDict(actual),
                "requested_bounds": rectDict(desired),
                "message": "Applied \(act).",
            ]
        }
    }
}

// MARK: - Clipboard

enum Clipboard {
    /// Complete multi-item, multi-representation snapshot of an NSPasteboard.
    struct Snapshot {
        let items: [[(NSPasteboard.PasteboardType, Data)]]
        let changeCount: Int
    }

    static func snapshot(pasteboard: NSPasteboard = .general) -> Snapshot {
        onMain {
            let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pasteboard.pasteboardItems ?? []).compactMap { item in
                let reps: [(NSPasteboard.PasteboardType, Data)] = item.types.compactMap { type in
                    guard let data = item.data(forType: type) else { return nil }
                    return (type, data)
                }
                return reps.isEmpty ? nil : reps
            }
            return Snapshot(items: saved, changeCount: pasteboard.changeCount)
        }
    }

    static func restore(_ snapshot: Snapshot, pasteboard: NSPasteboard = .general) {
        onMain {
            pasteboard.clearContents()
            guard !snapshot.items.isEmpty else { return }
            let rebuilt: [NSPasteboardItem] = snapshot.items.map { reps in
                let item = NSPasteboardItem()
                for (type, data) in reps {
                    item.setData(data, forType: type)
                }
                return item
            }
            pasteboard.writeObjects(rebuilt)
        }
    }

    /// Pasteboard type markers indicating concealed or transient secrets from password managers.
    private static func containsConcealedSecretTypes(_ pasteboard: NSPasteboard) -> Bool {
        var rawTypes: [String] = (pasteboard.types ?? []).map { $0.rawValue.lowercased() }
        for item in pasteboard.pasteboardItems ?? [] {
            for t in item.types {
                rawTypes.append(t.rawValue.lowercased())
            }
        }
        for t in rawTypes {
            if t == "org.nspasteboard.concealedtype" || t == "org.nspasteboard.transienttype" ||
                t == "com.agilebits.onepassword" || t.hasPrefix("com.agilebits.onepassword.") ||
                t.hasPrefix("com.1password.") || t.hasPrefix("com.bitwarden.") || t.hasPrefix("org.keepassxc.") {
                return true
            }
        }
        return false
    }

    /// Read UTF-8 text from the clipboard, bounded by maxChars.
    /// Refuses when blockedBySecret is true, secure input is active, a password manager is frontmost,
    /// or the pasteboard carries concealed/transient secret markers.
    static func read(maxChars: Int = 65_536, blockedBySecret: Bool = false, pasteboard: NSPasteboard = .general) throws -> J {
        if blockedBySecret || IsSecureEventInputEnabled() {
            throw Refused("Clipboard read is blocked while secure input or a password field is active.")
        }
        if let frontBundle = onMain({ NSWorkspace.shared.frontmostApplication?.bundleIdentifier }),
           isPasswordManager(frontBundle) {
            throw Refused("Clipboard read is blocked while a password manager is active.")
        }
        let limit = max(1, min(maxChars, 1_048_576))
        let (isConcealed, textVal, changes) = onMain {
            (containsConcealedSecretTypes(pasteboard), pasteboard.string(forType: .string), pasteboard.changeCount)
        }
        if isConcealed {
            throw Refused("Clipboard read is blocked because the pasteboard contains concealed or transient secret data.")
        }
        guard let textVal else {
            return [
                "ok": true,
                "implemented": true,
                "action": "clipboard_read",
                "has_text": false,
                "text": "",
                "character_count": 0,
                "truncated": false,
                "change_count": changes,
            ]
        }
        let total = textVal.unicodeScalars.count
        let truncated = total > limit
        let shown = truncated ? String(textVal.unicodeScalars.prefix(limit)) : textVal
        return [
            "ok": true,
            "implemented": true,
            "action": "clipboard_read",
            "has_text": true,
            "text": shown,
            "character_count": total,
            "truncated": truncated,
            "change_count": changes,
        ]
    }

    /// Write UTF-8 text to the clipboard.
    static func write(_ text: String, pasteboard: NSPasteboard = .general) throws -> J {
        let (ok, changes) = onMain { () -> (Bool, Int) in
            pasteboard.clearContents()
            let wrote = pasteboard.setString(text, forType: .string)
            return (wrote, pasteboard.changeCount)
        }
        guard ok else { throw Refused("Failed to write text to clipboard.") }
        return [
            "ok": true,
            "implemented": true,
            "action": "clipboard_write",
            "character_count": text.unicodeScalars.count,
            "change_count": changes,
            "message": "Wrote text to clipboard.",
        ]
    }

    /// Clear all items from the clipboard.
    static func clear(pasteboard: NSPasteboard = .general) -> J {
        let changes = onMain { () -> Int in
            pasteboard.clearContents()
            return pasteboard.changeCount
        }
        return [
            "ok": true,
            "implemented": true,
            "action": "clipboard_clear",
            "change_count": changes,
            "message": "Clipboard cleared.",
        ]
    }

    /// Atomically snapshot all pasteboard item representations, write `text`, invoke `sendPaste()`,
    /// verify `changeCount`, and restore the original pasteboard unless externally modified.
    static func pasteWithRestore(
        _ text: String,
        pasteboard: NSPasteboard = .general,
        restoreDelayMs: Int = 80,
        sendPaste: () throws -> Void
    ) throws -> J {
        let saved = snapshot(pasteboard: pasteboard)
        let (wrote, writtenCount) = onMain { () -> (Bool, Int) in
            pasteboard.clearContents()
            let ok = pasteboard.setString(text, forType: .string)
            return (ok, pasteboard.changeCount)
        }
        guard wrote else {
            restore(saved, pasteboard: pasteboard)
            throw Refused("Failed to write text to clipboard before pasting.")
        }

        var sendError: Error?
        do {
            try sendPaste()
        } catch {
            sendError = error
        }

        if sendError == nil, restoreDelayMs > 0 {
            usleep(UInt32(min(restoreDelayMs, 2000) * 1000))
        }

        let currentCount = onMain { pasteboard.changeCount }
        let unchanged = currentCount == writtenCount
        if unchanged {
            restore(saved, pasteboard: pasteboard)
        }

        if let sendError { throw sendError }
        return [
            "ok": true,
            "implemented": true,
            "action": "paste_with_restore",
            "character_count": text.unicodeScalars.count,
            "restored": unchanged,
            "pasteboard_modified_externally": !unchanged,
        ]
    }
}

// MARK: - Diagnostics

enum Diagnostics {
    /// Classify an AXError during a per-app probe to distinguish global denials, macOS 27 per-app
    /// denials or hangs, exited processes, and healthy responses.
    static func classifyAXError(_ err: AXError, alive: Bool, processTrusted: Bool) -> (status: String, detail: String) {
        switch err {
        case .success:
            return ("granted", "Per-app Accessibility query succeeded.")
        case .noValue, .attributeUnsupported:
            return ("granted", "App responded to Accessibility (requested attribute was absent).")
        case .apiDisabled:
            return ("denied_global", "Global Accessibility access is disabled for the host app.")
        case .cannotComplete:
            if !alive {
                return ("process_exited", "Target process exited during probe.")
            }
            if !processTrusted {
                return ("denied_global", "Global Accessibility access is disabled for the host app.")
            }
            return ("denied_or_unresponsive", "Target app denied per-app Accessibility access or timed out. On macOS 27+, check Device Control and Data Access -> System & App Protection Override.")
        case .notImplemented:
            return ("unsupported", "Target app does not expose an Accessibility interface.")
        case .invalidUIElement:
            return ("stale_element", "Target UI element is no longer valid.")
        default:
            return ("error", "Accessibility returned error code \(err.rawValue).")
        }
    }

    /// Build actionable macOS System Settings guidance tailored to the OS version and probe state.
    static func settingsGuidance(
        macosMajor: Int,
        accessibility: Bool?,
        screenRecording: Bool?,
        perAppStatus: String? = nil
    ) -> [String] {
        var steps: [String] = []
        if accessibility == false {
            if macosMajor >= 27 {
                steps.append("Enable the host app in System Settings > Privacy & Security > Accessibility.")
                steps.append("On macOS 27+, also check System Settings > Privacy & Security > Device Control and Data Access > System & App Protection Override, and review per-app 'Ask Every Time' grants.")
            } else {
                steps.append("Enable the host app in System Settings > Privacy & Security > Accessibility.")
            }
        }
        if perAppStatus == "denied_or_unresponsive" {
            if macosMajor >= 27 {
                steps.append("Per-app Accessibility probe failed: grant access to this app in System Settings > Privacy & Security > Device Control and Data Access > System & App Protection Override (or confirm the app is not hung).")
            } else {
                steps.append("Per-app Accessibility probe failed: confirm the target app is responsive and that Accessibility permission is active for the host app.")
            }
        }
        if screenRecording == false {
            steps.append("Enable the host app in System Settings > Privacy & Security > Screen & System Audio Recording.")
        }
        return steps
    }

    private static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private static func currentKeyboardLayoutID() -> String {
        onMain {
            guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else {
                return "unknown"
            }
            return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
        }
    }

    private static func displayList() -> [J] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        let activeIDs = Array(ids.prefix(Int(count)))
        let frames = activeIDs.map(CGDisplayBounds)
        let order = reading(frames)
        let mainID = CGMainDisplayID()

        let screenInfoByID: [CGDirectDisplayID: (scale: Double, visible: CGRect)] = onMain {
            let screens = NSScreen.screens
            let primaryH = screens.first(where: { $0.frame.origin == .zero })?.frame.height
                ?? screens.first?.frame.height
                ?? CGDisplayBounds(mainID).height
            var map: [CGDirectDisplayID: (Double, CGRect)] = [:]
            for s in screens {
                if let num = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value {
                    let vis = WindowActions.cocoaToCG(rect: s.visibleFrame, primaryScreenHeight: primaryH)
                    map[CGDirectDisplayID(num)] = (Double(s.backingScaleFactor), vis)
                }
            }
            return map
        }

        return order.enumerated().map { listIdx, rawIdx in
            let did = activeIDs[rawIdx]
            let bounds = frames[rawIdx]
            let info = screenInfoByID[did]
            let scale: Double
            if let s = info?.scale, s > 0 {
                scale = s
            } else if let mode = CGDisplayCopyDisplayMode(did), bounds.width > 0 {
                scale = Double(mode.pixelWidth) / Double(bounds.width)
            } else {
                scale = 1.0
            }
            let visible = info?.visible ?? bounds
            return [
                "index": listIdx,
                "id": Int(did),
                "main": did == mainID,
                "scale": scale,
                "bounds": rectDict(bounds),
                "visible_bounds": rectDict(visible),
            ]
        }
    }

    private static func probeApplication(_ query: String, hideBundle: String, processTrusted: Bool) -> J {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let running = onMain { NSWorkspace.shared.runningApplications }
        let matched: NSRunningApplication?
        if let pidVal = Int32(trimmed), pidVal > 0 {
            matched = running.first { $0.processIdentifier == pidVal }
        } else {
            let low = trimmed.lowercased()
            matched = running.first {
                ($0.bundleIdentifier?.lowercased() == low) || ($0.localizedName?.lowercased() == low)
            } ?? running.first {
                ($0.bundleIdentifier?.lowercased().hasSuffix("." + low) == true)
            }
        }

        guard let app = matched else {
            return [
                "query": trimmed,
                "found": false,
                "status": "not_running",
                "detail": "No running application matches '\(trimmed)'.",
            ]
        }
        let bundle = app.bundleIdentifier ?? ""
        let name = app.localizedName ?? ""
        let pid = app.processIdentifier
        if !hideBundle.isEmpty, bundle.lowercased() == hideBundle.lowercased() {
            return [
                "query": trimmed,
                "found": true,
                "status": "hidden",
                "detail": "Application is excluded by COMPUTER_USE_MAC_HIDE.",
            ]
        }

        axSetTimeout(pid, 0.5)
        let appAX = AXUIElementCreateApplication(pid)
        let (err, ref) = axAttrStatus(appAX, kAXWindowsAttribute)
        let classified = classifyAXError(err, alive: runs(pid), processTrusted: processTrusted)
        let windowCount = (ref as? [AXUIElement])?.count ?? 0
        return [
            "query": trimmed,
            "found": true,
            "app": name,
            "app_id": bundle,
            "pid": Int(pid),
            "status": classified.status,
            "ax_error": Int(err.rawValue),
            "window_count": windowCount,
            "detail": classified.detail,
        ]
    }

    /// Generate a full diagnostic report covering macOS version, architecture, displays,
    /// keyboard layout, TCC permissions, optional per-app AX probe, and Settings guidance.
    /// Pass noTCC: true for CI / TCC-free environments so no permission APIs are called.
    static func doctorReport(
        version: String,
        hideBundle: String = "",
        noTCC: Bool = false,
        probeApp: String? = nil,
        indicatorState: J? = nil
    ) -> J {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let arch = currentArchitecture()
        let displays = displayList()
        let layout = currentKeyboardLayoutID()
        let indicator = indicatorState ?? ["enabled": false, "connected": false]

        let axGranted: Bool?
        let srGranted: Bool?
        var perAppProbe: J?
        if noTCC {
            axGranted = nil
            srGranted = nil
        } else {
            let ax = AXIsProcessTrusted()
            let sr = CGPreflightScreenCaptureAccess()
            axGranted = ax
            srGranted = sr
            if let probeApp, !probeApp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                perAppProbe = probeApplication(probeApp, hideBundle: hideBundle, processTrusted: ax)
            }
        }

        let perAppStatus = perAppProbe?["status"] as? String
        let guidance = settingsGuidance(
            macosMajor: os.majorVersion,
            accessibility: axGranted,
            screenRecording: srGranted,
            perAppStatus: perAppStatus
        )

        let readiness: String
        if noTCC {
            readiness = "tcc_skipped"
        } else if axGranted == true && srGranted == true {
            readiness = perAppStatus == "denied_or_unresponsive" ? "per_app_denied" : "ready"
        } else if axGranted == true {
            readiness = "partial_no_screen_recording"
        } else if srGranted == true {
            readiness = "partial_no_accessibility"
        } else {
            readiness = "permissions_required"
        }

        var permissions: J = [
            "accessibility": noTCC ? "skipped" : (axGranted ?? false),
            "screen_recording": noTCC ? "skipped" : (srGranted ?? false),
            "tcc_skipped": noTCC,
        ]
        if let perAppProbe { permissions["per_app_probe"] = perAppProbe }

        let capabilities: J = [
            "accessibility": axGranted ?? false,
            "screen_recording": srGranted ?? false,
            "menus": axGranted ?? false,
            "window_actions": axGranted ?? false,
            "clipboard": true,
            "app_management": true,
        ]

        let note = os.majorVersion >= 27
            ? "macOS grants these to the host app that started this server. Allow it in System Settings > Privacy & Security > Accessibility, Screen & System Audio Recording, and Device Control and Data Access."
            : "macOS gives these to the app that started this server. Allow that app in System Settings, Privacy & Security."

        return [
            "version": version,
            "macos_version": osVersion,
            "macos_major": os.majorVersion,
            "arch": arch,
            "accessibility": axGranted ?? false,
            "screen_recording": srGranted ?? false,
            "permissions": permissions,
            "displays": displays,
            "keyboard_layout": layout,
            "hide_bundle": hideBundle,
            "indicator": indicator,
            "readiness": readiness,
            "capabilities": capabilities,
            "guidance": guidance,
            "note": note,
        ]
    }
}
