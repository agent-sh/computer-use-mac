// Built with Sources/Input.swift by tests/run.sh. Events are collected here and never sent.
import AppKit

var sent: [CGEvent] = [], failed = false
func expect(_ ok: Bool, _ what: String) {
    print(ok ? "ok  " : "FAIL", what)
    if !ok { failed = true }
}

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
        sent = []
        expect(!Input.key("cmd+nothing") && sent.isEmpty, "an unknown key sends nothing")
        if failed { exit(1) }
    }
}
