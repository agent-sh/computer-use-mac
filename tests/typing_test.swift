// Built with Sources/Typing.swift by tests/run.sh.
import Darwin

func f(_ i: Int, _ page: Bool, _ y: Double, _ focused: Bool = false, password: Bool = false) -> Field { Field(index: i, inPage: page, focused: focused, password: password, y: y) }
func expect(_ got: [String: Any]?, _ target: Int?, _ bar: Int?, _ what: String) {
    let ok = got?["target"] as? Int == target && got?["address_bar"] as? Int == bar
    print(ok ? "ok  " : "FAIL", what)
    if !ok { failed = true }
}
var failed = false

@main enum Run {
    static func main() {
        expect(typing([f(0, false, 40, true), f(1, true, 200)], page: true, browser: true, whole: true), 1, 0, "the only page field wins over the address bar")
        expect(typing([f(0, false, 40), f(1, true, 200)], page: true, browser: true, whole: true), 1, 0, "also when nothing is in use")
        expect(typing([f(0, false, 40, true), f(1, true, 200), f(2, true, 300)], page: true, browser: true, whole: true), nil, 0, "several page fields leave the choice open")
        expect(typing([f(0, false, 40), f(1, true, 200), f(2, true, 300, true)], page: true, browser: true, whole: true), 2, 0, "a field in use keeps the text")
        expect(typing([f(0, false, 40), f(1, false, 95, true), f(2, true, 300)], page: true, browser: true, whole: true), 1, 0, "a find bar is not the address bar")
        expect(typing([f(0, false, 40, true), f(1, true, 200)], page: true, browser: false, whole: true), 0, nil, "other apps have no address bar")
        expect(typing([f(0, false, 40, true)], page: true, browser: true, whole: true), nil, 0, "the address bar is never the target")
        let far = Field(index: 2, inPage: true, focused: false, password: false, y: 9000, shown: false)
        expect(typing([f(0, false, 40, true), f(1, true, 200), far], page: true, browser: true, whole: true), 1, 0, "a field out of sight does not count")
        expect(typing([f(0, false, 40, true), far], page: true, browser: true, whole: true), nil, 0, "nor is it the target when it is the only one")
        expect(typing([f(0, false, 40, true)], page: false, browser: true, whole: true), nil, nil, "a browser without a page names no target")
        expect(typing([f(0, false, 40, true)], page: false, browser: false, whole: true), 0, nil, "another app without a page does")
        expect(typing([f(0, false, 40, true), f(1, true, 200)], page: true, browser: true, whole: false), nil, 0, "an unread rest leaves the choice open")
        expect(typing([f(0, false, 40, true), f(1, true, 200, password: true)], page: true, browser: true, whole: true), nil, 0, "nor is an unused password field")
        if failed { exit(1) }
    }
}
