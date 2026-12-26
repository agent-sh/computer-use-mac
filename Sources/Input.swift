import AppKit
import Carbon.HIToolbox

/// Keys, text, clicks and wheel. Every event carries `mark`, so an app that watches the person's own input can tell the two apart.
enum Input {
    static let mark: Int64 = 0x46_52_45_45
    /// Where events go. Tests put their own here.
    static var post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    private static let source: CGEventSource? = {
        let s = CGEventSource(stateID: .privateState)
        s?.userData = mark
        s?.localEventsSuppressionInterval = 0
        return s
    }()
    private static let mods: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "super": .maskCommand, "meta": .maskCommand, "ctrl": .maskControl, "control": .maskControl,
        "alt": .maskAlternate, "option": .maskAlternate, "shift": .maskShift,
    ]
    private static let codes: [String: Int] = {
        var all = [
            "return": kVK_Return, "enter": kVK_Return, "escape": kVK_Escape, "esc": kVK_Escape, "tab": kVK_Tab, "space": kVK_Space, "backspace": kVK_Delete, "delete": kVK_ForwardDelete, "up": kVK_UpArrow, "down": kVK_DownArrow,
            "left": kVK_LeftArrow, "right": kVK_RightArrow, "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "+": kVK_ANSI_Equal, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, "`": kVK_ANSI_Grave, "\\": kVK_ANSI_Backslash,
        ]
        let letters = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M,
                       kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z]
        for (c, code) in zip("abcdefghijklmnopqrstuvwxyz", letters) { all[String(c)] = code }
        for (c, code) in zip("0123456789", [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]) { all[String(c)] = code }
        for (i, code) in [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12].enumerated() { all["f\(i + 1)"] = code }
        return all
    }()

    private static func stroke(_ code: Int, _ flags: CGEventFlags, _ text: String? = nil) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down) else { return }
            e.flags = flags
            if let text { let u = Array(text.utf16); e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
            post(e)
        }
    }

    /// "cmd+shift+t". A key it does not know sends nothing.
    static func key(_ chord: String) -> Bool {
        var names = chord.lowercased().split(separator: "+", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: "") }
        if chord.hasSuffix("+") { names.append("+") }
        guard let last = names.last, let code = codes[last], names.dropLast().allSatisfy({ mods[$0] != nil }) else { return false }
        stroke(code, names.dropLast().reduce(into: CGEventFlags()) { $0.insert(mods[$1]!) })
        return true
    }

    /// `hold` hears how many characters went out, and ends the typing by throwing. It is asked first, then every 50 characters,
    /// and after every Return and Tab, which may open another window or go to the next field.
    static func type(_ text: String, hold: (Int) throws -> Void) rethrows {
        try hold(0)
        var next = 50
        for (n, ch) in text.enumerated() {
            if n >= next { try hold(n); next = n + 50 }
            if ch.isNewline { stroke(kVK_Return, []) } else { stroke(0, [], String(ch)) }
            if ch.isNewline || ch == "\t" { next = n + 1 }
            usleep(1200)
        }
    }

    private static func mouse(_ kind: CGEventType, _ p: CGPoint, _ clicks: Int64 = 0, _ button: CGMouseButton = .left) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: p, mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: clicks)
        e.flags = []
        post(e)
    }

    /// Borrow the pointer for an instant and put it back where the person left it.
    private static func borrow(_ p: CGPoint, _ act: () -> Void) {
        let home = CGEvent(source: nil)?.location ?? p
        mouse(.mouseMoved, p)
        usleep(16000)
        act()
        usleep(30000)
        mouse(.mouseMoved, home)
    }

    static func click(_ p: CGPoint, _ button: String, _ times: Int) {
        let (down, up, which): (CGEventType, CGEventType, CGMouseButton) = switch button {
        case "right": (.rightMouseDown, .rightMouseUp, .right)
        case "middle": (.otherMouseDown, .otherMouseUp, .center)
        default: (.leftMouseDown, .leftMouseUp, .left)
        }
        borrow(p) {
            for i in 1...max(1, min(times, 10)) {
                mouse(down, p, Int64(i), which)
                usleep(12000)
                mouse(up, p, Int64(i), which)
                usleep(12000)
            }
        }
    }

    static func drag(_ from: CGPoint, _ to: CGPoint) {
        borrow(from) {
            mouse(.leftMouseDown, from, 1)
            usleep(60000)
            let steps = 24
            for i in 1...steps {
                let part = Double(i) / Double(steps)
                mouse(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part), 1)
                usleep(10000)
            }
            usleep(80000)  // what is under the pointer gets a moment to take the drop
            mouse(.leftMouseUp, to, 1)
        }
    }

    /// Positive goes right and down. Without a place, where the pointer is.
    static func scroll(_ place: CGPoint?, _ dx: Double, _ dy: Double) {
        guard let p = place ?? CGEvent(source: nil)?.location else { return }
        borrow(p) {
            let steps = 18
            for i in 0..<steps {
                // Quick at first, gentle at the end.
                let part = Double(2 * (steps - i) - 1) / Double(steps * steps)
                guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(-dy * part), wheel2: Int32(-dx * part), wheel3: 0) else { return }
                e.location = p
                e.flags = []
                post(e)
                usleep(12000)
            }
        }
    }
}
