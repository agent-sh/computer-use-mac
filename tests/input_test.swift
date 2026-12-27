// Built with Sources/Input.swift by tests/run.sh. Events are collected here and never sent.
import AppKit
import Carbon.HIToolbox

var sent: [CGEvent] = [], failed = false
func expect(_ ok: Bool, _ what: String) {
    print(ok ? "ok  " : "FAIL", what)
    if !ok { failed = true }
}

let shipped = TISCreateInputSourceList([kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary, true).takeRetainedValue() as! [TISInputSource]
func value(_ source: TISInputSource, _ key: CFString) -> CFTypeRef? { TISGetInputSourceProperty(source, key).map { Unmanaged<CFTypeRef>.fromOpaque($0).takeUnretainedValue() } }
/// The keyboard layouts that come with macOS.
let layouts: [String: Data] = shipped.reduce(into: [:]) { all, one in
    if let id = value(one, kTISPropertyInputSourceID) as? String, let keys = value(one, kTISPropertyUnicodeKeyLayoutData) as? Data { all[id.replacingOccurrences(of: "com.apple.keylayout.", with: "")] = keys }
}
/// The key press that a chord becomes on a layout.
func press(_ chord: String, _ name: String) -> CGEvent? {
    Input.layout = { layouts[name]! }
    sent = []
    return Input.key(chord) ? sent.first { $0.type == .keyDown } : nil
}
/// What an app is told that key gives: with the modifiers that came along, or with shift alone.
func gives(_ e: CGEvent, _ name: String, ignoring: Bool = false, dead waits: Bool = true) -> String {
    var state = 0, dead: UInt32 = 0, n = 0, chars = [UniChar](repeating: 0, count: 4)
    for (flag, key) in [(CGEventFlags.maskCommand, cmdKey), (.maskShift, shiftKey), (.maskAlternate, optionKey)] where e.flags.contains(flag) && (!ignoring || key == shiftKey) { state |= key >> 8 }
    layouts[name]!.withUnsafeBytes { raw in
        _ = UCKeyTranslate(raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!, UInt16(e.getIntegerValueField(.keyboardEventKeycode)), UInt16(kUCKeyActionDown), UInt32(state), UInt32(e.getIntegerValueField(.keyboardEventKeyboardType)), OptionBits(waits ? kUCKeyTranslateNoDeadKeysMask : 0), &dead, 4, &n, &chars)
    }
    return String(utf16CodeUnits: chars, count: n)
}
func meaning(_ chord: String, _ name: String) -> String {
    press(chord, name).map { ($0.flags.contains(.maskCommand) ? "cmd+" : "") + gives($0, name) } ?? "nothing"
}
func text(_ e: CGEvent?) -> String {
    var n = 0, chars = [UniChar](repeating: 0, count: 8)
    e?.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &n, unicodeString: &chars)
    return String(utf16CodeUnits: chars, count: n)
}

let asked = Input.layout

@main enum Run {
    static func main() {
        Input.post = { sent.append($0) }
        let p = CGPoint(x: 100, y: 200), q = CGPoint(x: 340, y: 80)
        func kinds() -> [CGEventType] { sent.map(\.type) }

        Input.click(p, "left", 2)
        expect(kinds() == [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp, .mouseMoved], "a double click presses twice and gives the pointer back")
        expect(sent.map { $0.getIntegerValueField(.mouseEventClickState) } == [0, 1, 1, 2, 2, 0], "and counts its clicks")
        expect(sent.dropLast().allSatisfy { $0.location == p }, "at its place")
        for (button, down, up, number) in [("right", CGEventType.rightMouseDown, CGEventType.rightMouseUp, Int64(1)), ("middle", .otherMouseDown, .otherMouseUp, 2)] {
            sent = []
            Input.click(p, button, 1)
            expect(kinds() == [.mouseMoved, down, up, .mouseMoved] && sent[1].getIntegerValueField(.mouseEventButtonNumber) == number, "a \(button) click uses the \(button) button")
        }

        sent = []
        Input.drag(p, q)
        expect(kinds().prefix(2) == [.mouseMoved, .leftMouseDown] && kinds().suffix(2) == [.leftMouseUp, .mouseMoved], "a drag presses, lets go and gives the pointer back")
        expect(sent[1].location == p && sent[sent.count - 2].location == q, "from one place to the other")
        let way = sent.filter { $0.type == .leftMouseDragged }.map(\.location)
        expect(way.count > 10 && way.last == q && zip(way, way.dropFirst()).allSatisfy { $0.x < $1.x && $0.y > $1.y }, "moving all the way in between")

        for (far, whole) in [(324, 324), (9, 9), (40, 40), (100, 100), (1, 1), (-7, -7), (0.4, 1), (0, 0)] as [(Double, Int64)] {
            sent = []
            Input.scroll(p, 0, far)
            let went = sent.filter { $0.type == .scrollWheel }.map { -$0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }
            expect(went.reduce(0, +) == whole && went.allSatisfy { $0 * whole >= 0 }, "a scroll by \(far) points goes \(went.reduce(0, +))")
        }

        sent = []
        Input.scroll(p, 500, 0)
        let wheel = sent.filter { $0.type == .scrollWheel }
        expect(wheel.reduce(0) { $0 + $1.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) } < -400 && wheel.allSatisfy { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 0 }, "a scroll to the right is only sideways")

        func typed() -> Int { sent.filter { $0.type == .keyDown }.count }
        /// How many characters went out before the focus was lost, as told, or nil when all did.
        func type(_ text: String, until lost: Int) -> Int? {
            sent = []
            var told = 0
            do { try Input.type(text) { told = $0; if typed() >= lost { throw CancellationError() } } } catch { return told }
            return nil
        }
        func a(_ n: Int) -> String { String(repeating: "a", count: n) }
        expect(type(a(30), until: 31) == nil && typed() == 30, "text for a window that keeps the focus is typed")
        expect(type(a(30), until: 0) == 0 && typed() == 0, "none is when it does not have it")
        let told = type(a(1000), until: 100)
        expect(told != nil && typed() < 300, "typing stops soon after the focus is lost: at 100 of 1000, \(typed()) were typed")
        expect(told == typed(), "and tells how many")
        expect(type("ok\n" + a(9), until: 3) == 3 && typed() == 3, "it stops right after a Return that opens another window")
        expect(type("ok\t" + a(9), until: 3) == 3 && typed() == 3, "and right after a Tab that goes to another field")
        expect(type("", until: 0) == 0, "an empty text is checked too")

        Input.type("a") { _ in }
        _ = Input.key("cmd+s")
        expect(sent.allSatisfy { $0.getIntegerValueField(.eventSourceUserData) == Input.mark }, "every event carries the mark")
        for name in ["US", "French", "German"] {
            for chord in ["cmd+a", "cmd+s", "cmd+z"] {
                let got = meaning(chord, name)
                expect(got == chord, "\(chord) on the \(name) layout is \(got)")
            }
        }
        for sign in ["=", "+"] {
            let got = meaning(sign, "US")
            expect(got == sign, "the key \(sign) on the US layout is \(got)")
        }
        keys()
        sent = []
        expect(!Input.key("cmd+nothing") && sent.isEmpty, "an unknown key sends nothing")
        expect(meaning("_", "US") == "_" && meaning("cmd+_", "US") == meaning("cmd+-", "US") && press("cmd+_", "US")?.flags.contains(.maskShift) == true, "the sign _ is shift and the key it is on")
        expect(press("page_down", "US") != nil && press("back_space", "US") != nil, "and a name may be written with one")

        // CU-004: Tab sends kVK_Tab (48) and triggers onBoundary before next char
        sent = []
        var boundaries = 0
        Input.type("a\tb\nc\t", onBoundary: { boundaries += 1 }) { _ in }
        let downCodes = sent.filter { $0.type == .keyDown }.map { $0.getIntegerValueField(.keyboardEventKeycode) }
        expect(downCodes.count == 6 && downCodes[1] == Int64(kVK_Tab) && downCodes[3] == Int64(kVK_Return) && downCodes[5] == Int64(kVK_Tab), "Tab sends kVK_Tab and Return sends kVK_Return in type()")
        expect(boundaries == 2, "onBoundary fires after Return/Tab when more chars follow (not after trailing Tab)")

        // CU-015: dead keys, single uppercase chars, empty layout Data
        for deadLayout in ["German", "French", "Spanish"] where layouts[deadLayout] != nil {
            let e = press("cmd+`", deadLayout)
            expect(e != nil && gives(e!, deadLayout, dead: true) == "`", "dead-key shortcut cmd+` resolves on \(deadLayout) layout")
        }
        let upperA = press("A", "US"), upperZ = press("Z", "US"), cmdUpperA = press("Cmd+A", "US")
        expect(upperA?.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_A) && upperA?.flags.contains(.maskShift) == true, "single uppercase A adds shift")
        expect(upperZ?.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_Z) && upperZ?.flags.contains(.maskShift) == true, "single uppercase Z adds shift")
        expect(cmdUpperA?.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_A) && cmdUpperA?.flags.contains(.maskCommand) == true && cmdUpperA?.flags.contains(.maskShift) == false, "Cmd+A keeps cmd without adding spurious shift")
        expect(text(press("A", "Hebrew")) == "A" && press("A", "Hebrew")?.flags.contains(.maskShift) == true, "single uppercase A on Hebrew sends shift + A")
        expect(press("RETURN", "US")?.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Return) && press("F15", "US")?.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_F15), "named keys stay case-insensitive and F13-F20 work")
        Input.layout = { Data() }
        sent = []
        expect(Input.key("cmd+a") && sent.first?.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_A), "empty layout Data falls back cleanly without crashing")

        // New primitives: modifier-click, hover, repeat/hold_ms, postToPid, layout cache invalidation
        Input.layout = { layouts["US"]! }
        sent = []
        Input.click(p, "left", 1, modifiers: [.maskCommand, .maskShift])
        expect(sent[1].flags.contains(.maskCommand) && sent[1].flags.contains(.maskShift), "modifier-click attaches modifier flags")
        sent = []
        Input.hover(p)
        expect(kinds() == [.mouseMoved] && sent[0].location == p, "hover moves pointer without restoring")
        sent = []
        expect(Input.key("a", repeat: 3, holdMs: 5) && sent.filter { $0.type == .keyDown }.count == 3, "repeat sends 3 keydowns with holdMs")
        var bgSent: [(pid_t, CGEventType)] = []
        Input.postToPid = { bgSent.append(($0, $1.type)) }
        sent = []
        expect(Input.key("cmd+s", pid: 4242) && sent.isEmpty && bgSent.map(\.0) == [4242, 4242], "key with pid dispatches via postToPid")
        bgSent = []
        Input.click(p, "left", 1, pid: 4242)
        expect(sent.isEmpty && bgSent.map(\.1) == [.leftMouseDown, .leftMouseUp], "click with pid dispatches via postToPid without borrowing cursor")
        bgSent = []
        Input.scroll(p, 0, 100, pid: 4242)
        expect(sent.isEmpty && !bgSent.isEmpty && bgSent.allSatisfy { $0.0 == 4242 && $0.1 == .scrollWheel }, "scroll with pid dispatches via postToPid")
        expect(Input.flags(for: ["cmd", "shift"]) == [.maskCommand, .maskShift] && Input.flags(for: ["bogus"]) == nil, "flags(for:) parses valid modifiers and rejects unknown ones")
        Input.invalidateLayoutCache()
        if failed { exit(1) }
    }

    static func keys() {
        // What a person presses, by the name the key has on a US keyboard.
        let same = [("c", kVK_ANSI_C), ("q", kVK_ANSI_Q), ("w", kVK_ANSI_W), ("/", kVK_ANSI_Slash), ("1", kVK_ANSI_1)].flatMap { [("cmd+" + $0, $1, false), ("ctrl+" + $0, $1, false)] } + [("cmd++", kVK_ANSI_Equal, true), ("alt+q", kVK_ANSI_Q, false)]
        let plus = [("cmd++", kVK_ANSI_Equal, true), ("ctrl++", kVK_ANSI_Equal, true)]
        for (name, chords) in [
            ("US", same), ("Hebrew", same), ("Arabic", same), ("Russian", same), ("DVORAK-QWERTYCMD", same.dropLast() + [("c", kVK_ANSI_I, false)]),
            ("Dvorak", [("cmd+c", kVK_ANSI_I, false), ("ctrl+c", kVK_ANSI_I, false), ("cmd+1", kVK_ANSI_1, false)]), ("Dvorak-Left", [("cmd+1", kVK_ANSI_Equal, false)]),
            ("French", [("cmd+q", kVK_ANSI_A, false), ("ctrl+a", kVK_ANSI_Q, false), ("cmd+m", kVK_ANSI_Semicolon, false), ("cmd+.", kVK_ANSI_Comma, true), ("1", kVK_ANSI_1, true), ("shift+1", kVK_ANSI_1, true), ("cmd+1", kVK_ANSI_1, false), ("ctrl+1", kVK_ANSI_1, false), ("alt+1", kVK_ANSI_1, false), ("cmd+shift+4", kVK_ANSI_4, true)]),
            ("2SetHangul", plus), ("Estonian", plus), ("InuttitutNunavik", plus), ("Brazilian-ABNT2", [("cmd+/", kVK_JIS_Underscore, false)]),
            ("German", [("cmd+y", kVK_ANSI_Z, false), ("cmd+-", kVK_ANSI_Slash, false), ("cmd+/", kVK_ANSI_7, true), ("cmd+shift+z", kVK_ANSI_Y, true), ("cmd+\u{F6}", kVK_ANSI_Semicolon, false)]),
        ] as [(String, [(String, Int, Bool)])] {
            let wrong = chords.filter { chord, code, shift in
                let e = press(chord, name)
                return e?.getIntegerValueField(.keyboardEventKeycode) != Int64(code) || e?.flags.contains(.maskShift) != shift
            }
            expect(wrong.isEmpty, "shortcuts and keys on the \(name) layout are where a person finds them \(wrong.map(\.0))")
        }
        expect(text(press("a", "Hebrew")) == "a" && text(press("shift+a", "Hebrew")) == "A" && text(press("1", "Arabic")) == "1", "a key alone that the layout does not have takes its character along")
        expect(press("cmd+]", "German") == nil && press("cmd+[", "Turkish-Standard") == nil && press("\u{F6}", "US") == nil, "a shortcut that would become another one is refused")

        let signs = "abcdefghijklmnopqrstuvwxyz0123456789[]-=+,./;'`\\".map(String.init)
        var wrong: [String] = [], refused: [String] = [], apart: [String] = []
        for name in layouts.keys.sorted() {
            // Every character that a key gives, but those that wait for another key.
            let there = Set([[], .maskShift, .maskCommand, [.maskCommand, .maskShift]].flatMap { (flags: CGEventFlags) in
                (Array(0...50) + [kVK_JIS_Yen, kVK_JIS_Underscore]).map { code in
                    let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
                    e.flags = flags
                    return gives(e, name, dead: false)
                }
            })
            for c in signs {
                let e = press("cmd+" + c, name), other = press("ctrl+" + c, name)
                if e?.getIntegerValueField(.keyboardEventKeycode) != other?.getIntegerValueField(.keyboardEventKeycode) || e?.flags.contains(.maskShift) != other?.flags.contains(.maskShift) { apart.append("\(name) \(c)") }
                guard let e else {
                    if there.contains(c) { refused.append("\(name) cmd+\(c)") }
                    continue
                }
                let seen = [gives(e, name), gives(e, name, ignoring: true)], digit = ("0"..."9").contains(c)
                e.flags.insert(.maskShift)
                // With cmd, apps are told = for + on a US layout too.
                if !seen.contains(c), !(c == "+" && seen.contains("=")), seen.contains(where: signs.contains), !(digit && gives(e, name, ignoring: true) == c) { wrong.append("\(name) cmd+\(c) is \(seen)") }
            }
        }
        expect(layouts.count > 100 && wrong.isEmpty, "on none of the \(layouts.count) layouts does a letter or a sign with cmd become another shortcut, and a number is its number key \(wrong.prefix(9))")
        expect(refused == ["Tifinagh-AZERTY cmd+\\"], "what is refused is not on the layout, but for one sign whose key is another shortcut there \(refused.count): \(refused.prefix(30))")
        expect(apart.isEmpty, "ctrl takes the same keys as cmd \(apart.prefix(9))")

        var there: Data?
        let here = asked()
        Thread.detachNewThread {
            there = asked()
            DispatchQueue.main.async { CFRunLoopStop(CFRunLoopGetMain()) }
        }
        CFRunLoopRunInMode(.defaultMode, 5, false)
        expect(here != nil && there == here, "the layout in use can be asked for on any thread")

        // CANCEL-04: Input.key interrupts mid-hold on stopped() and still emits balanced keyUp
        do {
            let prevPost = Input.post
            defer { Input.post = prevPost }
            var events: [CGEventType] = []
            Input.post = { events.append($0.type) }
            var stopNow = false
            let t0 = Date()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { stopNow = true }
            _ = Input.key("a", repeat: 20, holdMs: 2000, stopped: { stopNow })
            let elapsed = Date().timeIntervalSince(t0)
            expect(elapsed < 0.5 && events.count == 2 && events[0] == .keyDown && events[1] == .keyUp,
                   "CANCEL-04: Input.key stops quickly on cancellation and emits balanced keyDown/keyUp (\(Int(elapsed * 1000))ms, events=\(events.count))")
        }
    }
}
