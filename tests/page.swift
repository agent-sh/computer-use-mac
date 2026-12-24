// A long web page in a window beyond the edge of every screen, for tests/page.py. It never takes the focus.
import AppKit
import WebKit

final class Ready: NSObject, WKNavigationDelegate {
    let window: NSWindow
    init(_ window: NSWindow) { self.window = window }
    func webView(_ view: WKWebView, didFinish _: WKNavigation!) { print(window.windowNumber); fflush(stdout) }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let window = NSWindow(contentRect: NSRect(x: -30000, y: 200, width: 900, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700)), ready = Ready(window)
view.navigationDelegate = ready
window.contentView = view
let rows = (1...1500).map { "<h3>Part \($0)</h3><p>Some words about <a href='#\($0)'>link \($0)</a> and <button>button \($0)</button></p>" }.joined()
view.loadHTMLString("<title>Long</title><h1>Top</h1><input aria-label='Search'><div role=tablist><span role=tab tabindex=0 aria-selected=true>Tab one</span><span role=tab tabindex=0>Tab two</span></div><div role=listbox aria-label=Colors><div role=option tabindex=0>Red</div></div><div role=menu><div role=menuitem tabindex=0>Copy</div><div role=menuitemcheckbox aria-checked=true tabindex=0>Ruler</div></div><div role=tree><div role=treeitem tabindex=0>Folder</div></div><iframe srcdoc=\"<button>Inner</button>\" width=300 height=60></iframe>\(rows)<textarea aria-label='Comment'></textarea><div contenteditable role=textbox aria-label='Editor'><p>one</p><p>two</p></div><input type=password aria-label='Secret'>", baseURL: nil)
window.orderBack(nil)
DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(0) }
app.run()
