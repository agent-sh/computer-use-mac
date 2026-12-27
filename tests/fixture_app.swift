// Self-contained .accessory AppKit test fixture for live_e2e.py and bench.py.
// Runs without stealing focus (orderBack), exposes native AppKit controls, an AX-blind
// custom-drawn OCR canvas, a menu bar ("File > Trigger Action"), an NSPopover extending
// past the window edge, a bottom-edge NSPopUpButton, and a tall NSScrollView.
import AppKit
import Foundation

final class ReadOnlyTextField: NSTextField {
    override func accessibilityRole() -> NSAccessibility.Role? {
        .textField
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class OCRCanvasView: NSView {
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityLabel() -> String? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()

        NSColor.black.setStroke()
        let border = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
        border.lineWidth = 2
        border.stroke()

        let attrs1: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 22, weight: .bold),
            .foregroundColor: NSColor.black,
        ]
        let attrs2: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 18, weight: .semibold),
            .foregroundColor: NSColor.black,
        ]
        NSAttributedString(string: "CANVAS OCR TARGET 4291", attributes: attrs1)
            .draw(at: NSPoint(x: 18, y: bounds.height - 42))
        NSAttributedString(string: "ALPHA BETA GAMMA", attributes: attrs2)
            .draw(at: NSPoint(x: 18, y: 14))
    }
}

// Lossless multi-type clipboard snapshot/restore helpers so E2E tests never clobber user clipboard.
func saveClipboard(to path: String) -> Int32 {
    let pb = NSPasteboard.general
    var serialized: [[String: Data]] = []
    if let items = pb.pasteboardItems {
        for item in items {
            var entry: [String: Data] = [:]
            for t in item.types {
                if let d = item.data(forType: t) {
                    entry[t.rawValue] = d
                }
            }
            if !entry.isEmpty {
                serialized.append(entry)
            }
        }
    }
    do {
        let data = try PropertyListSerialization.data(fromPropertyList: serialized, format: .binary, options: 0)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        _ = chmod(path, 0o600)
        return 0
    } catch {
        fputs("save-clipboard failed: \(error)\n", stderr)
        return 1
    }
}

func restoreClipboard(from path: String) -> Int32 {
    let pb = NSPasteboard.general
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard let serialized = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [[String: Data]] else {
            return 1
        }
        pb.clearContents()
        if !serialized.isEmpty {
            var objects: [NSPasteboardItem] = []
            for entry in serialized {
                let item = NSPasteboardItem()
                for (typeRaw, bytes) in entry {
                    item.setData(bytes, forType: NSPasteboard.PasteboardType(typeRaw))
                }
                objects.append(item)
            }
            pb.writeObjects(objects)
        }
        return 0
    } catch {
        fputs("restore-clipboard failed: \(error)\n", stderr)
        return 1
    }
}

final class NonActivatingWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class FixtureController: NSObject {
    let window: NSWindow
    let statusLabel: NSTextField
    let counterLabel: NSTextField
    let editableField: NSTextField
    let readOnlyField: ReadOnlyTextField
    let passwordField: NSSecureTextField
    let slider: NSSlider
    let popUpButton: NSPopUpButton
    let popoverButton: NSButton
    let canvasView: OCRCanvasView
    var popover: NSPopover?
    var clicks = 0

    override init() {
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let winW: CGFloat = 560
        let winH: CGFloat = 520
        let originX = screenFrame.minX + 80
        let originY = max(screenFrame.minY + 40, screenFrame.maxY - winH - 80)
        let rect = NSRect(x: originX, y: originY, width: winW, height: winH)

        let panel = NonActivatingWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = false
        panel.becomesKeyOnlyIfNeeded = true
        window = panel
        window.title = "CUFixture"
        window.isReleasedWhenClosed = false

        statusLabel = NSTextField(labelWithString: "Status: Ready")
        statusLabel.frame = NSRect(x: 20, y: 478, width: 320, height: 22)

        counterLabel = NSTextField(labelWithString: "Clicks: 0")
        counterLabel.frame = NSRect(x: 360, y: 478, width: 180, height: 22)

        // AX-blind OCR canvas prominently near the top
        canvasView = OCRCanvasView(frame: NSRect(x: 20, y: 382, width: 520, height: 84))

        editableField = NSTextField(string: "initial text")
        editableField.frame = NSRect(x: 20, y: 342, width: 250, height: 24)
        editableField.isEditable = true
        editableField.isSelectable = true
        editableField.setAccessibilityLabel("Editable Field")

        readOnlyField = ReadOnlyTextField(string: "read only value")
        readOnlyField.frame = NSRect(x: 290, y: 342, width: 250, height: 24)
        readOnlyField.isEditable = false
        readOnlyField.isSelectable = true
        readOnlyField.isBezeled = true
        readOnlyField.drawsBackground = true
        readOnlyField.setAccessibilityLabel("ReadOnly Field")

        passwordField = NSSecureTextField(string: "s3cr3t")
        passwordField.frame = NSRect(x: 20, y: 304, width: 250, height: 24)
        passwordField.setAccessibilityLabel("Password Field")

        slider = NSSlider(value: 25, minValue: 0, maxValue: 100, target: nil, action: nil)
        slider.frame = NSRect(x: 290, y: 304, width: 250, height: 24)
        slider.setAccessibilityLabel("Volume Slider")

        popoverButton = NSButton(title: "Show Popover", target: nil, action: nil)
        popoverButton.frame = NSRect(x: 410, y: 258, width: 130, height: 30)

        popUpButton = NSPopUpButton(frame: NSRect(x: 20, y: 12, width: 180, height: 26), pullsDown: false)
        popUpButton.addItems(withTitles: ["Apple", "Banana", "Cherry"])
        popUpButton.setAccessibilityLabel("Fruit Picker")

        super.init()

        let content = NSView(frame: NSRect(x: 0, y: 0, width: winW, height: winH))
        window.contentView = content

        let clickButton = NSButton(title: "Click Me", target: self, action: #selector(handleClickMe))
        clickButton.frame = NSRect(x: 20, y: 258, width: 120, height: 30)

        popoverButton.target = self
        popoverButton.action = #selector(handleShowPopover)

        slider.target = self
        slider.action = #selector(handleSliderChanged)

        // Scrolled NSScrollView with on-screen and off-screen buttons
        let scrollView = NSScrollView(frame: NSRect(x: 20, y: 60, width: 520, height: 180))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        let docView = FlippedView(frame: NSRect(x: 0, y: 0, width: 500, height: 960))

        let topBtn = NSButton(title: "Top Row Button", target: self, action: #selector(handleTopRow))
        topBtn.frame = NSRect(x: 12, y: 12, width: 160, height: 28)
        docView.addSubview(topBtn)

        for idx in 1...12 {
            let lbl = NSTextField(labelWithString: "Scroll Row \(idx)")
            lbl.frame = NSRect(x: 12, y: CGFloat(54 + idx * 54), width: 220, height: 20)
            docView.addSubview(lbl)
        }

        let offBtn = NSButton(title: "Offscreen Button", target: self, action: #selector(handleOffscreen))
        offBtn.frame = NSRect(x: 12, y: 880, width: 180, height: 28)
        docView.addSubview(offBtn)

        scrollView.documentView = docView
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        content.addSubview(statusLabel)
        content.addSubview(counterLabel)
        content.addSubview(canvasView)
        content.addSubview(editableField)
        content.addSubview(readOnlyField)
        content.addSubview(passwordField)
        content.addSubview(slider)
        content.addSubview(clickButton)
        content.addSubview(popoverButton)
        content.addSubview(scrollView)
        content.addSubview(popUpButton)

        installMenuBar()
    }

    private func installMenuBar() {
        let mainMenu = NSMenu(title: "MainMenu")

        let appMenuItem = NSMenuItem(title: "CUFixture", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "CUFixture")
        appMenu.addItem(withTitle: "Quit CUFixture", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let fileMenuItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        let fileMenu = NSMenu(title: "File")
        let triggerItem = NSMenuItem(title: "Trigger Action", action: #selector(handleMenuTrigger), keyEquivalent: "t")
        triggerItem.target = self
        fileMenu.addItem(triggerItem)
        let exportItem = NSMenuItem(title: "Export Report...", action: #selector(handleMenuExport), keyEquivalent: "e")
        exportItem.target = self
        fileMenu.addItem(exportItem)
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        NSApplication.shared.mainMenu = mainMenu
    }

    @objc func handleClickMe() {
        clicks += 1
        counterLabel.stringValue = "Clicks: \(clicks)"
        statusLabel.stringValue = "Status: Clicked \(clicks)"
    }

    @objc func handleSliderChanged() {
        statusLabel.stringValue = "Status: Slider \(Int(slider.doubleValue.rounded()))"
    }

    @objc func handleTopRow() {
        statusLabel.stringValue = "Status: Top Row"
    }

    @objc func handleOffscreen() {
        statusLabel.stringValue = "Status: Offscreen Clicked"
    }

    @objc func handleMenuTrigger() {
        statusLabel.stringValue = "Status: Menu Triggered"
    }

    @objc func handleMenuExport() {
        statusLabel.stringValue = "Status: Export Triggered"
    }

    @objc func handleShowPopover() {
        if let pop = popover, pop.isShown {
            pop.close()
            popover = nil
            statusLabel.stringValue = "Status: Popover Closed"
            return
        }
        let vc = NSViewController()
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 110))
        let lbl = NSTextField(labelWithString: "Popover Active")
        lbl.frame = NSRect(x: 16, y: 68, width: 188, height: 22)
        let btn = NSButton(title: "Popover Confirm", target: self, action: #selector(handlePopoverConfirm))
        btn.frame = NSRect(x: 16, y: 20, width: 150, height: 30)
        v.addSubview(lbl)
        v.addSubview(btn)
        vc.view = v

        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .applicationDefined
        pop.animates = false
        pop.show(relativeTo: popoverButton.bounds, of: popoverButton, preferredEdge: .maxX)
        popover = pop
        statusLabel.stringValue = "Status: Popover Shown"
    }

    @objc func handlePopoverConfirm() {
        statusLabel.stringValue = "Status: Popover Confirmed"
        popover?.close()
        popover = nil
    }

    func emitReady() {
        let frame = window.frame
        let mainH = NSScreen.screens.first?.frame.height ?? 1080
        // Convert AppKit bottom-left frame to global top-left screen points.
        let cgY = mainH - frame.maxY
        let canvasWinRect = canvasView.convert(canvasView.bounds, to: nil)
        let canvasScreenRect = window.convertToScreen(canvasWinRect)
        let canvasCGY = mainH - canvasScreenRect.maxY

        let info: [String: Any] = [
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "window_id": window.windowNumber,
            "title": window.title,
            "bounds": [
                "x": Double(frame.minX),
                "y": Double(cgY),
                "width": Double(frame.width),
                "height": Double(frame.height),
            ],
            "canvas_bounds": [
                "x": Double(canvasScreenRect.minX),
                "y": Double(canvasCGY),
                "width": Double(canvasScreenRect.width),
                "height": Double(canvasScreenRect.height),
            ],
        ]
        if let data = try? JSONSerialization.data(withJSONObject: info),
           let line = String(data: data, encoding: .utf8) {
            print(line)
            fflush(stdout)
        }
    }
}

// MARK: - Entry point

let cliArgs = Array(CommandLine.arguments.dropFirst())
if cliArgs.count == 2 && cliArgs[0] == "--save-clipboard" {
    exit(saveClipboard(to: cliArgs[1]))
}
if cliArgs.count == 2 && cliArgs[0] == "--restore-clipboard" {
    exit(restoreClipboard(from: cliArgs[1]))
}

var timeoutSeconds: Double = 120
var idx = 0
while idx < cliArgs.count {
    if cliArgs[idx] == "--timeout", idx + 1 < cliArgs.count, let v = Double(cliArgs[idx + 1]), v > 0 {
        timeoutSeconds = v
        idx += 2
        continue
    }
    idx += 1
}

let priorFrontmost = NSWorkspace.shared.frontmostApplication
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

signal(SIGTERM, SIG_IGN)
let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termSource.setEventHandler { exit(0) }
termSource.resume()

let controller = FixtureController()
controller.window.orderBack(nil)
controller.window.displayIfNeeded()

DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
    if app.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
        app.deactivate()
        if let prior = priorFrontmost, prior.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            prior.activate(options: [])
        }
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
    controller.emitReady()
}
DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) {
    exit(0)
}

app.run()
