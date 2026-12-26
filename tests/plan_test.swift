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
    }

    static func windows() {
        let all: [J] = [
            ["window_id": 7, "pid": 1, "app_id": "com.example.Notes", "title": "Shopping list"],
            ["window_id": 8, "pid": 2, "app_id": "com.example.Mail", "title": "Inbox"],
            ["window_id": 9, "pid": 2, "app_id": "com.example.Mail", "title": "A new list"],
            ["window_id": 10, "pid": 3, "app_id": "org.other.Notes", "title": "Other"],
        ]
        func pick(_ a: J) -> Int? { try? named(a, in: all) }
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
        func shown(_ id: Int, _ layer: Int, _ x: Double, _ y: Double, _ width: Double, _ height: Double, pid: Int = 1) -> J {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowBounds as String: ["X": x, "Y": y, "Width": width, "Height": height]]
        }
        let frame = CGRect(x: 100, y: 100, width: 600, height: 400), it = shown(5, 0, 100, 100, 600, 400)
        func area(_ list: J...) -> CGRect { pictured(frame, id: 5, pid: 1, in: list) }
        expect(area(shown(8, 0, 0, 0, 900, 900, pid: 2), it) == frame, "a picture of a window leaves other apps out")
        expect(area(shown(7, 101, 650, 450, 100, 200), shown(6, 0, 200, 300, 400, 250), it) == CGRect(x: 100, y: 100, width: 650, height: 550), "its sheets and open menus come along")
        expect(area(it, shown(4, 0, 60, 60, 600, 400)) == frame, "another window of the app behind it does not")
    }

    static func batches() {
        var ran: [String] = [], shots = 0
        func tool(_ name: String, _ a: J) -> J {
            ran.append(name + (a["snapshot_id"] as? String ?? ""))
            switch name {
            case "get_app_state":
                shots += 1
                return ["content": [["type": "image", "data": "\(shots)"] as J], "structuredContent": ["snapshot_id": "\(shots)", "accessibility_tree": [1, 2, 3]] as J]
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
}
