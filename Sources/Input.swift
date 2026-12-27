import AppKit
import Carbon.HIToolbox

/// Keys, text, clicks and wheel. Every event carries `mark`, so an app that watches the person's own input can tell the two apart.
enum Input {
    static let mark: Int64 = 0x46_52_45_45
    /// Where events go. Tests put their own here.
    static var post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    /// Where background pid-targeted events go. Tests put their own here.
    static var postToPid: (pid_t, CGEvent) -> Void = { $1.postToPid($0) }

    private static let cacheLock = NSLock()
    private static var observerInstalled = false
    private static var cacheGeneration: UInt64 = 0
    private static var cachedSourceID: String?
    private static var cachedLayoutData: Data?
    private static var tableCache: [Data: LayoutTable] = [:]

    static func invalidateLayoutCache() {
        cacheLock.lock()
        cacheGeneration &+= 1
        cachedSourceID = nil
        cachedLayoutData = nil
        cacheLock.unlock()
    }

    private static func installLayoutObserverLocked() {
        guard !observerInstalled else { return }
        observerInstalled = true
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDistributedCenter(),
            nil,
            { _, _, _, _, _ in Input.invalidateLayoutCache() },
            kTISNotifySelectedKeyboardInputSourceChanged,
            nil,
            .deliverImmediately
        )
    }

    private static func systemLayout() -> Data? {
        cacheLock.lock()
        installLayoutObserverLocked()
        if let data = cachedLayoutData, cachedSourceID != nil {
            cacheLock.unlock()
            return data
        }
        let gen = cacheGeneration
        cacheLock.unlock()

        func now() -> (String, Data)? {
            guard let it = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let keys = TISGetInputSourceProperty(it, kTISPropertyUnicodeKeyLayoutData) else { return nil }
            let id = TISGetInputSourceProperty(it, kTISPropertyInputSourceID).map {
                Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String
            } ?? ""
            let data = withExtendedLifetime(it) { Unmanaged<CFData>.fromOpaque(keys).takeUnretainedValue() as Data }
            return (id, data)
        }
        // The system allows this question on the main thread only.
        guard let got = Thread.isMainThread ? now() : DispatchQueue.main.sync(execute: now) else { return nil }
        cacheLock.lock()
        if cacheGeneration == gen {
            cachedSourceID = got.0
            cachedLayoutData = got.1
        }
        cacheLock.unlock()
        return got.1
    }

    /// The keyboard layout in use, as UCKeyTranslate takes it, or nil when the system has none to give. Tests put their own here.
    static var layout: () -> Data? = { systemLayout() }

    private static let source: CGEventSource? = {
        let s = CGEventSource(stateID: .privateState)
        s?.userData = mark
        s?.localEventsSuppressionInterval = 0
        return s
    }()

    private static let mods: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "super": .maskCommand, "meta": .maskCommand,
        "ctrl": .maskControl, "control": .maskControl,
        "alt": .maskAlternate, "option": .maskAlternate, "shift": .maskShift,
    ]

    private static let codes: [String: Int] = {
        var all = [
            "return": kVK_Return, "enter": kVK_Return, "escape": kVK_Escape, "esc": kVK_Escape, "tab": kVK_Tab,
            "space": kVK_Space, "backspace": kVK_Delete, "delete": kVK_ForwardDelete,
            "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "+": kVK_ANSI_Equal,
            ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "`": kVK_ANSI_Grave, "\\": kVK_ANSI_Backslash,
        ]
        let letters = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M,
                       kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z]
        for (c, code) in zip("abcdefghijklmnopqrstuvwxyz", letters) { all[String(c)] = code }
        for (c, code) in zip("0123456789", [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]) { all[String(c)] = code }
        let fkeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
                     kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        for (i, code) in fkeys.enumerated() { all["f\(i + 1)"] = code }
        return all
    }()

    /// Parse an array of modifier names ("cmd", "ctrl", "alt", "shift", etc.) into CGEventFlags.
    static func flags(for names: [String]) -> CGEventFlags? {
        var out = CGEventFlags()
        for raw in names {
            let key = raw.lowercased().trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "")
            guard let f = mods[key] else { return nil }
            out.insert(f)
        }
        return out
    }

    private struct LayoutTable {
        let turns: Bool
        let normal: [String: [Int]]
        let cmd: [String: [Int]]
        let shift: [String: [Int]]
        let cmdShift: [String: [Int]]
        let deadNormal: [String: [Int]]
        let deadCmd: [String: [Int]]
        let deadShift: [String: [Int]]
        let deadCmdShift: [String: [Int]]
        let noDead0: [Int: String]
        let noDeadCmd: [Int: String]

        static func build(from keys: Data, kbType: UInt32) -> LayoutTable? {
            guard !keys.isEmpty else { return nil }
            let scanCodes = Array(0...50) + [kVK_JIS_Yen, kVK_JIS_Underscore]
            var normal: [String: [Int]] = [:], cmd: [String: [Int]] = [:], shift: [String: [Int]] = [:], cmdShift: [String: [Int]] = [:]
            var deadNormal: [String: [Int]] = [:], deadCmd: [String: [Int]] = [:], deadShift: [String: [Int]] = [:], deadCmdShift: [String: [Int]] = [:]
            var noDead0: [Int: String] = [:], noDeadCmd: [Int: String] = [:]
            var turns = false

            keys.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
                func gives(_ code: Int, _ mods: Int, _ how: Int) -> String {
                    var dead: UInt32 = 0, n = 0, chars = [UniChar](repeating: 0, count: 4)
                    let got = UCKeyTranslate(ptr, UInt16(code), UInt16(kUCKeyActionDown), UInt32(mods >> 8), kbType, OptionBits(how), &dead, 4, &n, &chars)
                    return got == noErr ? String(utf16CodeUnits: chars, count: n) : ""
                }
                for code in scanCodes {
                    let s0 = gives(code, 0, 0)
                    let sCmd = gives(code, cmdKey, 0)
                    let sShift = gives(code, shiftKey, 0)
                    let sCmdShift = gives(code, cmdKey | shiftKey, 0)
                    if !s0.isEmpty { normal[s0, default: []].append(code) }
                    if !sCmd.isEmpty { cmd[sCmd, default: []].append(code) }
                    if !sShift.isEmpty { shift[sShift, default: []].append(code) }
                    if !sCmdShift.isEmpty { cmdShift[sCmdShift, default: []].append(code) }
                    if ("a"..."z").contains(sCmd) && sCmd != s0 { turns = true }

                    let d0 = gives(code, 0, kUCKeyTranslateNoDeadKeysMask)
                    let dCmd = gives(code, cmdKey, kUCKeyTranslateNoDeadKeysMask)
                    let dShift = gives(code, shiftKey, kUCKeyTranslateNoDeadKeysMask)
                    let dCmdShift = gives(code, cmdKey | shiftKey, kUCKeyTranslateNoDeadKeysMask)
                    noDead0[code] = d0
                    noDeadCmd[code] = dCmd
                    if s0.isEmpty, !d0.isEmpty { deadNormal[d0, default: []].append(code) }
                    if sCmd.isEmpty, !dCmd.isEmpty { deadCmd[dCmd, default: []].append(code) }
                    if sShift.isEmpty, !dShift.isEmpty { deadShift[dShift, default: []].append(code) }
                    if sCmdShift.isEmpty, !dCmdShift.isEmpty { deadCmdShift[dCmdShift, default: []].append(code) }
                }
            }
            return LayoutTable(
                turns: turns,
                normal: normal, cmd: cmd, shift: shift, cmdShift: cmdShift,
                deadNormal: deadNormal, deadCmd: deadCmd, deadShift: deadShift, deadCmdShift: deadCmdShift,
                noDead0: noDead0, noDeadCmd: noDeadCmd
            )
        }

        func pick(_ table: [String: [Int]], _ c: String, prefer us: Int?) -> Int? {
            guard let list = table[c], !list.isEmpty else { return nil }
            if let us, list.contains(us) { return us }
            return list[0]
        }
    }

    private static func table(for keys: Data) -> LayoutTable? {
        guard !keys.isEmpty else { return nil }
        cacheLock.lock()
        if let hit = tableCache[keys] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()
        guard let built = LayoutTable.build(from: keys, kbType: source?.keyboardType ?? 40) else { return nil }
        cacheLock.lock()
        if tableCache.count >= 64 { tableCache.removeAll(keepingCapacity: true) }
        tableCache[keys] = built
        cacheLock.unlock()
        return built
    }

    private static func emit(_ e: CGEvent, pid: pid_t?) {
        if let pid { postToPid(pid, e) } else { post(e) }
    }

    private static func sleepInterruptible(_ totalMs: Int, stopped: () -> Bool) {
        let clamped = min(max(0, totalMs), 5000)
        guard clamped > 0 else { return }
        let deadline = Date().addingTimeInterval(Double(clamped) / 1000.0)
        while !stopped() {
            let rem = deadline.timeIntervalSinceNow
            if rem <= 0 { break }
            usleep(UInt32(min(0.010, rem) * 1_000_000))
        }
    }

    private static func stroke(_ code: Int, _ flags: CGEventFlags, _ text: String? = nil, holdMs: Int = 0, pid: pid_t? = nil, stopped: () -> Bool = { false }) {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        if let text {
            let u = Array(text.utf16)
            down.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
            up.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
        }
        emit(down, pid: pid)
        if holdMs > 0 { sleepInterruptible(holdMs, stopped: stopped) }
        emit(up, pid: pid)
    }

    /// The key that gives a character on the layout in use, with the modifiers and, if need be, the character to send along. Nil when there is no such key.
    private static func place(_ c: String, _ held: CGEventFlags) -> (code: Int, flags: CGEventFlags, text: String?)? {
        let us = codes[c]
        guard let keys = layout(), !keys.isEmpty, let tab = table(for: keys) else {
            return us.map { ($0, c == "+" ? held.union(.maskShift) : held, nil) }
        }
        // Layouts without Latin letters give those of a US one while cmd or ctrl is held, and so does "Dvorak - QWERTY".
        let shortcut = !held.isDisjoint(with: [.maskCommand, .maskControl])
        let turns = tab.turns
        if let code = tab.pick(shortcut ? tab.cmd : tab.normal, c, prefer: us) { return (code, held, nil) }
        if let code = tab.pick(shortcut && turns ? tab.cmdShift : tab.shift, c, prefer: us) {
            // On a French layout numbers take shift, but cmd+1 is cmd and that key. With shift it would be another shortcut.
            return (code, !held.isEmpty && ("0"..."9").contains(c) ? held : held.union(.maskShift), nil)
        }
        // Some layouts lose their + while cmd is held. It is shift and the = key then, as on a US one.
        if shortcut, c == "+", let code = tab.pick(tab.cmd, "=", prefer: codes["="]) { return (code, held.union(.maskShift), nil) }
        // Dead keys (e.g. ` on German/French/Spanish): match their true layout keycode via kUCKeyTranslateNoDeadKeysMask instead of falling through to wrong US keys.
        if let code = tab.pick(shortcut ? tab.deadCmd : tab.deadNormal, c, prefer: us) {
            return (code, held, held.isEmpty ? c : nil)
        }
        if let code = tab.pick(shortcut && turns ? tab.deadCmdShift : tab.deadShift, c, prefer: us) {
            let flags = !held.isEmpty && ("0"..."9").contains(c) ? held : held.union(.maskShift)
            return (code, flags, held.isEmpty ? c : nil)
        }
        guard let us else { return nil }
        // By itself it stands for its character, which then goes along as in typing.
        if held.isEmpty { return (us, held, c) }
        if held == .maskShift, ("a"..."z").contains(c) { return (us, held, c.uppercased()) }
        // The US place is a last try, and not when another shortcut is there: on one Turkish layout cmd+[ would be cmd+q.
        let there = turns ? [tab.noDeadCmd[us] ?? ""] : [tab.noDeadCmd[us] ?? "", tab.noDead0[us] ?? ""]
        return there.allSatisfy { $0 == c || codes[$0] == nil } ? (us, held, nil) : nil
    }

    private static func parseKey(_ chord: String) -> (code: Int, flags: CGEventFlags, text: String?)? {
        var rawParts = chord.split(separator: "+", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
        if chord.hasSuffix("+") { rawParts.append("+") }
        guard let rawLast = rawParts.last, !rawLast.isEmpty else { return nil }
        let modNames = rawParts.dropLast().map { $0.lowercased().replacingOccurrences(of: "_", with: "") }
        guard modNames.allSatisfy({ mods[$0] != nil }) else { return nil }
        var held = modNames.reduce(into: CGEventFlags()) { $0.insert(mods[$1]!) }

        if rawLast.count == 1 {
            let lower = rawLast.lowercased()
            if let ch = rawLast.first, ch.isUppercase, lower != rawLast, held.isEmpty || held == .maskShift {
                held.insert(.maskShift)
            }
            return place(lower, held)
        }
        let named = rawLast.lowercased().replacingOccurrences(of: "_", with: "")
        return codes[named].map { ($0, held, nil) }
    }

    /// "cmd+shift+t". A key it does not know, or that the layout in use does not have, sends nothing.
    static func key(_ chord: String, repeat count: Int = 1, holdMs: Int = 0, pid: pid_t? = nil, stopped: () -> Bool = { false }) -> Bool {
        guard let parsed = parseKey(chord) else { return false }
        let times = max(1, min(count, 100))
        for i in 0..<times {
            if stopped() { break }
            stroke(parsed.code, parsed.flags, parsed.text, holdMs: holdMs, pid: pid, stopped: stopped)
            if i + 1 < times {
                if stopped() { break }
                sleepInterruptible(12, stopped: stopped)
            }
        }
        return true
    }

    /// Guarded key press with per-repeat focus/secret/cancellation verification.
    static func keyGuarded(
        _ chord: String,
        repeat count: Int = 1,
        holdMs: Int = 0,
        pid: pid_t? = nil,
        stopped: () -> Bool = { false },
        guardStroke: (Int) throws -> Void
    ) throws -> Bool {
        guard let parsed = parseKey(chord) else { return false }
        let times = max(1, min(count, 100))
        for i in 0..<times {
            try guardStroke(i)
            stroke(parsed.code, parsed.flags, parsed.text, holdMs: holdMs, pid: pid, stopped: stopped)
            if i + 1 < times {
                sleepInterruptible(12, stopped: stopped)
            }
        }
        return true
    }

    /// `hold` hears how many characters went out, and ends the typing by throwing. It is asked first, then every 50 characters,
    /// and after every Return and Tab, which may open another window or go to the next field.
    static func type(_ text: String, pid: pid_t? = nil, onBoundary: (() -> Void)? = nil, hold: (Int) throws -> Void) rethrows {
        try hold(0)
        var next = 50, crossed = false
        for (n, ch) in text.enumerated() {
            if n >= next {
                if crossed {
                    onBoundary?()
                    crossed = false
                }
                try hold(n)
                next = n + 50
            }
            if ch.isNewline { stroke(kVK_Return, [], pid: pid) }
            else if ch == "\t" { stroke(kVK_Tab, [], pid: pid) }
            else { stroke(0, [], String(ch), pid: pid) }
            if ch.isNewline || ch == "\t" {
                next = n + 1
                crossed = true
            }
            usleep(1200)
        }
    }

    private static func mouse(_ kind: CGEventType, _ p: CGPoint, _ clicks: Int64 = 0, _ button: CGMouseButton = .left, flags: CGEventFlags = [], pid: pid_t? = nil) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: p, mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: clicks)
        e.flags = flags
        emit(e, pid: pid)
    }

    /// Borrow the pointer for an instant and put it back where the person left it.
    private static func borrow(_ p: CGPoint, _ act: () -> Void) {
        let home = CGEvent(source: nil)?.location ?? p
        mouse(.mouseMoved, p)
        usleep(6000)
        act()
        usleep(10000)
        mouse(.mouseMoved, home)
    }

    /// Move the pointer to `p` without clicking or restoring its previous position.
    static func hover(_ p: CGPoint) {
        mouse(.mouseMoved, p)
    }

    static func click(_ p: CGPoint, _ button: String, _ times: Int, modifiers: CGEventFlags = [], pid: pid_t? = nil) {
        let (down, up, which): (CGEventType, CGEventType, CGMouseButton) = switch button {
        case "right": (.rightMouseDown, .rightMouseUp, .right)
        case "middle": (.otherMouseDown, .otherMouseUp, .center)
        default: (.leftMouseDown, .leftMouseUp, .left)
        }
        let run = {
            for i in 1...max(1, min(times, 10)) {
                mouse(down, p, Int64(i), which, flags: modifiers, pid: pid)
                usleep(8000)
                mouse(up, p, Int64(i), which, flags: modifiers, pid: pid)
                usleep(8000)
            }
        }
        if pid != nil { run() } else { borrow(p, run) }
    }

    static func drag(_ from: CGPoint, _ to: CGPoint, button: String = "left", modifiers: CGEventFlags = [], durationMs: Int? = nil, pid: pid_t? = nil) {
        let (down, dragged, up, which): (CGEventType, CGEventType, CGEventType, CGMouseButton) =
            button == "right" ? (.rightMouseDown, .rightMouseDragged, .rightMouseUp, .right)
            : (.leftMouseDown, .leftMouseDragged, .leftMouseUp, .left)
        let dist = hypot(to.x - from.x, to.y - from.y)
        let totalMs = max(40, min(5000, durationMs ?? max(80, min(260, Int(dist * 0.25)))))
        let steps = max(12, min(24, totalMs / 10))
        let stepUs = UInt32(max(4000, (totalMs * 1000) / steps))
        let run = {
            mouse(down, from, 1, which, flags: modifiers, pid: pid)
            usleep(20000)
            for i in 1...steps {
                let part = Double(i) / Double(steps)
                mouse(dragged, CGPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part), 1, which, flags: modifiers, pid: pid)
                usleep(stepUs)
            }
            usleep(30000) // what is under the pointer gets a moment to take the drop
            mouse(up, to, 1, which, flags: modifiers, pid: pid)
        }
        if pid != nil { run() } else { borrow(from, run) }
    }

    /// Positive goes right and down. Without a place, where the pointer is.
    static func scroll(_ place: CGPoint?, _ dx: Double, _ dy: Double, pid: pid_t? = nil) {
        guard let p = place ?? CGEvent(source: nil)?.location else { return }
        let run = {
            let all = (x: -dx.rounded(.awayFromZero), y: -dy.rounded(.awayFromZero))
            let mag = max(abs(all.x), abs(all.y))
            let steps = mag == 0 ? 1 : min(12, max(1, Int(ceil(mag / 60))))
            var gone = (x: Int32(0), y: Int32(0))
            for i in 1...steps {
                // Quick at first, gentle at the end. A wheel moves by whole points, so each step goes to where the wheel should be by then.
                let left = Double(steps - i) / Double(steps), part = 1 - left * left
                let next = (x: Int32((all.x * part).rounded()), y: Int32((all.y * part).rounded()))
                guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: next.y - gone.y, wheel2: next.x - gone.x, wheel3: 0) else { return }
                gone = next
                e.location = p
                e.flags = []
                emit(e, pid: pid)
                usleep(6000)
            }
        }
        if pid != nil { run() } else { borrow(p, run) }
    }
}
