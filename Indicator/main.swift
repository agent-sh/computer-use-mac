import AppKit
import Darwin
import Foundation
import QuartzCore

private let kEscapeKeyCode: UInt16 = 53
private let kAgentEventMark: Int64 = 0x46_52_45_45
private let kMaxSunPathBytes = 99
private let kIdleDebounceSeconds: TimeInterval = 0.45
private let kFadeOutDuration: TimeInterval = 0.28
private let kHudHoldSeconds: TimeInterval = 1.5
private let kAutoIdleSeconds: TimeInterval = 15.0

// MARK: - CLI & Configuration

private struct Config {
    let socketPath: String
    let peerPath: String?
    let agentName: String
    let parentPid: pid_t?
    let hideText: Bool
}

private func envBool(_ key: String) -> Bool {
    guard let raw = ProcessInfo.processInfo.environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
        return false
    }
    return raw == "1" || raw == "true" || raw == "yes" || raw == "on"
}

private func printUsage() {
    let text = """
    Usage: computer-use-mac-indicator [options]

    Options:
      --socket PATH       Unix datagram socket path to listen on (sun_path < 100 bytes)
      --peer PATH         Optional peer Unix datagram socket path for cancel messages
      --agent NAME        Display name shown in the status pill (default: Agent)
      --parent-pid PID    Exit automatically when parent process terminates
      -h, --help          Show this help message
    """
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

private func ensurePrivateDirectory(_ dirPath: String) -> Bool {
    var st = stat()
    if lstat(dirPath, &st) == 0 {
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            return false
        }
        _ = chmod(dirPath, 0o700)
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
    _ = chmod(dirPath, 0o700)
    return lstat(dirPath, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == getuid()
}

private func trimTrailingSlashes(_ path: String) -> String {
    var result = path
    while result.count > 1 && result.hasSuffix("/") {
        result.removeLast()
    }
    return result
}

private func resolveDefaultSocketPath() -> String? {
    let env = ProcessInfo.processInfo.environment
    if let explicit = env["COMPUTER_USE_MAC_INDICATOR_SOCKET"]?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
        guard explicit.utf8.count <= kMaxSunPathBytes else {
            return nil
        }
        let parentDir = (explicit as NSString).deletingLastPathComponent
        if !parentDir.isEmpty {
            guard ensurePrivateDirectory(parentDir) else { return nil }
        }
        return explicit
    }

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
        if !clean.isEmpty && !bases.contains(clean) {
            bases.append(clean)
        }
    }

    let uid = getuid()
    let suffixes = [
        ("cu-mac-\(uid)", "ind.sock"),
        ("cm\(uid)", "i.sock")
    ]

    for (dirName, fileName) in suffixes {
        for base in bases {
            let dir = "\(base)/\(dirName)"
            let sock = "\(dir)/\(fileName)"
            let worstReply = "\(dir)/c-99999999.sock"
            if worstReply.utf8.count <= kMaxSunPathBytes, sock.utf8.count <= kMaxSunPathBytes, ensurePrivateDirectory(dir) {
                return sock
            }
        }
    }
    return nil
}

private func parseConfig() -> Config {
    let args = Array(CommandLine.arguments.dropFirst())
    var socketArg: String?
    var peerArg: String?
    var agentArg: String?
    var parentPid: pid_t?

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            printUsage()
            exit(0)
        case "--socket":
            guard i + 1 < args.count else {
                fputs("indicator: --socket requires a path\n", stderr)
                exit(2)
            }
            socketArg = args[i + 1]
            i += 2
        case "--peer":
            guard i + 1 < args.count else {
                fputs("indicator: --peer requires a path\n", stderr)
                exit(2)
            }
            peerArg = args[i + 1]
            i += 2
        case "--agent":
            guard i + 1 < args.count else {
                fputs("indicator: --agent requires a name\n", stderr)
                exit(2)
            }
            agentArg = args[i + 1]
            i += 2
        case "--parent-pid":
            guard i + 1 < args.count, let parsed = Int32(args[i + 1]), parsed > 0 else {
                fputs("indicator: --parent-pid requires a positive integer\n", stderr)
                exit(2)
            }
            parentPid = pid_t(parsed)
            i += 2
        default:
            fputs("indicator: unknown argument \(arg)\n", stderr)
            exit(2)
        }
    }

    let socketPath: String
    if let explicit = socketArg {
        guard explicit.utf8.count > 0 && explicit.utf8.count <= kMaxSunPathBytes else {
            fputs("indicator: socket path must be 1..\(kMaxSunPathBytes) UTF-8 bytes\n", stderr)
            exit(2)
        }
        let parentDir = (explicit as NSString).deletingLastPathComponent
        if !parentDir.isEmpty {
            guard ensurePrivateDirectory(parentDir) else {
                fputs("indicator: failed to prepare private directory \(parentDir)\n", stderr)
                exit(1)
            }
        }
        socketPath = explicit
    } else {
        guard let resolved = resolveDefaultSocketPath() else {
            fputs("indicator: could not resolve a socket path under \(kMaxSunPathBytes) bytes\n", stderr)
            exit(1)
        }
        socketPath = resolved
    }

    let env = ProcessInfo.processInfo.environment
    let defaultAgent = env["COMPUTER_USE_MAC_INDICATOR_AGENT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    let agentName = (agentArg?.isEmpty == false ? agentArg : nil)
        ?? (defaultAgent?.isEmpty == false ? defaultAgent : nil)
        ?? "Agent"

    return Config(
        socketPath: socketPath,
        peerPath: peerArg,
        agentName: agentName,
        parentPid: parentPid,
        hideText: envBool("COMPUTER_USE_MAC_INDICATOR_HIDE_TEXT")
    )
}

// MARK: - Unix Datagram Socket Helpers

private func makeSockAddr(_ path: String) -> (sockaddr_un, socklen_t)? {
    let bytes = Array(path.utf8)
    var addr = sockaddr_un()
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    guard !bytes.isEmpty, bytes.count < maxLen, bytes.count <= kMaxSunPathBytes else {
        return nil
    }
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        buf.initializeMemory(as: UInt8.self, repeating: 0)
        for (idx, b) in bytes.enumerated() {
            buf[idx] = b
        }
    }
    let offset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 2
    let length = offset + bytes.count + 1
    addr.sun_len = UInt8(length)
    return (addr, socklen_t(length))
}

private func extractPeerPath(_ addr: sockaddr_un, length: socklen_t) -> String? {
    let offset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 2
    guard Int(length) > offset else { return nil }
    var copy = addr
    return withUnsafeBytes(of: &copy.sun_path) { raw in
        let limit = min(raw.count, Int(length) - offset)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(limit)
        for idx in 0..<limit {
            let b = raw[idx]
            if b == 0 { break }
            bytes.append(b)
        }
        guard !bytes.isEmpty else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }
}

private func bindDatagramSocket(at path: String) -> Int32? {
    var st = stat()
    if lstat(path, &st) == 0 {
        if (st.st_mode & S_IFMT) == S_IFSOCK {
            unlink(path)
        } else {
            fputs("indicator: refusing to overwrite non-socket file at \(path)\n", stderr)
            return nil
        }
    }

    let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
    guard fd >= 0 else {
        perror("indicator: socket")
        return nil
    }

    let flags = fcntl(fd, F_GETFL, 0)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

    guard let (addrVal, addrLen) = makeSockAddr(path) else {
        close(fd)
        fputs("indicator: invalid socket path \(path)\n", stderr)
        return nil
    }
    var addr = addrVal

    let oldMask = umask(0o077)
    let bindResult = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.bind(fd, sa, addrLen)
        }
    }
    _ = umask(oldMask)

    guard bindResult == 0 else {
        perror("indicator: bind")
        close(fd)
        return nil
    }
    _ = chmod(path, 0o600)
    return fd
}

private func sendJSON(_ payload: [String: Any], from fd: Int32, to path: String) {
    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
          let (addrVal, addrLen) = makeSockAddr(path) else {
        return
    }
    var addr = addrVal
    data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(fd, base, data.count, 0, sa, addrLen)
            }
        }
    }
}

// MARK: - Formatting Helpers

private func doubleValue(_ any: Any?) -> Double? {
    if let d = any as? Double, d.isFinite { return d }
    if let i = any as? Int { return Double(i) }
    if let n = any as? NSNumber {
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }
    return nil
}

private func intValue(_ any: Any?) -> Int? {
    if let i = any as? Int { return i }
    if let d = any as? Double, d.isFinite { return Int(d) }
    if let n = any as? NSNumber { return n.intValue }
    return nil
}

private func boolValue(_ any: Any?) -> Bool? {
    if let b = any as? Bool { return b }
    if let n = any as? NSNumber { return n.boolValue }
    return nil
}

private func formatKeyDisplay(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let parts = trimmed.split(separator: "+").map { part -> String in
        let p = part.trimmingCharacters(in: .whitespaces)
        switch p.lowercased() {
        case "cmd", "command", "super", "meta": return "Cmd"
        case "ctrl", "control": return "Ctrl"
        case "alt", "opt", "option": return "Opt"
        case "shift": return "Shift"
        case "return", "enter": return "Return"
        case "tab": return "Tab"
        case "esc", "escape": return "Esc"
        case "space": return "Space"
        case "backspace", "delete": return "Delete"
        case "up": return "Up"
        case "down": return "Down"
        case "left": return "Left"
        case "right": return "Right"
        default:
            return p.count == 1 ? p.uppercased() : p
        }
    }
    return parts.joined(separator: " + ")
}

private func formatTypingDisplay(text: String?, textLen: Int?, hideText: Bool) -> String? {
    if hideText {
        let count = textLen ?? text?.count ?? 0
        guard count > 0 else { return "Typing" }
        let dots = String(repeating: "\u{2022}", count: min(max(count, 1), 10))
        return "\(dots) (\(count) chars)"
    }
    if let raw = text, !raw.isEmpty {
        let sanitized = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        let maxTail = 22
        if sanitized.count > maxTail {
            return "..." + String(sanitized.suffix(maxTail))
        }
        return sanitized
    }
    if let count = textLen, count > 0 {
        let dots = String(repeating: "\u{2022}", count: min(count, 10))
        return "\(dots) (\(count) chars)"
    }
    return nil
}

private func truncateLabel(_ s: String, limit: Int) -> String {
    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > limit else { return trimmed }
    return String(trimmed.prefix(max(1, limit - 3))) + "..."
}

// MARK: - Non-Activating Overlay Window & View

private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class OverlayView: NSView {
    private let edgeOuterLayer = CAShapeLayer()
    private let edgeInnerLayer = CAShapeLayer()
    private let rippleContainer = CALayer()
    private let cursorLayer = CALayer()
    private let cursorRingLayer = CAShapeLayer()
    private let cursorHighlightLayer = CAShapeLayer()
    private let cursorDotLayer = CAShapeLayer()

    private let statusPill = CALayer()
    private let statusDot = CAShapeLayer()
    private let statusText = CATextLayer()

    private let hudPill = CALayer()
    private let hudText = CATextLayer()

    private var hasCursorPosition = false
    private var currentScale: CGFloat = 2.0
    private var visibleInsetTop: CGFloat = 38.0
    private var visibleInsetBottom: CGFloat = 74.0

    private let accentColor = NSColor(calibratedRed: 0.24, green: 0.62, blue: 1.0, alpha: 1.0)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupLayers()
    }

    required init?(coder: NSCoder) {
        nil
    }

    private func setupLayers() {
        guard let root = layer else { return }
        root.backgroundColor = NSColor.clear.cgColor

        // Subtle screen-edge glow
        edgeInnerLayer.fillColor = NSColor.clear.cgColor
        edgeInnerLayer.strokeColor = accentColor.withAlphaComponent(0.20).cgColor
        edgeInnerLayer.lineWidth = 8.0
        root.addSublayer(edgeInnerLayer)

        edgeOuterLayer.fillColor = NSColor.clear.cgColor
        edgeOuterLayer.strokeColor = accentColor.withAlphaComponent(0.70).cgColor
        edgeOuterLayer.lineWidth = 2.5
        edgeOuterLayer.shadowColor = accentColor.cgColor
        edgeOuterLayer.shadowOpacity = 0.75
        edgeOuterLayer.shadowRadius = 12.0
        edgeOuterLayer.shadowOffset = .zero
        root.addSublayer(edgeOuterLayer)

        // Ripples sit below cursor ring
        root.addSublayer(rippleContainer)

        // Smooth gliding cursor ring
        cursorLayer.bounds = CGRect(x: 0, y: 0, width: 32, height: 32)
        cursorLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        cursorLayer.opacity = 0

        cursorRingLayer.frame = cursorLayer.bounds
        cursorRingLayer.path = CGPath(ellipseIn: CGRect(x: 2, y: 2, width: 28, height: 28), transform: nil)
        cursorRingLayer.fillColor = accentColor.withAlphaComponent(0.12).cgColor
        cursorRingLayer.strokeColor = accentColor.withAlphaComponent(0.92).cgColor
        cursorRingLayer.lineWidth = 2.2
        cursorRingLayer.shadowColor = accentColor.cgColor
        cursorRingLayer.shadowOpacity = 0.7
        cursorRingLayer.shadowRadius = 6.0
        cursorRingLayer.shadowOffset = .zero
        cursorLayer.addSublayer(cursorRingLayer)

        cursorHighlightLayer.frame = cursorLayer.bounds
        cursorHighlightLayer.path = CGPath(ellipseIn: CGRect(x: 5, y: 5, width: 22, height: 22), transform: nil)
        cursorHighlightLayer.fillColor = NSColor.clear.cgColor
        cursorHighlightLayer.strokeColor = NSColor.white.withAlphaComponent(0.70).cgColor
        cursorHighlightLayer.lineWidth = 1.0
        cursorLayer.addSublayer(cursorHighlightLayer)

        cursorDotLayer.frame = cursorLayer.bounds
        cursorDotLayer.path = CGPath(ellipseIn: CGRect(x: 13.5, y: 13.5, width: 5, height: 5), transform: nil)
        cursorDotLayer.fillColor = NSColor.white.withAlphaComponent(0.95).cgColor
        cursorLayer.addSublayer(cursorDotLayer)

        root.addSublayer(cursorLayer)

        // Compact status pill
        statusPill.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.86).cgColor
        statusPill.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        statusPill.borderWidth = 1.0
        statusPill.cornerRadius = 15.0
        statusPill.shadowColor = NSColor.black.cgColor
        statusPill.shadowOpacity = 0.38
        statusPill.shadowRadius = 10.0
        statusPill.shadowOffset = CGSize(width: 0, height: -2)
        statusPill.opacity = 0

        statusDot.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 8, height: 8), transform: nil)
        statusDot.fillColor = accentColor.cgColor
        statusDot.shadowColor = accentColor.cgColor
        statusDot.shadowOpacity = 0.85
        statusDot.shadowRadius = 4.0
        statusDot.shadowOffset = .zero
        statusPill.addSublayer(statusDot)

        statusText.alignmentMode = .left
        statusText.truncationMode = .end
        statusText.isWrapped = false
        statusPill.addSublayer(statusText)
        root.addSublayer(statusPill)

        // Keycap / typing tail pill
        hudPill.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.88).cgColor
        hudPill.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        hudPill.borderWidth = 1.0
        hudPill.cornerRadius = 12.0
        hudPill.shadowColor = NSColor.black.cgColor
        hudPill.shadowOpacity = 0.35
        hudPill.shadowRadius = 8.0
        hudPill.shadowOffset = CGSize(width: 0, height: -2)
        hudPill.opacity = 0

        hudText.alignmentMode = .center
        hudText.truncationMode = .start
        hudText.isWrapped = false
        hudPill.addSublayer(hudText)
        root.addSublayer(hudPill)
    }

    func updateLayout(for screen: NSScreen) {
        currentScale = max(1.0, screen.backingScaleFactor)
        let size = screen.frame.size
        frame = CGRect(origin: .zero, size: size)

        let topBar = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let dockBottom = max(0, screen.visibleFrame.minY - screen.frame.minY)
        visibleInsetTop = topBar + 12.0
        visibleInsetBottom = dockBottom + 36.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        layer?.contentsScale = currentScale
        edgeOuterLayer.contentsScale = currentScale
        edgeInnerLayer.contentsScale = currentScale
        cursorRingLayer.contentsScale = currentScale
        cursorHighlightLayer.contentsScale = currentScale
        cursorDotLayer.contentsScale = currentScale
        statusDot.contentsScale = currentScale
        statusText.contentsScale = currentScale
        hudText.contentsScale = currentScale

        let outerRect = bounds.insetBy(dx: 2.0, dy: 2.0)
        edgeOuterLayer.frame = bounds
        edgeOuterLayer.path = CGPath(roundedRect: outerRect, cornerWidth: 10, cornerHeight: 10, transform: nil)

        let innerRect = bounds.insetBy(dx: 5.0, dy: 5.0)
        edgeInnerLayer.frame = bounds
        edgeInnerLayer.path = CGPath(roundedRect: innerRect, cornerWidth: 9, cornerHeight: 9, transform: nil)

        rippleContainer.frame = bounds
        layoutStatusPill()
        layoutHudPill()

        CATransaction.commit()
    }

    func startPulseIfNeeded() {
        if edgeOuterLayer.animation(forKey: "edgePulse") == nil {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.62
            pulse.toValue = 1.0
            pulse.duration = 1.8
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            edgeOuterLayer.add(pulse, forKey: "edgePulse")
        }
        if statusDot.animation(forKey: "dotPulse") == nil {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.45
            pulse.toValue = 1.0
            pulse.duration = 1.0
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            statusDot.add(pulse, forKey: "dotPulse")
        }
    }

    func updateStatus(text: String) {
        let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white.withAlphaComponent(0.95)
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        statusText.string = attrStr
        statusPill.opacity = 1.0
        layoutStatusPill()
        CATransaction.commit()
    }

    private func layoutStatusPill() {
        guard let attr = statusText.string as? NSAttributedString, attr.length > 0 else { return }
        let measured = attr.size()
        let maxTextWidth = max(120.0, bounds.width - 120.0)
        let textWidth = min(ceil(measured.width), maxTextWidth)
        let textHeight = ceil(measured.height)
        let pillHeight: CGFloat = 30.0
        let leftPad: CGFloat = 12.0
        let dotSize: CGFloat = 8.0
        let dotGap: CGFloat = 8.0
        let rightPad: CGFloat = 14.0
        let pillWidth = leftPad + dotSize + dotGap + textWidth + rightPad

        let x = round((bounds.width - pillWidth) * 0.5)
        let y = round(bounds.height - visibleInsetTop - pillHeight)
        statusPill.frame = CGRect(x: x, y: y, width: pillWidth, height: pillHeight)
        statusDot.frame = CGRect(x: leftPad, y: round((pillHeight - dotSize) * 0.5), width: dotSize, height: dotSize)
        statusText.frame = CGRect(
            x: leftPad + dotSize + dotGap,
            y: round((pillHeight - textHeight) * 0.5) - 1.0,
            width: textWidth,
            height: textHeight + 2.0
        )
    }

    func showHud(text: String, monospaced: Bool) {
        let font: NSFont = monospaced
            ? NSFont.monospacedSystemFont(ofSize: 13.0, weight: .semibold)
            : NSFont.systemFont(ofSize: 13.0, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white.withAlphaComponent(0.96)
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hudText.string = attrStr
        layoutHudPill()
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = hudPill.presentation()?.opacity ?? hudPill.opacity
        fade.toValue = Float(1.0)
        fade.duration = 0.12
        hudPill.opacity = 1.0
        hudPill.add(fade, forKey: "hudOpacity")
    }

    func hideHud() {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = hudPill.presentation()?.opacity ?? hudPill.opacity
        fade.toValue = Float(0.0)
        fade.duration = 0.22
        hudPill.opacity = 0.0
        hudPill.add(fade, forKey: "hudOpacity")
    }

    private func layoutHudPill() {
        guard let attr = hudText.string as? NSAttributedString, attr.length > 0 else { return }
        let measured = attr.size()
        let maxTextWidth = max(140.0, bounds.width - 160.0)
        let textWidth = min(ceil(measured.width), maxTextWidth)
        let textHeight = ceil(measured.height)
        let pillHeight: CGFloat = 34.0
        let padX: CGFloat = 16.0
        let pillWidth = textWidth + padX * 2.0

        let x = round((bounds.width - pillWidth) * 0.5)
        let y = round(visibleInsetBottom)
        hudPill.frame = CGRect(x: x, y: y, width: pillWidth, height: pillHeight)
        hudText.frame = CGRect(
            x: padX,
            y: round((pillHeight - textHeight) * 0.5) - 1.0,
            width: textWidth,
            height: textHeight + 2.0
        )
    }

    func moveCursor(to localPoint: CGPoint, from startPoint: CGPoint? = nil, ripple: Bool) {
        let clamped = CGPoint(
            x: min(max(localPoint.x, 0), bounds.width),
            y: min(max(localPoint.y, 0), bounds.height)
        )

        if let start = startPoint {
            let clampedStart = CGPoint(
                x: min(max(start.x, 0), bounds.width),
                y: min(max(start.y, 0), bounds.height)
            )
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.position = clampedStart
            cursorLayer.opacity = 1.0
            CATransaction.commit()
            hasCursorPosition = true
        }

        if !hasCursorPosition {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.position = clamped
            cursorLayer.opacity = 1.0
            CATransaction.commit()
            hasCursorPosition = true
        } else {
            let fromPos = cursorLayer.presentation()?.position ?? cursorLayer.position
            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = NSValue(point: fromPos)
            move.toValue = NSValue(point: clamped)
            move.duration = 0.18
            move.timingFunction = CAMediaTimingFunction(name: .easeOut)
            cursorLayer.position = clamped
            cursorLayer.opacity = 1.0
            cursorLayer.add(move, forKey: "cursorGlide")
        }

        if ripple {
            spawnRipple(at: clamped)
        }
    }

    func spawnRipple(at point: CGPoint) {
        let ring = CAShapeLayer()
        ring.contentsScale = currentScale
        ring.bounds = CGRect(x: 0, y: 0, width: 32, height: 32)
        ring.position = point
        ring.path = CGPath(ellipseIn: CGRect(x: 2, y: 2, width: 28, height: 28), transform: nil)
        ring.fillColor = accentColor.withAlphaComponent(0.18).cgColor
        ring.strokeColor = accentColor.withAlphaComponent(0.90).cgColor
        ring.lineWidth = 2.4
        rippleContainer.addSublayer(ring)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.5
        scale.toValue = 2.4

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.90
        opacity.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = 0.42
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            ring.removeFromSuperlayer()
        }
        ring.add(group, forKey: "clickRipple")
        CATransaction.commit()
    }

    func resetCursorState() {
        hasCursorPosition = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.opacity = 0
        CATransaction.commit()
    }
}

// MARK: - Indicator Controller

private final class IndicatorController: NSObject, NSApplicationDelegate {
    private let config: Config
    private var sockFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?
    private var parentSource: DispatchSourceProcess?
    private var escapeGlobalMonitor: Any?
    private var escapeLocalMonitor: Any?

    private var window: OverlayWindow?
    private var overlayView: OverlayView?
    private var currentScreen: NSScreen?

    private var agentName: String
    private var isActive = false
    private var isCapturing = false
    private var lastReplyTo: String?
    private var lastSenderPath: String?

    private var idleWorkItem: DispatchWorkItem?
    private var autoIdleWorkItem: DispatchWorkItem?
    private var hudWorkItem: DispatchWorkItem?
    private var fadeGeneration: UInt64 = 0
    private var hasCleanedUp = false
    private var exitWhenReadSourceCancelled = false

    init(config: Config) {
        self.config = config
        self.agentName = config.agentName
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        setupSignals()
        setupParentWatchdog()
        setupWindowIfAvailable()
        setupEscapeMonitor()

        guard let fd = bindDatagramSocket(at: config.socketPath) else {
            NSApp.terminate(nil)
            return
        }
        sockFD = fd
        setupSocketReader()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanup()
    }

    private func cleanup() {
        guard !hasCleanedUp else { return }
        hasCleanedUp = true

        idleWorkItem?.cancel()
        autoIdleWorkItem?.cancel()
        hudWorkItem?.cancel()

        if let m = escapeGlobalMonitor {
            NSEvent.removeMonitor(m)
            escapeGlobalMonitor = nil
        }
        if let m = escapeLocalMonitor {
            NSEvent.removeMonitor(m)
            escapeLocalMonitor = nil
        }

        let pendingSource = readSource
        readSource = nil
        sigIntSource?.cancel()
        sigIntSource = nil
        sigTermSource?.cancel()
        sigTermSource = nil
        parentSource?.cancel()
        parentSource = nil

        if let win = window {
            win.orderOut(nil)
            window = nil
        }

        unlink(config.socketPath)

        if let src = pendingSource {
            // Let DispatchSourceRead's cancel handler close sockFD after libdispatch completes async deregistration.
            sockFD = -1
            src.cancel()
        } else if sockFD >= 0 {
            close(sockFD)
            sockFD = -1
        }
    }

    private func shutdownCleanly() {
        let hadSource = readSource != nil
        if hadSource {
            exitWhenReadSourceCancelled = true
        }
        cleanup()
        if !hadSource {
            exit(0)
        }
    }

    private func setupSignals() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.shutdownCleanly()
        }
        intSrc.resume()
        sigIntSource = intSrc

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.shutdownCleanly()
        }
        termSrc.resume()
        sigTermSource = termSrc
    }

    private func setupParentWatchdog() {
        guard let pid = config.parentPid else { return }
        if kill(pid, 0) != 0 && errno == ESRCH {
            shutdownCleanly()
            return
        }
        let procSrc = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        procSrc.setEventHandler { [weak self] in
            self?.shutdownCleanly()
        }
        procSrc.resume()
        parentSource = procSrc
    }

    private func setupWindowIfAvailable() {
        guard let screen = activeScreen(forCGPoint: nil) else { return }
        ensureWindow(on: screen)
    }

    private func ensureWindow(on screen: NSScreen) {
        if let win = window, let view = overlayView {
            if currentScreen?.frame != screen.frame || currentScreen?.backingScaleFactor != screen.backingScaleFactor {
                currentScreen = screen
                win.setFrame(screen.frame, display: true)
                view.updateLayout(for: screen)
            }
            return
        }

        let win = OverlayWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        win.level = .screenSaver
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.sharingType = .none
        win.isReleasedWhenClosed = false
        win.hidesOnDeactivate = false
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        win.alphaValue = 0

        let view = OverlayView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.updateLayout(for: screen)
        win.contentView = view

        window = win
        overlayView = view
        currentScreen = screen
    }

    @objc private func screensChanged() {
        guard let screen = activeScreen(forCGPoint: nil) else { return }
        ensureWindow(on: screen)
    }

    private func primaryScreenHeight() -> CGFloat {
        if let originScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return originScreen.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 0
    }

    private func cgToNSPoint(_ cgPoint: CGPoint) -> CGPoint {
        CGPoint(x: cgPoint.x, y: primaryScreenHeight() - cgPoint.y)
    }

    private func activeScreen(forCGPoint cgPoint: CGPoint?) -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        if let pt = cgPoint {
            let nsPt = cgToNSPoint(pt)
            if let hit = screens.first(where: { $0.frame.contains(nsPt) }) {
                return hit
            }
        }
        let mouse = NSEvent.mouseLocation
        if let hit = screens.first(where: { $0.frame.contains(mouse) }) {
            return hit
        }
        return NSScreen.main ?? screens.first
    }

    private func setupEscapeMonitor() {
        escapeGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == kEscapeKeyCode {
                if let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == kAgentEventMark {
                    return
                }
                DispatchQueue.main.async {
                    self?.handleEscapePressed()
                }
            }
        }
        escapeLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == kEscapeKeyCode {
                if let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == kAgentEventMark {
                    return event
                }
                self?.handleEscapePressed()
            }
            return event
        }
    }

    private func handleEscapePressed() {
        guard isActive || isCapturing else { return }
        if sockFD >= 0, let target = resolveCancelTarget() {
            sendJSON(["type": "cancel", "reason": "escape"], from: sockFD, to: target)
        }
        if isActive {
            isActive = false
            idleWorkItem?.cancel()
            autoIdleWorkItem?.cancel()
            fadeOutOverlay()
        }
    }

    private func resolveCancelTarget() -> String? {
        if let peer = config.peerPath, !peer.isEmpty { return peer }
        if let reply = lastReplyTo, !reply.isEmpty { return reply }
        if let sender = lastSenderPath, !sender.isEmpty { return sender }
        return nil
    }

    private func setupSocketReader() {
        let fd = sockFD
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            self?.drainSocket()
        }
        source.setCancelHandler { [weak self] in
            close(fd)
            if self?.exitWhenReadSourceCancelled == true {
                exit(0)
            }
        }
        source.resume()
        readSource = source
    }

    private func drainSocket() {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            var peerAddr = sockaddr_un()
            var peerLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let count = withUnsafeMutablePointer(to: &peerAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(sockFD, &buffer, buffer.count, 0, sa, &peerLen)
                }
            }
            if count <= 0 {
                if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    break
                }
                if count < 0 && errno == EINTR {
                    continue
                }
                break
            }
            let senderPath = extractPeerPath(peerAddr, length: peerLen)
            if let s = senderPath, !s.isEmpty {
                lastSenderPath = s
            }
            let data = Data(buffer[0..<count])
            handleDatagram(data, senderPath: senderPath)
        }
    }

    private func handleDatagram(_ data: Data, senderPath: String?) {
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let msg = obj as? [String: Any],
              let type = msg["type"] as? String else {
            return
        }

        if let replyTo = msg["reply_to"] as? String, !replyTo.isEmpty {
            lastReplyTo = replyTo
        }

        switch type {
        case "action":
            handleAction(msg)
        case "idle":
            handleIdle()
        case "capture_begin":
            handleCaptureBegin(msg, senderPath: senderPath)
        case "capture_end":
            handleCaptureEnd()
        case "ping":
            handlePing(msg, senderPath: senderPath)
        case "shutdown":
            shutdownCleanly()
        default:
            break
        }
    }

    private func handleAction(_ msg: [String: Any]) {
        idleWorkItem?.cancel()
        idleWorkItem = nil
        fadeGeneration &+= 1
        isActive = true

        if let agent = msg["agent"] as? String, !agent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            agentName = agent.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let tool = (msg["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = (msg["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let x = doubleValue(msg["x"]) ?? doubleValue(msg["end_x"])
        let y = doubleValue(msg["y"]) ?? doubleValue(msg["end_y"])
        let startX = doubleValue(msg["start_x"])
        let startY = doubleValue(msg["start_y"])
        let targetCGPoint: CGPoint? = (x != nil && y != nil) ? CGPoint(x: x!, y: y!) : nil

        if let screen = activeScreen(forCGPoint: targetCGPoint) {
            ensureWindow(on: screen)
            if let view = overlayView {
                let statusStr = buildStatusString(agent: agentName, tool: tool, label: label)
                view.updateStatus(text: statusStr)
                view.startPulseIfNeeded()

                if let cgPt = targetCGPoint {
                    let nsPt = cgToNSPoint(cgPt)
                    let localPt = CGPoint(x: nsPt.x - screen.frame.minX, y: nsPt.y - screen.frame.minY)
                    var localStart: CGPoint?
                    if let sx = startX, let sy = startY {
                        let nsStart = cgToNSPoint(CGPoint(x: sx, y: sy))
                        localStart = CGPoint(x: nsStart.x - screen.frame.minX, y: nsStart.y - screen.frame.minY)
                    }
                    let explicitClick = boolValue(msg["click"])
                    let toolLower = tool.lowercased()
                    let shouldRipple = explicitClick ?? (
                        toolLower.contains("click")
                            || toolLower.contains("drag")
                            || toolLower.contains("scroll")
                            || toolLower.isEmpty
                    )
                    view.moveCursor(to: localPt, from: localStart, ripple: shouldRipple)
                }

                if let keyStr = msg["key"] as? String, !keyStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let formatted = formatKeyDisplay(keyStr)
                    if !formatted.isEmpty {
                        showHudTemporarily(text: formatted, monospaced: true)
                    }
                } else {
                    let textLen = intValue(msg["text_len"])
                    let rawText = msg["text"] as? String
                    let isTyping = tool.lowercased().contains("type") || textLen != nil || (rawText != nil && !rawText!.isEmpty)
                    if isTyping, let hudStr = formatTypingDisplay(text: rawText, textLen: textLen, hideText: config.hideText) {
                        showHudTemporarily(text: hudStr, monospaced: false)
                    }
                }
            }
        }

        if !isCapturing {
            showOverlayImmediately()
        }

        scheduleAutoIdle()
    }

    private func buildStatusString(agent: String, tool: String, label: String) -> String {
        let shortAgent = truncateLabel(agent, limit: 20)
        let detail: String
        if !tool.isEmpty && !label.isEmpty && label.lowercased() != tool.lowercased() {
            detail = "\(truncateLabel(tool, limit: 20)): \(truncateLabel(label, limit: 28))"
        } else if !tool.isEmpty {
            detail = truncateLabel(tool, limit: 24)
        } else if !label.isEmpty {
            detail = truncateLabel(label, limit: 28)
        } else {
            detail = "working"
        }
        return "\(shortAgent) \u{00B7} \(detail) \u{00B7} Esc to stop"
    }

    private func showHudTemporarily(text: String, monospaced: Bool) {
        hudWorkItem?.cancel()
        overlayView?.showHud(text: text, monospaced: monospaced)
        let item = DispatchWorkItem { [weak self] in
            self?.overlayView?.hideHud()
        }
        hudWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + kHudHoldSeconds, execute: item)
    }

    private func scheduleAutoIdle() {
        autoIdleWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.handleIdle()
        }
        autoIdleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + kAutoIdleSeconds, execute: item)
    }

    private func showOverlayImmediately() {
        guard let win = window else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        win.animator().alphaValue = 1.0
        NSAnimationContext.endGrouping()
        win.alphaValue = 1.0
        win.orderFrontRegardless()
        CATransaction.commit()
        CATransaction.flush()
    }

    private func handleIdle() {
        isActive = false
        if !isCapturing {
            lastReplyTo = nil
            lastSenderPath = nil
        }
        autoIdleWorkItem?.cancel()
        autoIdleWorkItem = nil
        idleWorkItem?.cancel()

        let item = DispatchWorkItem { [weak self] in
            self?.fadeOutOverlay()
        }
        idleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + kIdleDebounceSeconds, execute: item)
    }

    private func fadeOutOverlay() {
        guard let win = window else { return }
        if isCapturing {
            win.alphaValue = 0
            win.orderOut(nil)
            overlayView?.resetCursorState()
            return
        }
        fadeGeneration &+= 1
        let gen = fadeGeneration
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = kFadeOutDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            win.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            if self.fadeGeneration == gen && !self.isActive {
                win.orderOut(nil)
                self.overlayView?.resetCursorState()
            }
        })
    }

    private func handleCaptureBegin(_ msg: [String: Any], senderPath: String?) {
        isCapturing = true
        fadeGeneration &+= 1
        if let win = window {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            win.animator().alphaValue = 0.0
            NSAnimationContext.endGrouping()
            win.alphaValue = 0.0
            win.orderOut(nil)
            CATransaction.commit()
            CATransaction.flush()
        }

        let replyTarget = (msg["reply_to"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? senderPath
            ?? config.peerPath
        if let target = replyTarget {
            var ack: [String: Any] = ["type": "capture_ack"]
            if let id = msg["id"] {
                ack["id"] = id
            }
            sendJSON(ack, from: sockFD, to: target)
        }
    }

    private func handleCaptureEnd() {
        isCapturing = false
        if isActive {
            showOverlayImmediately()
        }
    }

    private func handlePing(_ msg: [String: Any], senderPath: String?) {
        let replyTarget = (msg["reply_to"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? senderPath
            ?? config.peerPath
        guard let target = replyTarget else { return }
        var pong: [String: Any] = [
            "type": "pong",
            "pid": Int(getpid())
        ]
        if let id = msg["id"] {
            pong["id"] = id
        }
        sendJSON(pong, from: sockFD, to: target)
    }
}

// MARK: - Entry Point

private let config = parseConfig()
private let app = NSApplication.shared
app.setActivationPolicy(.accessory)
private let controller = IndicatorController(config: config)
app.delegate = controller
app.run()
