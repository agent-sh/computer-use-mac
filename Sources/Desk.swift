import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin
import ScreenCaptureKit

private func deskOnMain<T>(_ work: () -> T) -> T {
    Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
}

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> Int32

/// The window a click at `place` hits, of all windows when `window` is 0 and `order` is 1.
/// NSWindow.windowNumber(at:belowWindowWithWindowNumber:) asks the same, but only in a process with an NSApplication.
/// Inside another app's bundle that would make this server a second app with the same name.
@_silgen_name("CGSFindWindowAndOwner")
func CGSFindWindowAndOwner(_ connection: Int32, _ window: Int32, _ order: Int32, _ options: Int32, _ place: UnsafePointer<CGPoint>, _ inside: UnsafeMutablePointer<CGPoint>,
                           _ found: UnsafeMutablePointer<CGWindowID>, _ owner: UnsafeMutablePointer<Int32>) -> CGError

func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

func element(_ v: CFTypeRef?) -> AXUIElement? {
    guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
}

/// The words in a field. An empty one may have no value at all, which is not the same as no answer.
func content(of e: AXUIElement) -> String? {
    var v: CFTypeRef?
    let got = AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v)
    return got == .noValue ? "" : got == .success ? v as? String : nil
}

func window(_ e: AXUIElement) -> Int? {
    var id: CGWindowID = 0
    return _AXUIElementGetWindow(e, &id) == .success ? Int(id) : nil
}

func box(_ r: CGRect) -> J { ["x": r.minX, "y": r.minY, "width": r.width, "height": r.height] }

/// Thread-safe one-shot result handoff between a ScreenCaptureKit Task and the synchronous worker thread.
final class CaptureBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var timedOut = false
    private let sem = DispatchSemaphore(value: 0)

    func finish(_ value: Result<T, Error>) {
        lock.lock()
        let shouldSignal = !timedOut && result == nil
        if shouldSignal { result = value }
        lock.unlock()
        if shouldSignal { sem.signal() }
    }

    func wait(timeout seconds: Double, onTimeout: () -> Void) -> Result<T, Error> {
        let status = sem.wait(timeout: .now() + seconds)
        lock.lock()
        defer { lock.unlock() }
        if status == .timedOut, result == nil {
            timedOut = true
            onTimeout()
            return .failure(Refused("The picture took too long."))
        }
        return result ?? .failure(Refused("The picture took too long."))
    }
}

private final class IndicatorExitRegistry {
    static let shared = IndicatorExitRegistry()
    private let lock = NSLock()
    private var paths = Set<String>()
    private var installed = false

    func register(_ path: String) {
        lock.lock()
        paths.insert(path)
        if !installed {
            installed = true
            atexit { IndicatorExitRegistry.shared.sweepAll() }
        }
        lock.unlock()
    }

    func unregister(_ path: String) {
        lock.lock()
        paths.remove(path)
        lock.unlock()
    }

    func sweepAll() {
        lock.lock()
        let list = Array(paths)
        paths.removeAll()
        lock.unlock()
        for p in list { _ = unlink(p) }
    }
}

/// Optional Unix datagram IPC client for the companion visual activity indicator.
/// Active only when COMPUTER_USE_MAC_INDICATOR=1; zero syscalls or threads until first use or startIfEnabled().
final class IndicatorClient {
    let enabled: Bool
    private let socketDir: String
    private let targetPath: String
    private let replyPath: String
    private let hideText: Bool
    private let agentName: String
    private let lock = NSLock()
    private let ioLock = NSLock()
    private let ackCond = NSCondition()
    private let listenDone = DispatchGroup()
    private var sockFD: Int32 = -1
    private var wakeReadFD: Int32 = -1
    private var wakeWriteFD: Int32 = -1
    private var started = false
    private var connected = false
    private var lastAckID: String?
    private var seq: UInt64 = 0
    private var stopped = false
    private var listenThreadID: mach_port_t = 0
    private var _onCancel: (() -> Void)?

    var onCancel: (() -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onCancel
        }
        set {
            lock.lock()
            _onCancel = newValue
            lock.unlock()
        }
    }

    private static func trimTrailingSlashes(_ path: String) -> String {
        var s = path
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func ensurePrivateDirectory(_ dirPath: String) -> Bool {
        var st = stat()
        if lstat(dirPath, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
                return false
            }
            _ = Darwin.chmod(dirPath, 0o700)
            return true
        }
        do {
            try FileManager.default.createDirectory(
                atPath: dirPath,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return false
        }
        _ = Darwin.chmod(dirPath, 0o700)
        return lstat(dirPath, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == getuid()
    }

    /// Resolve (dir, defaultTargetPath) identically to Indicator/main.swift so daemon and client always agree.
    private static func resolveDefaultPaths(env: [String: String]) -> (dir: String, target: String) {
        let candidateBases: [String?] = [
            env["TMPDIR"],
            NSTemporaryDirectory(),
            FileManager.default.temporaryDirectory.path,
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache").path,
        ]
        var bases: [String] = []
        for raw in candidateBases {
            guard let raw, !raw.isEmpty else { continue }
            let clean = trimTrailingSlashes(raw)
            if !clean.isEmpty && !bases.contains(clean) { bases.append(clean) }
        }
        let uid = getuid()
        let layouts: [(dirName: String, sockName: String)] = [
            ("cu-mac-\(uid)", "ind.sock"),
            ("cm\(uid)", "i.sock"),
        ]
        for layout in layouts {
            for base in bases {
                let dir = "\(base)/\(layout.dirName)"
                let worstReply = "\(dir)/c-99999999.sock"
                let sock = "\(dir)/\(layout.sockName)"
                if worstReply.utf8.count <= 99 && sock.utf8.count <= 99 {
                    return (dir, sock)
                }
            }
        }
        let fallbackBase = trimTrailingSlashes(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache").path)
        let dir = "\(fallbackBase)/cm\(uid)"
        return (dir, "\(dir)/i.sock")
    }

    init(env: [String: String] = ProcessInfo.processInfo.environment) {
        let raw = env["COMPUTER_USE_MAC_INDICATOR"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        self.enabled = ["1", "true", "yes", "on"].contains(raw)
        let hideRaw = env["COMPUTER_USE_MAC_INDICATOR_HIDE_TEXT"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        self.hideText = ["1", "true", "yes", "on"].contains(hideRaw)
        self.agentName = env["COMPUTER_USE_MAC_AGENT_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? env["COMPUTER_USE_MAC_AGENT_NAME"]!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "agent"
        let resolved = Self.resolveDefaultPaths(env: env)
        self.socketDir = resolved.dir
        let customEnv = (env["COMPUTER_USE_MAC_INDICATOR_SOCKET"] ?? env["COMPUTER_USE_MAC_INDICATOR_SOCK"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let custom = customEnv, !custom.isEmpty, custom.utf8.count <= 99 {
            self.targetPath = custom
        } else {
            self.targetPath = resolved.target
        }
        self.replyPath = "\(resolved.dir)/c-\(getpid()).sock"
    }

    deinit {
        shutdown()
    }

    var status: J {
        lock.lock()
        let conn = connected
        lock.unlock()
        return ["enabled": enabled, "connected": conn]
    }

    /// Start the reply socket and Escape listener if enabled (safe to call multiple times).
    func startIfEnabled() {
        guard enabled else { return }
        ensureStarted()
    }

    private func ensureStarted() {
        guard enabled else { return }
        lock.lock()
        if started || stopped {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()
        startSocket()
    }

    private static func makeUnixAddr(_ path: String) -> (sockaddr_un, socklen_t)? {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard !bytes.isEmpty, bytes.count <= maxLen else { return nil }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<bytes.count { raw[i] = bytes[i] }
            raw[bytes.count] = 0
        }
        return (addr, socklen_t(MemoryLayout<sockaddr_un>.size))
    }

    private func startSocket() {
        guard Self.ensurePrivateDirectory(socketDir) else { return }
        var st = stat()
        if lstat(replyPath, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK else { return }
            _ = unlink(replyPath)
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let fl = fcntl(fd, F_GETFL)
        if fl >= 0 { _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK) }

        guard let built = Self.makeUnixAddr(replyPath) else {
            Darwin.close(fd)
            return
        }
        var addr = built.0
        let len = built.1
        let oldMask = umask(0o077)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len)
            }
        }
        _ = umask(oldMask)
        guard rc == 0 else {
            Darwin.close(fd)
            return
        }
        _ = Darwin.chmod(replyPath, 0o600)

        var wakePipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&wakePipe) == 0 else {
            Darwin.close(fd)
            _ = unlink(replyPath)
            return
        }
        _ = fcntl(wakePipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(wakePipe[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(wakePipe[0], F_SETFL, fcntl(wakePipe[0], F_GETFL) | O_NONBLOCK)
        _ = fcntl(wakePipe[1], F_SETFL, fcntl(wakePipe[1], F_GETFL) | O_NONBLOCK)

        lock.lock()
        if stopped {
            lock.unlock()
            Darwin.close(fd)
            Darwin.close(wakePipe[0])
            Darwin.close(wakePipe[1])
            _ = unlink(replyPath)
            return
        }
        sockFD = fd
        wakeReadFD = wakePipe[0]
        wakeWriteFD = wakePipe[1]
        let group = listenDone
        group.enter()
        lock.unlock()

        IndicatorExitRegistry.shared.register(replyPath)

        Thread.detachNewThread { [weak self] in
            let tid = pthread_mach_thread_np(pthread_self())
            if let s = self {
                s.lock.lock()
                s.listenThreadID = tid
                s.lock.unlock()
            }
            defer {
                if let s = self {
                    s.lock.lock()
                    if s.listenThreadID == tid { s.listenThreadID = 0 }
                    s.lock.unlock()
                }
                group.leave()
            }
            self?.listenLoop(fd: fd, wakeFD: wakePipe[0])
        }
    }

    private func listenLoop(fd: Int32, wakeFD: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            var pfds = [
                pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0),
            ]
            let prc = Darwin.poll(&pfds, 2, 250)
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { break }
            if prc < 0 {
                if errno == EINTR { continue }
                break
            }
            if prc == 0 { continue }
            if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 { break }
            if (pfds[0].revents & Int16(POLLERR | POLLNVAL | POLLHUP)) != 0 { break }
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            guard n > 0 else { continue }
            let data = Data(buf.prefix(n))
            guard let msg = try? JSONSerialization.jsonObject(with: data) as? J,
                  let kind = msg["type"] as? String else { continue }
            switch kind {
            case "capture_ack":
                let ackID = msg["id"] as? String ?? ""
                ackCond.lock()
                lastAckID = ackID
                ackCond.broadcast()
                ackCond.unlock()
            case "cancel":
                let cb = onCancel
                cb?()
            default:
                break
            }
        }
    }

    @discardableResult
    private func send(_ payload: J) -> Bool {
        guard enabled else { return false }
        ensureStarted()
        guard let built = Self.makeUnixAddr(targetPath) else { return false }
        var addr = built.0
        let len = built.1
        var msg = payload
        msg["reply_to"] = replyPath
        let data = Data(text(msg).utf8)

        ioLock.lock()
        lock.lock()
        let fd = stopped ? -1 : sockFD
        lock.unlock()
        guard fd >= 0 else {
            ioLock.unlock()
            return false
        }
        let sent = data.withUnsafeBytes { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, base, raw.count, 0, $0, len)
                }
            }
        }
        ioLock.unlock()

        let ok = sent == data.count
        lock.lock()
        connected = ok
        lock.unlock()
        return ok
    }

    func notifyAction(tool: String, point: CGPoint? = nil, key: String? = nil, textPreview: String? = nil) {
        guard enabled else { return }
        var payload: J = ["type": "action", "tool": tool, "agent": agentName]
        if let point {
            payload["x"] = point.x
            payload["y"] = point.y
        }
        if let key { payload["key"] = key }
        if let textPreview {
            payload["text"] = hideText ? String(repeating: "*", count: min(textPreview.count, 16)) : String(textPreview.suffix(24))
        }
        _ = send(payload)
    }

    func notifyIdle() {
        guard enabled else { return }
        _ = send(["type": "idle"])
    }

    func captureBegin() -> String? {
        guard enabled else { return nil }
        lock.lock()
        seq &+= 1
        let id = "\(getpid())-\(seq)"
        lock.unlock()
        ackCond.lock()
        lastAckID = nil
        ackCond.unlock()
        guard send(["type": "capture_begin", "id": id]) else { return nil }
        let deadline = Date().addingTimeInterval(0.05)
        ackCond.lock()
        while lastAckID != id, ackCond.wait(until: deadline) {}
        ackCond.unlock()
        return id
    }

    func captureEnd(_ id: String?) {
        guard enabled, let id else { return }
        _ = send(["type": "capture_end", "id": id])
    }

    func shutdown() {
        let selfTID = pthread_mach_thread_np(pthread_self())
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let wfd = wakeWriteFD
        wakeWriteFD = -1
        let onListenThread = (listenThreadID != 0 && listenThreadID == selfTID)
        lock.unlock()

        if wfd >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wfd, &byte, 1)
            Darwin.close(wfd)
        }
        if !onListenThread {
            listenDone.wait()
        }

        ioLock.lock()
        lock.lock()
        let fd = sockFD
        sockFD = -1
        let rfd = wakeReadFD
        wakeReadFD = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
        }
        ioLock.unlock()

        if rfd >= 0 {
            Darwin.close(rfd)
        }
        if fd >= 0 {
            _ = unlink(replyPath)
            IndicatorExitRegistry.shared.unregister(replyPath)
        }
    }
}

/// The windows, what is in one of them, and what it looks like. Requests come one at a time.
final class Desk {
    /// Serializes all ScreenCaptureKit captures across the process to prevent concurrent-capture hangs.
    static let captureLock = NSLock()

    /// An app that must never be a target or in a picture, such as the one that shows an overlay for this server.
    private let hidden = (ProcessInfo.processInfo.environment["COMPUTER_USE_MAC_HIDE"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    private var hiddenLow: String { hidden.lowercased() }
    var hiddenBundle: String { hidden }

    /// 8-slot LRU multi-window snapshot store.
    var store = SnapshotStore()

    /// Optional companion visual indicator client (active when COMPUTER_USE_MAC_INDICATOR=1).
    let indicator = IndicatorClient()

    private var prepared: [pid_t: UInt64] = [:], prepareCalls = 0
    private var front: App?

    /// Short-TTL (350ms) SCShareableContent cache guarded by captureLock.
    private var cachedSCContent: SCShareableContent?
    private var cachedSCAt: Date = .distantPast
    private static let scCacheTTL: TimeInterval = 0.35

    init() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        // The system tells which app takes the keys only to a process that has asked the window server for something.
        _ = CGWindowListCopyWindowInfo([.optionIncludingWindow], kCGNullWindowID)
    }

    func invalidateCaptureCache() {
        Self.captureLock.lock()
        cachedSCContent = nil
        cachedSCAt = .distantPast
        Self.captureLock.unlock()
    }

    static func setTimeout(_ pid: pid_t, _ seconds: Float) {
        guard pid > 0 else { return }
        AXUIElementSetMessagingTimeout(AXUIElementCreateApplication(pid), seconds)
    }

    // ---- windows

    struct Win { let ax: AXUIElement, id: Int, pid: pid_t, bundle: String, focused: Bool }

    /// The app to read, and whether the hidden one takes the keys.
    private func inFront() -> (lead: App?, hidden: Bool) {
        let now: App? = deskOnMain { NSWorkspace.shared.frontmostApplication }.map { ($0.processIdentifier, $0.localizedName ?? "", $0.bundleIdentifier ?? "") }
        front = leading(now, before: front, hidden: hidden)
        var keys: pid_t = 0, app: CFTypeRef?
        if !hidden.isEmpty {
            // At times this comes with the error that there is no value, and names the right app all the same.
            AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &app)
            if let app = element(app) { AXUIElementGetPid(app, &keys) }
        }
        return (front, taken(front: now?.bundle, keys: keys > 0 ? NSRunningApplication(processIdentifier: keys)?.bundleIdentifier : nil, hidden: hidden))
    }

    private func lead() -> App? { inFront().lead }

    private static func procStartTime(_ pid: pid_t) -> UInt64? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return UInt64(info.pbi_start_tvsec) &* 1_000_000 &+ UInt64(info.pbi_start_tvusec)
    }

    /// Enable accessibility tree exposure on browsers and Electron apps, tracked by (pid, procStartTime) to handle PID reuse and eviction.
    @discardableResult
    func prepare(_ pid: pid_t, _ bundle: String) -> Bool {
        guard pid > 0 else { return false }
        prepareCalls += 1
        if prepareCalls >= 32 || prepared.count > 64 {
            prepareCalls = 0
            prepared = prepared.filter { p, started in
                runs(p) && (Self.procStartTime(p) ?? 0) == started
            }
        }
        let started = Self.procStartTime(pid) ?? 0
        if prepared[pid] == started { return false }
        prepared[pid] = started
        // Browsers and Electron apps describe their pages only once somebody asks.
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if isChromiumBundle(bundle) { AXUIElementSetAttributeValue(ax, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
        return true
    }

    private static let frameAttrs = [kAXPositionAttribute, kAXSizeAttribute]

    static func frame(_ e: AXUIElement) -> CGRect {
        var got: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, frameAttrs as CFArray, [], &got) == .success,
              let values = got as? [AnyObject], values.count == 2 else { return .zero }
        var p = CGPoint.zero, z = CGSize.zero
        if CFGetTypeID(values[0]) == AXValueGetTypeID() {
            let a = values[0] as! AXValue
            if AXValueGetType(a) == .cgPoint { AXValueGetValue(a, .cgPoint, &p) }
        }
        if CFGetTypeID(values[1]) == AXValueGetTypeID() {
            let a = values[1] as! AXValue
            if AXValueGetType(a) == .cgSize { AXValueGetValue(a, .cgSize, &z) }
        }
        return CGRect(origin: p, size: z)
    }

    private func focused(_ pid: pid_t) -> (AXUIElement, Int)? {
        let ax = AXUIElementCreateApplication(pid)
        guard let win = element(attr(ax, kAXFocusedWindowAttribute)) ?? element(attr(ax, kAXMainWindowAttribute)) else { return nil }
        return window(win).map { (win, $0) }
    }

    private static func displayIndex(for rect: CGRect, in screens: [(id: CGDirectDisplayID, frame: CGRect)]) -> Int {
        guard !screens.isEmpty else { return 0 }
        var bestIdx = 0
        var bestArea: CGFloat = -1
        for (i, s) in screens.enumerated() {
            let inter = s.frame.intersection(rect)
            let area = inter.isNull ? 0 : inter.width * inter.height
            if area > bestArea {
                bestArea = area
                bestIdx = i
            }
        }
        return bestIdx
    }

    /// Fast-path focused window lookup without scanning all windows.
    func focusedWindow() -> (window: J?, hiddenFocused: Bool) {
        let now = inFront()
        guard !now.hidden, let lead = now.lead else { return (nil, now.hidden) }
        prepare(lead.pid, lead.bundle)
        guard let (win, id) = focused(lead.pid) else { return (nil, false) }
        var f = Self.frame(win)
        if f.width <= 0 || f.height <= 0 {
            if let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [J])?.first,
               let b = info[kCGWindowBounds as String] as? J,
               let x = (b["X"] as? NSNumber)?.doubleValue, let y = (b["Y"] as? NSNumber)?.doubleValue,
               let w = (b["Width"] as? NSNumber)?.doubleValue, let h = (b["Height"] as? NSNumber)?.doubleValue {
                f = CGRect(x: x, y: y, width: w, height: h)
            }
        }
        guard f.width > 0 else { return (nil, false) }
        let rawTitle = attr(win, kAXTitleAttribute) as? String ?? ""
        let title = rawTitle.isEmpty ? lead.app : rawTitle
        let scrList = Self.screens()
        let dict: J = [
            "window_id": id,
            "title": title,
            "app": lead.app,
            "app_id": lead.bundle,
            "pid": Int(lead.pid),
            "focused": true,
            "state": "on_screen",
            "display_index": Self.displayIndex(for: f, in: scrList),
            "bounds": box(f),
        ]
        return (dict, false)
    }

    func windows(includeHidden: Bool = false) -> [J] {
        let lead = lead()
        if let lead { prepare(lead.pid, lead.bundle) }
        let top = lead.flatMap { focused($0.pid) }
        let scrList = Self.screens()
        let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [J] ?? []

        // Keep CGWindow bounds indexed by ID so the focused window can fall back if AX frame() times out.
        var cgBoundsByID: [Int: CGRect] = [:]
        // Cache AX window titles per PID only when kCGWindowName is empty (e.g. without Screen Recording permission).
        var axTitlesByPID: [pid_t: [Int: String]] = [:]
        func axTitle(pid: pid_t, id: Int) -> String? {
            if axTitlesByPID[pid] == nil {
                Self.setTimeout(pid, 0.4)
                var map: [Int: String] = [:]
                let wins = attr(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
                for w in wins {
                    if let wid = window(w), let t = attr(w, kAXTitleAttribute) as? String, !t.isEmpty {
                        map[wid] = t
                    }
                }
                axTitlesByPID[pid] = map
            }
            return axTitlesByPID[pid]?[id]
        }

        var list: [J] = rawList.compactMap { w in
            guard (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.intValue,
                  let id = (w[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  let b = w[kCGWindowBounds as String] as? J,
                  let x = (b["X"] as? NSNumber)?.doubleValue, let y = (b["Y"] as? NSNumber)?.doubleValue,
                  let width = (b["Width"] as? NSNumber)?.doubleValue, let height = (b["Height"] as? NSNumber)?.doubleValue else { return nil }
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0 else { return nil }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            cgBoundsByID[id] = rect
            guard id != top?.1, width > 60, height > 40 else { return nil }
            let bundle = NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier ?? ""
            if !hiddenLow.isEmpty, bundle.lowercased() == hiddenLow { return nil }
            let app = w[kCGWindowOwnerName as String] as? String ?? ""
            var title = w[kCGWindowName as String] as? String ?? ""
            if title.isEmpty { title = axTitle(pid: pid_t(pid), id: id) ?? "" }
            return [
                "window_id": id,
                "title": title.isEmpty ? app : title,
                "app": app,
                "app_id": bundle,
                "pid": pid,
                "focused": false,
                "state": "on_screen",
                "display_index": Self.displayIndex(for: rect, in: scrList),
                "bounds": ["x": x, "y": y, "width": width, "height": height],
            ]
        }

        if let lead, let (win, id) = top {
            var f = Self.frame(win)
            if f.width <= 0 || f.height <= 0, let fallback = cgBoundsByID[id] { f = fallback }
            if f.width > 0 {
                let rawTitle = attr(win, kAXTitleAttribute) as? String ?? ""
                let title = rawTitle.isEmpty ? lead.app : rawTitle
                list.insert([
                    "window_id": id,
                    "title": title,
                    "app": lead.app,
                    "app_id": lead.bundle,
                    "pid": Int(lead.pid),
                    "focused": true,
                    "state": "on_screen",
                    "display_index": Self.displayIndex(for: f, in: scrList),
                    "bounds": box(f),
                ], at: 0)
            }
        }

        if includeHidden {
            var seenIDs = Set(list.compactMap { $0["window_id"] as? Int })
            let allCG = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [J] ?? []
            var cgPIDsWithWindows = Set<pid_t>()
            for w in allCG {
                if (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                   let p = (w[kCGWindowOwnerPID as String] as? NSNumber)?.intValue {
                    cgPIDsWithWindows.insert(pid_t(p))
                }
            }
            let running = deskOnMain { NSWorkspace.shared.runningApplications }
            for app in running where app.activationPolicy == .regular || (app.activationPolicy == .accessory && cgPIDsWithWindows.contains(app.processIdentifier)) {
                let bundle = app.bundleIdentifier ?? ""
                if !hiddenLow.isEmpty, bundle.lowercased() == hiddenLow { continue }
                let pid = app.processIdentifier
                Self.setTimeout(pid, 0.4)
                let wins = attr(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
                let appName = app.localizedName ?? ""
                for w in wins {
                    guard let wid = window(w), wid > 0, !seenIDs.contains(wid) else { continue }
                    let isMin = attr(w, kAXMinimizedAttribute) as? Bool == true
                    let state = isMin ? "minimized" : (app.isHidden ? "hidden" : "other_space")
                    let f = Self.frame(w)
                    if !isMin, !app.isHidden, (f.width <= 60 || f.height <= 40) { continue }
                    let rawTitle = attr(w, kAXTitleAttribute) as? String ?? ""
                    let title = rawTitle.isEmpty ? appName : rawTitle
                    seenIDs.insert(wid)
                    list.append([
                        "window_id": wid,
                        "title": title,
                        "app": appName,
                        "app_id": bundle,
                        "pid": Int(pid),
                        "focused": false,
                        "state": state,
                        "display_index": Self.displayIndex(for: f, in: scrList),
                        "bounds": box(f),
                    ])
                }
            }
        }
        return list
    }

    /// The window that takes keys and clicks at this moment, and its app. No window while the hidden app has the focus.
    func focus() -> (window: Int?, app: pid_t?, hidden: Bool) {
        let now = inFront()
        return (now.hidden ? nil : now.lead.flatMap { focused($0.pid) }?.1, now.lead?.pid, now.hidden)
    }

    /// Refuse places where a click would hit the hidden app, whose windows no picture shows.
    func avoidHidden(at places: [CGPoint]) throws {
        try avoid(hidden, at: places, owner: { self.hitTest(at: $0)?.bundle })
    }

    /// Detailed hit-test via CGSFindWindowAndOwner at a screen coordinate.
    func hitTestDetailed(at p: CGPoint) -> Hit? {
        var pt = p, inside = CGPoint.zero, id: CGWindowID = 0, connection: Int32 = 0
        guard CGSFindWindowAndOwner(CGSMainConnectionID(), 0, 1, 0, &pt, &inside, &id, &connection) == .success, id != 0,
              let w = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [J])?.first,
              let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.intValue else { return nil }
        let bundle = NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier ?? ""
        let ownerName = w[kCGWindowOwnerName as String] as? String ?? ""
        let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        var bounds = CGRect.zero
        if let b = w[kCGWindowBounds as String] as? J,
           let x = (b["X"] as? NSNumber)?.doubleValue, let y = (b["Y"] as? NSNumber)?.doubleValue,
           let width = (b["Width"] as? NSNumber)?.doubleValue, let height = (b["Height"] as? NSNumber)?.doubleValue {
            bounds = CGRect(x: x, y: y, width: width, height: height)
        }
        return Hit(windowID: Int(id), pid: pid_t(pid), bundle: bundle, layer: layer, bounds: bounds, ownerName: ownerName)
    }

    /// The window, PID and bundle identifier hit by a pointer at `p`.
    func hitTest(at p: CGPoint) -> (windowID: Int, pid: pid_t, bundle: String)? {
        hitTestDetailed(at: p).map { ($0.windowID, $0.pid, $0.bundle) }
    }

    /// Verify every point hits the named window or a same-PID overlay/menu/sheet/popover.
    func verifyTarget(_ targetWindow: Int, at places: [CGPoint]) throws {
        guard !places.isEmpty else { return }
        let win = try find(targetWindow)
        let targetFrame = Self.frame(win.ax)
        try verifyHit(places, targetWindow: win.id, targetPID: win.pid, targetFrame: targetFrame, hit: { self.hitTestDetailed(at: $0) })
    }

    /// An app that is still busy with many words answers late. That is not a lost focus, so give it up to 3 seconds.
    func settle() {
        let end = Date().addingTimeInterval(3)
        while case let now = focus(), now.window == nil, !now.hidden, Date() < end { usleep(50000) }
    }

    /// The window asked for, or the focused one.
    func find(_ id: Int?) throws -> Win {
        if let lead = lead(), let (ax, top) = focused(lead.pid), id == nil || id == top {
            prepare(lead.pid, lead.bundle)
            return Win(ax: ax, id: top, pid: lead.pid, bundle: lead.bundle, focused: true)
        }
        guard let id else { throw Refused("No window is focused.") }
        let w = windows().first(where: { $0["window_id"] as? Int == id })
            ?? windows(includeHidden: true).first(where: { $0["window_id"] as? Int == id })
        guard let w else { throw Refused("There is no such window.") }
        let pid = pid_t(w["pid"] as! Int), bundle = w["app_id"] as! String
        prepare(pid, bundle)
        Self.setTimeout(pid, 1.0)
        let all = attr(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
        guard let ax = all.first(where: { window($0) == id }) else { throw Refused("The app does not give access to that window.") }
        return Win(ax: ax, id: id, pid: pid, bundle: bundle, focused: false)
    }

    func activate(_ id: Int) throws -> J {
        let win = try find(id)
        let asked = windows().first { $0["window_id"] as? Int == id } ?? windows(includeHidden: true).first { $0["window_id"] as? Int == id }
        Self.setTimeout(win.pid, 1.0)
        if let running = NSRunningApplication(processIdentifier: win.pid) {
            if running.isHidden { running.unhide() }
            running.activate(options: [])
        }
        if attr(win.ax, kAXMinimizedAttribute) as? Bool == true {
            AXUIElementSetAttributeValue(win.ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(win.pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(win.ax, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(win.ax, kAXRaiseAction as CFString)
        let end = Date().addingTimeInterval(1.5)
        while focus().window != id, Date() < end { usleep(30000) }
        invalidateCaptureCache()
        let now = inFront().hidden ? nil : windows().first { isTrue($0["focused"]) }, exact = now?["window_id"] as? Int == id
        var focusInfo: J = ["exact_window_focused": exact, "app_focused": now?["pid"] as? Int == Int(win.pid), "backend": "macos", "note": "Read back from the Accessibility API."]
        focusInfo["requested_window"] = asked
        focusInfo["focused_window"] = now
        var got: J = ["ok": exact, "implemented": true, "backend": "macos", "focus": focusInfo]
        if !exact { got["error"] = "The window did not take the focus." }
        return got
    }

    /// Move or resize a window, and tell where it ended up. The app may choose another size than the one asked for.
    func place(_ id: Int, at p: CGPoint? = nil, size: CGSize? = nil) throws -> J {
        let win = try find(id), name = (p == nil ? kAXSizeAttribute : kAXPositionAttribute) as CFString
        Self.setTimeout(win.pid, 1.0)
        var p = p ?? .zero, z = size ?? .zero, can: DarwinBoolean = false
        let value = size == nil ? AXValueCreate(.cgPoint, &p)! : AXValueCreate(.cgSize, &z)!
        guard AXUIElementIsAttributeSettable(win.ax, name, &can) == .success, can.boolValue, AXUIElementSetAttributeValue(win.ax, name, value) == .success else {
            throw Refused("The window does not allow that.")
        }
        func there(_ f: CGRect) -> Bool { size == nil ? abs(f.minX - p.x) < 1 && abs(f.minY - p.y) < 1 : abs(f.width - z.width) < 1 && abs(f.height - z.height) < 1 }
        let end = Date().addingTimeInterval(0.6)
        while !there(Self.frame(win.ax)), Date() < end { usleep(30000) }
        invalidateCaptureCache()
        let f = Self.frame(win.ax), did = size == nil ? "Moved." : "Resized."
        var got: J = ["ok": true, "implemented": true, "backend": "macos", "message": there(f) ? did : "The window settled on other bounds than asked for."]
        if var w = windows().first(where: { $0["window_id"] as? Int == id }) {
            w["bounds"] = box(f)
            got["window"] = w
        }
        return got
    }

    func apps(includeBackground: Bool = false) -> J {
        let all: [J] = deskOnMain { NSWorkspace.shared.runningApplications }.compactMap { app in
            let policyName: String
            switch app.activationPolicy {
            case .regular: policyName = "regular"
            case .accessory:
                guard includeBackground else { return nil }
                policyName = "accessory"
            default:
                return nil
            }
            let bundle = app.bundleIdentifier ?? ""
            guard hiddenLow.isEmpty || bundle.lowercased() != hiddenLow else { return nil }
            return [
                "name": app.localizedName ?? "",
                "pid": Int(app.processIdentifier),
                "bundle_id": bundle,
                "app_id": bundle,
                "command": app.executableURL?.path ?? "",
                "policy": policyName,
                "hidden": app.isHidden,
                "active": app.isActive,
            ]
        }
        let allowed = AXIsProcessTrusted()
        let note = includeBackground
            ? "Running regular and accessory (menu-bar/background) apps."
            : "Running apps that have a place in the Dock."
        var got: J = ["apps": all, "accessible_apps": allowed ? all.map { ["name": $0["name"]!, "pid": $0["pid"]!, "role": "application"] as J } : [J](), "note": note]
        if !allowed { got["accessibility_error"] = "Accessibility is not allowed for the app that started this server." }
        return got
    }

    // ---- controls

    // Base attribute list without kAXValueAttribute (read lazily or via kAXStringForRange for huge fields) and optional kAXChildrenAttribute.
    // Indices: 0=Role, 1=Subrole, 2=Title, 3=Description, 4=Position, 5=Size, 6=Enabled, 7=Focused, 8=Selected, 9=Placeholder, 10=Expanded, 11=NumberOfCharacters, 12=Identifier, [13=Children]
    private static let wantedLeaf = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXFocusedAttribute,
        kAXSelectedAttribute, kAXPlaceholderValueAttribute, kAXExpandedAttribute, kAXNumberOfCharactersAttribute,
        kAXIdentifierAttribute,
    ]
    private static let wantedFull = wantedLeaf + [kAXChildrenAttribute]
    private static let roleSubAttrs = [kAXRoleAttribute, kAXSubroleAttribute]
    private static let wordAttrs = [kAXRoleAttribute, kAXSubroleAttribute, kAXChildrenAttribute, kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute]
    private static let clipAttrs = [kAXParentAttribute, kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute]

    // The names AT-SPI uses, so one client reads both desktops.
    private static let roles = [
        "AXButton": "button", "AXCheckBox": "check box", "AXRadioButton": "radio button", "AXPopUpButton": "combo box", "AXMenuButton": "menu button", "AXLink": "link",
        "AXTextField": "text box", "AXTextArea": "text box", "AXComboBox": "text box", "AXMenuItem": "menu item", "AXMenuBarItem": "menu", "AXRow": "list item", "AXCell": "table cell",
        "AXStaticText": "label", "AXHeading": "heading", "AXImage": "image", "AXSlider": "slider", "AXDisclosureTriangle": "toggle button", "AXIncrementor": "spin button", "AXTab": "tab",
        "AXWebArea": "document web",
    ]
    private static let subroles = ["AXSecureTextField": "password text", "AXSearchField": "search box", "AXSwitch": "switch", "AXToggle": "toggle button", "AXTabButton": "tab"]
    private static let buttons = ["AXCloseButton": "Close", "AXMinimizeButton": "Minimize", "AXFullScreenButton": "Full screen", "AXZoomButton": "Zoom"]
    private static let unclippedRoles: Set<String> = ["AXMenuBarItem", "AXPopover", "AXSheet", "AXMenu"]
    private static let containerRoles: Set<String> = ["AXList", "AXMenu", "AXOutline", "AXTabGroup"]
    private static let searchedDescendRoles: Set<String> = ["AXPopUpButton", "AXMenuButton", "AXComboBox", "AXList", "AXMenu", "AXOutline", "AXTabGroup"]
    private static let valueKindChecked: Set<String> = ["check box", "radio button", "switch", "toggle button", "tab"]
    private static let passiveActionSkip: Set<String> = ["label", "heading", "image", "document web"]

    private struct Item {
        var text: [Any?]
        var frame: CGRect
        var children: [AXUIElement]
    }

    private func item(_ e: AXUIElement, needChildren: Bool) -> Item? {
        let attrs = needChildren ? Self.wantedFull : Self.wantedLeaf
        var got: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, attrs as CFArray, [], &got) == .success,
              let values = got as? [AnyObject], values.count == attrs.count else { return nil }
        var p = CGPoint.zero, z = CGSize.zero
        let clean: [Any?] = values.map { v in
            guard CFGetTypeID(v) == AXValueGetTypeID() else { return v is NSNull ? nil : v }
            let a = v as! AXValue
            if AXValueGetType(a) == .cgPoint { AXValueGetValue(a, .cgPoint, &p) }
            else if AXValueGetType(a) == .cgSize { AXValueGetValue(a, .cgSize, &z) }
            return nil
        }
        let children = needChildren ? (clean[13] as? [AXUIElement] ?? []) : []
        return Item(text: clean, frame: CGRect(origin: p, size: z), children: children)
    }

    private static func isEditable(_ e: AXUIElement) -> Bool {
        var can: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &can) == .success, can.boolValue { return true }
        if AXUIElementIsAttributeSettable(e, kAXSelectedTextAttribute as CFString, &can) == .success, can.boolValue { return true }
        return false
    }

    private static func tailText(_ e: AXUIElement, total: Int, limit: Int = 2000) -> String? {
        let start = max(0, total - limit)
        var range = CFRange(location: start, length: total - start)
        guard let axRange = AXValueCreate(.cfRange, &range) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(e, kAXStringForRangeParameterizedAttribute as CFString, axRange, &out) == .success else { return nil }
        return out as? String
    }

    /// The words inside a row, heading, or link that has no name of its own. Bounded by deadline and 24 node visits;
    /// fails closed on kAXSubroleAttribute errors and never reads AXValue or recurses into AXSecureTextField children.
    private func words(_ e: AXUIElement, initialChildren: [AXUIElement]? = nil, end: Date) -> String {
        var visits = 0
        func isSubroleSecret(_ raw: AnyObject) -> Bool {
            if CFGetTypeID(raw) == AXValueGetTypeID() {
                let axVal = raw as! AXValue
                if AXValueGetType(axVal) == .axError {
                    var err: AXError = .success
                    AXValueGetValue(axVal, .axError, &err)
                    return err != .noValue && err != .attributeUnsupported
                }
                return true
            }
            if raw is NSNull { return false }
            if let s = raw as? String { return s == kAXSecureTextFieldSubrole }
            return true
        }
        func walkChildren(_ children: [AXUIElement], _ depth: Int) -> String {
            guard depth < 4, visits < 24, Date() < end else { return "" }
            for child in children.prefix(6) {
                guard visits < 24, Date() < end else { return "" }
                visits += 1
                var got: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(child, Self.wordAttrs as CFArray, [], &got) == .success,
                      let vals = got as? [AnyObject], vals.count == Self.wordAttrs.count else { continue }
                let isSecret = isSubroleSecret(vals[1])
                if isSecret { continue }
                if let s = vals[3] as? String, !s.isEmpty { return s }
                if let s = vals[4] as? String, !s.isEmpty { return s }
                if let s = vals[5] as? String, !s.isEmpty { return s }
                if depth + 1 < 4, let grand = vals[2] as? [AXUIElement], !grand.isEmpty {
                    let inner = walkChildren(grand, depth + 1)
                    if !inner.isEmpty { return inner }
                }
            }
            return ""
        }
        let firstChildren = initialChildren ?? (attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        return walkChildren(firstChildren, 0)
    }

    private static let prose: Set = ["AXStaticText", "AXImage"]
    private static let most = 2000

    /// The elements of these kinds in a web page, in its order. The browser looks them up at once, however long the page is. Nil when it cannot.
    private static func search(_ page: AXUIElement, _ kinds: [String], visible: Bool) -> [AXUIElement]? {
        let what: J = ["AXSearchKey": kinds, "AXDirection": "AXDirectionNext", "AXResultsLimit": most, "AXVisibleOnly": visible, "AXImmediateDescendantsOnly": false]
        var got: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(page, "AXUIElementsForSearchPredicate" as CFString, what as CFDictionary, &got) == .success else { return nil }
        return got as? [AXUIElement]
    }

    private static let valueRangeAttrs = [kAXMinValueAttribute, kAXMaxValueAttribute, kAXValueIncrementAttribute]

    private static func selectedTextRange(_ e: AXUIElement) -> CFRange? {
        guard let raw = attr(e, kAXSelectedTextRangeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axVal = raw as! AXValue
        guard AXValueGetType(axVal) == .cfRange else { return nil }
        var r = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axVal, .cfRange, &r), r.location >= 0, r.length >= 0 else { return nil }
        return r
    }

    private static func valueRangeMetadata(_ e: AXUIElement) -> (min: Double?, max: Double?, inc: Double?) {
        var got: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, valueRangeAttrs as CFArray, [], &got) == .success,
              let vals = got as? [AnyObject], vals.count == 3 else { return (nil, nil, nil) }
        func numVal(_ obj: AnyObject) -> Double? {
            guard CFGetTypeID(obj) != CFBooleanGetTypeID(),
                  CFGetTypeID(obj) != AXValueGetTypeID(),
                  let d = (obj as? NSNumber)?.doubleValue, d.isFinite else { return nil }
            return d
        }
        return (numVal(vals[0]), numVal(vals[1]), numVal(vals[2]))
    }

    /// With `visibleOnly`, a web page is asked for its controls and headings on screen and for all its text fields, instead of being walked.
    /// With `fullText`, long texts and names come whole. Stores the full snapshot in the 8-slot LRU SnapshotStore when `recordInStore` is true.
    func state(
        _ id: Int?,
        visibleOnly: Bool = false,
        fullText: Bool = false,
        interactiveOnly: Bool = false,
        detail: TreeDetail = .compact,
        maxNodes: Int = 1000,
        maxDepth: Int = 32,
        maxTreeBytes: Int? = nil,
        diffAgainst: String? = nil,
        recordInStore: Bool = true
    ) throws -> (facts: J, snapshot: Snapshot) {
        let win = try find(id)
        Self.setTimeout(win.pid, 0.4)
        let nodeLimit = max(1, min(maxNodes, 10_000))
        let depthLimit = max(1, min(maxDepth, 64))
        let bytesLimit: Int
        if let explicitBytes = maxTreeBytes {
            bytesLimit = max(0, min(explicitBytes, SnapshotStore.maxAllowedTreeBytes))
        } else {
            bytesLimit = SnapshotStore.maxAllowedTreeBytes
        }
        let visitLimit = max(4000, nodeLimit * 4)
        let walkBudget = min(2.5, 0.8 + Double(max(0, nodeLimit - 1000)) / 4000.0)

        var localElements: [AXUIElement] = []
        var localMenus = Set<Int>()
        var localTexts = Texts()
        var nodes: [J] = [], fields: [Field] = [], pages = Set<Int>()
        var nodeDepths: [Int: Int] = [:]
        let winFrame = Self.frame(win.ax)

        // What to read: element, clip rect, nearest listed ancestor index, searched flag, and traversal depth.
        var waiting: [(AXUIElement, CGRect, Int?, Bool, Int)] = [(win.ax, winFrame, nil, false, 0)], at = 0
        var found: Set<AXUIElement> = [win.ax], owner: [AXUIElement: Int] = [:], options = Set<AXUIElement>(), whole = true
        let end = Date().addingTimeInterval(walkBudget)
        // The menu bar comes along, with the items of a menu that is open.
        if win.focused, let bar = element(attr(AXUIElementCreateApplication(win.pid), kAXMenuBarAttribute)) {
            for top in (attr(bar, kAXChildrenAttribute) as? [AXUIElement] ?? []).dropFirst() {
                if found.insert(top).inserted { waiting.append((top, .infinite, nil, false, 0)) }
            }
        }
        while at < waiting.count, at < visitLimit, localElements.count < nodeLimit, Date() < end {
            let (e, clip, above, searched, axDepth) = waiting[at], up = owner[e] ?? above
            at += 1
            var needChildren = !searched && axDepth < depthLimit
            // Most of what a page shows is text and boxes. Role + subrole together tell in one IPC.
            if searched {
                var got: CFArray?
                if AXUIElementCopyMultipleAttributeValues(e, Self.roleSubAttrs as CFArray, [], &got) == .success,
                   let vals = got as? [AnyObject], vals.count == 2 {
                    let preRole = vals[0] as? String ?? "", preSub = vals[1] as? String ?? ""
                    let hasRole = Self.roles[preRole] != nil && !Self.prose.contains(preRole)
                    let hasSubrole = Self.subroles[preSub] != nil
                    let isContainer = Self.containerRoles.contains(preRole)
                    if isContainer && (preRole != "AXList" || preSub.isEmpty) {
                        if axDepth < depthLimit {
                            let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
                            options.formUnion(kids)
                            for kid in kids where found.insert(kid).inserted {
                                waiting.append((kid, clip, up, true, axDepth + 1))
                            }
                        } else {
                            whole = false
                        }
                        if !hasRole && !hasSubrole { continue }
                    } else if !hasRole && !hasSubrole {
                        if options.contains(e), preRole == "AXGroup" {
                            if axDepth < depthLimit {
                                // Descend AXGroup wrappers inside AXList/AXMenu/AXOutline/AXTabGroup.
                                let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
                                options.formUnion(kids)
                                for kid in kids where found.insert(kid).inserted {
                                    waiting.append((kid, clip, up, true, axDepth + 1))
                                }
                            } else {
                                whole = false
                            }
                            continue
                        }
                        if !options.contains(e) { continue }
                    }
                    needChildren = Self.searchedDescendRoles.contains(preRole) || preRole == "AXHeading" || preRole == "AXRow" || preRole == "AXCell" || preRole == "AXLink" || preRole == "AXButton"
                }
            }
            guard let i = item(e, needChildren: needChildren) else { continue }
            let role = i.text[0] as? String ?? "", sub = i.text[1] as? String ?? ""
            let inPage = up.map(pages.contains) == true
            let overlay = role == "AXMenuBarItem" || role == "AXPopover" || role == "AXSheet" || (role == "AXMenu" && !inPage)
            let empty = i.frame.width <= 0 || i.frame.height <= 0
            let shown = empty || clip.isInfinite || overlay || i.frame.intersects(clip)
            if !shown, !searched { continue } // scrolled out of sight, with everything in it
            let kind = empty ? nil : Self.subroles[sub] ?? Self.roles[role], me = kind == nil ? up : localElements.count
            let open = i.text[8] as? Bool == true
            if visibleOnly, role == "AXWebArea", let me, let seenEls = Self.search(e, ["AXAnyTypeSearchKey"], visible: true), let fieldEls = Self.search(e, ["AXTextFieldSearchKey"], visible: false) {
                // The search enters a frame, or stops at it when the frame is a process of its own. That one is walked down to its page.
                let frames = Self.search(e, ["AXFrameSearchKey"], visible: true)
                whole = whole && frames != nil && max(seenEls.count, fieldEls.count) < Self.most
                let doors = Set(frames ?? [])
                for one in seenEls + (frames ?? []) + fieldEls where one != e {
                    owner[one] = me // a page inside this one comes later and takes its own
                    if found.insert(one).inserted { waiting.append((one, clip, me, !doors.contains(one), axDepth + 1)) }
                }
            } else if searched ? (Self.searchedDescendRoles.contains(role) || (role == "AXGroup" && options.contains(e))) : (role == "AXMenuBarItem" || role == "AXMenuItem" ? open : true) {
                if axDepth < depthLimit {
                    let nextClip = overlay ? .infinite : clip
                    let descendKids = needChildren ? i.children : (attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [])
                    if Self.containerRoles.contains(role) || (role == "AXGroup" && options.contains(e)) {
                        options.formUnion(descendKids)
                    }
                    for child in descendKids where found.insert(child).inserted {
                        waiting.append((child, nextClip, me, false, axDepth + 1))
                    }
                } else {
                    whole = false
                }
            }
            guard let kind, let me else { continue }
            if kind == "document web" || inPage { pages.insert(me) }
            let edits = ["text box", "search box", "password text"].contains(kind)
            let desc = i.text[3] as? String ?? ""
            var name = [i.text[2], i.text[3]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? Self.buttons[sub] ?? ""

            // Lazy value fetch: only query AXValue when the role actually needs it, using tail range read for huge text fields when !fullText.
            var rawVal: CFTypeRef?
            var fetchedVal = false
            func loadVal() -> CFTypeRef? {
                if !fetchedVal {
                    fetchedVal = true
                    rawVal = attr(e, kAXValueAttribute)
                }
                return rawVal
            }

            if name.isEmpty, kind != "document web" {
                if kind == "label" {
                    name = loadVal() as? String ?? ""
                } else if edits {
                    name = i.text[9] as? String ?? ""
                } else {
                    // For headings (Safari AXHeading puts heading level integer in AXValue), links, rows, cells, buttons: read child text words.
                    name = words(e, initialChildren: needChildren ? i.children : nil, end: end)
                }
            }

            let enabled = i.text[6] as? Bool ?? true
            let editableNow = edits && enabled && Self.isEditable(e)
            let on = i.text[7] as? Bool == true
            var states = shown ? ["showing"] : []
            if enabled {
                states.append("sensitive")
                if editableNow {
                    states.append("editable")
                    fields.append(Field(index: me, inPage: pages.contains(me), focused: on, password: kind == "password text", y: i.frame.minY, shown: shown))
                }
            }
            if on { states.append("focused") }
            if open { states.append("selected") }
            if i.text[10] as? Bool == true { states.append("expanded") }
            if Self.valueKindChecked.contains(kind), (loadVal() as? NSNumber)?.intValue == 1 { states.append("checked") }

            let emittedDepth = up.map { (nodeDepths[$0] ?? 0) + 1 } ?? 0
            nodeDepths[me] = emittedDepth

            var node: J = [
                "index": me,
                "role": kind,
                "depth": emittedDepth,
                "description": desc,
                "states": states,
                "bounds": box(i.frame),
            ].merging(nameText(name, full: fullText)) { $1 }
            if let up { node["parent_index"] = up }
            if let axIdent = i.text[12] as? String, !axIdent.isEmpty { node["element_identifier"] = axIdent }
            if edits, kind != "password text" {
                let charCount = (i.text[11] as? NSNumber)?.intValue ?? 0
                var textDict: J
                if !fullText, charCount > 20_000, let tail = Self.tailText(e, total: charCount) {
                    textDict = localTexts.showTail(me, tail: tail, total: charCount)
                } else {
                    let strVal = loadVal() as? String ?? ""
                    textDict = localTexts.show(me, strVal, full: fullText)
                }
                if let selRange = Self.selectedTextRange(e) {
                    textDict["caret_offset"] = selRange.location
                    if selRange.length > 0 {
                        textDict["selections"] = [["start": selRange.location, "end": selRange.location + selRange.length] as J]
                    }
                }
                node["text"] = textDict
            }
            if editableNow { node["supports_editable_text"] = true }
            if ["slider", "spin button"].contains(kind), let n = loadVal() as? NSNumber {
                var valDict: J = ["current": n.doubleValue]
                let meta = Self.valueRangeMetadata(e)
                if let mn = meta.min { valDict["minimum"] = mn }
                if let mx = meta.max { valDict["maximum"] = mx }
                if let inc = meta.inc { valDict["minimum_increment"] = inc }
                node["value"] = valDict
            }
            nodes.append(node)
            if clip.isInfinite || overlay { localMenus.insert(me) }
            localElements.append(e)
        }

        // Compute direct emitted child_count for every node.
        var childCounts: [Int: Int] = [:]
        for node in nodes {
            if let p = node["parent_index"] as? Int {
                childCounts[p, default: 0] += 1
            }
        }
        for idx in nodes.indices {
            let me = (nodes[idx]["index"] as? Int) ?? idx
            nodes[idx]["child_count"] = childCounts[me] ?? 0
        }

        // Two-pass action querying within the 0.3s budget: controls first, then clickable labels/headings/images.
        whole = whole && at >= waiting.count
        let late = Date().addingTimeInterval(0.3)
        for n in nodes.indices where !Self.passiveActionSkip.contains(nodes[n]["role"] as! String) && Date() < late {
            let all = Self.actions(localElements[n])
            if !all.isEmpty { nodes[n]["actions"] = all.map(actionName) }
        }
        for n in nodes.indices where Date() < late {
            let r = nodes[n]["role"] as! String
            guard Self.passiveActionSkip.contains(r), r != "document web" else { continue }
            let all = Self.actions(localElements[n])
            if !all.isEmpty { nodes[n]["actions"] = all.map(actionName) }
        }

        // Resolve diff_against BEFORE store.record() so an 8th LRU slot is never evicted before diffing against it.
        let diffBase: Snapshot?
        if let diffAgainst, !diffAgainst.isEmpty {
            diffBase = try store.requireSnapshot(diffAgainst)
        } else {
            diffBase = nil
        }

        let snap: Snapshot
        if recordInStore {
            snap = store.record(
                windowID: win.id,
                pid: win.pid,
                bounds: winFrame,
                capturedAt: Date(),
                elements: localElements,
                menus: localMenus,
                nodes: nodes,
                texts: localTexts,
                windowElement: win.ax
            )
        } else {
            let (stamped, refs) = SnapshotStore.assignObjectRefs(nodes, windowID: win.id)
            snap = Snapshot(
                id: "",
                windowID: win.id,
                pid: win.pid,
                bounds: winFrame,
                capturedAt: Date(),
                elements: localElements,
                menus: localMenus,
                nodes: stamped,
                texts: localTexts,
                objectRefs: refs,
                windowElement: win.ax
            )
        }

        var got: J = [
            "snapshot_id": snap.id,
            "window_id": win.id,
            "accessibility_tree_truncated": !whole,
        ]
        got["window_context"] = windows().first { $0["window_id"] as? Int == win.id }
            ?? windows(includeHidden: true).first { $0["window_id"] as? Int == win.id }

        if let oldSnap = diffBase {
            let delta = SnapshotStore.computeDiff(from: oldSnap, to: snap, interactiveOnly: interactiveOnly, detail: detail)
            got["diff"] = delta
            got["accessibility_tree"] = [J]()
        } else if recordInStore {
            let (inline, partial, spill) = store.project(
                snap.nodes,
                interactiveOnly: interactiveOnly,
                detail: detail,
                maxBytes: bytesLimit,
                snapshotID: snap.id
            )
            got["accessibility_tree"] = inline
            if partial { got["accessibility_tree_partial"] = true }
            if let spill { got["accessibility_tree_spill"] = spill }
            if interactiveOnly || visibleOnly { got["tree_scoped"] = true }
        } else {
            got["accessibility_tree"] = snap.nodes
        }

        if let t = typing(fields, page: !pages.isEmpty, browser: isBrowserBundle(win.bundle), whole: whole) { got["typing"] = t }
        return (got, snap)
    }

    func resolve(
        snapshotID: String? = nil,
        elementIndex: Int? = nil,
        objectRef: String? = nil,
        selector: ElementSelector? = nil
    ) throws -> (snapshot: Snapshot, index: Int, element: AXUIElement) {
        let (snap, idx) = try store.resolve(
            snapshotID: snapshotID,
            elementIndex: elementIndex,
            objectRef: objectRef,
            selector: selector
        )
        guard snap.elements.indices.contains(idx) else {
            throw Refused("There is no such element (index \(idx)).")
        }
        return (snap, idx, snap.elements[idx])
    }

    private func pick(_ shot: String?, _ n: Int) throws -> (snapshot: Snapshot, index: Int, element: AXUIElement) {
        try resolve(snapshotID: shot, elementIndex: n)
    }

    private static func actions(_ e: AXUIElement) -> [String] {
        var all: CFArray?
        return AXUIElementCopyActionNames(e, &all) == .success ? all as? [String] ?? [] : []
    }

    /// The window this snapshot is of.
    func home(_ shot: String?) throws -> Int {
        if let snap = store.get(shot) { return snap.windowID }
        if let shot, !shot.isEmpty {
            throw Refused("A later snapshot replaced this one.")
        }
        throw Refused("There is no snapshot yet. Call get_app_state first.")
    }

    func press(_ snap: Snapshot, _ n: Int) throws -> Bool {
        guard snap.elements.indices.contains(n) else { throw Refused("There is no such element.") }
        let e = snap.elements[n]
        var pid: pid_t = 0
        if AXUIElementGetPid(e, &pid) == .success { Self.setTimeout(pid, 1.0) }
        guard Self.actions(e).contains(kAXPressAction) else { return false }
        return Self.perform(e, kAXPressAction)
    }

    func press(_ shot: String?, _ n: Int) throws -> Bool {
        let r = try pick(shot, n)
        return try press(r.snapshot, r.index)
    }

    private static func perform(_ e: AXUIElement, _ name: String) -> Bool {
        let got = AXUIElementPerformAction(e, name as CFString)
        if got == .invalidUIElement || got == .actionUnsupported || got == .attributeUnsupported { return false }
        var pid: pid_t = 0
        return took(got, alive: AXUIElementGetPid(e, &pid) == .success && runs(pid))
    }

    func act(_ snap: Snapshot, _ n: Int, _ asked: String?) throws -> (Bool, String) {
        guard snap.elements.indices.contains(n) else { throw Refused("There is no such element.") }
        let e = snap.elements[n]
        var pid: pid_t = 0
        if AXUIElementGetPid(e, &pid) == .success { Self.setTimeout(pid, 1.0) }
        let all = Self.actions(e)
        guard let name = action(asked, of: all) else {
            return (false, all.isEmpty ? "The element offers no actions." : "The element does not offer that. It offers: \(all.map(actionName).joined(separator: ", ")).")
        }
        return Self.perform(e, name) ? (true, "\(actionName(name)) was invoked.") : (false, "\(actionName(name)) failed.")
    }

    func act(_ shot: String?, _ n: Int, _ asked: String?) throws -> (Bool, String) {
        let r = try pick(shot, n)
        return try act(r.snapshot, r.index, asked)
    }

    /// Check whether an AXUIElement belongs to a password field or password manager. Fails closed on AX IPC errors.
    func elementIsSecret(_ e: AXUIElement) -> Bool {
        if IsSecureEventInputEnabled() { return true }
        var pid: pid_t = 0
        if AXUIElementGetPid(e, &pid) == .success,
           let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
           isPasswordManager(bundle) {
            return true
        }
        var subRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(e, kAXSubroleAttribute as CFString, &subRef)
        switch err {
        case .success: return (subRef as? String) == kAXSecureTextFieldSubrole
        case .noValue, .attributeUnsupported: return false
        default: return true
        }
    }

    /// Fail-closed secret check for a target PID (used by delivery: "background").
    func secretForPID(_ pid: pid_t, bundle: String, element targetElement: AXUIElement? = nil) -> Bool {
        if IsSecureEventInputEnabled() { return true }
        if isPasswordManager(bundle) { return true }
        if let targetElement, elementIsSecret(targetElement) { return true }
        if prepare(pid, bundle) { usleep(50_000) }
        let appAX = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        let fErr = AXUIElementCopyAttributeValue(appAX, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        switch fErr {
        case .success:
            guard let e = element(focusedRef) else { return false }
            return elementIsSecret(e)
        case .noValue, .attributeUnsupported:
            return false
        default:
            return true // fail closed on AX IPC errors/timeouts
        }
    }

    /// Set a value and read it back.
    func set(_ snap: Snapshot, _ n: Int, _ value: String) throws -> (Bool, String) {
        if IsSecureEventInputEnabled() { throw Refused("password field") }
        guard snap.elements.indices.contains(n) else { throw Refused("There is no such element.") }
        let e = snap.elements[n]
        var pid: pid_t = 0
        if AXUIElementGetPid(e, &pid) == .success {
            Self.setTimeout(pid, 1.0)
            if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, isPasswordManager(bundle) {
                throw Refused("password field")
            }
        }
        try snap.texts.replace(n, with: value)
        var sub: CFTypeRef?, can: DarwinBoolean = false
        let known = AXUIElementCopyAttributeValue(e, kAXSubroleAttribute as CFString, &sub)
        guard [.success, .noValue, .attributeUnsupported].contains(known) else { throw Refused("The element does not answer. Nothing was set.") }
        if sub as? String == kAXSecureTextFieldSubrole { throw Refused("password field") }
        guard AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &can) == .success, can.boolValue else { throw Refused("The element does not take a value.") }
        var there: () -> Bool = { content(of: e) == value }, new: CFTypeRef = value as CFString
        if attr(e, kAXValueAttribute) is NSNumber {
            guard let num = Double(value), num.isFinite else { throw Refused("The element takes a number.") }
            new = num as CFNumber
            there = { (attr(e, kAXValueAttribute) as? NSNumber).map { abs($0.doubleValue - num) <= 1e-6 * max(1, abs(num)) } ?? false }
        }
        guard AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, new) == .success else { throw Refused("The element did not take the value.") }
        let end = Date().addingTimeInterval(0.6)
        while !there() {
            if Date() > end { return (false, "The value was sent, but the element now holds something else. Look at it again before another try.") }
            usleep(30000)
        }
        store.updateTexts(snapshotID: snap.id) { $0.replaced(n) }
        return (true, "The value was set and read back.")
    }

    func set(_ shot: String?, _ n: Int, _ value: String) throws -> (Bool, String) {
        let r = try pick(shot, n)
        return try set(r.snapshot, r.index, value)
    }

    /// Posting to a PID targets the app's focused window, even when another window was requested.
    func checkBackgroundTarget(_ win: Win, field: AXUIElement?) throws {
        let app = AXUIElementCreateApplication(win.pid)
        guard let target = element(attr(app, kAXFocusedWindowAttribute)), window(target) == win.id else {
            throw Refused("The target window is not focused in its application.")
        }
        if let field, element(attr(app, kAXFocusedUIElementAttribute)) != field {
            throw Refused("The target element is not focused in its application.")
        }
    }

    /// Background AXSelectedText insertion for delivery: "background". Refuses password fields.
    func insertTextBackground(_ e: AXUIElement, text value: String) throws -> Bool {
        if elementIsSecret(e) { throw Refused("password field") }
        var pid: pid_t = 0
        if AXUIElementGetPid(e, &pid) == .success { Self.setTimeout(pid, 1.0) }
        var can: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(e, kAXSelectedTextAttribute as CFString, &can) == .success, can.boolValue else {
            return false
        }
        // Readback may lag a successful write. Never replay an attempted insertion as keystrokes.
        let err = AXUIElementSetAttributeValue(e, kAXSelectedTextAttribute as CFString, value as CFString)
        guard err == .success else { throw Refused("Could not confirm background insertion. Check the field before retrying.") }
        return true
    }

    /// What an element can show in (batched parent/role/position/size IPC per ancestor).
    private static func clip(_ e: AXUIElement, in window: AXUIElement) -> CGRect {
        var above: [(role: String, frame: CGRect)] = [], whole = false
        var cur = element(attr(e, kAXParentAttribute))
        for _ in 0..<60 {
            guard let up = cur else { break }
            if up == window { whole = true; break }
            var got: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(up, clipAttrs as CFArray, [], &got) == .success,
                  let vals = got as? [AnyObject], vals.count == 4 else { break }
            let role = vals[1] as? String ?? ""
            var p = CGPoint.zero, z = CGSize.zero
            if CFGetTypeID(vals[2]) == AXValueGetTypeID() {
                let a = vals[2] as! AXValue
                if AXValueGetType(a) == .cgPoint { AXValueGetValue(a, .cgPoint, &p) }
            }
            if CFGetTypeID(vals[3]) == AXValueGetTypeID() {
                let a = vals[3] as! AXValue
                if AXValueGetType(a) == .cgSize { AXValueGetValue(a, .cgSize, &z) }
            }
            above.append((role, CGRect(origin: p, size: z)))
            cur = element(vals[0])
        }
        return sight(through: above, in: frame(window), whole: whole)
    }

    /// Where the pointer goes for an element. One that is out of sight is scrolled into view first, and `moved` tells so.
    func center(_ snap: Snapshot, _ n: Int) throws -> (place: CGPoint, moved: Bool) {
        guard snap.elements.indices.contains(n) else { throw Refused("There is no such element.") }
        let e = snap.elements[n], screens = Self.screens().map(\.frame), window = snap.menus.contains(n) ? nil : snap.windowElement
        func place(least: CGFloat = 2) -> CGPoint? { aim(at: Self.frame(e), in: window.map { Self.clip(e, in: $0) } ?? .infinite, on: screens, least: least) }
        if let p = place() { return (p, false) }
        var last: CGPoint?
        let scrolled = AXUIElementPerformAction(e, "AXScrollToVisible" as CFString)
        // What cannot be scrolled may be this thin by itself.
        if scrolled == .actionUnsupported, let p = place(least: 1) { return (p, false) }
        // An app that is busy with it answers late. It may still get there.
        if scrolled == .success || scrolled == .cannotComplete {
            // Some views glide there, so look until the place is the same twice.
            let end = Date().addingTimeInterval(1)
            while Date() < end {
                usleep(40000)
                let p = place()
                if p != nil, p == last { break }
                last = p
            }
        }
        guard let last else { throw Refused("The element is out of sight and could not be scrolled into view. Nothing was sent.") }
        return (last, true)
    }

    func center(_ shot: String?, _ n: Int) throws -> (place: CGPoint, moved: Bool) {
        let r = try pick(shot, n)
        return try center(r.snapshot, r.index)
    }

    /// Focus an element, polling kAXFocusedAttribute with adaptive backoff up to 400ms for async browsers/Electron apps.
    func focus(_ snap: Snapshot, _ n: Int, stopped: () -> Bool = { false }) throws -> Bool {
        guard snap.elements.indices.contains(n) else { throw Refused("There is no such element.") }
        let e = snap.elements[n]
        var pid: pid_t = 0
        if AXUIElementGetPid(e, &pid) == .success {
            let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            if prepare(pid, bundle) { usleep(50_000) }
            Self.setTimeout(pid, 1.0)
        }
        AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if attr(e, kAXFocusedAttribute) as? Bool == true { return true }
        let deadline = Date().addingTimeInterval(0.4)
        var delayUs: UInt32 = 10_000
        while Date() < deadline, !stopped() {
            usleep(delayUs)
            if attr(e, kAXFocusedAttribute) as? Bool == true { return true }
            delayUs = min(50_000, delayUs == 10_000 ? 15_000 : delayUs == 15_000 ? 25_000 : 50_000)
        }
        return attr(e, kAXFocusedAttribute) as? Bool == true
    }

    func focus(_ shot: String?, _ n: Int, stopped: () -> Bool = { false }) throws -> Bool {
        let r = try pick(shot, n)
        return try focus(r.snapshot, r.index, stopped: stopped)
    }

    /// Current focused AX element of the leading app, if readable.
    func focusedElement() -> AXUIElement? {
        guard let lead = lead() else { return nil }
        return element(attr(AXUIElementCreateApplication(lead.pid), kAXFocusedUIElementAttribute))
    }

    /// Safe metadata about the currently focused AX element (never reads password values).
    func focusedElementInfo() -> J? {
        guard let e = focusedElement() else { return nil }
        let rawRole = attr(e, kAXRoleAttribute) as? String ?? ""
        let rawSub = attr(e, kAXSubroleAttribute) as? String ?? ""
        let kind = Self.subroles[rawSub] ?? Self.roles[rawRole] ?? rawRole
        let title = attr(e, kAXTitleAttribute) as? String ?? ""
        let desc = attr(e, kAXDescriptionAttribute) as? String ?? ""
        let placeholder = attr(e, kAXPlaceholderValueAttribute) as? String ?? ""
        let name = [title, desc, placeholder].first { !$0.isEmpty } ?? ""
        let enabled = attr(e, kAXEnabledAttribute) as? Bool ?? true
        let editable = enabled && Self.isEditable(e)
        return [
            "role": kind,
            "name": String(name.prefix(200)),
            "editable": editable,
        ]
    }

    /// Would typing or keys go into a password field or password manager? Fails closed on AX IPC errors/timeouts.
    func secret() -> Bool {
        if IsSecureEventInputEnabled() { return true }
        guard let lead = lead() else { return false }
        if isPasswordManager(lead.bundle) { return true }
        if prepare(lead.pid, lead.bundle) { usleep(50_000) }
        let appAX = AXUIElementCreateApplication(lead.pid)
        var focusedRef: CFTypeRef?
        let fErr = AXUIElementCopyAttributeValue(appAX, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        switch fErr {
        case .success:
            guard let e = element(focusedRef) else { return false }
            var subRef: CFTypeRef?
            let sErr = AXUIElementCopyAttributeValue(e, kAXSubroleAttribute as CFString, &subRef)
            switch sErr {
            case .success: return (subRef as? String) == kAXSecureTextFieldSubrole
            case .noValue, .attributeUnsupported: return false
            default: return true // fail closed on AX IPC errors/timeouts
            }
        case .noValue, .attributeUnsupported:
            return false
        default:
            return true // fail closed on AX IPC errors/timeouts
        }
    }

    // ---- pictures

    struct Shape {
        let width: Double
        let height: Double
        let quality: Int
        let png: Bool
        let scale: Double?
        let maxBytes: Int?
        let showsCursor: Bool

        init(
            width: Double = 1568,
            height: Double = 1568,
            quality: Int = 80,
            png: Bool = false,
            scale: Double? = nil,
            maxBytes: Int? = nil,
            showsCursor: Bool = false
        ) {
            self.width = width
            self.height = height
            self.quality = quality
            self.png = png
            self.scale = scale
            self.maxBytes = maxBytes
            self.showsCursor = showsCursor
        }
    }

    struct Captured {
        let image: CGImage
        let part: CGRect
        let facts: J
        let width: Int
        let height: Int
    }

    static func screens() -> [(id: CGDirectDisplayID, frame: CGRect)] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        let frames = ids.prefix(Int(n)).map(CGDisplayBounds)
        return reading(frames).map { (ids[$0], frames[$0]) }
    }

    /// What a picture of a window shows: its open menus and attached sheets/popovers too, while it is focused. Only the part on one screen.
    private func crop(_ win: Win, _ screens: [(id: CGDirectDisplayID, frame: CGRect)]) throws -> (part: CGRect, screen: CGDirectDisplayID) {
        let frame = Self.frame(win.ax)
        let area = win.focused ? pictured(frame, id: win.id, pid: Int(win.pid), in: CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [J] ?? []) : frame
        func shared(_ r: CGRect) -> CGFloat { let r = r.intersection(area); return r.isNull ? 0 : r.width * r.height }
        guard let screen = screens.max(by: { shared($0.frame) < shared($1.frame) }) else { throw Refused("There is no display.") }
        guard shared(screen.frame) > 0 else { throw Refused("The window is off the screen.") }
        return (win.focused ? area.intersection(screen.frame) : frame, screen.id)
    }

    func middle(_ id: Int) throws -> CGPoint {
        guard let p = aim(at: Self.frame(try find(id).ax), in: .infinite, on: Self.screens().map(\.frame)) else { throw Refused("The window is off the screen.") }
        return p
    }

    /// Where the picture of the focused window begins.
    func corner(_ id: Int) throws -> CGPoint { try crop(try find(id), Self.screens()).part.origin }

    /// Single-flight ScreenCaptureKit capture with 350ms SCShareableContent cache, indicator handshake, and optional 1:1 DPI region zoom.
    func captureCGImage(
        _ win: Win?,
        monitor: Int?,
        shape: Shape,
        region: CGRect? = nil,
        nativeResolution: Bool = false
    ) throws -> Captured {
        guard CGPreflightScreenCaptureAccess() else { throw Refused("Screen Recording is not allowed for the app that started this server.") }
        Self.captureLock.lock()
        defer { Self.captureLock.unlock() }

        let capToken = indicator.captureBegin()
        defer { indicator.captureEnd(capToken) }

        let screens = Self.screens(), hiddenLow = hiddenLow
        var facts: J = ["source": "screencapturekit", "cropped_to_window": win != nil], part: CGRect, screen: CGDirectDisplayID
        if let win {
            (part, screen) = try crop(win, screens)
            facts["window_title"] = attr(win.ax, kAXTitleAttribute) as? String ?? ""
        } else {
            let n: Int?
            if let monitor {
                n = monitor
            } else if let region {
                let best = screens.enumerated().max { a, b in
                    let ia = a.element.frame.intersection(region)
                    let ib = b.element.frame.intersection(region)
                    let areaA = ia.isNull ? 0 : ia.width * ia.height
                    let areaB = ib.isNull ? 0 : ib.width * ib.height
                    return areaA < areaB
                }
                if let best, !best.element.frame.intersection(region).isNull {
                    n = best.offset
                } else {
                    n = screens.firstIndex(where: { $0.id == CGMainDisplayID() })
                }
            } else {
                n = screens.firstIndex(where: { $0.id == CGMainDisplayID() })
            }
            guard let n, screens.indices.contains(n) else {
                throw Refused("There is no such monitor. There are \(screens.count), counted from 0.")
            }
            (screen, part) = screens[n]
            facts.merge(["monitor": n, "monitor_count": screens.count, "monitor_x": part.minX, "monitor_y": part.minY]) { $1 }
        }

        let targetRegion: CGRect?
        if let region {
            let clipped = region.intersection(part)
            guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else {
                throw Refused("region does not intersect the captured area.")
            }
            targetRegion = clipped
        } else {
            targetRegion = nil
        }

        let behind = win.flatMap { $0.focused ? nil : CGWindowID($0.id) }, origin = CGDisplayBounds(screen).origin
        let hiddenRunningPIDs: Set<pid_t> = hiddenLow.isEmpty ? [] : Set(
            deskOnMain { NSWorkspace.shared.runningApplications }
                .filter { ($0.bundleIdentifier ?? "").lowercased() == hiddenLow }
                .map(\.processIdentifier)
        )
        let priorContent: SCShareableContent? = (Date().timeIntervalSince(cachedSCAt) < Self.scCacheTTL) ? cachedSCContent : nil
        let boxResult = CaptureBox<(Captured, SCShareableContent)>()
        let task = Task.detached { [part, targetRegion, screen, facts, hiddenLow, hiddenRunningPIDs, behind, origin, shape, nativeResolution, priorContent] in
            do {
                if Task.isCancelled { return }
                let all: SCShareableContent
                if let priorContent {
                    let hit: Bool
                    if let behind {
                        hit = priorContent.windows.contains { $0.windowID == behind }
                    } else {
                        let priorAppPIDs = Set(priorContent.applications.map(\.processID))
                        let hiddenCovered = hiddenRunningPIDs.isSubset(of: priorAppPIDs)
                        hit = hiddenCovered && priorContent.displays.contains { $0.displayID == screen }
                    }
                    all = hit ? priorContent : try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                } else {
                    all = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                }
                if Task.isCancelled { return }
                let conf = SCStreamConfiguration(), filter: SCContentFilter
                var effectivePart = part
                if let behind {
                    guard let w = all.windows.first(where: { $0.windowID == behind }) else { throw Refused("The window is off the screen.") }
                    filter = SCContentFilter(desktopIndependentWindow: w)
                    conf.ignoreShadowsSingleWindow = true
                } else {
                    guard let display = all.displays.first(where: { $0.displayID == screen }) else { throw Refused("There is no display.") }
                    filter = SCContentFilter(display: display, excludingApplications: all.applications.filter { !hiddenLow.isEmpty && $0.bundleIdentifier.lowercased() == hiddenLow }, exceptingWindows: [])
                    if let targetRegion { effectivePart = targetRegion }
                    conf.sourceRect = effectivePart.offsetBy(dx: -origin.x, dy: -origin.y)
                }

                let nativeScale = Double(filter.pointPixelScale)
                let shrink: Double
                if nativeResolution || targetRegion != nil {
                    if let explicitScale = shape.scale, explicitScale > 0 {
                        shrink = min(nativeScale, explicitScale)
                    } else {
                        shrink = nativeScale
                    }
                } else if let explicitScale = shape.scale, explicitScale > 0 {
                    shrink = min(nativeScale, explicitScale, shape.width / effectivePart.width, shape.height / effectivePart.height)
                } else {
                    shrink = min(nativeScale, shape.width / effectivePart.width, shape.height / effectivePart.height)
                }
                conf.width = max(1, Int((effectivePart.width * shrink).rounded()))
                conf.height = max(1, Int((effectivePart.height * shrink).rounded()))
                conf.showsCursor = shape.showsCursor
                if Task.isCancelled { return }
                var image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: conf)
                if Task.isCancelled { return }

                if behind != nil, let targetRegion {
                    guard let cropped = VisionEngine.crop(image, captureBounds: part, region: targetRegion) else {
                        throw Refused("Could not crop requested region from window.")
                    }
                    image = cropped.image
                    effectivePart = cropped.bounds
                }

                boxResult.finish(.success((Captured(image: image, part: effectivePart, facts: facts, width: image.width, height: image.height), all)))
            } catch {
                boxResult.finish(.failure(error))
            }
        }

        do {
            let (captured, freshContent) = try boxResult.wait(timeout: 5) {
                task.cancel()
            }.get()
            if priorContent == nil || freshContent !== priorContent {
                cachedSCContent = freshContent
                cachedSCAt = Date()
            }
            return captured
        } catch {
            cachedSCContent = nil
            cachedSCAt = .distantPast
            throw error
        }
    }

    /// Capture, optionally annotate (SoM), encode with VisionEngine (ImageIO + max_bytes), and optionally save atomically to disk.
    func picture(
        _ win: Win?,
        monitor: Int?,
        _ shape: Shape,
        region: CGRect? = nil,
        annotateNodes: [J]? = nil,
        filePath: String? = nil
    ) throws -> (J, [J]) {
        let captured = try captureCGImage(win, monitor: monitor, shape: shape, region: region)
        var finalImage = captured.image
        var marks: [J]?
        if let annotateNodes {
            let annotated = VisionEngine.annotate(finalImage, captureBounds: captured.part, nodes: annotateNodes)
            finalImage = annotated.image
            marks = annotated.marks
        }
        let encoded = try VisionEngine.encode(finalImage, png: shape.png, quality: shape.quality, maxBytes: shape.maxBytes)
        let mime = shape.png ? "image/png" : "image/jpeg"
        var facts = captured.facts.merging([
            "mime_type": mime,
            "format": shape.png ? "png" : "jpeg",
            "width": encoded.width,
            "height": encoded.height,
            "coordinate_width": captured.part.width,
            "coordinate_height": captured.part.height,
            "scale": Double(encoded.width) / captured.part.width,
            "bytes": encoded.data.count,
            "bounds": box(captured.part),
        ]) { $1 }
        if let q = encoded.quality { facts["quality"] = q }
        if let marks { facts["annotations"] = marks }
        if let filePath, !filePath.isEmpty {
            try VisionEngine.saveAtomic(encoded.data, to: filePath, png: shape.png)
            facts["file_path"] = filePath
            facts["screenshot_file_path"] = filePath
            facts["saved"] = true
            return (facts, [])
        }
        return (facts, [["type": "image", "mimeType": mime, "data": encoded.data.base64EncodedString()]])
    }
}
