// Built with Sources/Plan.swift Sources/MacOS.swift.
import AppKit
import ApplicationServices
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

@main enum Run {
    static func main() {
        menus()
        apps()
        windowActions()
        clipboard()
        diagnostics()
        if failed { exit(1) }
    }

    static func menus() {
        expect(Menus.normalizeTitle("  Export as PDF\u{2026}  ") == "export as pdf...", "normalizeTitle turns Unicode ellipsis into ...")
        expect(Menus.normalizeTitle("Save   As...") == "save as...", "normalizeTitle collapses whitespace and lowercases")

        let fileMenu = ["New Window", "Open\u{2026}", "Export\u{2026}", "Export as PDF\u{2026}", "Save", "Save As\u{2026}", "Close"]
        expect((try? Menus.matchIndex("Save", in: fileMenu)) == 4, "exact match picks Save over Save As")
        expect((try? Menus.matchIndex("Export as PDF...", in: fileMenu)) == 3, "ASCII ... matches Unicode ellipsis")
        expect((try? Menus.matchIndex("Export as PDF\u{2026}", in: fileMenu)) == 3, "Unicode ellipsis matches exact item")
        expect((try? Menus.matchIndex("Export", in: fileMenu)) == 2, "bare title matches Export... over Export as PDF...")
        expect((try? Menus.matchIndex("Export as", in: fileMenu)) == 3, "unambiguous prefix matches Export as PDF...")
        expect((try? Menus.matchIndex("New Win", in: fileMenu)) == 0, "case-insensitive prefix matches New Window")
        expect(why { try Menus.matchIndex("Exp", in: fileMenu) }?.contains("ambiguous") == true, "ambiguous prefix is refused")
        expect(why { try Menus.matchIndex("Print", in: fileMenu) }?.contains("not found") == true, "missing item is refused")
        expect(why { try Menus.matchIndex("   ", in: fileMenu) }?.contains("empty") == true, "empty component is refused")

        // Shortcut decoding: Carbon modifier mask bits (Shift=1, Option=2, Ctrl=4, NoCommand=8).
        expect(Menus.decodeShortcut(cmdChar: "S", modifiers: 0) == "Cmd+S", "modifiers=0 implies Cmd")
        expect(Menus.decodeShortcut(cmdChar: "s", modifiers: 1) == "Cmd+Shift+S", "Shift bit adds Shift")
        expect(Menus.decodeShortcut(cmdChar: "I", modifiers: 2) == "Cmd+Option+I", "Option bit adds Option")
        expect(Menus.decodeShortcut(cmdChar: "F", modifiers: 4) == "Cmd+Ctrl+F", "Ctrl bit adds Ctrl")
        expect(Menus.decodeShortcut(cmdChar: "K", modifiers: 7) == "Cmd+Ctrl+Option+Shift+K", "all modifier bits decode in order")
        expect(Menus.decodeShortcut(cmdChar: "S", modifiers: 8) == "S", "NoCommand bit suppresses Cmd")
        expect(Menus.decodeShortcut(cmdChar: "T", modifiers: 12) == "Ctrl+T", "Ctrl+NoCommand decodes as Ctrl+T")
        expect(Menus.decodeShortcut(cmdChar: " ", modifiers: 0) == "Cmd+Space", "space character decodes as Space")
        expect(Menus.decodeShortcut(cmdChar: nil, modifiers: 0, glyph: 0x0B) == "Cmd+Return", "Return glyph decodes")
        expect(Menus.decodeShortcut(cmdChar: "", modifiers: 12, glyph: 0x02) == "Ctrl+Tab", "Tab glyph with Ctrl+NoCommand decodes")
        expect(Menus.decodeShortcut(cmdChar: nil, modifiers: 8, glyph: 0x1B) == "Escape", "Escape glyph decodes without Cmd")
        expect(Menus.decodeShortcut(cmdChar: nil, modifiers: 8, glyph: 0x73) == "F5", "F5 glyph decodes")
        expect(Menus.decodeShortcut(cmdChar: nil, modifiers: 0, glyph: nil) == nil, "no char and no glyph yields nil")

        // Validation guards.
        expect(why { try Menus.invoke(pid: getpid(), path: []) }?.contains("at least one") == true, "empty menu path is refused")
        expect(why { try Menus.list(pid: -1) }?.contains("not running") == true, "invalid pid is refused in Menus.list")
    }

    static func apps() {
        let finderByName = Apps.resolveURL("Finder")
        let finderByBundle = Apps.resolveURL("com.apple.finder")
        expect(finderByName != nil && finderByName!.lastPathComponent == "Finder.app", "resolveURL finds Finder by name")
        expect(finderByBundle != nil && finderByBundle!.lastPathComponent == "Finder.app", "resolveURL finds Finder by bundle ID")

        let textEditByName = Apps.resolveURL("TextEdit")
        let textEditWithExt = Apps.resolveURL("TextEdit.app")
        let textEditByBundle = Apps.resolveURL("com.apple.TextEdit")
        let textEditByPath = Apps.resolveURL("/System/Applications/TextEdit.app")
        expect(textEditByName != nil && textEditByName!.lastPathComponent == "TextEdit.app", "resolveURL finds TextEdit by name")
        expect(textEditWithExt != nil && textEditWithExt!.lastPathComponent == "TextEdit.app", "resolveURL finds TextEdit.app")
        expect(textEditByBundle != nil && textEditByBundle!.lastPathComponent == "TextEdit.app", "resolveURL finds TextEdit by bundle ID")
        expect(textEditByPath != nil && textEditByPath!.lastPathComponent == "TextEdit.app", "resolveURL finds TextEdit by absolute path")

        expect(Apps.resolveURL("") == nil, "resolveURL returns nil for empty query")
        expect(Apps.resolveURL("NonExistentAppXYZ987654321") == nil, "resolveURL returns nil for missing app")

        // COMPUTER_USE_MAC_HIDE refusal (by bundle ID and by resolved app name).
        expect(why { try Apps.launch(query: "com.apple.TextEdit", hideBundle: "com.apple.TextEdit") }?.contains("COMPUTER_USE_MAC_HIDE") == true, "launch refuses hidden bundle ID")
        expect(why { try Apps.launch(query: "TextEdit", hideBundle: "com.apple.TextEdit") }?.contains("COMPUTER_USE_MAC_HIDE") == true, "launch refuses hidden bundle resolved from app name")
        expect(why { try Apps.launch(query: "   ") } != nil, "launch refuses empty query")

        // openURL validation.
        expect(why { try Apps.openURL("") }?.contains("Invalid URL") == true, "openURL refuses empty URL")
        expect(why { try Apps.openURL("not-a-valid-scheme") }?.contains("Invalid URL") == true, "openURL refuses schemeless URL")

        // quit/hide guards.
        expect(why { try Apps.quit(pid: getpid()) }?.contains("Refusing to terminate") == true, "quit refuses self-termination")
        expect(why { try Apps.quit(pid: 1) }?.contains("Invalid pid") == true, "quit refuses pid 1")
        if let finderApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
            let fpid = finderApp.processIdentifier
            expect(why { try Apps.quit(pid: fpid, startTime: 1) }?.contains("start time") == true, "quit refuses mismatched startTime")
            expect(why { try Apps.quit(pid: fpid, hideBundle: "com.apple.finder") }?.contains("COMPUTER_USE_MAC_HIDE") == true, "quit refuses hidden bundle")
            expect(why { try Apps.hide(pid: fpid, hidden: true, hideBundle: "com.apple.finder") }?.contains("COMPUTER_USE_MAC_HIDE") == true, "hide refuses hidden bundle")
        }
    }

    static func windowActions() {
        // Cocoa-to-CG coordinate conversion across all multi-display arrangements.
        let primaryH: CGFloat = 1080
        // Primary display 1920x1080 with 25pt menu bar at top and 50pt dock at bottom:
        let primaryVisCocoa = CGRect(x: 0, y: 50, width: 1920, height: 1005)
        let primaryVisCG = WindowActions.cocoaToCG(rect: primaryVisCocoa, primaryScreenHeight: primaryH)
        expect(primaryVisCG == CGRect(x: 0, y: 25, width: 1920, height: 1005), "cocoaToCG converts primary display visibleFrame")

        // Secondary display to the left (negative X), 2560x1440, top-aligned with primary, 25pt menu bar:
        let leftVisCocoa = CGRect(x: -2560, y: -360, width: 2560, height: 1415)
        let leftVisCG = WindowActions.cocoaToCG(rect: leftVisCocoa, primaryScreenHeight: primaryH)
        expect(leftVisCG == CGRect(x: -2560, y: 25, width: 2560, height: 1415), "cocoaToCG converts negative-X left display visibleFrame")

        // Secondary display directly above primary (negative Y in CG), 1920x1080, 25pt menu bar:
        let aboveVisCocoa = CGRect(x: 0, y: 1080, width: 1920, height: 1055)
        let aboveVisCG = WindowActions.cocoaToCG(rect: aboveVisCocoa, primaryScreenHeight: primaryH)
        expect(aboveVisCG == CGRect(x: 0, y: -1055, width: 1920, height: 1055), "cocoaToCG converts above-primary negative-Y display")

        // Secondary display directly below primary:
        let belowVisCocoa = CGRect(x: 0, y: -1080, width: 1920, height: 1055)
        let belowVisCG = WindowActions.cocoaToCG(rect: belowVisCocoa, primaryScreenHeight: primaryH)
        expect(belowVisCG == CGRect(x: 0, y: 1105, width: 1920, height: 1055), "cocoaToCG converts below-primary display")

        // Multi-display computeFrame math.
        let current = CGRect(x: 100, y: 100, width: 800, height: 600)
        expect((try? WindowActions.computeFrame(action: "maximize", current: current, visibleFrame: primaryVisCG)) == primaryVisCG, "maximize fills visibleFrame")
        expect((try? WindowActions.computeFrame(action: "tile_left", current: current, visibleFrame: primaryVisCG)) == CGRect(x: 0, y: 25, width: 960, height: 1005), "tile_left on primary")
        expect((try? WindowActions.computeFrame(action: "tile_right", current: current, visibleFrame: primaryVisCG)) == CGRect(x: 960, y: 25, width: 960, height: 1005), "tile_right on primary")

        // Negative-origin monitor tiling and centering.
        expect((try? WindowActions.computeFrame(action: "tile_left", current: current, visibleFrame: leftVisCG)) == CGRect(x: -2560, y: 25, width: 1280, height: 1415), "tile_left on negative-X monitor")
        expect((try? WindowActions.computeFrame(action: "tile_right", current: current, visibleFrame: leftVisCG)) == CGRect(x: -1280, y: 25, width: 1280, height: 1415), "tile_right on negative-X monitor")
        expect((try? WindowActions.computeFrame(action: "maximize", current: current, visibleFrame: aboveVisCG)) == aboveVisCG, "maximize on negative-Y monitor")
        expect((try? WindowActions.computeFrame(action: "center", current: current, visibleFrame: leftVisCG)) == CGRect(x: -1680, y: 432, width: 800, height: 600), "center on negative-X monitor")

        // Odd-width display splits without gap or overlap.
        let oddVis = CGRect(x: -1441, y: 25, width: 1441, height: 875)
        let oddL = try! WindowActions.computeFrame(action: "tile_left", current: current, visibleFrame: oddVis)
        let oddR = try! WindowActions.computeFrame(action: "tile_right", current: current, visibleFrame: oddVis)
        expect(oddL.maxX == oddR.minX && oddL.width + oddR.width == oddVis.width, "odd-width tile_left and tile_right abut with zero gap")

        // Center clamping for oversized or empty current window.
        let huge = CGRect(x: 0, y: 0, width: 4000, height: 3000)
        expect((try? WindowActions.computeFrame(action: "center", current: huge, visibleFrame: primaryVisCG)) == primaryVisCG, "center clamps oversized window to visibleFrame")
        let emptyCentered = try! WindowActions.computeFrame(action: "center", current: .zero, visibleFrame: primaryVisCG)
        expect(emptyCentered.width > 0 && emptyCentered.height > 0 && primaryVisCG.contains(emptyCentered), "center handles zero-sized current rect")

        // set_frame and error validation.
        let custom = CGRect(x: -500, y: -200, width: 640, height: 480)
        expect((try? WindowActions.computeFrame(action: "set_frame", current: current, visibleFrame: primaryVisCG, targetFrame: custom)) == custom, "set_frame accepts negative coordinates")
        expect(why { try WindowActions.computeFrame(action: "set_frame", current: current, visibleFrame: primaryVisCG, targetFrame: nil) } != nil, "set_frame without targetFrame is refused")
        expect(why { try WindowActions.computeFrame(action: "set_frame", current: current, visibleFrame: primaryVisCG, targetFrame: CGRect(x: 0, y: 0, width: 0, height: 100)) } != nil, "set_frame with zero width is refused")
        expect(why { try WindowActions.computeFrame(action: "set_frame", current: current, visibleFrame: primaryVisCG, targetFrame: CGRect(x: 2_000_000, y: 0, width: 100, height: 100)) } != nil, "set_frame with extreme coordinate is refused")
        expect(why { try WindowActions.computeFrame(action: "maximize", current: current, visibleFrame: .zero) } != nil, "invalid visibleFrame is refused")
        expect(why { try WindowActions.computeFrame(action: "minimize", current: current, visibleFrame: primaryVisCG) } != nil, "non-frame action is refused by computeFrame")
    }

    static func clipboard() {
        // Use a private named pasteboard so the user's real NSPasteboard.general is never touched.
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // Basic write / read / clear / truncation / secret block.
        let wrote = try! Clipboard.write("Hello, macOS clipboard!", pasteboard: pb)
        expect(isTrue(wrote["ok"]) && (wrote["character_count"] as? Int) == 23, "Clipboard.write reports character count")
        let readBack = try! Clipboard.read(maxChars: 100, blockedBySecret: false, pasteboard: pb)
        expect((readBack["text"] as? String) == "Hello, macOS clipboard!" && !isTrue(readBack["truncated"]), "Clipboard.read returns written text")

        let truncated = try! Clipboard.read(maxChars: 5, blockedBySecret: false, pasteboard: pb)
        expect((truncated["text"] as? String) == "Hello" && isTrue(truncated["truncated"]) && (truncated["character_count"] as? Int) == 23, "Clipboard.read enforces maxChars truncation")
        expect(why { try Clipboard.read(maxChars: 100, blockedBySecret: true, pasteboard: pb) }?.contains("blocked") == true, "Clipboard.read refuses when blockedBySecret is true")

        _ = Clipboard.clear(pasteboard: pb)
        let afterClear = try! Clipboard.read(maxChars: 100, blockedBySecret: false, pasteboard: pb)
        expect((afterClear["has_text"] as? Bool) == false && (afterClear["text"] as? String) == "", "Clipboard.clear empties pasteboard")

        // Multi-item, multi-representation snapshot & restore via pasteWithRestore.
        let customType = NSPasteboard.PasteboardType("org.example.custom-binary")
        let htmlType = NSPasteboard.PasteboardType.html
        let binaryPayload = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03])
        let htmlPayload = Data("<b>Original</b>".utf8)
        let item1 = NSPasteboardItem()
        item1.setString("Original plain text", forType: .string)
        item1.setData(htmlPayload, forType: htmlType)
        item1.setData(binaryPayload, forType: customType)
        let item2 = NSPasteboardItem()
        item2.setString("Second item", forType: .string)
        pb.clearContents()
        pb.writeObjects([item1, item2])

        var seenDuringPaste: String?
        let pasteRes = try! Clipboard.pasteWithRestore("Temporary paste payload", pasteboard: pb, restoreDelayMs: 0) {
            seenDuringPaste = pb.string(forType: .string)
        }
        expect(seenDuringPaste == "Temporary paste payload", "pasteWithRestore writes temporary text before sendPaste")
        expect(isTrue(pasteRes["restored"]) && (pasteRes["pasteboard_modified_externally"] as? Bool) == false, "pasteWithRestore reports clean restore")

        let restoredItems = pb.pasteboardItems ?? []
        expect(restoredItems.count == 2, "pasteWithRestore restores all pasteboard items")
        expect(restoredItems.first?.string(forType: .string) == "Original plain text", "pasteWithRestore restores item 1 plain text")
        expect(restoredItems.first?.data(forType: htmlType) == htmlPayload, "pasteWithRestore restores item 1 HTML data")
        expect(restoredItems.first?.data(forType: customType) == binaryPayload, "pasteWithRestore restores item 1 custom binary representation")
        expect(restoredItems.last?.string(forType: .string) == "Second item", "pasteWithRestore restores item 2")

        // Restore still happens if sendPaste throws.
        let threw = why {
            try Clipboard.pasteWithRestore("Failing paste", pasteboard: pb, restoreDelayMs: 0) {
                throw Refused("simulated paste failure")
            }
        }
        expect(threw == "simulated paste failure", "pasteWithRestore propagates sendPaste error")
        expect(pb.pasteboardItems?.first?.data(forType: customType) == binaryPayload, "pasteWithRestore restores original pasteboard even when sendPaste throws")

        // External clipboard modification during sendPaste is preserved (never clobbered).
        let extRes = try! Clipboard.pasteWithRestore("Temporary", pasteboard: pb, restoreDelayMs: 0) {
            pb.clearContents()
            pb.setString("User copied something new", forType: .string)
        }
        expect((extRes["restored"] as? Bool) == false && isTrue(extRes["pasteboard_modified_externally"]), "pasteWithRestore detects external changeCount modification")
        expect(pb.string(forType: .string) == "User copied something new", "pasteWithRestore does not clobber external clipboard update")
    }

    static func diagnostics() {
        let report = Diagnostics.doctorReport(
            version: "1.0.0",
            hideBundle: "com.example.overlay",
            noTCC: true,
            probeApp: "Finder",
            indicatorState: ["enabled": true, "connected": false]
        )
        expect((report["version"] as? String) == "1.0.0", "doctorReport includes version")
        expect((report["macos_version"] as? String)?.split(separator: ".").count == 3, "doctorReport includes macos_version")
        expect(["arm64", "x86_64"].contains(report["arch"] as? String ?? ""), "doctorReport includes arch")
        expect((report["hide_bundle"] as? String) == "com.example.overlay", "doctorReport includes hide_bundle")
        expect((report["readiness"] as? String) == "tcc_skipped", "doctorReport --no-tcc sets readiness to tcc_skipped")
        expect(!(report["keyboard_layout"] as? String ?? "").isEmpty, "doctorReport includes keyboard_layout")

        let perms = report["permissions"] as? J ?? [:]
        expect(isTrue(perms["tcc_skipped"]) && (perms["accessibility"] as? String) == "skipped" && (perms["screen_recording"] as? String) == "skipped", "doctorReport --no-tcc marks permissions skipped")
        expect(perms["per_app_probe"] == nil, "doctorReport --no-tcc skips live per-app AX probe")

        let displays = report["displays"] as? [J] ?? []
        if !displays.isEmpty {
            let d0 = displays[0]
            expect(d0["index"] is Int && d0["id"] is Int && d0["main"] is Bool && (d0["scale"] as? Double ?? 0) > 0 && d0["bounds"] is J && d0["visible_bounds"] is J, "display entry includes index, id, main, scale, bounds, visible_bounds")
        } else {
            expect(true, "display list is valid array in headless environment")
        }

        // Serializes cleanly to valid JSON.
        let encoded = text(report)
        let parsed = try? JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? J
        expect(parsed?["version"] as? String == "1.0.0", "doctorReport serializes cleanly to JSON")

        // AX error classification (including macOS 27 per-app denials).
        expect(Diagnostics.classifyAXError(.success, alive: true, processTrusted: true).status == "granted", "classifyAXError success -> granted")
        expect(Diagnostics.classifyAXError(.noValue, alive: true, processTrusted: true).status == "granted", "classifyAXError noValue -> granted")
        expect(Diagnostics.classifyAXError(.apiDisabled, alive: true, processTrusted: false).status == "denied_global", "classifyAXError apiDisabled -> denied_global")
        expect(Diagnostics.classifyAXError(.cannotComplete, alive: true, processTrusted: true).status == "denied_or_unresponsive", "classifyAXError cannotComplete when trusted -> denied_or_unresponsive")
        expect(Diagnostics.classifyAXError(.cannotComplete, alive: false, processTrusted: true).status == "process_exited", "classifyAXError cannotComplete when dead -> process_exited")
        expect(Diagnostics.classifyAXError(.cannotComplete, alive: true, processTrusted: false).status == "denied_global", "classifyAXError cannotComplete when untrusted -> denied_global")
        expect(Diagnostics.classifyAXError(.notImplemented, alive: true, processTrusted: true).status == "unsupported", "classifyAXError notImplemented -> unsupported")

        // Settings guidance for macOS 27 vs macOS 15.
        let g27 = Diagnostics.settingsGuidance(macosMajor: 27, accessibility: false, screenRecording: false, perAppStatus: nil)
        expect(g27.contains { $0.contains("Device Control and Data Access") }, "macOS 27 guidance mentions Device Control and Data Access")
        expect(g27.contains { $0.contains("Screen & System Audio Recording") }, "guidance mentions Screen & System Audio Recording")

        let g27PerApp = Diagnostics.settingsGuidance(macosMajor: 27, accessibility: true, screenRecording: true, perAppStatus: "denied_or_unresponsive")
        expect(g27PerApp.count == 1 && g27PerApp[0].contains("Device Control and Data Access"), "macOS 27 per-app denial guidance points to Device Control and Data Access")

        let g15 = Diagnostics.settingsGuidance(macosMajor: 15, accessibility: false, screenRecording: true, perAppStatus: nil)
        expect(g15.count == 1 && !g15[0].contains("Device Control and Data Access"), "macOS 15 guidance omits macOS 27-only panel")

        let gReady = Diagnostics.settingsGuidance(macosMajor: 27, accessibility: true, screenRecording: true, perAppStatus: "granted")
        expect(gReady.isEmpty, "ready state produces empty guidance")

        // SEC-004: resolveURL rejects non-.app binaries and scripts; openURL refuses hidden app binary / executables
        expect(Apps.resolveURL("/bin/sh") == nil, "SEC-004: resolveURL rejects non-.app executable /bin/sh")
        expect(Apps.resolveURL("/System/Applications/Calculator.app/Contents/MacOS/Calculator") == nil, "SEC-004: resolveURL rejects Mach-O inside .app bundle")
        expect(why { try Apps.openURL("file:///bin/sh") } != nil, "SEC-004: openURL refuses executable file:// URL")
        expect(why { try Apps.openURL("file:///System/Applications/Calculator.app/Contents/MacOS/Calculator", hideBundle: "com.apple.calculator") } != nil, "SEC-004: openURL refuses binary inside hidden .app bundle")

        // SEC-018: Spotlight wildcard injection returns nil
        expect(Apps.resolveURL("*") == nil && Apps.resolveURL("?") == nil, "SEC-018: resolveURL rejects Spotlight wildcard queries")

        // SEC-010: Clipboard.read blocks concealed/transient password-manager pasteboard types
        do {
            let pb = NSPasteboard(name: NSPasteboard.Name("com.agent-sh.test.concealed.\(UUID().uuidString)"))
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setString("s3cr3t-pass", forType: .string)
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            pb.writeObjects([item])
            expect(why { try Clipboard.read(pasteboard: pb) }?.contains("concealed") == true, "SEC-010: Clipboard.read blocks org.nspasteboard.ConcealedType")

            pb.clearContents()
            let item2 = NSPasteboardItem()
            item2.setString("s3cr3t-transient", forType: .string)
            item2.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            pb.writeObjects([item2])
            expect(why { try Clipboard.read(pasteboard: pb) }?.contains("concealed") == true, "SEC-010: Clipboard.read blocks org.nspasteboard.TransientType")
            pb.releaseGlobally()
        }

        // F23: visibleDisplayFrame throws on invalid monitor index
        expect(why { try WindowActions.visibleDisplayFrame(for: .zero, monitor: 99) }?.contains("no such monitor") == true, "F23: visibleDisplayFrame refuses out-of-range monitor index")
    }
}
