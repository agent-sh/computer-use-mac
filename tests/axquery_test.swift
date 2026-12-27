// Built with Sources/Plan.swift and Sources/AXQuery.swift.
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

var failed = false
func expect(_ ok: Bool, _ what: String) {
    print(ok ? "ok  " : "FAIL", what)
    if !ok { failed = true }
}

func why(_ act: () throws -> Any?) -> String? {
    do {
        _ = try act()
        return nil
    } catch {
        return (error as? Refused)?.why
    }
}

func makeNode(
    index: Int,
    role: String,
    name: String = "",
    parent: Int? = nil,
    states: [String] = ["showing", "sensitive"],
    bounds: CGRect = CGRect(x: 10, y: 20, width: 100, height: 30),
    textContent: String? = nil,
    editable: Bool = false,
    value: Double? = nil,
    actions: [String]? = nil,
    objectRef: String? = nil,
    description: String? = nil,
    depth: Int? = nil,
    elementIdentifier: String? = nil
) -> J {
    var node: J = [
        "index": index,
        "role": role,
        "name": name,
        "states": states,
        "bounds": ["x": bounds.minX, "y": bounds.minY, "width": bounds.width, "height": bounds.height],
    ]
    if let parent { node["parent_index"] = parent }
    if let textContent {
        node["text"] = ["content": textContent, "character_count": textContent.unicodeScalars.count, "truncated": false]
    }
    if editable { node["supports_editable_text"] = true }
    if let value { node["value"] = ["current": value] }
    if let actions { node["actions"] = actions }
    if let objectRef { node["object_ref"] = objectRef }
    if let description { node["description"] = description }
    if let depth { node["depth"] = depth }
    if let elementIdentifier { node["element_identifier"] = elementIdentifier }
    return node
}

func tempTestDir(_ name: String) -> URL {
    let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    let dir = base.appendingPathComponent("axquery-test-\(name)-\(getpid())-\(UUID().uuidString.prefix(8))", isDirectory: true)
    return dir
}

@main enum Run {
    static func main() {
        if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "exit-spill" {
            // Child process helper: create a spill file in the given directory and exit cleanly
            // without calling cleanupSpills() so atexit sweep is verified.
            let dir = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            let store = SnapshotStore(spillDirectory: dir)
            let nodes = (0..<20).map { i in
                makeNode(index: i, role: "button", name: "Button \(i) " + String(repeating: "x", count: 40))
            }
            let (_, partial, spill) = store.project(nodes, interactiveOnly: false, detail: .compact, maxBytes: 120, snapshotID: "exit-1")
            guard partial, let path = spill?["path"] as? String, FileManager.default.fileExists(atPath: path) else {
                fputs("child failed to create spill file\n", stderr)
                exit(2)
            }
            // Keep store alive until exit() so atexit (not deinit) performs the cleanup.
            print(path)
            fflush(stdout)
            withExtendedLifetime(store) {
                exit(0)
            }
        }

        lruAndMultiWindow()
        elementSelectorAndResolve()
        projectionAndInteractiveCollapsing()
        spillSecurityAndLifecycle()
        treePaging()
        structuralDiff()
        threadSafetyStress()

        if failed { exit(1) }
    }

    static func lruAndMultiWindow() {
        let dir = tempTestDir("lru")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(spillDirectory: dir)

        expect(store.maxSlots == 8, "default SnapshotStore capacity is 8 slots")
        expect(why { try store.resolve(elementIndex: 0) }?.contains("no snapshot yet") == true, "empty store reports missing snapshot")

        // Fill 8 slots across 8 windows.
        for i in 1...8 {
            let snap = store.record(
                windowID: 100 + i,
                pid: pid_t(1000 + i),
                bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
                menus: [0],
                nodes: [makeNode(index: 0, role: "button", name: "Win \(i) OK")]
            )
            expect(snap.id == String(i), "snapshot \(i) gets monotonic ID")
        }
        expect(store.count == 8, "store holds 8 snapshots")
        expect(store.latestID == "8", "latestID is 8")

        // Touch slot "1" to promote it to MRU, then insert "9". Slot "2" should be evicted, not "1".
        let s1 = store.get("1")
        expect(s1?.windowID == 101, "get(1) returns window 101")
        expect(store.latestID == "8", "get(1) does not clobber latestCapturedID")

        let s9 = store.record(
            windowID: 109,
            pid: 1009,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            nodes: [makeNode(index: 0, role: "button", name: "Win 9 OK")]
        )
        expect(s9.id == "9", "9th snapshot allocated")
        expect(store.count == 8, "store remains capped at 8 slots")
        expect(store.get("1") != nil, "recently accessed slot 1 survived eviction")
        expect(store.get("2") == nil, "least recently used slot 2 was evicted")
        expect(why { try store.resolve(snapshotID: "2", elementIndex: 0) }?.contains("replaced") == true, "evicted snapshot reports clear replaced error")
        expect(why { try store.resolve(snapshotID: "999", elementIndex: 0) }?.contains("Unknown snapshot_id") == true, "never-seen snapshot reports unknown ID")

        // Multi-window lookup by windowID.
        expect(store.getForWindow(101)?.id == "1", "getForWindow finds cached window 101")
        expect(store.getForWindow(102) == nil, "getForWindow returns nil for evicted window 102")
        expect(store.getForWindow(109)?.id == "9", "getForWindow finds newest window 109")

        // Texts persistence via updateTexts.
        var texts = Texts()
        _ = texts.show(0, String(repeating: "a", count: 2500), full: false)
        let s10 = Snapshot(
            id: "10",
            windowID: 110,
            pid: 1010,
            bounds: CGRect(x: 0, y: 0, width: 500, height: 400),
            nodes: [makeNode(index: 0, role: "text box", name: "Notes", editable: true)],
            texts: texts
        )
        store.put(s10)
        expect(why { try store.get("10")?.texts.replace(0, with: "short") } != nil, "truncated text protection persists in stored snapshot")
        store.updateTexts(snapshotID: "10") { $0.replaced(0) }
        expect(why { try store.get("10")?.texts.replace(0, with: "short") } == nil, "updateTexts marks text as replaced")
    }

    static func elementSelectorAndResolve() {
        let dir = tempTestDir("sel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(spillDirectory: dir)

        expect(ElementSelector.from([:]) == nil, "empty args produce nil selector")
        expect(ElementSelector.from(["role": "  ", "states": [""]]) == nil, "whitespace-only args produce nil selector")
        let parsed = ElementSelector.from(["role": "Button", "name": "Save", "states": ["Showing", "SENSITIVE"]])
        expect(parsed?.role == "Button" && parsed?.states == ["showing", "sensitive"], "ElementSelector.from normalizes states")

        let nodesA: [J] = [
            makeNode(index: 0, role: "document web", name: "Page"),
            makeNode(index: 1, role: "button", name: "Save", parent: 0, states: ["showing", "sensitive"], actions: ["press"], objectRef: "ref-save-exact"),
            makeNode(index: 2, role: "button", name: "Save As...", parent: 0, states: ["showing", "sensitive"], actions: ["press"], objectRef: "ref-save-as"),
            makeNode(index: 3, role: "menu button", name: "Save", parent: 0, states: ["showing", "sensitive"], actions: ["press"]),
            makeNode(index: 4, role: "text box", name: "Email", parent: 0, states: ["showing", "sensitive", "editable"], textContent: "user@example.com", editable: true),
            makeNode(index: 5, role: "text box", name: "Notes", parent: 0, states: ["sensitive", "editable"], textContent: "draft copy", editable: true),
            makeNode(index: 6, role: "button", name: "Delete", parent: 0, states: ["showing", "sensitive"]),
            makeNode(index: 7, role: "button", name: "Delete", parent: 0, states: ["showing", "sensitive"]),
            makeNode(index: 8, role: "button", name: "Export CSV", parent: 0, states: ["sensitive"]), // off-screen (not showing)
            makeNode(index: 9, role: "button", name: "Export CSV", parent: 0, states: ["showing", "sensitive"]), // on-screen
            makeNode(index: 10, role: "label", name: "Status", parent: 0, description: "Connected to server"),
            makeNode(index: 11, role: "button", name: "Cancel", parent: 0, elementIdentifier: "btn-cancel"),
        ]
        let snapA = store.record(windowID: 201, pid: 2001, nodes: nodesA)

        // Capture a second window so snapA is no longer the latest.
        let snapB = store.record(
            windowID: 202,
            pid: 2002,
            nodes: [makeNode(index: 0, role: "button", name: "Close Window B")]
        )
        expect(snapB.id == "2", "second window captured as snapshot 2")

        // Multi-window resolve against snapshot 1 while snapshot 2 is latest.
        let rExact = try? store.resolve(snapshotID: snapA.id, selector: ElementSelector(role: "button", name: "save"))
        expect(rExact?.snapshot.id == snapA.id && rExact?.index == 1, "exact role 'button' + exact name 'Save' beats 'Save As...' and 'menu button'")

        // Role underscore normalization + text content match + all-states match.
        let rEmail = try? store.resolve(snapshotID: snapA.id, selector: ElementSelector(role: "text_box", text: "EXAMPLE.COM", states: ["showing", "editable"]))
        expect(rEmail?.index == 4, "case-insensitive text.content + normalized role + all-states match finds Email")

        // Missing one required state fails.
        expect(why {
            try store.resolve(snapshotID: snapA.id, selector: ElementSelector(role: "text box", name: "Notes", states: ["showing", "editable"]))
        }?.contains("No element matches") == true, "all-states match rejects node missing 'showing'")

        // Text matches description too.
        let rDesc = try? store.resolve(snapshotID: snapA.id, selector: ElementSelector(text: "connected to server"))
        expect(rDesc?.index == 10, "text selector matches node description")

        // Visible ('showing') beats off-screen when role/name tie.
        let rVisible = try? store.resolve(snapshotID: snapA.id, selector: ElementSelector(role: "button", name: "Export CSV"))
        expect(rVisible?.index == 9, "showing element outranks off-screen duplicate")

        // Genuine tie on two visible identical buttons raises clear ambiguity error.
        let ambigErr = why { try store.resolve(snapshotID: snapA.id, selector: ElementSelector(role: "button", name: "Delete")) }
        expect(ambigErr?.contains("Ambiguous") == true && ambigErr?.contains("index 6") == true && ambigErr?.contains("index 7") == true, "tied visible duplicates raise clear ambiguity error with candidate indices")

        // Substring tie ('Save As...' vs 'Save' when only searching 'sa' without exact match).
        let subAmbig = why { try store.resolve(snapshotID: snapA.id, selector: ElementSelector(role: "button", name: "sav")) }
        expect(subAmbig?.contains("Ambiguous") == true, "tied substring matches raise ambiguity error")

        // Resolve by objectRef and element_identifier.
        let rObj = try? store.resolve(snapshotID: snapA.id, objectRef: "ref-save-as")
        expect(rObj?.index == 2, "resolve by explicit object_ref succeeds")

        let rIdent = try? store.resolve(snapshotID: snapA.id, objectRef: "btn-cancel")
        expect(rIdent?.index == 11, "resolve by element_identifier succeeds")

        // Resolve by elementIndex + cross-check objectRef mismatch.
        let rIdx = try? store.resolve(snapshotID: snapA.id, elementIndex: 4)
        expect(rIdx?.index == 4, "resolve by element_index succeeds")
        expect(why { try store.resolve(snapshotID: snapA.id, elementIndex: 99) }?.contains("no such element") == true, "out-of-range element_index fails")
        expect(why { try store.resolve(snapshotID: snapA.id, elementIndex: 1, objectRef: "ref-save-as") }?.contains("does not match") == true, "mismatched element_index and object_ref is refused")
        expect(why { try store.resolve(snapshotID: snapA.id) }?.contains("Specify") == true, "resolve with no target criteria fails")

        // Default nil snapshotID resolves against latest snapshot (snapB).
        let rLatest = try? store.resolve(selector: ElementSelector(name: "Close Window B"))
        expect(rLatest?.snapshot.id == snapB.id && rLatest?.index == 0, "nil snapshotID targets latest captured snapshot")

        // match() returns deterministically ordered list.
        let allButtons = (try? store.match(snapshotID: snapA.id, selector: ElementSelector(role: "button", name: "Save"))) ?? []
        expect(allButtons == [1, 3, 2], "match ranks exact button+Save (1), exact name menu button (3), substring Save As (2)")
    }

    static func projectionAndInteractiveCollapsing() {
        let dir = tempTestDir("proj")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(spillDirectory: dir)

        // Tree:
        // 0: document web (nil)           [non-interactive]
        // 1: heading (parent 0)           [non-interactive]
        // 2: menu (parent 0)              [interactive]
        // 3: label (parent 2)             [non-interactive]
        // 4: menu item (parent 3)         [interactive] -> collapsed parent should be 2
        // 5: label with action (parent 1) [interactive via actions] -> collapsed parent should be nil
        // 6: button (parent 0)            [interactive] -> collapsed parent should be nil
        let nodes: [J] = [
            makeNode(index: 0, role: "document web", name: "Doc", objectRef: "w1:doc", description: "Main document", depth: 0),
            makeNode(index: 1, role: "heading", name: "Title", parent: 0, objectRef: "w1:h1", depth: 1),
            makeNode(index: 2, role: "menu", name: "File", parent: 0, states: ["showing", "sensitive", "expanded"], objectRef: "w1:menu", depth: 1),
            makeNode(index: 3, role: "label", name: "Section", parent: 2, objectRef: "w1:lbl", depth: 2),
            makeNode(index: 4, role: "menu item", name: "Export", parent: 3, states: ["showing", "sensitive"], actions: ["press"], objectRef: "w1:mi", description: "Export file", depth: 3),
            makeNode(index: 5, role: "label", name: "Clickable badge", parent: 1, states: ["showing", "sensitive"], actions: ["press"], objectRef: "w1:badge", depth: 2),
            makeNode(index: 6, role: "button", name: "OK", parent: 0, states: ["showing", "sensitive", "focused"], value: 1.0, objectRef: "w1:ok", depth: 1),
        ]

        let (inter, partialI, spillI) = store.project(nodes, interactiveOnly: true, detail: .compact, maxBytes: 32_000)
        expect(!partialI && spillI == nil, "small interactive projection fits inline without spill")
        let indices = inter.compactMap { $0["index"] as? Int }
        expect(indices == [2, 4, 5, 6], "interactive_only keeps exact original indices [2, 4, 5, 6]")
        let byIdx = Dictionary(uniqueKeysWithValues: inter.map { ($0["index"] as! Int, $0) })
        expect(byIdx[2]?["parent_index"] == nil, "node 2 collapsed parent_index is nil")
        expect(byIdx[4]?["parent_index"] as? Int == 2, "node 4 parent_index collapses through dropped label 3 to menu 2")
        expect(byIdx[5]?["parent_index"] == nil, "node 5 collapsed parent_index through dropped heading 1 and doc 0 is nil")
        expect(byIdx[6]?["parent_index"] == nil, "node 6 collapsed parent_index is nil")

        let original = AXUIElementCreateApplication(getpid())
        let replacement = AXUIElementCreateSystemWide()
        let moved = Snapshot(id: "moved", windowID: 8, pid: getpid(), elements: [replacement, original], nodes: [
            makeNode(index: 0, role: "button", name: "Other", objectRef: "other"),
            makeNode(index: 1, role: "button", name: "Save", objectRef: "save")
        ])
        let gone = Snapshot(id: "gone", windowID: 8, pid: getpid(), elements: [replacement], nodes: [moved.nodes[0]])
        expect(SnapshotStore.waitMatch(in: moved, element: original, ref: nil, selector: nil) == 1, "a wait follows a reordered element")
        expect(SnapshotStore.waitMatch(in: gone, element: original, ref: nil, selector: nil) == nil, "a replacement at the same index is not the original element")
        expect(SnapshotStore.waitMatch(in: moved, element: nil, ref: "other", selector: ElementSelector(name: "Save")) == nil, "a selector cannot substitute for a different requested reference")

        let clipped: J = ["index": 0, "role": "text box", "text": ["content": "part", "truncated": true, "character_count": 750] as J]
        let (small, _, _) = store.project([clipped], interactiveOnly: false, detail: .minimal, maxBytes: 32_000)
        expect((small.first?["text"] as? J)?["character_count"] as? Int == 750, "minimal keeps the full length of clipped text")

        // Detail levels: minimal < compact <= full.
        let (minNodes, _, _) = store.project(nodes, interactiveOnly: false, detail: .minimal, maxBytes: 32_000)
        let (cmpNodes, _, _) = store.project(nodes, interactiveOnly: false, detail: .compact, maxBytes: 32_000)
        let (fullNodes, _, _) = store.project(nodes, interactiveOnly: false, detail: .full, maxBytes: 32_000)

        let minBytes = text(minNodes).utf8.count
        let cmpBytes = text(cmpNodes).utf8.count
        let fullBytes = text(fullNodes).utf8.count
        expect(minBytes < cmpBytes && cmpBytes < fullBytes, "TreeDetail sizes strictly grow: minimal (\(minBytes)) < compact (\(cmpBytes)) < full (\(fullBytes))")
        expect(minNodes[6]["bounds"] == nil && minNodes[6]["actions"] == nil, "minimal omits bounds and actions")
        expect((minNodes[6]["states"] as? [String]) == ["focused"], "minimal keeps only noteworthy states like focused")
        expect(cmpNodes[4]["description"] == nil && cmpNodes[4]["depth"] == nil && cmpNodes[4]["bounds"] != nil && cmpNodes[4]["object_ref"] != nil, "compact keeps bounds/object_ref and drops verbose description/depth")
        expect(fullNodes[4]["description"] as? String == "Export file" && fullNodes[4]["depth"] as? Int == 3, "full preserves description and depth")

        // Cycle in parent_index does not hang during collapse.
        let cyclic: [J] = [
            makeNode(index: 0, role: "label", name: "A", parent: 1),
            makeNode(index: 1, role: "label", name: "B", parent: 0),
            makeNode(index: 2, role: "button", name: "Leaf", parent: 1),
        ]
        let collapsedCycle = SnapshotStore.collapseInteractive(cyclic)
        expect(collapsedCycle.count == 1 && collapsedCycle[0]["parent_index"] == nil, "cycle in dropped ancestors terminates safely")
    }

    static func spillSecurityAndLifecycle() {
        // Default spill directory uses NSTemporaryDirectory() and uid suffix.
        let defaultDir = SnapshotStore.defaultSpillDirectory().path
        expect(defaultDir.hasSuffix("computer-use-mac-spills-\(getuid())"), "default spill dir ends with computer-use-mac-spills-<uid>")
        expect(defaultDir.hasPrefix(URL(fileURLWithPath: NSTemporaryDirectory()).path), "default spill dir lives under NSTemporaryDirectory()")

        let dir = tempTestDir("spill")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(maxSlots: 2, spillDirectory: dir, spillTTL: 3600)

        let bigNodes = (0..<30).map { i in
            makeNode(index: i, role: "button", name: "Action Button #\(i) " + String(repeating: "z", count: 32), actions: ["press"])
        }

        // 1. Overflow spill with positive maxBytes.
        let (inline, partial, spill) = store.project(bigNodes, interactiveOnly: false, detail: .compact, maxBytes: 800, snapshotID: "1")
        let inlineSize = text(inline).utf8.count
        expect(partial, "overflow sets partial=true")
        expect(!inline.isEmpty && inline.count < bigNodes.count && inlineSize <= 800, "inline prefix fits strictly within maxBytes (\(inlineSize) <= 800)")
        let spillPath1 = spill?["path"] as? String ?? ""
        expect(!spillPath1.isEmpty && FileManager.default.fileExists(atPath: spillPath1), "spill file was created")
        expect(spill?["total_nodes"] as? Int == 30 && spill?["inline_nodes"] as? Int == inline.count && spill?["omitted_nodes"] as? Int == 30 - inline.count, "spill metadata counts match")

        // Verify 0700 dir and 0600 file permissions.
        var dirSt = stat()
        var fileSt = stat()
        expect(lstat(dir.path, &dirSt) == 0 && (dirSt.st_mode & 0o777) == 0o700, "spill directory mode is 0700")
        expect(lstat(spillPath1, &fileSt) == 0 && (fileSt.st_mode & 0o777) == 0o600, "spill file mode is 0600")

        // Verify full JSON integrity on disk.
        let diskData = try? Data(contentsOf: URL(fileURLWithPath: spillPath1))
        let diskNodes = diskData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [J] }
        expect(diskNodes?.count == 30, "spill file holds all 30 valid JSON nodes")

        // 2. maxBytes == 0 spills everything and returns empty inline array.
        let (zeroInline, zeroPartial, zeroSpill) = store.project(bigNodes, interactiveOnly: false, detail: .minimal, maxBytes: 0, snapshotID: "1")
        let spillPath2 = zeroSpill?["path"] as? String ?? ""
        expect(zeroInline.isEmpty && zeroPartial && !spillPath2.isEmpty, "maxBytes=0 returns empty inline and writes spill file")
        // Overwrite of same snapshotID ("1") must delete previous spill file.
        expect(!FileManager.default.fileExists(atPath: spillPath1), "overwriting spill for same snapshotID removes previous spill file")
        expect(FileManager.default.fileExists(atPath: spillPath2), "new spill file exists after overwrite")

        // 3. Eviction removes associated spill file.
        store.put(Snapshot(id: "1", windowID: 1, pid: 1, nodes: bigNodes))
        store.put(Snapshot(id: "2", windowID: 2, pid: 2, nodes: bigNodes))
        store.put(Snapshot(id: "3", windowID: 3, pid: 3, nodes: bigNodes)) // evicts "1"
        expect(!FileManager.default.fileExists(atPath: spillPath2), "evicting snapshot removes its spill file")

        // 4. 1-hour TTL sweep deletes stale files and preserves fresh ones.
        let (_, _, freshSpill) = store.project(bigNodes, maxBytes: 0, snapshotID: "fresh")
        let (_, _, oldSpill) = store.project(bigNodes, maxBytes: 0, snapshotID: "old")
        let freshPath = freshSpill?["path"] as? String ?? ""
        let oldPath = oldSpill?["path"] as? String ?? ""
        let expiredDate = Date().addingTimeInterval(-3700)
        try? FileManager.default.setAttributes([.modificationDate: expiredDate], ofItemAtPath: oldPath)
        let swept = store.sweepExpiredSpills()
        expect(swept == 1, "TTL sweep removed 1 expired file")
        expect(!FileManager.default.fileExists(atPath: oldPath), "expired spill file was deleted")
        expect(FileManager.default.fileExists(atPath: freshPath), "fresh spill file was preserved")

        // 5. Symlink directory refusal.
        let symBase = tempTestDir("symbase")
        let symTarget = symBase.appendingPathComponent("real", isDirectory: true)
        let symLink = symBase.appendingPathComponent("link", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: symBase) }
        try? FileManager.default.createDirectory(at: symTarget, withIntermediateDirectories: true)
        _ = symlink(symTarget.path, symLink.path)
        let symStore = SnapshotStore(spillDirectory: symLink)
        let (_, symPartial, symSpill) = symStore.project(bigNodes, maxBytes: 0)
        expect(symPartial && (symSpill?["error"] as? String)?.contains("symlink") == true, "symlink spill directory is refused")

        // 6. Clean exit sweep via child process.
        let childDir = tempTestDir("exitsweep")
        defer { try? FileManager.default.removeItem(at: childDir) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        proc.arguments = ["exit-spill", childDir.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try? proc.run()
        proc.waitUntilExit()
        let outData = pipe.fileHandleForReading.readDataToEndOfFile()
        let childSpillPath = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        expect(proc.terminationStatus == 0 && !childSpillPath.isEmpty, "child process wrote spill file and exited cleanly")
        expect(!FileManager.default.fileExists(atPath: childSpillPath), "clean exit sweep deleted spill file automatically")

        store.cleanupSpills()
        expect(!FileManager.default.fileExists(atPath: freshPath), "cleanupSpills deletes remaining tracked files")
    }

    static func treePaging() {
        let dir = tempTestDir("page")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(spillDirectory: dir)

        let nodes: [J] = [
            makeNode(index: 0, role: "document web", name: "App"),
            makeNode(index: 1, role: "label", name: "Sidebar", parent: 0),
            makeNode(index: 2, role: "button", name: "Inbox", parent: 1, actions: ["press"]),
            makeNode(index: 3, role: "button", name: "Sent", parent: 1, actions: ["press"]),
            makeNode(index: 4, role: "label", name: "Editor", parent: 0),
            makeNode(index: 5, role: "text box", name: "Subject", parent: 4, textContent: "Quarterly review", editable: true),
            makeNode(index: 6, role: "button", name: "Send Now", parent: 4, actions: ["press"]),
            makeNode(index: 7, role: "heading", name: "Preview", parent: 4),
        ]
        let snap = store.record(windowID: 301, pid: 3001, nodes: nodes)

        // Full paging with pageLimit=3.
        let p0 = try? store.page(snapshotID: snap.id, offset: 0, pageLimit: 3)
        expect(p0?["total_nodes"] as? Int == 8 && (p0?["nodes"] as? [J])?.count == 3 && p0?["next_offset"] as? Int == 3 && isTrue(p0?["has_more"]), "first page returns 3 of 8 with next_offset=3")

        let p1 = try? store.page(snapshotID: snap.id, offset: 3, pageLimit: 3)
        expect((p1?["nodes"] as? [J])?.count == 3 && p1?["next_offset"] as? Int == 6, "second page returns 3 with next_offset=6")

        let p2 = try? store.page(snapshotID: snap.id, offset: 6, pageLimit: 3)
        expect((p2?["nodes"] as? [J])?.count == 2 && p2?["next_offset"] == nil && !isTrue(p2?["has_more"]), "last page returns remaining 2 with no next_offset")

        // Filter by role.
        let buttons = try? store.page(snapshotID: snap.id, role: "button")
        expect(buttons?["total_nodes"] as? Int == 3, "role='button' returns 3 buttons")

        // Filter by query across name and text.content.
        let qRes = try? store.page(snapshotID: snap.id, query: "quarterly")
        expect(qRes?["total_nodes"] as? Int == 1 && ((qRes?["nodes"] as? [J])?.first?["index"] as? Int) == 5, "query matches text.content case-insensitively")

        // Filter by within subtree + interactiveOnly.
        let sub = try? store.page(snapshotID: snap.id, within: 4, interactiveOnly: true, detail: .minimal)
        let subIndices = (sub?["nodes"] as? [J])?.compactMap { $0["index"] as? Int } ?? []
        expect(subIndices == [5, 6], "within=4 + interactiveOnly returns only interactive descendants [5, 6]")
        expect((sub?["nodes"] as? [J])?.first?["bounds"] == nil, "detail=.minimal applied in page()")

        // Byte-capped page still makes progress of at least 1 node.
        let tiny = try? store.page(snapshotID: snap.id, offset: 0, maxBytes: 10)
        expect((tiny?["nodes"] as? [J])?.count == 1 && tiny?["next_offset"] as? Int == 1, "tight maxBytes still returns 1 node to guarantee forward progress")

        // Invalid inputs.
        expect(why { try store.page(snapshotID: snap.id, offset: -1) } != nil, "negative offset is refused")
        expect(why { try store.page(snapshotID: snap.id, within: 99) }?.contains("within=99") == true, "unknown within index is refused")
    }

    static func structuralDiff() {
        let dir = tempTestDir("diff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(spillDirectory: dir)

        let oldNodes: [J] = [
            makeNode(index: 0, role: "document web", name: "Form", bounds: CGRect(x: 0, y: 0, width: 600, height: 400)),
            makeNode(index: 1, role: "text box", name: "Email", parent: 0, states: ["showing", "sensitive", "editable"], bounds: CGRect(x: 20, y: 40, width: 200, height: 30), textContent: "", editable: true, elementIdentifier: "email-field"),
            makeNode(index: 2, role: "check box", name: "Remember me", parent: 0, states: ["showing", "sensitive"], bounds: CGRect(x: 20, y: 80, width: 120, height: 24), elementIdentifier: "remember-cb"),
            makeNode(index: 3, role: "button", name: "Submit", parent: 0, states: ["showing", "sensitive"], bounds: CGRect(x: 20, y: 120, width: 80, height: 30), actions: ["press"], elementIdentifier: "submit-btn"),
            makeNode(index: 4, role: "label", name: "Old Notice", parent: 0, bounds: CGRect(x: 20, y: 160, width: 150, height: 20), elementIdentifier: "old-notice"),
        ]
        let oldSnap = store.record(windowID: 401, pid: 4001, nodes: oldNodes)

        // Identical snapshot produces zero delta.
        let sameSnap = store.record(windowID: 401, pid: 4001, nodes: oldNodes)
        let sameDiff = try? store.diff(from: oldSnap.id, to: sameSnap)
        expect(
            sameDiff?["added_count"] as? Int == 0 &&
            sameDiff?["removed_count"] as? Int == 0 &&
            sameDiff?["changed_count"] as? Int == 0 &&
            sameDiff?["unchanged_count"] as? Int == 5,
            "identical snapshots report 0 added/removed/changed and 5 unchanged"
        )

        // Updated snapshot:
        // - 0: doc web has 0.25pt subpixel jitter -> still unchanged!
        // - 1: Email gained text + focused state -> changed (states, text)
        // - 2: Remember me gained checked state -> changed (states)
        // - 3: Submit moved 50pt down -> changed (bounds)
        // - 4: Old Notice removed -> removed
        // - 5: Validation Banner added -> added
        let newNodes: [J] = [
            makeNode(index: 0, role: "document web", name: "Form", bounds: CGRect(x: 0.2, y: 0.1, width: 600, height: 400)),
            makeNode(index: 1, role: "text box", name: "Email", parent: 0, states: ["showing", "sensitive", "editable", "focused"], bounds: CGRect(x: 20, y: 40, width: 200, height: 30), textContent: "hello@example.com", editable: true, elementIdentifier: "email-field"),
            makeNode(index: 2, role: "check box", name: "Remember me", parent: 0, states: ["showing", "sensitive", "checked"], bounds: CGRect(x: 20, y: 80, width: 120, height: 24), elementIdentifier: "remember-cb"),
            makeNode(index: 3, role: "button", name: "Submit", parent: 0, states: ["showing", "sensitive"], bounds: CGRect(x: 20, y: 170, width: 80, height: 30), actions: ["press"], elementIdentifier: "submit-btn"),
            makeNode(index: 4, role: "label", name: "Saved!", parent: 0, bounds: CGRect(x: 20, y: 210, width: 100, height: 20), elementIdentifier: "banner-saved"),
        ]
        let newSnap = store.record(windowID: 401, pid: 4001, nodes: newNodes)
        let d = try? store.diff(from: oldSnap.id, to: newSnap)

        expect(d?["unchanged_count"] as? Int == 1, "subpixel jitter (0.2pt) counts as unchanged")
        expect(d?["added_count"] as? Int == 1, "1 added node detected")
        expect(d?["removed_count"] as? Int == 1, "1 removed node detected")
        expect(d?["changed_count"] as? Int == 3, "3 changed nodes detected")

        let added = d?["added"] as? [J] ?? []
        let removed = d?["removed"] as? [J] ?? []
        let changed = d?["changed"] as? [J] ?? []
        expect(added.first?["name"] as? String == "Saved!", "added node is Saved! banner")
        expect(removed.first?["name"] as? String == "Old Notice", "removed node is Old Notice")

        let changedEmail = changed.first { $0["name"] as? String == "Email" }
        let emailFields = Set(changedEmail?["changed_fields"] as? [String] ?? [])
        expect(emailFields == ["states", "text"], "Email diff reports exact changed_fields [states, text]")
        let prevText = ((changedEmail?["previous"] as? J)?["text"] as? J)?["content"] as? String
        expect(prevText == "", "Email diff includes previous text content")

        let changedSubmit = changed.first { $0["name"] as? String == "Submit" }
        expect((changedSubmit?["changed_fields"] as? [String]) == ["bounds"], "Submit diff reports bounds change")

        // Diff without element_identifier or explicit object_ref (pure structural keys).
        let rawOld = store.record(windowID: 402, pid: 4002, nodes: [
            makeNode(index: 0, role: "button", name: "Play"),
            makeNode(index: 1, role: "slider", name: "Volume", value: 0.5),
        ])
        let rawNew = store.record(windowID: 402, pid: 4002, nodes: [
            makeNode(index: 0, role: "button", name: "Pause"),
            makeNode(index: 1, role: "slider", name: "Volume", value: 0.8),
        ])
        let rawDiff = try? store.diff(from: rawOld.id, to: rawNew)
        expect(rawDiff?["changed_count"] as? Int == 2 && rawDiff?["unchanged_count"] as? Int == 0, "structural-key diff detects Play->Pause and slider 0.5->0.8")

        // Diffing against missing snapshot fails cleanly.
        expect(why { try store.diff(from: "missing-id", to: rawNew) } != nil, "diff against unknown snapshot fails cleanly")
    }

    static func threadSafetyStress() {
        let dir = tempTestDir("stress")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(maxSlots: 8, spillDirectory: dir)

        // Seed initial snapshot.
        _ = store.record(windowID: 500, pid: 5000, nodes: [
            makeNode(index: 0, role: "button", name: "Seed"),
        ])

        let errLock = NSLock()
        var unexpectedErrors = 0

        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for iter in 0..<25 {
                let winID = 500 + (worker % 4)
                let nodes = [
                    makeNode(index: 0, role: "document web", name: "Win \(winID)"),
                    makeNode(index: 1, role: "button", name: "Action \(worker)-\(iter)", parent: 0, actions: ["press"]),
                    makeNode(index: 2, role: "text box", name: "Input", parent: 0, textContent: "val-\(iter)", editable: true),
                ]
                let snap = store.record(windowID: winID, pid: pid_t(5000 + worker), nodes: nodes)
                _ = store.get(snap.id)
                _ = store.getForWindow(winID)
                _ = try? store.resolve(snapshotID: snap.id, selector: ElementSelector(role: "text box", name: "Input"))
                _ = try? store.page(snapshotID: snap.id, interactiveOnly: true, detail: .minimal)
                _ = store.project(nodes, interactiveOnly: true, detail: .compact, maxBytes: 4096, snapshotID: snap.id)
                if let prev = store.get(nil) {
                    _ = SnapshotStore.computeDiff(from: prev, to: snap)
                }
                if store.count > 8 {
                    errLock.lock()
                    unexpectedErrors += 1
                    errLock.unlock()
                }
            }
        }

        store.cleanupSpills()
        expect(unexpectedErrors == 0 && store.count <= 8 && store.count > 0, "concurrent multi-thread stress preserves LRU invariant (count=\(store.count))")

        // LEAK-03: 400 recordings keep store bounded and still detect evicted monotonic IDs.
        do {
            let ring = SnapshotStore(maxSlots: 4, spillDirectory: dir)
            for i in 0..<400 {
                _ = ring.record(windowID: 1, pid: 1, nodes: [makeNode(index: 0, role: "button", name: "B\(i)")])
            }
            let err1 = why { try ring.requireSnapshot("1") } ?? ""
            let err390 = why { try ring.requireSnapshot("390") } ?? ""
            expect(ring.count == 4 && err1.contains("replaced") && err390.contains("replaced"), "LEAK-03: bounded eviction history still reports evicted monotonic IDs")
        }

        // F08: interactiveOnly diff excludes passive nodes; F21: identical selections never false-diff.
        do {
            let n1: [J] = [
                makeNode(index: 0, role: "label", name: "Banner A"),
                [
                    "index": 1, "role": "text box", "name": "Editor",
                    "states": ["showing", "sensitive", "editable"],
                    "supports_editable_text": true,
                    "text": ["content": "hello", "character_count": 5, "truncated": false, "selections": [["start": 0, "end": 5] as J]] as J,
                ],
            ]
            let n2: [J] = [
                makeNode(index: 0, role: "label", name: "Banner B"),
                [
                    "index": 1, "role": "text box", "name": "Editor",
                    "states": ["showing", "sensitive", "editable"],
                    "supports_editable_text": true,
                    "text": ["content": "hello", "character_count": 5, "truncated": false, "selections": [["end": 5, "start": 0] as J]] as J,
                ],
            ]
            let s1 = Snapshot(id: "1", windowID: 9, pid: 1, nodes: n1)
            let s2 = Snapshot(id: "2", windowID: 9, pid: 1, nodes: n2)
            let interactiveDiff = SnapshotStore.computeDiff(from: s1, to: s2, interactiveOnly: true)
            expect((interactiveDiff["changed_count"] as? Int) == 0 && (interactiveDiff["added_count"] as? Int) == 0 && (interactiveDiff["removed_count"] as? Int) == 0,
                   "F08/F21: interactiveOnly diff skips passive label changes and identical selections do not false-diff")
        }
    }
}
