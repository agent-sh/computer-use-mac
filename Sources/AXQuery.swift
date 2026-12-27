import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

// Multi-window snapshot ring buffer, semantic element matching, tree projection,
// paging, structural diffing, and secure spill-to-file storage.

/// Detail level for projected accessibility trees.
enum TreeDetail: String, CaseIterable {
    case minimal
    case compact
    case full

    init?(parsing raw: String?) {
        guard let raw else { return nil }
        self.init(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

/// Semantic element selector matching computer-use-linux rules:
/// case-insensitive substring for role/name/text and all-states match.
struct ElementSelector: Equatable {
    let role: String?
    let name: String?
    let text: String?
    let states: [String]?

    init(role: String? = nil, name: String? = nil, text: String? = nil, states: [String]? = nil) {
        let cleanRole = role?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.role = (cleanRole?.isEmpty == false) ? cleanRole : nil
        self.name = (name?.isEmpty == false) ? name : nil
        self.text = (text?.isEmpty == false) ? text : nil
        let cleanedStates = states?.compactMap { raw -> String? in
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return s.isEmpty ? nil : s
        }
        self.states = (cleanedStates?.isEmpty == false) ? cleanedStates : nil
    }

    var isEmpty: Bool {
        role == nil && name == nil && text == nil && states == nil
    }

    /// Build a selector from MCP tool arguments, or nil when no selector field is set.
    static func from(_ args: J) -> ElementSelector? {
        let role = args["role"] as? String
        let name = args["name"] as? String
        let text = args["text"] as? String
        let states = (args["states"] as? [Any])?.compactMap { $0 as? String }
        let sel = ElementSelector(role: role, name: name, text: text, states: states)
        return sel.isEmpty ? nil : sel
    }

    func describe() -> String {
        var parts: [String] = []
        if let role { parts.append("role=\(role)") }
        if let name { parts.append("name=\"\(name)\"") }
        if let text { parts.append("text=\"\(text)\"") }
        if let states { parts.append("states=[\(states.joined(separator: ", "))]") }
        return parts.isEmpty ? "(empty selector)" : parts.joined(separator: ", ")
    }
}

/// Captured state of one window in the multi-window snapshot store.
struct Snapshot {
    let id: String
    let windowID: Int
    let pid: pid_t
    let bounds: CGRect
    let capturedAt: Date
    let elements: [AXUIElement]
    let menus: Set<Int>
    let nodes: [J]
    var texts: Texts
    let objectRefs: [String: Int]
    let windowElement: AXUIElement?

    init(
        id: String,
        windowID: Int,
        pid: pid_t,
        bounds: CGRect = .zero,
        capturedAt: Date = Date(),
        elements: [AXUIElement] = [],
        menus: Set<Int> = [],
        nodes: [J] = [],
        texts: Texts = Texts(),
        objectRefs: [String: Int]? = nil,
        windowElement: AXUIElement? = nil
    ) {
        self.id = id
        self.windowID = windowID
        self.pid = pid
        self.bounds = bounds
        self.capturedAt = capturedAt
        self.elements = elements
        self.menus = menus
        self.nodes = nodes
        self.texts = texts
        self.windowElement = windowElement
        if let objectRefs {
            self.objectRefs = objectRefs
        } else {
            self.objectRefs = SnapshotStore.indexObjectRefs(nodes, windowID: windowID)
        }
    }
}

// ---- Process-level spill tracking for clean exit cleanup

private final class SpillExitRegistry {
    static let shared = SpillExitRegistry()

    private let lock = NSLock()
    private var files = Set<String>()
    private var dirs = Set<String>()
    private var installed = false

    func register(file path: String, directory dirPath: String) {
        lock.lock()
        files.insert(path)
        dirs.insert(dirPath)
        if !installed {
            installed = true
            atexit {
                SpillExitRegistry.shared.sweepAll()
            }
        }
        lock.unlock()
    }

    func unregister(file path: String) {
        lock.lock()
        files.remove(path)
        lock.unlock()
    }

    func sweepAll() {
        lock.lock()
        let toRemove = Array(files)
        let toCheckDirs = Array(dirs)
        files.removeAll()
        lock.unlock()

        for path in toRemove {
            _ = unlink(path)
        }
        for dir in toCheckDirs {
            // Only removes the directory if it is empty.
            _ = rmdir(dir)
        }
    }
}

/// Thread-safe multi-window LRU store for accessibility snapshots, semantic resolution,
/// tree projection, paging, diffing, and spill-to-file management.
final class SnapshotStore {
    static let defaultMaxSlots = 8
    static let defaultMaxTreeBytes = 32_000
    static let maxAllowedTreeBytes = 4 * 1024 * 1024
    static let defaultSpillTTL: TimeInterval = 3600
    private static let maxEvictedHistory = 256

    static let interactiveRoles: Set<String> = [
        "button", "check box", "radio button", "combo box", "menu button", "link",
        "text box", "search box", "password text", "menu item", "menu",
        "slider", "toggle button", "spin button", "tab", "switch",
        "list item", "table cell", "tree item", "option", "menuitem",
    ]

    private static let minimalNoteworthyStates: Set<String> = [
        "focused", "checked", "selected", "expanded", "editable",
    ]

    private let lock = NSLock()
    let maxSlots: Int
    let spillDirectory: URL
    let spillTTL: TimeInterval

    private var counter: Int = 0
    private var maxAssignedNumericID: Int = 0
    private var snapshots: [String: Snapshot] = [:]
    /// Oldest (LRU) at index 0, newest (MRU) at the end.
    private var lruOrder: [String] = []
    private var latestCapturedID: String?
    private var latestByWindow: [Int: String] = [:]
    private var evictedIDs = Set<String>()
    private var evictedOrder: [String] = []
    private var spillBySnapshot: [String: String] = [:]
    private var trackedSpills = Set<String>()
    private var spillSeq: UInt64 = 0

    init(
        maxSlots: Int = SnapshotStore.defaultMaxSlots,
        spillDirectory: URL? = nil,
        spillTTL: TimeInterval = SnapshotStore.defaultSpillTTL
    ) {
        self.maxSlots = max(1, maxSlots)
        self.spillDirectory = spillDirectory ?? Self.defaultSpillDirectory()
        self.spillTTL = max(1, spillTTL)
    }

    deinit {
        cleanupSpills()
    }

    /// Default per-user spill directory under NSTemporaryDirectory().
    static func defaultSpillDirectory() -> URL {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("computer-use-mac-spills-\(getuid())", isDirectory: true)
    }

    // ---- Store operations

    /// Allocate the next monotonic snapshot ID ("1", "2", ...).
    func nextID() -> String {
        lock.lock()
        defer { lock.unlock() }
        counter += 1
        return String(counter)
    }

    /// Store a snapshot, updating LRU order and evicting the least recently used slot past capacity.
    @discardableResult
    func put(_ snapshot: Snapshot) -> Snapshot {
        var evictedSpillPaths: [String] = []
        lock.lock()
        snapshots[snapshot.id] = snapshot
        evictedIDs.remove(snapshot.id)
        touchLocked(snapshot.id)
        latestCapturedID = snapshot.id
        latestByWindow[snapshot.windowID] = snapshot.id
        if let n = Int(snapshot.id) {
            if n > counter { counter = n }
            if n > maxAssignedNumericID { maxAssignedNumericID = n }
        }

        while lruOrder.count > maxSlots {
            let victim = lruOrder.removeFirst()
            if let old = snapshots.removeValue(forKey: victim) {
                if evictedIDs.insert(victim).inserted {
                    evictedOrder.append(victim)
                    if evictedOrder.count > Self.maxEvictedHistory {
                        let dropped = evictedOrder.removeFirst()
                        evictedIDs.remove(dropped)
                    }
                }
                if latestByWindow[old.windowID] == victim {
                    latestByWindow.removeValue(forKey: old.windowID)
                }
                if latestCapturedID == victim {
                    latestCapturedID = lruOrder.last
                }
                if let sp = spillBySnapshot.removeValue(forKey: victim) {
                    trackedSpills.remove(sp)
                    evictedSpillPaths.append(sp)
                }
            }
        }
        lock.unlock()

        for path in evictedSpillPaths {
            removeSpillFile(atPath: path)
        }
        return snapshot
    }

    /// Allocate an ID, stamp deterministic object_refs onto nodes if missing, store, and return the Snapshot.
    @discardableResult
    func record(
        windowID: Int,
        pid: pid_t,
        bounds: CGRect = .zero,
        capturedAt: Date = Date(),
        elements: [AXUIElement] = [],
        menus: Set<Int> = [],
        nodes: [J],
        texts: Texts = Texts(),
        windowElement: AXUIElement? = nil
    ) -> Snapshot {
        let id = nextID()
        let (stamped, refs) = Self.assignObjectRefs(nodes, windowID: windowID)
        let snap = Snapshot(
            id: id,
            windowID: windowID,
            pid: pid,
            bounds: bounds,
            capturedAt: capturedAt,
            elements: elements,
            menus: menus,
            nodes: stamped,
            texts: texts,
            objectRefs: refs,
            windowElement: windowElement
        )
        return put(snap)
    }

    /// Retrieve a snapshot by ID (or the latest captured snapshot when ID is nil), promoting it to MRU.
    func get(_ id: String? = nil) -> Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        let targetID: String?
        if let id, !id.isEmpty {
            targetID = id
        } else {
            targetID = latestCapturedID ?? lruOrder.last
        }
        guard let key = targetID, let snap = snapshots[key] else { return nil }
        touchLocked(key)
        return snap
    }

    /// Retrieve the most recent cached snapshot for a specific window, promoting it to MRU.
    func getForWindow(_ windowID: Int) -> Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let id = latestByWindow[windowID], let snap = snapshots[id] else { return nil }
        touchLocked(id)
        return snap
    }

    /// Mutate the stored Texts tracker for a snapshot (for example after set_value replaces truncated text).
    func updateTexts(snapshotID: String, _ mutate: (inout Texts) throws -> Void) rethrows {
        lock.lock()
        defer { lock.unlock() }
        guard var snap = snapshots[snapshotID] else { return }
        try mutate(&snap.texts)
        snapshots[snapshotID] = snap
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return snapshots.count
    }

    /// Snapshot IDs in LRU-to-MRU order.
    var allIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lruOrder
    }

    var latestID: String? {
        lock.lock()
        defer { lock.unlock() }
        return latestCapturedID ?? lruOrder.last
    }

    func clear() {
        lock.lock()
        snapshots.removeAll()
        lruOrder.removeAll()
        latestCapturedID = nil
        latestByWindow.removeAll()
        evictedIDs.removeAll()
        evictedOrder.removeAll()
        maxAssignedNumericID = 0
        let spills = Array(trackedSpills)
        trackedSpills.removeAll()
        spillBySnapshot.removeAll()
        lock.unlock()

        for path in spills {
            removeSpillFile(atPath: path)
        }
    }

    private func touchLocked(_ id: String) {
        if let idx = lruOrder.firstIndex(of: id) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(id)
    }

    func requireSnapshot(_ snapshotID: String?) throws -> Snapshot {
        lock.lock()
        defer { lock.unlock() }

        if let id = snapshotID, !id.isEmpty {
            if let snap = snapshots[id] {
                touchLocked(id)
                return snap
            }
            let wasEvictedNumeric = Int(id).map { $0 >= 1 && $0 <= maxAssignedNumericID } ?? false
            if evictedIDs.contains(id) || wasEvictedNumeric {
                throw Refused("Snapshot \(id) was replaced by newer snapshots. Call get_app_state again.")
            }
            if snapshots.isEmpty {
                throw Refused("There is no snapshot yet. Call get_app_state first.")
            }
            throw Refused("Unknown snapshot_id \(id). Call get_app_state first.")
        }

        guard let key = latestCapturedID ?? lruOrder.last, let snap = snapshots[key] else {
            throw Refused("There is no snapshot yet. Call get_app_state first.")
        }
        touchLocked(key)
        return snap
    }

    // ---- Object references & structural keys

    /// Stamp deterministic structural object_ref strings onto nodes that do not already carry one.
    static func assignObjectRefs(_ nodes: [J], windowID: Int) -> (nodes: [J], objectRefs: [String: Int]) {
        let keys = structuralKeys(for: nodes, windowID: windowID)
        var out = nodes
        var refs: [String: Int] = [:]
        for i in out.indices {
            let idx = axInt(out[i]["index"]) ?? i
            let ref = keys[i]
            if (out[i]["object_ref"] as? String)?.isEmpty != false {
                out[i]["object_ref"] = ref
            }
            let effectiveRef = (out[i]["object_ref"] as? String) ?? ref
            if refs[effectiveRef] == nil {
                refs[effectiveRef] = idx
            }
        }
        return (out, refs)
    }

    /// Build a lookup map of object_ref -> element_index for a node array.
    static func indexObjectRefs(_ nodes: [J], windowID: Int) -> [String: Int] {
        let keys = structuralKeys(for: nodes, windowID: windowID)
        var refs: [String: Int] = [:]
        for i in nodes.indices {
            let idx = axInt(nodes[i]["index"]) ?? i
            let ref = keys[i]
            if refs[ref] == nil {
                refs[ref] = idx
            }
        }
        return refs
    }

    /// Compute one unique key per node (preferring explicit object_ref, falling back to structural path).
    static func structuralKeys(for nodes: [J], windowID: Int) -> [String] {
        var posByIndex: [Int: Int] = [:]
        var parentByPos = [Int?](repeating: nil, count: nodes.count)
        for i in nodes.indices {
            let idx = axInt(nodes[i]["index"]) ?? i
            posByIndex[idx] = i
        }
        for i in nodes.indices {
            if let pIdx = axInt(nodes[i]["parent_index"]), let pPos = posByIndex[pIdx], pPos != i {
                parentByPos[i] = pPos
            }
        }

        // Sibling ordinal among nodes sharing the same (parentPos, roleSlug).
        struct SiblingKey: Hashable {
            let parent: Int
            let role: String
        }
        var siblingCounts: [SiblingKey: Int] = [:]
        var localSegment = [String](repeating: "", count: nodes.count)
        for i in nodes.indices {
            let slug = roleSlug(nodes[i]["role"] as? String ?? "node")
            if let ident = nodes[i]["element_identifier"] as? String, !ident.isEmpty {
                localSegment[i] = "\(slug)#\(ident)"
            } else {
                let sKey = SiblingKey(parent: parentByPos[i] ?? -1, role: slug)
                let ord = siblingCounts[sKey, default: 0]
                siblingCounts[sKey] = ord + 1
                localSegment[i] = "\(slug)[\(ord)]"
            }
        }

        var pathMemo = [String?](repeating: nil, count: nodes.count)
        func path(for pos: Int) -> String {
            if let cached = pathMemo[pos] { return cached }
            var chain: [Int] = []
            var seen = Set<Int>()
            var cur: Int? = pos
            while let c = cur {
                if let cached = pathMemo[c] {
                    var built = cached
                    for step in chain.reversed() {
                        built += "/" + localSegment[step]
                        pathMemo[step] = built
                    }
                    return pathMemo[pos]!
                }
                if !seen.insert(c).inserted {
                    break
                }
                chain.append(c)
                cur = parentByPos[c]
            }
            var built = ""
            for step in chain.reversed() {
                built = built.isEmpty ? localSegment[step] : (built + "/" + localSegment[step])
                pathMemo[step] = built
            }
            return pathMemo[pos] ?? localSegment[pos]
        }

        var usedKeys: [String: Int] = [:]
        var result = [String](repeating: "", count: nodes.count)
        for i in nodes.indices {
            let base: String
            if let explicit = nodes[i]["object_ref"] as? String, !explicit.isEmpty {
                base = explicit
            } else {
                base = "w\(windowID):\(path(for: i))"
            }
            let seenCount = usedKeys[base, default: 0]
            usedKeys[base] = seenCount + 1
            result[i] = seenCount == 0 ? base : "\(base)#\(seenCount + 1)"
        }
        return result
    }

    // ---- Semantic matching & resolution

    private struct MatchScore: Comparable {
        let exactName: Int
        let exactText: Int
        let exactRole: Int
        let isShowing: Int
        let isSensitive: Int

        static func < (lhs: MatchScore, rhs: MatchScore) -> Bool {
            if lhs.exactName != rhs.exactName { return lhs.exactName < rhs.exactName }
            if lhs.exactText != rhs.exactText { return lhs.exactText < rhs.exactText }
            if lhs.exactRole != rhs.exactRole { return lhs.exactRole < rhs.exactRole }
            if lhs.isShowing != rhs.isShowing { return lhs.isShowing < rhs.isShowing }
            return lhs.isSensitive < rhs.isSensitive
        }
    }

    /// Return all matching node indices in a node list ordered deterministically by best score, then ascending index.
    static func matchNodes(_ nodes: [J], selector: ElementSelector) -> [Int] {
        guard !selector.isEmpty else { return [] }
        return rankedMatches(in: nodes, selector: selector).map(\.index)
    }

    /// Return all matching node indices ordered deterministically by best score, then ascending index.
    func match(snapshotID: String? = nil, selector: ElementSelector) throws -> [Int] {
        guard !selector.isEmpty else {
            throw Refused("Selector must set at least one of role, name, text, or states.")
        }
        let snap = try requireSnapshot(snapshotID)
        return Self.rankedMatches(in: snap.nodes, selector: selector).map(\.index)
    }

    /// Resolve a target element in a cached snapshot by element_index, object_ref, or semantic selector.
    func resolve(
        snapshotID: String? = nil,
        elementIndex: Int? = nil,
        objectRef: String? = nil,
        selector: ElementSelector? = nil
    ) throws -> (snapshot: Snapshot, index: Int) {
        let snap = try requireSnapshot(snapshotID)
        let cleanRef = (objectRef?.isEmpty == false) ? objectRef : nil
        let cleanSel = (selector?.isEmpty == false) ? selector : nil

        if let idx = elementIndex {
            let limit = snap.nodes.isEmpty ? snap.elements.count : snap.nodes.count
            guard idx >= 0, idx < limit else {
                throw Refused("There is no such element (index \(idx)).")
            }
            if let ref = cleanRef {
                guard let refIdx = Self.lookupObjectRef(ref, in: snap), refIdx == idx else {
                    throw Refused("element_index \(idx) does not match object_ref \(ref).")
                }
            }
            return (snap, idx)
        }

        if let ref = cleanRef {
            guard let idx = Self.lookupObjectRef(ref, in: snap) else {
                throw Refused("No element matches object_ref \(ref) in snapshot \(snap.id).")
            }
            return (snap, idx)
        }

        if let sel = cleanSel {
            let matches = Self.rankedMatches(in: snap.nodes, selector: sel)
            guard let top = matches.first else {
                throw Refused("No element matches \(sel.describe()).")
            }
            let tied = matches.filter { $0.score == top.score }
            if tied.count > 1 {
                let preview = tied.prefix(5).map { entry -> String in
                    let role = entry.node["role"] as? String ?? "element"
                    let name = entry.node["name"] as? String ?? ""
                    return name.isEmpty ? "index \(entry.index): \(role)" : "index \(entry.index): \(role) \"\(name)\""
                }.joined(separator: ", ")
                let suffix = tied.count > 5 ? ", ..." : ""
                throw Refused("Ambiguous selector: \(tied.count) elements match \(sel.describe()) [\(preview)\(suffix)]. Use element_index, object_ref, or a more specific selector.")
            }
            return (snap, top.index)
        }

        throw Refused("Specify element_index, object_ref, or a selector (role, name, text, states).")
    }

    /// Follow the original AX element across reordering. A replacement at the same index is not a match.
    static func waitMatch(in snap: Snapshot, element: AXUIElement?, ref: String?, selector: ElementSelector?) -> Int? {
        let hits = selector.map { matchNodes(snap.nodes, selector: $0) }
        let index: Int?
        if let element {
            index = snap.elements.firstIndex(of: element)
        } else if let ref {
            index = lookupObjectRef(ref, in: snap)
        } else {
            return hits?.first
        }
        guard let index, snap.nodes.indices.contains(index), hits?.contains(index) != false else { return nil }
        return index
    }

    private static func lookupObjectRef(_ ref: String, in snap: Snapshot) -> Int? {
        if let idx = snap.objectRefs[ref] { return idx }
        for (i, node) in snap.nodes.enumerated() {
            if let nodeRef = node["object_ref"] as? String, nodeRef == ref {
                return Self.axInt(node["index"]) ?? i
            }
            if let ident = node["element_identifier"] as? String, ident == ref {
                return Self.axInt(node["index"]) ?? i
            }
        }
        return nil
    }

    private static func rankedMatches(in nodes: [J], selector: ElementSelector) -> [(index: Int, score: MatchScore, node: J)] {
        var hits: [(index: Int, score: MatchScore, node: J)] = []
        let wantedRole = selector.role.map(normalizeRole)

        for (pos, node) in nodes.enumerated() {
            let rawRole = node["role"] as? String ?? ""
            let normRole = normalizeRole(rawRole)
            let nodeName = node["name"] as? String ?? ""
            let nodeDesc = node["description"] as? String ?? ""
            let textContent = (node["text"] as? J)?["content"] as? String ?? ""
            let nodeStates = Set((node["states"] as? [String] ?? []).map { $0.lowercased() })

            var exactRole = 0
            if let wantedRole {
                let rawContains = rawRole.range(of: selector.role!, options: .caseInsensitive) != nil
                let normContains = normRole.contains(wantedRole)
                guard rawContains || normContains else { continue }
                if normRole == wantedRole { exactRole = 1 }
            }

            var exactName = 0
            if let wantedName = selector.name {
                guard nodeName.range(of: wantedName, options: .caseInsensitive) != nil else { continue }
                if nodeName.caseInsensitiveCompare(wantedName) == .orderedSame { exactName = 1 }
            }

            var exactText = 0
            if let wantedText = selector.text {
                let inContent = textContent.range(of: wantedText, options: .caseInsensitive) != nil
                let inName = nodeName.range(of: wantedText, options: .caseInsensitive) != nil
                let inDesc = nodeDesc.range(of: wantedText, options: .caseInsensitive) != nil
                guard inContent || inName || inDesc else { continue }
                if textContent.caseInsensitiveCompare(wantedText) == .orderedSame ||
                    nodeName.caseInsensitiveCompare(wantedText) == .orderedSame {
                    exactText = 1
                }
            }

            if let wantedStates = selector.states {
                guard wantedStates.allSatisfy({ nodeStates.contains($0) }) else { continue }
            }

            let score = MatchScore(
                exactName: exactName,
                exactText: exactText,
                exactRole: exactRole,
                isShowing: nodeStates.contains("showing") ? 1 : 0,
                isSensitive: nodeStates.contains("sensitive") ? 1 : 0
            )
            let idx = axInt(node["index"]) ?? pos
            hits.append((index: idx, score: score, node: node))
        }

        hits.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.index < b.index
        }
        return hits
    }

    // ---- Tree projection, interactive_only collapsing & spill-to-file

    /// Return whether a node is interactive (control role, editable, focused, or exposes actions).
    static func isInteractive(_ node: J) -> Bool {
        let role = normalizeRole(node["role"] as? String ?? "")
        if interactiveRoles.contains(role) { return true }
        if isTrue(node["supports_editable_text"]) { return true }
        if let states = node["states"] as? [String],
           states.contains(where: { let l = $0.lowercased(); return l == "editable" || l == "focused" }) {
            return true
        }
        if let actions = node["actions"] as? [String], !actions.isEmpty {
            return true
        }
        return false
    }

    /// Filter to interactive nodes while collapsing parent_index through dropped non-interactive ancestors.
    static func collapseInteractive(_ nodes: [J]) -> [J] {
        var parentByIndex: [Int: Int] = [:]
        for (pos, node) in nodes.enumerated() {
            let idx = axInt(node["index"]) ?? pos
            if let p = axInt(node["parent_index"]) {
                parentByIndex[idx] = p
            }
        }

        var keptIndices = Set<Int>()
        var keptNodes: [(idx: Int, node: J)] = []
        for (pos, node) in nodes.enumerated() {
            if isInteractive(node) {
                let idx = axInt(node["index"]) ?? pos
                keptIndices.insert(idx)
                keptNodes.append((idx, node))
            }
        }

        var collapsed: [J] = []
        collapsed.reserveCapacity(keptNodes.count)
        for (idx, var node) in keptNodes {
            var visited: Set<Int> = [idx]
            var cur = parentByIndex[idx]
            var newParent: Int?
            while let p = cur {
                if !visited.insert(p).inserted { break }
                if keptIndices.contains(p) {
                    newParent = p
                    break
                }
                cur = parentByIndex[p]
            }
            if let newParent {
                node["parent_index"] = newParent
            } else {
                node.removeValue(forKey: "parent_index")
            }
            collapsed.append(node)
        }
        return collapsed
    }

    /// Project a single node according to TreeDetail.
    static func projectNode(_ node: J, detail: TreeDetail) -> J {
        switch detail {
        case .full:
            return node
        case .compact:
            var out: J = [:]
            if let v = node["index"] { out["index"] = v }
            if let v = node["role"] { out["role"] = v }
            if let v = node["name"] { out["name"] = v }
            if isTrue(node["name_truncated"]) { out["name_truncated"] = true }
            if let v = node["states"] { out["states"] = v }
            if let v = node["bounds"] { out["bounds"] = v }
            if let v = node["parent_index"] { out["parent_index"] = v }
            if let v = node["text"] { out["text"] = v }
            if isTrue(node["supports_editable_text"]) { out["supports_editable_text"] = true }
            if let v = node["value"] { out["value"] = v }
            if let acts = node["actions"] as? [String], !acts.isEmpty { out["actions"] = acts }
            if let ref = node["object_ref"] as? String, !ref.isEmpty { out["object_ref"] = ref }
            if let ident = node["element_identifier"] as? String, !ident.isEmpty { out["element_identifier"] = ident }
            return out
        case .minimal:
            var out: J = [:]
            if let v = node["index"] { out["index"] = v }
            if let v = node["role"] { out["role"] = v }
            if let name = node["name"] as? String, !name.isEmpty { out["name"] = name }
            if isTrue(node["name_truncated"]) { out["name_truncated"] = true }
            if let v = node["parent_index"] { out["parent_index"] = v }
            if let t = node["text"] as? J {
                var compactText: J = [:]
                if let content = t["content"] as? String { compactText["content"] = content }
                if isTrue(t["truncated"]) { compactText["truncated"] = true }
                if let count = t["character_count"] { compactText["character_count"] = count }
                if !compactText.isEmpty { out["text"] = compactText }
            }
            if let val = node["value"] as? J, let cur = val["current"] {
                out["value"] = ["current": cur]
            }
            if let states = node["states"] as? [String] {
                let notable = states.filter { minimalNoteworthyStates.contains($0.lowercased()) }
                if !notable.isEmpty { out["states"] = notable }
            }
            return out
        }
    }

    /// Project nodes for inline response within `maxBytes`, spilling full projected nodes to a 0600 file on overflow
    /// (or when `maxBytes == 0` and nodes are non-empty).
    func project(
        _ nodes: [J],
        interactiveOnly: Bool = false,
        detail: TreeDetail = .compact,
        maxBytes: Int = SnapshotStore.defaultMaxTreeBytes,
        snapshotID: String? = nil
    ) -> (inline: [J], partial: Bool, spill: J?) {
        let filtered = interactiveOnly ? Self.collapseInteractive(nodes) : nodes
        let projected = filtered.map { Self.projectNode($0, detail: detail) }

        guard !projected.isEmpty else {
            return ([], false, nil)
        }

        let budget = max(0, maxBytes)
        let serializedNodes = projected.map { text($0) }
        let totalBytes = 2 + serializedNodes.reduce(0) { $0 + $1.utf8.count } + max(0, serializedNodes.count - 1)

        if budget > 0, totalBytes <= budget {
            return (projected, false, nil)
        }

        var inline: [J] = []
        if budget > 0 {
            var used = 2 // '[' and ']'
            for (i, s) in serializedNodes.enumerated() {
                let need = s.utf8.count + (inline.isEmpty ? 0 : 1)
                if used + need > budget { break }
                used += need
                inline.append(projected[i])
            }
        }

        let fullJSON = "[" + serializedNodes.joined(separator: ",") + "]"
        let fullData = Data(fullJSON.utf8)

        let spillMeta: J
        do {
            let fileURL = try writeSpillFile(fullData, snapshotID: snapshotID)
            spillMeta = [
                "path": fileURL.path,
                "bytes": fullData.count,
                "total_nodes": projected.count,
                "inline_nodes": inline.count,
                "omitted_nodes": projected.count - inline.count,
                "detail": detail.rawValue,
                "interactive_only": interactiveOnly,
            ]
        } catch {
            let reason = (error as? Refused)?.why ?? error.localizedDescription
            spillMeta = [
                "error": reason,
                "bytes": fullData.count,
                "total_nodes": projected.count,
                "inline_nodes": inline.count,
                "omitted_nodes": projected.count - inline.count,
            ]
        }

        return (inline, true, spillMeta)
    }

    // ---- Spill file management (0700 dir, 0600 files, TTL sweep, overwrite & exit sweep)

    private func ensureSecureSpillDirectory() throws {
        let dirPath = spillDirectory.path
        var st = stat()
        if lstat(dirPath, &st) == 0 {
            let fileType = st.st_mode & S_IFMT
            guard fileType != S_IFLNK else {
                throw Refused("Spill directory path is a symlink and cannot be used safely.")
            }
            guard fileType == S_IFDIR else {
                throw Refused("Spill directory path exists and is not a directory.")
            }
            guard st.st_uid == getuid() else {
                throw Refused("Spill directory is not owned by the current user.")
            }
            if (st.st_mode & 0o777) != 0o700 {
                guard chmod(dirPath, 0o700) == 0 else {
                    throw Refused("Failed to enforce 0700 permissions on spill directory.")
                }
            }
            return
        }

        if mkdir(dirPath, 0o700) != 0 {
            if errno == ENOENT {
                try FileManager.default.createDirectory(at: spillDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } else if errno != EEXIST {
                throw Refused("Failed to create spill directory: \(String(cString: strerror(errno))).")
            }
        }
        guard lstat(dirPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            throw Refused("Spill directory failed security verification after creation.")
        }
        guard chmod(dirPath, 0o700) == 0 else {
            throw Refused("Failed to set 0700 permissions on spill directory.")
        }
    }

    private func writeSpillFile(_ data: Data, snapshotID: String?) throws -> URL {
        try ensureSecureSpillDirectory()
        sweepExpiredSpills()

        lock.lock()
        spillSeq += 1
        let seq = spillSeq
        let existedInSnapshots = snapshotID.map { snapshots[$0] != nil } ?? false
        let previousPath = snapshotID.flatMap { spillBySnapshot.removeValue(forKey: $0) }
        if let previousPath { trackedSpills.remove(previousPath) }
        lock.unlock()

        if let previousPath {
            removeSpillFile(atPath: previousPath)
        }

        let safeTag = snapshotID.map { id in
            String(id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }.prefix(32))
        } ?? "anon"
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let filename = "tree-\(getpid())-\(safeTag)-\(seq)-\(token).json"
        let fileURL = spillDirectory.appendingPathComponent(filename, isDirectory: false)
        let path = fileURL.path

        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw Refused("Failed to create spill file: \(String(cString: strerror(errno))).")
        }

        var writeOK = true
        if fchmod(fd, 0o600) != 0 {
            writeOK = false
        }
        if writeOK {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n <= 0 {
                        if errno == EINTR { continue }
                        writeOK = false
                        break
                    }
                    written += n
                }
            }
        }
        let closeRC = close(fd)
        if !writeOK || closeRC != 0 {
            _ = unlink(path)
            throw Refused("Failed to write spill file.")
        }

        var concurrentPrevPath: String?
        var evictedWhileWriting = false
        lock.lock()
        if let snapshotID {
            if existedInSnapshots && snapshots[snapshotID] == nil {
                evictedWhileWriting = true
            } else {
                if let existing = spillBySnapshot[snapshotID] {
                    trackedSpills.remove(existing)
                    concurrentPrevPath = existing
                }
                spillBySnapshot[snapshotID] = path
                trackedSpills.insert(path)
            }
        } else {
            trackedSpills.insert(path)
        }
        lock.unlock()

        if let concurrentPrevPath {
            removeSpillFile(atPath: concurrentPrevPath)
        }
        if evictedWhileWriting {
            _ = unlink(path)
            throw Refused("Snapshot \(snapshotID ?? "") was evicted while writing spill file.")
        }
        SpillExitRegistry.shared.register(file: path, directory: spillDirectory.path)
        return fileURL
    }

    private func removeSpillFile(atPath path: String) {
        _ = unlink(path)
        SpillExitRegistry.shared.unregister(file: path)
    }

    /// Delete any regular spill files in `spillDirectory` older than `spillTTL`.
    @discardableResult
    func sweepExpiredSpills(now: Date = Date()) -> Int {
        let dirPath = spillDirectory.path
        var dirStat = stat()
        guard lstat(dirPath, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == getuid() else {
            return 0
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else {
            return 0
        }
        let uid = getuid()
        var removed = 0
        for name in names where name.hasSuffix(".json") {
            let fullPath = spillDirectory.appendingPathComponent(name, isDirectory: false).path
            var st = stat()
            guard lstat(fullPath, &st) == 0 else { continue }
            guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == uid else { continue }
            let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9)
            if now.timeIntervalSince(mtime) >= spillTTL {
                if unlink(fullPath) == 0 {
                    removed += 1
                    lock.lock()
                    trackedSpills.remove(fullPath)
                    spillBySnapshot = spillBySnapshot.filter { $0.value != fullPath }
                    lock.unlock()
                    SpillExitRegistry.shared.unregister(file: fullPath)
                }
            }
        }
        return removed
    }

    /// Remove all spill files created by this store instance.
    func cleanupSpills() {
        lock.lock()
        let paths = Array(trackedSpills)
        trackedSpills.removeAll()
        spillBySnapshot.removeAll()
        lock.unlock()
        for path in paths {
            removeSpillFile(atPath: path)
        }
    }

    // ---- Tree paging (get_tree_page)

    /// Page and filter a cached snapshot without re-querying AX.
    func page(
        snapshotID: String? = nil,
        offset: Int = 0,
        query: String? = nil,
        role: String? = nil,
        within: Int? = nil,
        interactiveOnly: Bool = false,
        detail: TreeDetail = .compact,
        maxBytes: Int = SnapshotStore.defaultMaxTreeBytes,
        pageLimit: Int = 200
    ) throws -> J {
        guard offset >= 0 else {
            throw Refused("offset must be 0 or greater.")
        }
        let snap = try requireSnapshot(snapshotID)

        // Subtree membership is computed on the original tree before interactive collapsing.
        var allowedSubtree: Set<Int>?
        if let within {
            var known = Set<Int>()
            var childrenByParent: [Int: [Int]] = [:]
            for (pos, node) in snap.nodes.enumerated() {
                let idx = Self.axInt(node["index"]) ?? pos
                known.insert(idx)
                if let p = Self.axInt(node["parent_index"]) {
                    childrenByParent[p, default: []].append(idx)
                }
            }
            guard known.contains(within) else {
                throw Refused("There is no such element (within=\(within)).")
            }
            var subtree: Set<Int> = [within]
            var queue: [Int] = [within]
            var head = 0
            while head < queue.count {
                let cur = queue[head]
                head += 1
                for child in childrenByParent[cur] ?? [] {
                    if subtree.insert(child).inserted {
                        queue.append(child)
                    }
                }
            }
            allowedSubtree = subtree
        }

        var working = interactiveOnly ? Self.collapseInteractive(snap.nodes) : snap.nodes

        if let allowedSubtree {
            working = working.enumerated().compactMap { pos, node in
                let idx = Self.axInt(node["index"]) ?? pos
                return allowedSubtree.contains(idx) ? node : nil
            }
        }

        if let rawRole = role?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRole.isEmpty {
            let normWanted = Self.normalizeRole(rawRole)
            working = working.filter { node in
                let nodeRole = node["role"] as? String ?? ""
                return nodeRole.range(of: rawRole, options: .caseInsensitive) != nil ||
                    Self.normalizeRole(nodeRole).contains(normWanted)
            }
        }

        if let q = query, !q.isEmpty {
            working = working.filter { node in
                if let name = node["name"] as? String, name.range(of: q, options: .caseInsensitive) != nil { return true }
                if let r = node["role"] as? String, r.range(of: q, options: .caseInsensitive) != nil { return true }
                if let desc = node["description"] as? String, desc.range(of: q, options: .caseInsensitive) != nil { return true }
                if let ref = node["object_ref"] as? String, ref.range(of: q, options: .caseInsensitive) != nil { return true }
                if let content = (node["text"] as? J)?["content"] as? String, content.range(of: q, options: .caseInsensitive) != nil { return true }
                return false
            }
        }

        let projected = working.map { Self.projectNode($0, detail: detail) }
        let totalNodes = projected.count
        let limit = max(1, pageLimit)
        let budget = max(1, maxBytes)

        var pageNodes: [J] = []
        if offset < totalNodes {
            var used = 2
            for i in offset..<totalNodes {
                if pageNodes.count >= limit { break }
                let serialized = text(projected[i])
                let need = serialized.utf8.count + (pageNodes.isEmpty ? 0 : 1)
                if !pageNodes.isEmpty, used + need > budget { break }
                used += need
                pageNodes.append(projected[i])
            }
        }

        let nextOffset: Int? = (offset + pageNodes.count < totalNodes) ? (offset + pageNodes.count) : nil

        var out: J = [
            "snapshot_id": snap.id,
            "window_id": snap.windowID,
            "offset": offset,
            "total_nodes": totalNodes,
            "returned_nodes": pageNodes.count,
            "has_more": nextOffset != nil,
            "nodes": pageNodes,
            "detail": detail.rawValue,
            "interactive_only": interactiveOnly,
        ]
        if let nextOffset {
            out["next_offset"] = nextOffset
        }
        return out
    }

    // ---- Structural diffing (diff_against)

    /// Compute incremental delta between a cached snapshot (`oldID`) and `newSnap` by object_ref/structural key.
    func diff(from oldID: String, to newSnap: Snapshot, interactiveOnly: Bool = false, detail: TreeDetail = .compact) throws -> J {
        let oldSnap = try requireSnapshot(oldID)
        return Self.computeDiff(from: oldSnap, to: newSnap, interactiveOnly: interactiveOnly, detail: detail)
    }

    static func computeDiff(from oldSnap: Snapshot, to newSnap: Snapshot, interactiveOnly: Bool = false, detail: TreeDetail = .compact) -> J {
        let oldBaseKeys = structuralKeys(for: oldSnap.nodes, windowID: oldSnap.windowID)
        let newBaseKeys = structuralKeys(for: newSnap.nodes, windowID: newSnap.windowID)

        var stampedOld: [J] = []
        stampedOld.reserveCapacity(oldSnap.nodes.count)
        for i in oldSnap.nodes.indices {
            var n = oldSnap.nodes[i]
            if (n["object_ref"] as? String)?.isEmpty != false { n["object_ref"] = oldBaseKeys[i] }
            stampedOld.append(n)
        }
        var stampedNew: [J] = []
        stampedNew.reserveCapacity(newSnap.nodes.count)
        for i in newSnap.nodes.indices {
            var n = newSnap.nodes[i]
            if (n["object_ref"] as? String)?.isEmpty != false { n["object_ref"] = newBaseKeys[i] }
            stampedNew.append(n)
        }

        let oldNodes = interactiveOnly ? collapseInteractive(stampedOld) : stampedOld
        let newNodes = interactiveOnly ? collapseInteractive(stampedNew) : stampedNew
        let oldKeys = oldNodes.enumerated().map { idx, n in (n["object_ref"] as? String) ?? "old-\(idx)" }
        let newKeys = newNodes.enumerated().map { idx, n in (n["object_ref"] as? String) ?? "new-\(idx)" }

        var oldByKey: [String: J] = [:]
        oldByKey.reserveCapacity(oldNodes.count)
        for i in oldNodes.indices {
            oldByKey[oldKeys[i]] = oldNodes[i]
        }

        var newKeySet = Set<String>()
        newKeySet.reserveCapacity(newNodes.count)
        for k in newKeys { newKeySet.insert(k) }

        var added: [J] = []
        var changed: [J] = []
        var unchangedCount = 0

        for i in newNodes.indices {
            let key = newKeys[i]
            let newNode = newNodes[i]

            guard let oldNode = oldByKey[key] else {
                added.append(projectNode(newNode, detail: detail))
                continue
            }

            let delta = changedFields(from: oldNode, to: newNode)
            if delta.fields.isEmpty {
                unchangedCount += 1
            } else {
                var entry = projectNode(newNode, detail: detail)
                entry["object_ref"] = key
                entry["changed_fields"] = delta.fields
                entry["previous"] = delta.previous
                changed.append(entry)
            }
        }

        var removed: [J] = []
        for i in oldNodes.indices {
            let key = oldKeys[i]
            if !newKeySet.contains(key) {
                let oldNode = oldNodes[i]
                var item: J = [
                    "object_ref": key,
                    "role": oldNode["role"] as? String ?? "",
                    "name": oldNode["name"] as? String ?? "",
                ]
                if let idx = axInt(oldNode["index"]) { item["index"] = idx }
                if let pIdx = axInt(oldNode["parent_index"]) { item["parent_index"] = pIdx }
                removed.append(item)
            }
        }

        return [
            "from_snapshot_id": oldSnap.id,
            "to_snapshot_id": newSnap.id,
            "window_id": newSnap.windowID,
            "same_window": oldSnap.windowID == newSnap.windowID,
            "added": added,
            "removed": removed,
            "changed": changed,
            "unchanged_count": unchangedCount,
            "added_count": added.count,
            "removed_count": removed.count,
            "changed_count": changed.count,
        ]
    }

    private static func changedFields(from old: J, to new: J) -> (fields: [String], previous: J) {
        var fields: [String] = []
        var previous: J = [:]

        let oldRole = old["role"] as? String ?? ""
        let newRole = new["role"] as? String ?? ""
        if oldRole != newRole {
            fields.append("role")
            previous["role"] = oldRole
        }

        let oldName = old["name"] as? String ?? ""
        let newName = new["name"] as? String ?? ""
        if oldName != newName {
            fields.append("name")
            previous["name"] = oldName
        }

        let oldDesc = old["description"] as? String ?? ""
        let newDesc = new["description"] as? String ?? ""
        if oldDesc != newDesc {
            fields.append("description")
            previous["description"] = oldDesc
        }

        let oldStates = Set(old["states"] as? [String] ?? [])
        let newStates = Set(new["states"] as? [String] ?? [])
        if oldStates != newStates {
            fields.append("states")
            previous["states"] = old["states"] as? [String] ?? []
        }

        let oldEditable = isTrue(old["supports_editable_text"])
        let newEditable = isTrue(new["supports_editable_text"])
        if oldEditable != newEditable {
            fields.append("supports_editable_text")
            previous["supports_editable_text"] = oldEditable
        }

        if !equalText(old["text"] as? J, new["text"] as? J) {
            fields.append("text")
            previous["text"] = old["text"] ?? NSNull()
        }

        if !equalValue(old["value"] as? J, new["value"] as? J) {
            fields.append("value")
            previous["value"] = old["value"] ?? NSNull()
        }

        if !equalBounds(old["bounds"] as? J, new["bounds"] as? J) {
            fields.append("bounds")
            previous["bounds"] = old["bounds"] ?? NSNull()
        }

        let oldActions = Set(old["actions"] as? [String] ?? [])
        let newActions = Set(new["actions"] as? [String] ?? [])
        if oldActions != newActions {
            fields.append("actions")
            previous["actions"] = old["actions"] as? [String] ?? []
        }

        return (fields, previous)
    }

    // ---- Internal helpers

    private static func normalizeRole(_ role: String) -> String {
        role.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
    }

    private static func roleSlug(_ role: String) -> String {
        let normalized = normalizeRole(role)
        let slug = normalized.split(whereSeparator: \.isWhitespace).joined(separator: "_")
        return slug.isEmpty ? "node" : slug
    }

    private static func axInt(_ v: Any?) -> Int? {
        guard let v else { return nil }
        if CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() { return nil }
        if let n = v as? Int { return n }
        return (v as? NSNumber)?.intValue
    }

    private static func axDouble(_ v: Any?) -> Double? {
        guard let v else { return nil }
        if CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() { return nil }
        if let d = v as? Double { return d }
        return (v as? NSNumber)?.doubleValue
    }

    private static func equalBounds(_ a: J?, _ b: J?) -> Bool {
        if a == nil && b == nil { return true }
        guard let a, let b else { return false }
        let keys = ["x", "y", "width", "height"]
        for k in keys {
            guard let va = axDouble(a[k]), let vb = axDouble(b[k]) else {
                if a[k] == nil && b[k] == nil { continue }
                return false
            }
            if abs(va - vb) > 0.5 { return false }
        }
        return true
    }

    private static func equalValue(_ a: J?, _ b: J?) -> Bool {
        if a == nil && b == nil { return true }
        guard let a, let b else { return false }
        let keys = ["current", "minimum", "maximum", "minimum_increment"]
        for k in keys {
            let va = axDouble(a[k])
            let vb = axDouble(b[k])
            switch (va, vb) {
            case (nil, nil): continue
            case let (x?, y?):
                if abs(x - y) > 1e-6 * max(1.0, abs(x)) { return false }
            default:
                return false
            }
        }
        return true
    }

    private static func sortedJSON(_ v: Any) -> String {
        if JSONSerialization.isValidJSONObject(v),
           let data = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return text(v)
    }

    private static func equalText(_ a: J?, _ b: J?) -> Bool {
        if a == nil && b == nil { return true }
        guard let a, let b else { return false }
        if (a["content"] as? String) != (b["content"] as? String) { return false }
        if axInt(a["character_count"]) != axInt(b["character_count"]) { return false }
        if isTrue(a["truncated"]) != isTrue(b["truncated"]) { return false }
        if axInt(a["caret_offset"]) != axInt(b["caret_offset"]) { return false }
        if sortedJSON(a["selections"] ?? []) != sortedJSON(b["selections"] ?? []) { return false }
        return true
    }
}
