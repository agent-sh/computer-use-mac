// Built with Sources/Plan.swift by tests/run.sh.
import CoreGraphics
import Foundation

var failed = false
func expect(_ ok: Bool, _ what: String) {
    print(ok ? "ok  " : "FAIL", what)
    if !ok { failed = true }
}
func why(_ act: () throws -> Any?) -> String? {
    do { _ = try act(); return nil } catch { return (error as? Refused)?.why }
}
func json(_ s: String) -> J { try! JSONSerialization.jsonObject(with: Data(s.utf8)) as! J }

@main enum Run {
    static func main() {
        // An exception from the system ends the process it happens in, so answers() asks a copy of this one.
        if CommandLine.arguments.last == "infinite" {
            NSSetUncaughtExceptionHandler { _ in exit(3) }
            print(text(["id": 7, "value": Double.infinity]))
            return
        }
        arguments()
        windows()
        typed()
        hidden()
        covered()
        screens()
        controls()
        actions()
        places()
        scrolling()
        requests()
        pictures()
        batches()
        answers()
        auditRegressions()
        if failed { exit(1) }
    }

    static func arguments() {
        let props: J = ["n": ["type": "integer"], "x": ["type": "number"], "s": ["type": "string"], "b": ["type": "boolean"], "l": ["type": "array"], "button": ["type": "string", "enum": ["left", "right"]]]
        func bad(_ s: String, needs: [String] = []) -> String? { wrong(json(s), props: props, needs: needs) }
        expect(bad(#"{"n":2,"x":1.5,"s":"a","b":true,"l":[],"button":"Right"}"#) == nil, "good arguments pass")
        expect(bad(#"{"n":1.5}"#) == "n must be an integer.", "a fraction is not an integer")
        expect(bad(#"{"n":true}"#) != nil && bad(#"{"b":1}"#) != nil, "flags and numbers do not mix")
        expect(bad(#"{"button":"side"}"#) == "button must be left, right.", "an unknown choice is refused")
        expect(bad(#"{"z":1}"#) == "Unknown argument: z.", "an unknown argument is refused")
        expect(bad("{}", needs: ["s"]) == "s is missing.", "a missing argument is named")
        expect(bad(#"{"x":1e308}"#) != nil, "overflow-prone numbers are refused")
        let pidSchema: J = ["pid": ["type": "integer"]]
        expect(wrong(["pid": Int(Int32.max) + 1], props: pidSchema, needs: []) != nil, "out-of-range PID is rejected before dispatch")
        expect(wrong(["pid": 42], props: pidSchema, needs: []) == nil, "ordinary PID passes")
        expect(why { try validateClickCount(1) } == nil && why { try validateClickCount(10) } == nil, "click_count 1..10 is accepted")
        expect(why { try validateClickCount(0) } != nil && why { try validateClickCount(-1) } != nil && why { try validateClickCount(11) } != nil, "click_count outside 1..10 is refused")
        expect(why { try validPoint(-30000, 1_000_000) } == nil, "realistic screen coordinates pass")
        expect(why { try validPoint(-1e308, 0) } != nil && why { try validPoint(1_000_001, 0) } != nil && why { try validPoint(Double.nan, 0) } != nil && why { try validPoint(Double.infinity, 0) } != nil, "extreme or non-finite coordinates are refused")
    }

    static func windows() {
        let all: [J] = [
            ["window_id": 7, "pid": 1, "app_id": "com.example.Notes", "title": "Shopping list"],
            ["window_id": 8, "pid": 2, "app_id": "com.example.Mail", "title": "Inbox"],
            ["window_id": 9, "pid": 2, "app_id": "com.example.Mail", "title": "A new list"],
            ["window_id": 10, "pid": 3, "app_id": "org.other.Notes", "title": "Other"],
        ]
        func pick(_ a: J) -> Int? { try? named(a, in: all) }
        func windows(_ includeHidden: Bool) -> [J] {
            includeHidden ? all + [["window_id": 42, "state": "minimized", "title": "Draft"] as J] : all
        }
        func wait(_ query: J) -> Int? {
            (try? windowForWait(query, focused: 7, windows: windows))?["window_id"] as? Int
        }
        expect(wait(["window_id": 42]) == 42 && wait(["title": "Draft"]) == 42, "a minimized window still exists by id and title")
        expect(wait(["window_id": 43]) == nil && wait(["title": "Closed"]) == nil, "absent windows stay absent despite other focused windows")
        expect(wait([:]) == 7, "a window wait without a filter uses the focused window")
        expect(pick(["window_id": 9, "pid": 1]) == 9, "window_id comes first")
        expect(pick(["pid": 1]) == 7, "a pid with one window names it")
        expect(why { try named(["pid": 2], in: all) }?.contains("several windows") == true, "a pid with several does not")
        expect(pick(["app_id": "COM.example.mail"]) == 8 && pick(["app_id": "mail"]) == 8, "an app goes by its id or the end of it")
        expect(why { try named(["app_id": "notes"], in: all) }?.contains("several apps") == true, "an ending of two apps is refused")
        expect(why { try named(["app_id": "x.Mail"], in: all) } != nil, "a dotted id is never cut")
        expect(pick(["title": "LIST"]) == 7 && pick(["window_title": "new"]) == 9, "a part of the title is enough")
        expect((try? named(["title": "other"], in: [["window_id": 6, "title": "Another one"], ["window_id": 5, "title": "On the other hand"]] + all)) == 10, "but a window with exactly that title comes before one that has it inside")
        expect(why { try named(["title": "nothing"], in: all) } != nil, "no match is refused")
        let plain = all + [["window_id": 11, "pid": 4, "app_id": "", "title": "A script"], ["window_id": 12, "pid": 5, "app_id": "", "title": "A game"]] as [J]
        expect((try? named(["app_id": "com.example.Notes"], in: plain)) == 7, "apps without an id do not matter to one that has it")
        expect(why { try named(["app_id": ""], in: plain) }?.contains("app_id is empty") == true, "an empty app_id does not name one of them")
        expect((try? named(["app_id": "", "title": "Inbox"], in: plain)) == 8 && (try? named(["app_id": "", "window_id": 9], in: plain)) == 9 && (try? named(["app_id": "", "pid": 1], in: plain)) == 7, "and does not stand in the way of another name")
        expect(why { try named([:], in: all) } == nil && pick([:]) == nil, "no name is no window")
        expect(why { try hold(7, focused: 7) } == nil && why { try hold(nil, focused: 7) } == nil, "input for the focused window goes out")
        expect(why { try hold(7, focused: 8) }?.contains("Nothing was sent") == true, "input for another window does not")
        expect(why { try hold(7, focused: nil) }?.contains("Nothing was sent") == true, "nor when nothing is focused")
        expect(why { try hold(nil, focused: 7, app: 1, now: 2) }?.contains("Nothing was sent") == true, "text for an app whose window is not known ends when another app takes the focus")
        expect(why { try hold(nil, focused: 7, app: 1, now: 1) } == nil && why { try hold(7, focused: 7, app: 1, now: 2) } == nil, "and goes on in the same app, or in the window it is for")
    }

    static func typed() {
        let no = why { try hold(7, focused: 8) }!
        expect(cut(0, of: 900, no) == no, "a text that was refused at once keeps the reason")
        expect(cut(150, of: 900, no).contains("150 of 900") && !cut(150, of: 900, no).contains("Nothing was sent"), "one that was cut tells how much of it went out")
        expect(cut(150, of: 900, "password field") == "Typed 150 of 900 characters, then stopped: password field", "also when a password field came up")
    }

    static func hidden() {
        let notes: App = (1, "Notes", "com.example.Notes"), own: App = (9, "Own", "com.example.Own")
        expect(leading(notes, before: nil, hidden: own.bundle)?.pid == 1 && leading(own, before: notes, hidden: "")?.pid == 9, "the app in front is the one to read")
        expect(leading(own, before: notes, hidden: own.bundle)?.pid == 1, "the app before the hidden one is still the one to read")
        expect(!taken(front: notes.bundle, keys: notes.bundle, hidden: own.bundle) && !taken(front: notes.bundle, keys: nil, hidden: own.bundle), "another app may have the keys")
        expect(taken(front: own.bundle, keys: own.bundle, hidden: own.bundle) && taken(front: own.bundle, keys: nil, hidden: own.bundle), "the hidden one has them while it is in front")
        expect(taken(front: notes.bundle, keys: own.bundle, hidden: own.bundle), "also in a panel while another app is in front")
        expect(!taken(front: "", keys: "", hidden: "") && !taken(front: nil, keys: nil, hidden: own.bundle), "without a hidden app nothing is held back")
        for meant in [7, nil] {
            expect(why { try hold(meant, focused: nil, hidden: true) }?.contains("Nothing was sent") == true, "then no keys go out, \(meant == nil ? "also when no window is named" : "whatever window they are for")")
        }
    }

    static func covered() {
        let mine = CGRect(x: 100, y: 100, width: 50, height: 50), at = CGPoint(x: 120, y: 120), beside = CGPoint(x: 200, y: 120)
        func refused(_ hidden: String, _ places: CGPoint...) -> Bool { why { try avoid(hidden, at: places) { mine.contains($0) ? "com.example.Own" : nil } }?.contains("Nothing was sent") == true }
        expect(refused("com.example.Own", at) && refused("com.example.Own", beside, at), "the pointer does not go where the hidden app has a window, nor drag there")
        expect(!refused("com.example.Own", beside) && !refused("com.example.Other", at) && !refused("", at), "it goes everywhere else")

        // CU-019: verifyHit for window-targeted pointer clicks
        let targetFrame = CGRect(x: 100, y: 100, width: 600, height: 400)
        let directHit = Hit(windowID: 50, pid: 10, bundle: "com.example.App", layer: 0, bounds: targetFrame)
        let menuHit = Hit(windowID: 51, pid: 10, bundle: "com.example.App", layer: 101, bounds: CGRect(x: 100, y: 24, width: 200, height: 300))
        let popoverHit = Hit(windowID: 52, pid: 10, bundle: "com.example.App", layer: 3, bounds: CGRect(x: 50, y: 50, width: 100, height: 100))
        let sheetHit = Hit(windowID: 53, pid: 10, bundle: "com.example.App", layer: 0, bounds: CGRect(x: 200, y: 150, width: 300, height: 200))
        let distantSameApp = Hit(windowID: 54, pid: 10, bundle: "com.example.App", layer: 0, bounds: CGRect(x: 900, y: 100, width: 300, height: 200))
        let otherApp = Hit(windowID: 60, pid: 99, bundle: "com.apple.notificationcenterui", layer: 20, bounds: CGRect(x: 500, y: 100, width: 300, height: 80))
        expect(why { try verifyHit([at], targetWindow: 50, targetPID: 10, targetFrame: targetFrame) { _ in directHit } } == nil, "hitting the target window is allowed")
        expect(why { try verifyHit([at], targetWindow: 50, targetPID: 10, targetFrame: targetFrame) { _ in menuHit } } == nil, "hitting a same-PID menu overlay is allowed")
        expect(why { try verifyHit([at], targetWindow: 50, targetPID: 10, targetFrame: targetFrame) { _ in popoverHit } } == nil, "hitting a same-PID layer-3 popover is allowed")
        expect(why { try verifyHit([at], targetWindow: 50, targetPID: 10, targetFrame: targetFrame) { _ in sheetHit } } == nil, "hitting an intersecting same-PID sheet is allowed")
        expect(why { try verifyHit([at], targetWindow: 50, targetPID: 10, targetFrame: targetFrame) { _ in distantSameApp } }?.contains("Nothing was sent") == true, "hitting an unrelated distant window of the same app is refused")
        expect(why { try verifyHit([at], targetWindow: 50, targetPID: 10, targetFrame: targetFrame) { _ in otherApp } }?.contains("Nothing was sent") == true, "hitting an occluding other-app window is refused")
        expect(why { try verifyHit([at], targetWindow: 50, targetPID: 10, targetFrame: targetFrame) { _ in nil } }?.contains("Nothing was sent") == true, "hitting empty space outside the target window is refused")

        // CU-002, CU-003, CU-011: password managers, allowedInSecret, Chromium bundles
        for pm in ["com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop", "org.keepassxc.keepassxc", "com.apple.keychainaccess", "com.apple.Passwords", "com.apple.SecurityAgent"] {
            expect(isPasswordManager(pm), "password manager denied: \(pm)")
        }
        expect(!isPasswordManager("com.apple.Safari") && !isPasswordManager(""), "regular apps are not password managers")
        for okKey in ["escape", "Escape", "esc", "tab", "Tab", "shift+tab", "Shift+Tab"] {
            expect(allowedInSecret(key: okKey), "safe exit key allowed in secret field: \(okKey)")
        }
        for badKey in ["a", "A", "1", "space", "return", "enter", "cmd+v", "cmd+shift+v", "cmd+option+shift+v", "cmd+alt+shift+v", "ctrl+v", "cmd+tab", "cmd+a", "+"] {
            expect(!allowedInSecret(key: badKey), "typing/paste key refused in secret field: \(badKey)")
        }
        for cb in ["com.google.Chrome", "com.google.Chrome.canary", "com.google.Chrome.beta", "org.chromium.Chromium", "com.brave.Browser", "com.brave.Browser.beta", "com.microsoft.edgemac", "com.microsoft.edgemac.Dev", "company.thebrowser.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "ai.perplexity.comet", "com.openai.atlas", "com.github.Electron"] {
            expect(isChromiumBundle(cb) && isBrowserBundle(cb), "chromium bundle recognized: \(cb)")
        }
        expect(!isChromiumBundle("com.apple.Safari") && isBrowserBundle("com.apple.Safari") && isBrowserBundle("org.mozilla.firefox"), "non-chromium browsers recognized")
    }

    static func screens() {
        let side = [CGRect(x: 1000, y: 0, width: 1000, height: 800), CGRect(x: 0, y: 100, width: 1000, height: 800), CGRect(x: 0, y: 900, width: 1000, height: 800)]
        expect(reading(side) == [1, 0, 2], "screens side by side go left to right, then the row below")
    }

    static func controls() {
        let short = fieldText("Dear Ann"), long = fieldText(String(repeating: "a", count: 2001))
        expect(short["content"] as? String == "Dear Ann" && !isTrue(short["truncated"]), "a short text comes whole")
        expect((long["content"] as? String)?.count == 2001 || (isTrue(long["truncated"]) && long["character_count"] as? Int == 2001), "a longer one comes whole too, or says that it is cut and how long it is")
        let value = "Dear Ann" + String(repeating: "a", count: 3000), all = fieldText(value, full: true)
        expect(all["content"] as? String == value && !isTrue(all["truncated"]), "all of it comes when asked for")
        expect((fieldText(value)["content"] as? String).map { value.hasSuffix($0) && $0.count == 2000 } == true, "or else its end")
        var texts = Texts()
        expect(texts.show(4, "Dear Ann", full: false)["content"] as? String == "Dear Ann" && isTrue(texts.show(5, value, full: false)["truncated"]) && !isTrue(texts.show(6, value, full: true)["truncated"]), "a snapshot tells them the same way")
        expect(why { try texts.replace(5, with: "a") }?.contains("Nothing was set") == true, "and the one it shows cut is not replaced")
        expect([3, 4, 6].allSatisfy { n in why { try texts.replace(n, with: "a") } == nil }, "while those it shows whole are")
        expect(why { try texts.replace(5, with: "") } == nil && why { try texts.replace(5, with: "a") } != nil, "emptying it is allowed, which by itself changes nothing")
        texts.replaced(5)
        expect(why { try texts.replace(5, with: "a") } == nil, "and once that was read back, so is any other text")
        let tailMeta = texts.showTail(8, tail: String(repeating: "z", count: 2000), total: 50_000)
        expect(isTrue(tailMeta["truncated"]) && tailMeta["character_count"] as? Int == 50_000, "tail read marks huge text truncated")
        expect(why { try texts.replace(8, with: "new") }?.contains("Nothing was set") == true, "and refuses replacing a tail-read field")
        expect(nameText("Send").keys.sorted() == ["name"] && isTrue(nameText(value)["name_truncated"]) && (nameText(value)["name"] as? String)?.count == 200, "a long name says that it is cut too")
        expect(nameText(value, full: true)["name"] as? String == value && nameText(value, full: true)["name_truncated"] == nil, "and comes whole when asked for")
    }

    static func actions() {
        let own = "Name:Archive\nTarget:0x0\nSelector:(null)", all = ["AXShowMenu", "AXPress", own]
        expect(all.map(actionName) == ["show menu", "press", "Archive"], "actions have readable names")
        expect(action(nil, of: all) == "AXPress" && action(nil, of: ["AXRaise"]) == "AXRaise", "press is the default, or else the first")
        expect(action("show_menu", of: all) == "AXShowMenu" && action("AXShowMenu", of: all) == "AXShowMenu", "an action goes by its name")
        expect(action("archive", of: all) == own && action("2", of: all) == own, "also one of the app's own, or by its place")
        expect(action("increment", of: all) == nil && action("3", of: all) == nil && action(nil, of: []) == nil, "what is not offered is not found")
        expect(took(.success, alive: true) && !took(.actionUnsupported, alive: true), "an action is taken or it is not")
        expect(took(.cannotComplete, alive: true), "a late answer is fine")
        expect(!took(.cannotComplete, alive: false), "no answer from an app that has quit is not")
        let short = Process()
        short.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try! short.run()
        short.waitUntilExit()
        expect(runs(getpid()) && runs(1) && !runs(short.processIdentifier) && !runs(0), "a process runs until it has ended")
    }

    static func places() {
        let window = CGRect(x: 100, y: 100, width: 600, height: 400)
        expect(aim(at: CGRect(x: 200, y: 200, width: 100, height: 20), in: window) == CGPoint(x: 250, y: 210), "the pointer goes to the middle of an element in sight")
        expect(aim(at: CGRect(x: 0, y: 0, width: 50, height: 20), in: .infinite) == CGPoint(x: 25, y: 10), "also of a menu, which its window does not clip")
        expect(aim(at: CGRect(x: 100, y: -3000, width: 600, height: 5600), in: window).map(window.contains) == true, "in a text longer than its window, to a place inside the window")
        expect(aim(at: CGRect(x: 200, y: 900, width: 100, height: 20), in: window) == nil, "and nowhere for an element scrolled out of sight")
        expect(aim(at: CGRect(x: 100, y: 100, width: 0, height: 20), in: window) == nil && aim(at: window, in: .null) == nil, "nor for one without a size, or in a view that is gone")
        let strip = CGRect(x: 200, y: 499, width: 100, height: 1)
        expect(aim(at: strip, in: window) == nil, "nor for the strip of one point that Chrome leaves at the edge for an element out of sight")
        expect(aim(at: strip, in: window, least: 1) == CGPoint(x: 250, y: 499.5), "unless the caller knows that the element is that thin")
        let list = CGRect(x: 0, y: 100, width: 200, height: 300), popover = CGRect(x: 190, y: 150, width: 400, height: 80)
        expect(sight(through: [("AXRow", CGRect(x: 0, y: 120, width: 200, height: 20)), ("AXScrollArea", list)], in: window) == list.intersection(window), "a list shows its rows inside its scroll area")
        expect(sight(through: [("AXPopover", popover), ("AXRow", list), ("AXScrollArea", list)], in: window) == popover, "a popover opened from a row lies over the list and may reach beyond the window")
        expect(sight(through: [("AXScrollArea", CGRect(x: 200, y: 160, width: 100, height: 500)), ("AXPopover", popover), ("AXScrollArea", list)], in: window) == CGRect(x: 200, y: 160, width: 100, height: 70), "a scroll area in the popover still counts")
        expect(sight(through: [("AXMenu", popover), ("AXPopUpButton", list), ("AXScrollArea", list)], in: window) == popover, "so does an open menu of a button in a list")
        expect(sight(through: [("AXMenu", popover), ("AXGroup", list), ("AXWebArea", window), ("AXScrollArea", list)], in: window) == list.intersection(window), "but the menu of a web page scrolls with the page")
        expect(sight(through: [("AXMenu", .zero), ("AXPopUpButton", list), ("AXScrollArea", list)], in: window) == window, "a menu that does not tell its place is held to the window")
        expect(sight(through: [("AXMenu", popover), ("AXGroup", list)], in: window, whole: false) == window, "and so is one of which it is not known whether a web page is around it")
        let screens = [CGRect(x: 0, y: 0, width: 400, height: 800), CGRect(x: 400, y: 0, width: 1000, height: 800)]
        expect(aim(at: CGRect(x: 300, y: 0, width: 500, height: 100), in: .infinite, on: screens) == CGPoint(x: 600, y: 50), "of two screens the one with the bigger part counts")
        expect(aim(at: CGRect(x: -500, y: 0, width: 600, height: 100), in: .infinite, on: screens) == CGPoint(x: 50, y: 50), "a part beyond the edge does not count")
    }

    static func scrolling() {
        func far(_ s: String) -> [Double]? { (try? distance(json(s))).map { [$0.dx, $0.dy] } }
        expect(far(#"{"pixels":-240}"#) == [0, -240], "pixels go down when positive")
        expect(far(#"{"direction":"Down"}"#) == [0, 500] && far(#"{"direction":"left","pages":-2}"#) == [-1000, 0], "a page is 500 points, whatever its sign")
        expect(far(#"{"direction":"up","pages":0}"#) == [0, -100], "at least one notch")
        expect(far("{}") == nil && far(#"{"direction":"up","pixels":1}"#) == nil && far(#"{"direction":"up","pages":101}"#) == nil, "no distance, two of them, or too far are refused")
    }

    static func requests() {
        func ask(_ id: String) -> String { #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call"}"# }
        func cancel(_ id: String) -> String { #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(id)}}"# }
        func later(_ act: @escaping () -> Void) { DispatchQueue.global().asyncAfter(deadline: .now() + 0.1, execute: act) }
        var box = Inbox()
        [ask("1"), "not json", ask("2"), ask("3"), cancel("2")].forEach(box.put)
        expect(box.next() == ask("1") && box.next() == "not json" && box.next() == ask("3"), "requests come in their order, without one that was cancelled before it began")
        [cancel("1"), cancel("9"), cancel(#""3""#), #"{"method":"notifications/cancelled"}"#].forEach(box.put)
        expect(!box.stopped && box.ended(), "a cancel for a finished or unknown request, or for none, is ignored")
        later { box.put(ask(#""a""#)) }
        expect(box.next() == ask(#""a""#), "the next one is waited for")
        box.put(cancel(#""a""#))
        expect(box.stopped && !box.ended(), "a cancelled call should end and gets no answer")
        box.put(ask("4"))
        expect(box.next() == ask("4") && !box.stopped && box.ended(), "the one after it is not touched")

        for (how, act) in [("cancel", { box.put(cancel("5")) }), ("closed input", { box.close() })] {
            box = Inbox()
            box.put(ask("5"))
            box.put(ask("6"))
            _ = box.next()
            var ran: [String] = []
            let began = Date()
            later(act)
            let got = try! batch(json(#"{"stop_on_error":false,"steps":[{"tool":"first"},{"sleep_ms":30000},{"tool":"second"},{"tool":"third"}]}"#), pause: box.pause, stopped: { box.stopped }) { ran.append($0 + "\($1.count)"); return [:] }.0
            expect(Date().timeIntervalSince(began) < 5 && ran == ["first0"] && got["ok"] as? Bool == false, "a \(how) ends a batch in its pause, and no later step runs")
            expect(box.ended() == (how != "cancel") && box.next() == ask("6"), "what still waits is taken after a \(how)")
        }
        expect(box.stopped && box.next() == nil, "a closed input is the end")
        let began = Date()
        Inbox().pause(50)
        expect((0.05..<2).contains(Date().timeIntervalSince(began)), "a pause that nobody ends is as long as asked")
    }

    static func pictures() {
        func shown(_ id: Int, _ layer: Int, _ x: Double, _ y: Double, _ width: Double, _ height: Double, pid: Int = 1, alpha: Double = 1) -> J {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: ["X": x, "Y": y, "Width": width, "Height": height]]
        }
        let frame = CGRect(x: 100, y: 100, width: 600, height: 400), it = shown(5, 0, 100, 100, 600, 400)
        func area(_ list: J...) -> CGRect { pictured(frame, id: 5, pid: 1, in: list) }
        expect(area(shown(8, 0, 0, 0, 900, 900, pid: 2), it) == frame, "a picture of a window leaves other apps out")
        expect(area(shown(7, 101, 650, 450, 100, 200), shown(6, 0, 200, 300, 400, 250), it) == CGRect(x: 100, y: 100, width: 650, height: 550), "its sheets and open menus come along")
        expect(area(it, shown(4, 0, 60, 60, 600, 400)) == frame, "another window of the app behind it does not")
        // CU-008 regressions
        expect(area(shown(7, 101, 0, 0, 900, 900)) == frame, "missing target id bails immediately")
        expect(area(shown(9, 3, 0, 0, 400, 300, alpha: 0), it) == frame, "alpha==0 layer-3 helper window is ignored")
        expect(area(shown(10, 3, 0, 0, 0, 0), shown(11, 3, 0, 0, 1, 1), it) == frame, "0x0 and 1x1 tiny windows are ignored")
        expect(area(shown(12, 3, Double.nan, 0, 100, 100), shown(13, 3, 0, Double.infinity, 100, 100), it) == frame, "non-finite window bounds are ignored")
        expect(area(shown(14, 3, 0, 0, 50, 50), it) == frame, "unrelated distant floating layer-3 window (PiP/HUD) is not unioned")
        expect(area(shown(15, 3, 200, 504, 200, 120), it) == CGRect(x: 100, y: 100, width: 600, height: 524), "adjacent layer-3 popover is unioned")
    }

    static func batches() {
        var ran: [String] = [], shots = 0
        func tool(_ name: String, _ a: J) -> J {
            ran.append(name + (a["snapshot_id"] as? String ?? ""))
            switch name {
            case "get_app_state":
                shots += 1
                return ["content": [["type": "image", "data": "\(shots)"] as J], "structuredContent": ["snapshot_id": "\(shots)", "accessibility_tree": [1, 2, 3]] as J]
            case "press_key": return ["structuredContent": ["ok": true, "window_id": 73] as J]
            case "refuse": return ["content": [["type": "text", "text": "no"] as J], "isError": true]
            case "decline": return ["content": [], "structuredContent": ["ok": false, "message": "not offered"] as J]
            default: return ["content": [], "structuredContent": ["ok": true] as J]
            }
        }
        func go(_ s: String) -> (J, [J]) {
            ran = []
            shots = 0
            return try! batch(json(s), pause: { ran.append("sleep \($0)") }, run: tool)
        }
        let targeted = go(#"{"steps":[{"tool":"get_app_state"},{"tool":"press_key","args":{"title":"Notes"}},{"sleep_ms":5}]}"#).0
        expect(targeted["window_id"] as? Int == 73, "post-batch observation uses the last target even after an older snapshot")
        let explicit = go(#"{"steps":[{"tool":"click","args":{"window_id":31}},{"tool":"refuse"}]}"#).0
        expect(explicit["window_id"] as? Int == 31, "an unsuccessful step preserves the last successful window")
        var (got, images) = go(#"{"steps":[{"tool":"click"},{"sleep_ms":5},{"tool":"refuse"},{"tool":"click"}]}"#)
        expect(ran == ["click", "sleep 5", "refuse"], "steps run in order and stop at the first error")
        let results = got["results"] as! [J]
        expect(got["ok"] as? Bool == false && got["completed_steps"] as? Int == 3 && got["total_steps"] as? Int == 4, "the summary counts them")
        expect(results.map { $0["action"] as! String } == ["click", "sleep(5ms)", "refuse"] && results[2]["error"] as? String == "no" && results[2]["ok"] as? Bool == false, "each step has its result")
        (got, _) = go(#"{"steps":[{"tool":"decline"},{"tool":"click"}]}"#)
        expect(ran == ["decline"] && (got["results"] as! [J])[0]["error"] as? String == "not offered", "ok false stops it too")
        (got, _) = go(#"{"stop_on_error":false,"steps":[{"tool":"refuse"},{"tool":"click"}]}"#)
        expect(ran == ["refuse", "click"] && got["ok"] as? Bool == false, "stop_on_error false goes on")
        (got, images) = go(#"{"steps":[{"tool":"get_app_state"},{"tool":"click","args":{"element_index":1}},{"tool":"press_key"},{"tool":"get_app_state"},{"tool":"click","args":{"element_index":1,"snapshot_id":"9"}},{"tool":"get_app_state"}]}"#)
        expect(ran == ["get_app_state", "click1", "press_key", "get_app_state", "click9", "get_app_state"], "elements get the latest snapshot unless they name one")
        let trees = (got["results"] as! [J]).map { $0["result"] as! J }
        expect(trees[0]["accessibility_tree"] == nil && trees[0]["accessibility_tree_omitted_nodes"] as? Int == 3 && trees[5]["accessibility_tree"] != nil && got["snapshot_id"] as? String == "3", "only the last tree is whole")
        expect(images.map { $0["data"] as! String } == ["2", "3"], "the last two pictures come along")
        (got, _) = go(#"{"steps":[{"tool":"run_batch"}]}"#)
        expect(ran.isEmpty && got["ok"] as? Bool == false, "a batch cannot run a batch")
        (got, _) = go(#"{"steps":[{"tool":"click","sleep_ms":1}]}"#)
        expect(ran.isEmpty && got["ok"] as? Bool == false, "a step is a tool or a pause")
        for s in [#"{"steps":[]}"#, #"{"steps":[1]}"#, #"{"steps":[{"tool":"click"},{"tool":"click","args":"x"}]}"#] {
            expect(why { try batch(json(s), pause: { _ in }, run: tool) } != nil && ran.isEmpty, "malformed steps run nothing: \(s)")
        }
        // CU-020 regressions: NSNull in auto_snapshot_id, rolling 2-image cap, cancelled final sleep_ms
        (got, _) = go(#"{"steps":[{"tool":"get_app_state"},{"tool":"list_windows","args":{"element_index":null}},{"tool":"click","args":{"element_index":2,"snapshot_id":null}}]}"#)
        expect(ran == ["get_app_state", "list_windows", "click1"], "NSNull element_index does not inject snapshot_id, while NSNull snapshot_id gets latest")
        var cancelledSleep = false
        let (sleepRes, _) = try! batch(json(#"{"steps":[{"sleep_ms":1000}]}"#), pause: { _ in cancelledSleep = true }, stopped: { cancelledSleep }, run: tool)
        let sleepStep = (sleepRes["results"] as! [J])[0]
        expect(sleepRes["ok"] as? Bool == false && sleepStep["ok"] as? Bool == false, "cancelled final sleep_ms step marks ok false")
        (got, images) = go(#"{"steps":[{"tool":"get_app_state"},{"tool":"get_app_state"},{"tool":"get_app_state"},{"tool":"get_app_state"},{"tool":"get_app_state"}]}"#)
        expect(images.map { $0["data"] as! String } == ["4", "5"], "rolling 2-image cap keeps only the last two images")
    }

    static func answers() {
        func id(_ s: String) -> Int? { (try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? J)?["id"] as? Int }
        expect(id(text(["id": 7, "title": "a\u{1F600}"])) == 7, "an answer goes out with its id")
        expect(id(text(["id": 7, "title": NSString(characters: [0x61, 0xD83D], length: 2) as String])) == 7, "also when a title is cut inside an emoji")
        let copy = Process(), out = Pipe()
        copy.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        copy.arguments = ["infinite"]
        copy.standardOutput = out
        try! copy.run()
        let said = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        copy.waitUntilExit()
        expect(copy.terminationStatus == 0 && id(said) == 7, "and when a value is infinite, which must not end the server")
        if copy.terminationStatus == 0 {
            let got = json(text(["ok": true, "n": 2, "all": [["title": NSString(characters: [0x61, 0xD83D], length: 2) as String, "value": Double.nan, "next": "b"] as J]]))
            let one = (got["all"] as? [J])?.first
            expect(one?["title"] as? String == "a\u{FFFD}" && one?["value"] is NSNull && one?["next"] as? String == "b" && got["ok"] as? Bool == true && got["n"] as? Int == 2, "only what JSON cannot hold is replaced")
        }

        func error(_ line: String) -> J? { unread(line).flatMap { ($0["error"] as? J)?["code"] as? Int == -32700 ? $0 : nil } }
        expect(error(#"{"id":7,"method":"ping","params":{"t":"\ud83d"}}"#)?["id"] as? Int == 7, "a request with half an emoji is told so")
        expect(error(#"{"method":"ping","params":{"t":[1e999]},"id":"a"}"#)?["id"] as? String == "a", "also one with a number that is too big")
        expect(error(#"{"id":7,"method":"#)?["id"] is NSNull && error("hello")?["id"] is NSNull, "a line that has no id to be found gets none")
        expect(["[]", #"[{"id":7,"method":"ping"}]"#, "7"].allSatisfy { (unread($0)?["error"] as? J)?["code"] as? Int == -32600 && unread($0)?["id"] is NSNull }, "JSON that is not one request is told so")
        expect(unread(#"{"method":"notifications/cancelled","params":{"reason":"\ud83d"}}"#) == nil && unread(" ") == nil, "a notification and an empty line get no answer")
    }

    static func auditRegressions() {
        // SEC-001: parser differential on duplicate/leading '+' and cmd+alt+shift+esc
        for chord in ["cmd++ctrl+q", "+cmd+shift+q", "cmd++shift+alt+q", "cmd++alt+esc", "cmd+alt+shift+esc"] {
            expect(isDangerousSystemChord(chord), "SEC-001: dangerous system chord blocked: \(chord)")
        }

        // SEC-006: case-insensitive COMPUTER_USE_MAC_HIDE in leading, taken, avoid
        let safari: App = (10, "Safari", "com.apple.Safari")
        let notes: App = (11, "Notes", "com.apple.Notes")
        expect(leading(safari, before: notes, hidden: "com.apple.safari")?.pid == 11, "SEC-006: leading compares hidden case-insensitively")
        expect(taken(front: "com.apple.Safari", keys: nil, hidden: "com.apple.safari"), "SEC-006: taken compares front case-insensitively")
        expect(taken(front: nil, keys: "com.apple.Safari", hidden: "COM.APPLE.SAFARI"), "SEC-006: taken compares keys case-insensitively")
        expect(why { try avoid("com.apple.safari", at: [CGPoint(x: 10, y: 10)], owner: { _ in "com.apple.Safari" }) } != nil, "SEC-006: avoid compares owner case-insensitively")

        // F06: verifyHit allows global menu bar and XPC Open/Save panels while blocking other apps
        let targetFrame = CGRect(x: 100, y: 100, width: 400, height: 300)
        let menuBarHit = Hit(windowID: 1, pid: 1, bundle: "", layer: Int(CGWindowLevelForKey(.mainMenuWindow)), bounds: CGRect(x: 0, y: 0, width: 1440, height: 24), ownerName: "Window Server")
        let xpcPanelHit = Hit(windowID: 2, pid: 888, bundle: "com.apple.appkit.xpc.openAndSavePanelService", layer: 0, bounds: CGRect(x: 150, y: 150, width: 300, height: 200))
        expect(why { try verifyHit([CGPoint(x: 120, y: 12)], targetWindow: 50, targetPID: 10, targetFrame: targetFrame) { _ in menuBarHit } } == nil, "F06: verifyHit allows focused app menu bar")
        expect(why { try verifyHit([CGPoint(x: 200, y: 200)], targetWindow: 50, targetPID: 10, targetFrame: targetFrame) { _ in xpcPanelHit } } == nil, "F06: verifyHit allows XPC Open/Save panel")

        // AUDIT-004: nested object schema validation in wrong()
        let rectSchema: J = [
            "type": "object",
            "properties": ["x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"]] as J,
            "required": ["x", "y", "width", "height"],
            "additionalProperties": false,
        ]
        let rectProps: J = ["region": rectSchema]
        expect(wrong(json(#"{"region":{"x":1,"y":2,"width":10,"height":20}}"#), props: rectProps, needs: []) == nil, "AUDIT-004: valid nested rect passes")
        expect(wrong(json(#"{"region":{"x":true,"y":2,"width":10,"height":20}}"#), props: rectProps, needs: []) != nil, "AUDIT-004: boolean in nested rect rejected")
        expect(wrong(json(#"{"region":{"x":1,"y":2,"width":10,"height":20,"extra":5}}"#), props: rectProps, needs: []) != nil, "AUDIT-004: extra key in nested rect rejected")
        expect(wrong(json(#"{"region":{"x":1,"y":2,"width":10}}"#), props: rectProps, needs: []) != nil, "AUDIT-004: missing required key in nested rect rejected")

        // CANCEL-01 / CANCEL-03 / SEC-020: Inbox cancellation semantics
        do {
            let box = Inbox()
            // Escape while idle must NOT poison future calls.
            box.cancelRunning()
            expect(!box.stopped, "CANCEL-01: cancelRunning while idle does not poison Inbox.stopped")

            // Stdio call interrupted by Escape still returns true from ended() so reply is not dropped.
            box.put(#"{"jsonrpc":"2.0","id":42,"method":"tools/call"}"#)
            expect(box.next() != nil, "CANCEL-01: stdio next() dequeues call")
            var woke = false
            box.onCancel = { woke = true }
            box.cancelRunning()
            expect(box.stopped && woke, "CANCEL-01: cancelRunning stops active stdio call and invokes onCancel")
            expect(box.ended() == true, "CANCEL-01: indicator cancelRunning does NOT suppress stdio JSON-RPC response")
            expect(!box.stopped, "CANCEL-01: ended() resets stopped state")

            // HTTP external call lifecycle + Escape cancel does not brick next HTTP call.
            expect(box.beginExternalCall(id: 100 as NSNumber), "CANCEL-01: HTTP beginExternalCall succeeds")
            box.cancelRunning()
            expect(box.stopped, "CANCEL-01: cancelRunning interrupts active HTTP call")
            _ = box.endExternalCall()
            expect(!box.stopped, "CANCEL-01: endExternalCall clears stopped so subsequent HTTP calls work")

            // HTTP notifications/cancelled cancels active call and pre-queued call.
            expect(box.beginExternalCall(id: 200 as NSNumber), "CANCEL-03: active HTTP call begins")
            box.cancelRequest(200 as NSNumber)
            expect(box.stopped, "CANCEL-03: cancelRequest interrupts active HTTP call")
            expect(box.endExternalCall() == false, "CANCEL-03: client-cancelled HTTP call reports false")
            box.cancelRequest(201 as NSNumber)
            expect(box.beginExternalCall(id: 201 as NSNumber) == false, "CANCEL-03: pre-cancelled HTTP request id is immediately cancelled")
            _ = box.endExternalCall()
        }

        // F22 / F17: batch auto_snapshot_id injects snapshot_id for object_ref, start_element_index, end_element_index
        do {
            var seenShots: [String] = []
            let (_, _) = try! batch(
                json(#"{"steps":[{"tool":"get_app_state"},{"tool":"click","args":{"object_ref":"w1:b[0]"}},{"tool":"drag","args":{"start_element_index":1,"end_element_index":2}}]}"#),
                pause: { _ in },
                run: { tool, args in
                    if tool == "get_app_state" { return ["structuredContent": ["ok": true, "snapshot_id": "s9"] as J] }
                    seenShots.append(args["snapshot_id"] as? String ?? "nil")
                    return ["structuredContent": ["ok": true] as J]
                }
            )
            expect(seenShots == ["s9", "s9"], "F22/F17: run_batch auto_snapshot_id injects for object_ref and drag element indices")
        }
    }
}
