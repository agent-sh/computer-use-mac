import CryptoKit
import Darwin
import Foundation

// Streamable HTTP MCP transport, bounded shell runner, safe macOS notifier, and privacy-safe audit log.
// Zero external dependencies: POSIX sockets, posix_spawn, CryptoKit, and Foundation only.

// ---- Streamable HTTP MCP transport

final class HTTPServer {
    struct Config {
        var host: String = "127.0.0.1"
        var port: UInt16 = 0
        var token: String
        var allowedHosts: [String] = []
        var sessionTTL: TimeInterval = 3600
        var maxSessions: Int = 256
        var maxHeaderBytes: Int = 32 * 1024
        var maxBodyBytes: Int = 4 * 1024 * 1024
        var readTimeoutSeconds: Int = 15
        var maxConcurrentConnections: Int = 32
        var allowNonLoopback: Bool = false

        init(
            host: String = "127.0.0.1",
            port: UInt16 = 0,
            token: String,
            allowedHosts: [String] = [],
            sessionTTL: TimeInterval = 3600,
            maxSessions: Int = 256,
            maxHeaderBytes: Int = 32 * 1024,
            maxBodyBytes: Int = 4 * 1024 * 1024,
            readTimeoutSeconds: Int = 15,
            maxConcurrentConnections: Int = 32,
            allowNonLoopback: Bool = false
        ) {
            self.host = host
            self.port = port
            self.token = token
            self.allowedHosts = allowedHosts
            self.sessionTTL = sessionTTL
            self.maxSessions = maxSessions
            self.maxHeaderBytes = maxHeaderBytes
            self.maxBodyBytes = maxBodyBytes
            self.readTimeoutSeconds = readTimeoutSeconds
            self.maxConcurrentConnections = maxConcurrentConnections
            self.allowNonLoopback = allowNonLoopback
        }
    }

    final class Session {
        let id: String
        var lastUsed: Date
        let snapshots = SnapshotStore()

        init(id: String, now: Date) {
            self.id = id
            self.lastUsed = now
        }

        func requestKey(_ requestID: NSObject) -> NSObject {
            [id, requestID] as NSArray
        }
    }

    typealias MessageHandler = (_ message: J, _ session: Session) -> J?

    private let config: Config
    private let handler: MessageHandler
    private let allowedHosts: Set<String>
    private let stateLock = NSLock()
    private let sessionLock = NSLock()
    private let connQueue = DispatchQueue(label: "computer-use-mac.http.conn", attributes: .concurrent)
    private let maxConns: Int
    private let acceptDone = DispatchGroup()
    private let connGroup = DispatchGroup()

    private var listenFD: Int32 = -1
    private var wakeReadFD: Int32 = -1
    private var wakeWriteFD: Int32 = -1
    private var running = false
    private var activeConnections = 0
    private var activeClientFDs = Set<Int32>()
    private var acceptThreadID: mach_port_t = 0
    private var workerThreadIDs = Set<mach_port_t>()
    private var sessions: [String: Session] = [:]

    private(set) var boundHost: String
    private(set) var boundPort: UInt16 = 0

    init(config: Config, handler: @escaping MessageHandler) {
        self.config = config
        self.handler = handler
        self.boundHost = Self.stripBrackets(config.host)
        self.maxConns = max(1, config.maxConcurrentConnections)

        var hosts: Set<String> = ["127.0.0.1", "localhost", "[::1]", "::1"]
        for raw in config.allowedHosts {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !norm.isEmpty {
                hosts.insert(norm)
                let bare = Self.stripBrackets(norm)
                if !bare.isEmpty { hosts.insert(bare) }
            }
        }
        let bindNorm = config.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !bindNorm.isEmpty {
            hosts.insert(bindNorm)
            hosts.insert(Self.stripBrackets(bindNorm))
        }
        self.allowedHosts = hosts
    }

    deinit {
        stop()
    }

    // ---- Static configuration & security helpers

    /// Load bearer token from COMPUTER_USE_MAC_MCP_TOKEN_FILE or COMPUTER_USE_MAC_MCP_TOKEN.
    static func loadToken(env: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
        if let filePath = env["COMPUTER_USE_MAC_MCP_TOKEN_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !filePath.isEmpty {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: filePath, isDirectory: &isDir), !isDir.boolValue else {
                throw Refused("COMPUTER_USE_MAC_MCP_TOKEN_FILE does not exist or is a directory.")
            }
            let raw: String
            do {
                raw = try String(contentsOfFile: filePath, encoding: .utf8)
            } catch {
                throw Refused("Failed to read COMPUTER_USE_MAC_MCP_TOKEN_FILE.")
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw Refused("COMPUTER_USE_MAC_MCP_TOKEN_FILE is empty.")
            }
            return trimmed
        }
        if let envToken = env["COMPUTER_USE_MAC_MCP_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envToken.isEmpty {
            return envToken
        }
        throw Refused("HTTP transport requires COMPUTER_USE_MAC_MCP_TOKEN_FILE or COMPUTER_USE_MAC_MCP_TOKEN.")
    }

    /// Parse listen address strings such as "127.0.0.1:8765", "[::1]:8765", "localhost:8765", or ":8765".
    static func parseListenAddress(_ spec: String) throws -> (host: String, port: UInt16) {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Refused("Listen address is empty.") }

        let host: String
        let portString: String
        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else {
                throw Refused("Invalid IPv6 listen address.")
            }
            host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            let rest = trimmed[trimmed.index(after: closeIdx)...]
            guard rest.hasPrefix(":") else { throw Refused("Listen address must include :port.") }
            portString = String(rest.dropFirst())
        } else {
            guard let colon = trimmed.lastIndex(of: ":") else {
                throw Refused("Listen address must be host:port.")
            }
            let rawHost = String(trimmed[..<colon])
            if rawHost.contains(":") {
                throw Refused("IPv6 listen address must use brackets, e.g. [::1]:8765.")
            }
            host = rawHost.isEmpty ? "127.0.0.1" : rawHost
            portString = String(trimmed[trimmed.index(after: colon)...])
        }

        guard !portString.isEmpty, portString.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = UInt16(portString) else {
            throw Refused("Invalid listen port.")
        }
        return (host, port)
    }

    static func stripBrackets(_ host: String) -> String {
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            return String(host.dropFirst().dropLast())
        }
        return host
    }

    /// True if host resolves to a loopback literal ("127.0.0.1", "127.x.y.z", "::1", or "localhost").
    static func isLoopbackHost(_ raw: String) -> Bool {
        let h = stripBrackets(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        if h == "localhost" || h == "::1" || h == "127.0.0.1" { return true }
        var addr4 = in_addr()
        if inet_pton(AF_INET, h, &addr4) == 1 {
            let hostOrder = UInt32(bigEndian: addr4.s_addr)
            return (hostOrder & 0xFF00_0000) == 0x7F00_0000
        }
        return false
    }

    /// Constant-time comparison using fixed-length SHA-256 digests plus length check.
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        let digestA = Array(SHA256.hash(data: Data(aBytes)))
        let digestB = Array(SHA256.hash(data: Data(bBytes)))
        var diff: UInt8 = 0
        for i in 0..<32 {
            diff |= digestA[i] ^ digestB[i]
        }
        return diff == 0 && aBytes.count == bBytes.count
    }

    /// Validate HTTP Host header against the allowlist, permitting optional valid :port suffix.
    static func isHostAllowed(_ rawHost: String, allowedHosts: Set<String>) -> Bool {
        // Trim only HTTP OWS (SP / HTAB), never CR/LF, so control characters are always rejected below.
        let h = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).lowercased()
        guard !h.isEmpty else { return false }
        for scalar in h.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value >= 0x7F || scalar == "/" || scalar == "@" || scalar == "\\" {
                return false
            }
        }
        if allowedHosts.contains(h) { return true }

        if h.hasPrefix("[") {
            guard let closeIdx = h.firstIndex(of: "]") else { return false }
            let bracketed = String(h[...closeIdx])
            let bare = String(h[h.index(after: h.startIndex)..<closeIdx])
            let rest = h[h.index(after: closeIdx)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return false }
                let portStr = String(rest.dropFirst())
                guard isValidPortString(portStr) else { return false }
            }
            return allowedHosts.contains(bracketed) || allowedHosts.contains(bare)
        }

        if let colon = h.firstIndex(of: ":") {
            let bare = String(h[..<colon])
            let portStr = String(h[h.index(after: colon)...])
            if portStr.contains(":") { return false }
            guard !bare.isEmpty, isValidPortString(portStr) else { return false }
            return allowedHosts.contains(bare)
        }

        return allowedHosts.contains(h)
    }

    private static func isValidPortString(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 5, s.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(s), port >= 1 && port <= 65535 else { return false }
        return true
    }

    /// Enforce HTTP transport tool restrictions: refuse run_shell and screenshot_file_path (including inside run_batch).
    static func checkToolPolicy(name: String, arguments: J, viaHTTP: Bool) throws {
        guard viaHTTP else { return }
        if name == "run_shell" {
            throw Refused("run_shell is not allowed over HTTP transport.")
        }
        if let rawPath = arguments["screenshot_file_path"], !(rawPath is NSNull) {
            throw Refused("screenshot_file_path is not allowed over HTTP transport.")
        }
        if name == "run_batch", let steps = arguments["steps"] as? [J] {
            for step in steps {
                if let stepTool = step["tool"] as? String {
                    let stepArgs = step["args"] as? J ?? [:]
                    try checkToolPolicy(name: stepTool, arguments: stepArgs, viaHTTP: true)
                }
            }
        }
    }

    // ---- Server lifecycle

    var activeSessionCount: Int {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        evictExpiredSessionsLocked(now: Date())
        return sessions.count
    }

    func start() throws {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let token = config.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw Refused("HTTPServer requires a non-empty bearer token.")
        }
        let hostClean = Self.stripBrackets(config.host.trimmingCharacters(in: .whitespacesAndNewlines))
        if !config.allowNonLoopback && !Self.isLoopbackHost(hostClean) {
            throw Refused("HTTPServer refuses to bind non-loopback address \(hostClean) unless explicitly allowed.")
        }
        guard config.maxHeaderBytes >= 512, config.maxBodyBytes >= 64 else {
            throw Refused("HTTPServer header/body limits are too small.")
        }

        let isIPv6 = hostClean.contains(":")
        let family: Int32 = isIPv6 ? AF_INET6 : AF_INET
        let sock = Darwin.socket(family, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw Refused("Failed to create listening socket (errno \(errno)).")
        }

        var closedSocket = false
        func cleanupSocket() {
            if !closedSocket {
                Darwin.close(sock)
                closedSocket = true
            }
        }

        var one: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(sock, F_SETFD, FD_CLOEXEC)

        var bindResult: Int32 = -1
        if isIPv6 {
            _ = setsockopt(sock, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = config.port.bigEndian
            guard inet_pton(AF_INET6, hostClean, &addr6.sin6_addr) == 1 else {
                cleanupSocket()
                throw Refused("Invalid IPv6 bind address: \(hostClean).")
            }
            bindResult = withUnsafePointer(to: &addr6) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            let ip4 = hostClean.lowercased() == "localhost" ? "127.0.0.1" : hostClean
            var addr4 = sockaddr_in()
            addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr4.sin_family = sa_family_t(AF_INET)
            addr4.sin_port = config.port.bigEndian
            guard inet_pton(AF_INET, ip4, &addr4.sin_addr) == 1 else {
                cleanupSocket()
                throw Refused("Invalid IPv4 bind address: \(hostClean).")
            }
            bindResult = withUnsafePointer(to: &addr4) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        guard bindResult == 0 else {
            let err = errno
            cleanupSocket()
            throw Refused("Failed to bind \(hostClean):\(config.port) (errno \(err)).")
        }

        guard Darwin.listen(sock, 64) == 0 else {
            let err = errno
            cleanupSocket()
            throw Refused("Failed to listen on \(hostClean):\(config.port) (errno \(err)).")
        }

        let actualPort: UInt16
        if isIPv6 {
            var bound6 = sockaddr_in6()
            var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            _ = withUnsafeMutablePointer(to: &bound6) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(sock, $0, &len)
                }
            }
            actualPort = UInt16(bigEndian: bound6.sin6_port)
        } else {
            var bound4 = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound4) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(sock, $0, &len)
                }
            }
            actualPort = UInt16(bigEndian: bound4.sin_port)
        }

        var wakePipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&wakePipe) == 0 else {
            let err = errno
            cleanupSocket()
            throw Refused("Failed to create wakeup pipe (errno \(err)).")
        }
        _ = fcntl(wakePipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(wakePipe[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(wakePipe[0], F_SETFL, fcntl(wakePipe[0], F_GETFL) | O_NONBLOCK)
        _ = fcntl(wakePipe[1], F_SETFL, fcntl(wakePipe[1], F_GETFL) | O_NONBLOCK)

        stateLock.lock()
        listenFD = sock
        wakeReadFD = wakePipe[0]
        wakeWriteFD = wakePipe[1]
        boundHost = hostClean
        boundPort = actualPort
        running = true
        stateLock.unlock()

        let acceptGroup = acceptDone
        acceptGroup.enter()
        Thread.detachNewThread { [weak self] in
            let tid = pthread_mach_thread_np(pthread_self())
            if let s = self {
                s.stateLock.lock()
                s.acceptThreadID = tid
                s.stateLock.unlock()
            }
            defer {
                if let s = self {
                    s.stateLock.lock()
                    if s.acceptThreadID == tid { s.acceptThreadID = 0 }
                    s.stateLock.unlock()
                }
                acceptGroup.leave()
            }
            self?.acceptLoop(listenFD: sock, wakeReadFD: wakePipe[0])
        }
    }

    func stop() {
        let selfTID = pthread_mach_thread_np(pthread_self())
        stateLock.lock()
        guard running else {
            let lfd = listenFD
            listenFD = -1
            let rfd = wakeReadFD
            wakeReadFD = -1
            let wfd = wakeWriteFD
            wakeWriteFD = -1
            stateLock.unlock()
            if wfd >= 0 { Darwin.close(wfd) }
            if lfd >= 0 { Darwin.close(lfd) }
            if rfd >= 0 { Darwin.close(rfd) }
            return
        }
        running = false
        let wfd = wakeWriteFD
        wakeWriteFD = -1
        let cfds = Array(activeClientFDs)
        let onAcceptThread = (acceptThreadID != 0 && acceptThreadID == selfTID)
        let onWorkerThread = workerThreadIDs.contains(selfTID)
        stateLock.unlock()

        if wfd >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wfd, &byte, 1)
            Darwin.close(wfd)
        }
        for cfd in cfds {
            _ = Darwin.shutdown(cfd, SHUT_RDWR)
        }

        if !onAcceptThread {
            acceptDone.wait()
        }
        if !onWorkerThread {
            connGroup.wait()
        }

        stateLock.lock()
        let lfd = listenFD
        listenFD = -1
        let rfd = wakeReadFD
        wakeReadFD = -1
        stateLock.unlock()
        if lfd >= 0 {
            _ = Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        if rfd >= 0 { Darwin.close(rfd) }
    }

    // ---- Accept loop & connection handling

    private func acceptLoop(listenFD: Int32, wakeReadFD: Int32) {
        while true {
            stateLock.lock()
            let stillRunning = running
            stateLock.unlock()
            if !stillRunning { break }

            var pfds = [
                pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
            ]
            let rc = Darwin.poll(&pfds, 2, 1000)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 { continue }
            if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                break
            }
            if (pfds[0].revents & Int16(POLLERR | POLLNVAL)) != 0 {
                break
            }
            if (pfds[0].revents & Int16(POLLIN)) != 0 {
                var storage = sockaddr_storage()
                var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let clientFD = withUnsafeMutablePointer(to: &storage) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(listenFD, $0, &len)
                    }
                }
                if clientFD < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                    stateLock.lock()
                    let ok = running
                    stateLock.unlock()
                    if !ok { break }
                    continue
                }
                _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
                var one: Int32 = 1
                _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                var tv = timeval(tv_sec: max(1, config.readTimeoutSeconds), tv_usec: 0)
                _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                stateLock.lock()
                if !running {
                    stateLock.unlock()
                    Darwin.close(clientFD)
                    break
                }
                if activeConnections >= maxConns {
                    stateLock.unlock()
                    writeJSON(
                        fd: clientFD,
                        status: 503,
                        reason: "Service Unavailable",
                        headers: ["Retry-After": "1"],
                        body: ["error": "Server busy: too many concurrent connections."]
                    )
                    Darwin.close(clientFD)
                    continue
                }
                activeConnections += 1
                activeClientFDs.insert(clientFD)
                let cGroup = connGroup
                cGroup.enter()
                stateLock.unlock()

                connQueue.async { [weak self] in
                    let wtid = pthread_mach_thread_np(pthread_self())
                    if let s = self {
                        s.stateLock.lock()
                        s.workerThreadIDs.insert(wtid)
                        s.stateLock.unlock()
                    }
                    defer {
                        Darwin.close(clientFD)
                        if let s = self {
                            s.stateLock.lock()
                            s.activeClientFDs.remove(clientFD)
                            s.activeConnections = max(0, s.activeConnections - 1)
                            s.workerThreadIDs.remove(wtid)
                            s.stateLock.unlock()
                        }
                        cGroup.leave()
                    }
                    self?.handleConnection(fd: clientFD)
                }
            }
        }
    }

    private struct ParsedHead {
        let method: String
        let path: String
        let headers: [String: String]
        let hasOrigin: Bool
        let remainder: Data
    }

    private enum ParseError: Error {
        case badRequest(String)
        case headersTooLarge
        case bodyTooLarge
        case timeout
        case notImplemented(String)
        case closed
    }

    private func handleConnection(fd: Int32) {
        let readDeadline = Date().addingTimeInterval(Double(max(1, config.readTimeoutSeconds)))
        let head: ParsedHead
        do {
            head = try readHeaders(fd: fd, deadline: readDeadline)
        } catch ParseError.headersTooLarge {
            writeJSON(fd: fd, status: 431, reason: "Request Header Fields Too Large", body: ["error": "Request headers exceed limit."])
            return
        } catch ParseError.timeout {
            writeJSON(fd: fd, status: 408, reason: "Request Timeout", body: ["error": "Request header timeout."])
            return
        } catch ParseError.badRequest(let why) {
            writeJSON(fd: fd, status: 400, reason: "Bad Request", body: ["error": why])
            return
        } catch {
            return
        }

        // Security invariant 1: reject any request carrying an Origin header (DNS rebinding / browser CSRF defense).
        if head.hasOrigin {
            writeJSON(fd: fd, status: 403, reason: "Forbidden", body: ["error": "Origin header is not allowed."])
            return
        }

        // Security invariant 2: enforce strict Host header allowlist.
        guard let hostHeader = head.headers["host"], Self.isHostAllowed(hostHeader, allowedHosts: allowedHosts) else {
            writeJSON(fd: fd, status: 403, reason: "Forbidden", body: ["error": "Host header is not allowed."])
            return
        }

        switch head.path {
        case "/health":
            guard head.method == "GET" else {
                writeJSON(fd: fd, status: 405, reason: "Method Not Allowed", headers: ["Allow": "GET"], body: ["error": "Method not allowed."])
                return
            }
            writeJSON(fd: fd, status: 200, reason: "OK", body: [
                "ok": true,
                "transport": "streamable-http",
                "sessions": activeSessionCount,
            ])

        case "/mcp":
            guard head.method == "POST" || head.method == "DELETE" else {
                writeJSON(fd: fd, status: 405, reason: "Method Not Allowed", headers: ["Allow": "POST, DELETE"], body: ["error": "Method not allowed."])
                return
            }

            // Security invariant 3: bearer token authentication (constant-time compare).
            guard verifyAuthorization(head.headers["authorization"]) else {
                writeJSON(
                    fd: fd,
                    status: 401,
                    reason: "Unauthorized",
                    headers: ["WWW-Authenticate": "Bearer realm=\"computer-use-mac\""],
                    body: ["error": "Unauthorized."]
                )
                return
            }

            if head.method == "DELETE" {
                handleDeleteMCP(fd: fd, head: head)
            } else {
                handlePostMCP(fd: fd, head: head, deadline: readDeadline)
            }

        default:
            writeJSON(fd: fd, status: 404, reason: "Not Found", body: ["error": "Not found."])
        }
    }

    private func handleDeleteMCP(fd: Int32, head: ParsedHead) {
        guard let sid = head.headers["mcp-session-id"]?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty else {
            writeJSON(fd: fd, status: 400, reason: "Bad Request", body: ["error": "Missing Mcp-Session-Id header."])
            return
        }
        let removed = terminateSession(sid)
        if removed {
            writeRaw(fd: fd, status: 204, reason: "No Content", headers: [:], body: Data())
        } else {
            writeJSON(fd: fd, status: 404, reason: "Not Found", body: ["error": "Unknown or expired session."])
        }
    }

    private func handlePostMCP(fd: Int32, head: ParsedHead, deadline: Date) {
        if let ct = head.headers["content-type"] {
            let mediaType = ct.split(separator: ";", maxSplits: 1).first.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } ?? ""
            if mediaType != "application/json" {
                writeJSON(fd: fd, status: 415, reason: "Unsupported Media Type", body: ["error": "Content-Type must be application/json."])
                return
            }
        }

        let bodyData: Data
        do {
            bodyData = try readBody(fd: fd, headers: head.headers, initial: head.remainder, deadline: deadline)
        } catch ParseError.bodyTooLarge {
            writeJSON(fd: fd, status: 413, reason: "Payload Too Large", body: ["error": "Request body exceeds limit."])
            return
        } catch ParseError.timeout {
            writeJSON(fd: fd, status: 408, reason: "Request Timeout", body: ["error": "Request body timeout."])
            return
        } catch ParseError.notImplemented(let why) {
            writeJSON(fd: fd, status: 501, reason: "Not Implemented", body: ["error": why])
            return
        } catch ParseError.badRequest(let why) {
            writeJSON(fd: fd, status: 400, reason: "Bad Request", body: ["error": why])
            return
        } catch {
            return
        }

        guard let obj = try? JSONSerialization.jsonObject(with: bodyData), let msg = obj as? J else {
            let bodyStr = String(decoding: bodyData, as: UTF8.self)
            let errBody = unread(bodyStr) ?? [
                "jsonrpc": "2.0",
                "id": NSNull(),
                "error": ["code": -32700, "message": "Invalid JSON request body."] as J,
            ]
            writeJSON(fd: fd, status: 400, reason: "Bad Request", body: errBody)
            return
        }

        let reqMethod = msg["method"] as? String
        let providedSID = head.headers["mcp-session-id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let session: Session

        if reqMethod == "initialize" {
            if let sid = providedSID, !sid.isEmpty {
                guard let existing = touchSession(sid) else {
                    writeJSON(fd: fd, status: 404, reason: "Not Found", body: ["error": "Unknown or expired session."])
                    return
                }
                session = existing
            } else {
                session = createSession()
            }
        } else {
            guard let sid = providedSID, !sid.isEmpty else {
                writeJSON(fd: fd, status: 400, reason: "Bad Request", body: ["error": "Missing Mcp-Session-Id header. Call initialize first."])
                return
            }
            guard let existing = touchSession(sid) else {
                writeJSON(fd: fd, status: 404, reason: "Not Found", body: ["error": "Unknown or expired session."])
                return
            }
            session = existing
        }

        if let response = autoreleasepool(invoking: { handler(msg, session) }) {
            writeJSON(fd: fd, status: 200, reason: "OK", headers: ["Mcp-Session-Id": session.id], body: response)
        } else {
            writeRaw(fd: fd, status: 202, reason: "Accepted", headers: ["Mcp-Session-Id": session.id], body: Data())
        }
    }

    // ---- Session management

    private func evictExpiredSessionsLocked(now: Date) {
        let ttl = config.sessionTTL
        sessions = sessions.filter { now.timeIntervalSince($0.value.lastUsed) < ttl }
    }

    private func createSession() -> Session {
        let now = Date()
        sessionLock.lock()
        defer { sessionLock.unlock() }
        evictExpiredSessionsLocked(now: now)
        if sessions.count >= max(1, config.maxSessions) {
            if let oldest = sessions.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
                sessions.removeValue(forKey: oldest)
            }
        }
        let sid = Self.randomHex(byteCount: 24)
        let session = Session(id: sid, now: now)
        sessions[sid] = session
        return session
    }

    private func touchSession(_ sid: String) -> Session? {
        let now = Date()
        sessionLock.lock()
        defer { sessionLock.unlock() }
        evictExpiredSessionsLocked(now: now)
        sessions[sid]?.lastUsed = now
        return sessions[sid]
    }

    private func terminateSession(_ sid: String) -> Bool {
        let now = Date()
        sessionLock.lock()
        defer { sessionLock.unlock() }
        evictExpiredSessionsLocked(now: now)
        return sessions.removeValue(forKey: sid) != nil
    }

    private static func randomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        arc4random_buf(&bytes, byteCount)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func verifyAuthorization(_ header: String?) -> Bool {
        guard let header else { return false }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard let spaceIdx = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else { return false }
        let scheme = trimmed[..<spaceIdx].lowercased()
        guard scheme == "bearer" else { return false }
        let candidate = trimmed[spaceIdx...].trimmingCharacters(in: .whitespaces)
        guard !candidate.isEmpty else { return false }
        return Self.constantTimeEquals(candidate, config.token)
    }

    // ---- Bounded HTTP/1.1 reader and writer

    private func readWithDeadline(fd: Int32, into buf: inout [UInt8], maxCount: Int, deadline: Date) throws -> Int {
        while true {
            let rem = deadline.timeIntervalSinceNow
            if rem <= 0 { throw ParseError.timeout }
            let ms = Int32(max(1, min(Double(Int32.max), ceil(rem * 1000.0))))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let prc = Darwin.poll(&pfd, 1, ms)
            if prc < 0 {
                if errno == EINTR { continue }
                throw ParseError.closed
            }
            if prc == 0 {
                if deadline.timeIntervalSinceNow <= 0 { throw ParseError.timeout }
                continue
            }
            let n = Darwin.read(fd, &buf, min(buf.count, maxCount))
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if deadline.timeIntervalSinceNow <= 0 { throw ParseError.timeout }
                    continue
                }
                throw ParseError.closed
            }
            return n
        }
    }

    private func readHeaders(fd: Int32, deadline: Date) throws -> ParsedHead {
        let delim = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            if let range = buffer.range(of: delim) {
                let headerData = buffer[..<range.lowerBound]
                guard headerData.count <= config.maxHeaderBytes else {
                    throw ParseError.headersTooLarge
                }
                let remainder = Data(buffer[range.upperBound...])
                return try parseHead(headerData: Data(headerData), remainder: remainder)
            }
            if buffer.count > config.maxHeaderBytes + 4 {
                throw ParseError.headersTooLarge
            }
            let n = try readWithDeadline(fd: fd, into: &chunk, maxCount: chunk.count, deadline: deadline)
            if n == 0 {
                if buffer.isEmpty { throw ParseError.closed }
                throw ParseError.badRequest("Incomplete HTTP headers.")
            }
            buffer.append(chunk, count: n)
        }
    }

    private static func isValidHeaderName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        for scalar in name.unicodeScalars {
            // RFC 9110 token characters: visible ASCII excluding delimiters and whitespace.
            if scalar.value <= 0x20 || scalar.value >= 0x7F { return false }
            switch scalar {
            case "(", ")", "<", ">", "@", ",", ";", ":", "\\", "\"", "/", "[", "]", "?", "=", "{", "}":
                return false
            default:
                break
            }
        }
        return true
    }

    private static func isValidHeaderValue(_ value: String) -> Bool {
        for scalar in value.unicodeScalars {
            if scalar.value == 0x09 { continue } // HTAB allowed
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
        }
        return true
    }

    private func parseHead(headerData: Data, remainder: Data) throws -> ParsedHead {
        guard let raw = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            throw ParseError.badRequest("Unreadable HTTP headers.")
        }
        let lines = raw.components(separatedBy: "\r\n")
        for line in lines {
            if line.contains("\n") || line.contains("\r") {
                throw ParseError.badRequest("Bare CR or LF in HTTP headers is not allowed.")
            }
        }
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw ParseError.badRequest("Empty request line.")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            throw ParseError.badRequest("Malformed request line.")
        }
        let method = String(parts[0])
        let target = String(parts[1])
        let version = String(parts[2])
        guard !method.isEmpty, version.hasPrefix("HTTP/1."), target.hasPrefix("/") else {
            throw ParseError.badRequest("Unsupported HTTP request line.")
        }
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target

        var headers: [String: String] = [:]
        var hasOrigin = false
        let singleValueHeaders: Set<String> = ["host", "content-length", "authorization", "mcp-session-id", "transfer-encoding"]

        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                throw ParseError.badRequest("Malformed header line.")
            }
            // RFC 9112 §5.1: No whitespace is allowed between the field name and colon.
            let rawName = String(line[..<colon])
            guard Self.isValidHeaderName(rawName) else {
                throw ParseError.badRequest("Invalid header name.")
            }
            let name = rawName.lowercased()
            let rawValue = String(line[line.index(after: colon)...])
            guard Self.isValidHeaderValue(rawValue) else {
                throw ParseError.badRequest("Invalid header value.")
            }
            let value = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if name == "origin" {
                hasOrigin = true
            }
            if singleValueHeaders.contains(name), headers[name] != nil {
                throw ParseError.badRequest("Duplicate \(name) header.")
            }
            headers[name] = value
        }

        return ParsedHead(method: method, path: path, headers: headers, hasOrigin: hasOrigin, remainder: remainder)
    }

    private func readBody(fd: Int32, headers: [String: String], initial: Data, deadline: Date) throws -> Data {
        if let te = headers["transfer-encoding"] {
            if headers["content-length"] != nil {
                throw ParseError.badRequest("Cannot send both Content-Length and Transfer-Encoding.")
            }
            guard te.lowercased() == "chunked" else {
                throw ParseError.notImplemented("Unsupported Transfer-Encoding.")
            }
            return try readChunkedBody(fd: fd, initial: initial, deadline: deadline)
        }

        guard let clStr = headers["content-length"] else {
            return Data()
        }
        guard !clStr.isEmpty, clStr.allSatisfy({ $0.isASCII && $0.isNumber }), let expected = Int(clStr), expected >= 0 else {
            throw ParseError.badRequest("Invalid Content-Length.")
        }
        guard expected <= config.maxBodyBytes else {
            throw ParseError.bodyTooLarge
        }
        if expected == 0 { return Data() }

        var data = Data()
        data.reserveCapacity(min(expected, 64 * 1024))
        if !initial.isEmpty {
            data.append(initial.prefix(expected))
        }
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < expected {
            let need = min(chunk.count, expected - data.count)
            let n: Int
            do {
                n = try readWithDeadline(fd: fd, into: &chunk, maxCount: need, deadline: deadline)
            } catch ParseError.timeout {
                throw ParseError.timeout
            } catch {
                throw ParseError.badRequest("Connection interrupted while reading body.")
            }
            if n == 0 {
                throw ParseError.badRequest("Truncated request body.")
            }
            data.append(chunk, count: n)
        }
        return data
    }

    private func readChunkedBody(fd: Int32, initial: Data, deadline: Date) throws -> Data {
        var buf = initial
        var out = Data()
        let crlf = Data([0x0D, 0x0A])
        var scratch = [UInt8](repeating: 0, count: 8192)

        func ensure(_ minBytes: Int) throws {
            while buf.count < minBytes {
                let n: Int
                do {
                    n = try readWithDeadline(fd: fd, into: &scratch, maxCount: scratch.count, deadline: deadline)
                } catch ParseError.timeout {
                    throw ParseError.timeout
                } catch {
                    throw ParseError.badRequest("Connection interrupted while reading chunked body.")
                }
                if n == 0 { throw ParseError.badRequest("Truncated chunked body.") }
                buf.append(scratch, count: n)
            }
        }

        func readLine() throws -> String {
            while true {
                if let r = buf.range(of: crlf) {
                    let lineData = buf[..<r.lowerBound]
                    buf.removeSubrange(..<r.upperBound)
                    guard let s = String(data: lineData, encoding: .ascii),
                          !s.contains("\r"), !s.contains("\n") else {
                        throw ParseError.badRequest("Invalid chunk header.")
                    }
                    return s
                }
                if buf.count > 1024 { throw ParseError.badRequest("Chunk header too long.") }
                let n: Int
                do {
                    n = try readWithDeadline(fd: fd, into: &scratch, maxCount: scratch.count, deadline: deadline)
                } catch ParseError.timeout {
                    throw ParseError.timeout
                } catch {
                    throw ParseError.badRequest("Connection interrupted while reading chunked body.")
                }
                if n == 0 { throw ParseError.badRequest("Truncated chunked body.") }
                buf.append(scratch, count: n)
            }
        }

        while true {
            let sizeLine = try readLine()
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first.map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            } ?? ""
            // RFC 9112 §7.1: chunk-size is 1*HEXDIG (rejects signs like "+", spaces, and non-hex).
            guard !hexPart.isEmpty,
                  hexPart.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw ParseError.badRequest("Invalid chunk size.")
            }
            guard hexPart.count <= 16, let chunkSizeU64 = UInt64(hexPart, radix: 16) else {
                throw ParseError.bodyTooLarge
            }
            if chunkSizeU64 == 0 {
                return out
            }
            let remainingBudget = UInt64(max(0, config.maxBodyBytes - out.count))
            if chunkSizeU64 > remainingBudget {
                throw ParseError.bodyTooLarge
            }
            let chunkSize = Int(chunkSizeU64)
            try ensure(chunkSize + 2)
            out.append(buf.prefix(chunkSize))
            let tail = buf.dropFirst(chunkSize).prefix(2)
            guard Array(tail) == [0x0D, 0x0A] else {
                throw ParseError.badRequest("Missing CRLF after chunk.")
            }
            buf.removeFirst(chunkSize + 2)
        }
    }

    private func writeJSON(fd: Int32, status: Int, reason: String, headers: [String: String] = [:], body: J) {
        let payload = Data(text(body).utf8)
        var all = headers
        all["Content-Type"] = "application/json; charset=utf-8"
        writeRaw(fd: fd, status: status, reason: reason, headers: all, body: payload)
    }

    private func writeRaw(fd: Int32, status: Int, reason: String, headers: [String: String], body: Data) {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "Connection: close\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        head += "\r\n"

        var wire = Data(head.utf8)
        wire.append(body)
        wire.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: sent), rawBuf.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }
    }
}

// ---- Bounded ShellRunner (posix_spawn + process group + continuous pipe drain)

@_silgen_name("posix_spawn_file_actions_addchdir_np")
private func darwin_posix_spawn_file_actions_addchdir_np(
    _ file_actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>,
    _ path: UnsafePointer<CChar>
) -> Int32

enum ShellRunner {
    static let defaultTimeoutSeconds: Double = 30
    static let maxTimeoutSeconds: Double = 120
    static let defaultReturnCapBytes: Int = 512 * 1024
    static let defaultHardReadCapBytes: Int = 8 * 1024 * 1024
    static let defaultKillGraceSeconds: Double = 1.5

    struct Options {
        var cwd: String?
        var env: [String: String]?
        var timeoutSeconds: Double
        var returnCapBytes: Int
        var hardReadCapBytes: Int
        var killGraceSeconds: Double

        init(
            cwd: String? = nil,
            env: [String: String]? = nil,
            timeoutSeconds: Double = ShellRunner.defaultTimeoutSeconds,
            returnCapBytes: Int = ShellRunner.defaultReturnCapBytes,
            hardReadCapBytes: Int = ShellRunner.defaultHardReadCapBytes,
            killGraceSeconds: Double = ShellRunner.defaultKillGraceSeconds
        ) {
            self.cwd = cwd
            self.env = env
            self.timeoutSeconds = timeoutSeconds
            self.returnCapBytes = returnCapBytes
            self.hardReadCapBytes = hardReadCapBytes
            self.killGraceSeconds = killGraceSeconds
        }
    }

    struct Result {
        let ok: Bool
        let exitCode: Int
        let signal: Int?
        let timedOut: Bool
        let cancelled: Bool
        let stdout: String
        let stderr: String
        let stdoutBytes: Int
        let stderrBytes: Int
        let stdoutTruncated: Bool
        let stderrTruncated: Bool
        let hardCapExceeded: Bool
        let stderrSHA256: String
        let elapsedMs: Int

        func toJSON() -> J {
            var out: J = [
                "ok": ok,
                "exit_code": exitCode,
                "timed_out": timedOut,
                "cancelled": cancelled,
                "stdout": stdout,
                "stderr": stderr,
                "stdout_bytes": stdoutBytes,
                "stderr_bytes": stderrBytes,
                "stdout_truncated": stdoutTruncated,
                "stderr_truncated": stderrTruncated,
                "hard_cap_exceeded": hardCapExceeded,
                "stderr_sha256": stderrSHA256,
                "elapsed_ms": elapsedMs,
            ]
            if let signal { out["signal"] = signal }
            return out
        }
    }

    static func run(
        _ command: String,
        options: Options = Options(),
        stopped: () -> Bool = { false }
    ) throws -> Result {
        guard !command.isEmpty else { throw Refused("command must not be empty.") }
        guard !command.contains("\0") else { throw Refused("command must not contain NUL bytes.") }
        guard options.timeoutSeconds.isFinite, options.timeoutSeconds > 0, options.timeoutSeconds <= maxTimeoutSeconds else {
            throw Refused("timeout_seconds must be between 0 and \(Int(maxTimeoutSeconds)).")
        }
        guard options.returnCapBytes >= 0, options.hardReadCapBytes >= options.returnCapBytes else {
            throw Refused("Invalid shell output caps.")
        }

        if let cwd = options.cwd {
            guard !cwd.isEmpty, !cwd.contains("\0") else { throw Refused("Invalid cwd.") }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
                throw Refused("cwd does not exist or is not a directory.")
            }
        }

        var mergedEnv = ProcessInfo.processInfo.environment
        if let extra = options.env {
            for (k, v) in extra {
                guard !k.isEmpty, !k.contains("="), !k.contains("\0"), !v.contains("\0") else {
                    throw Refused("Invalid environment variable.")
                }
                mergedEnv[k] = v
            }
        }

        return try spawnAndCollect(
            executable: "/bin/sh",
            arguments: ["/bin/sh", "-c", command],
            cwd: options.cwd,
            environment: mergedEnv,
            options: options,
            stopped: stopped
        )
    }

    fileprivate static func spawnAndCollect(
        executable: String,
        arguments: [String],
        cwd: String?,
        environment: [String: String],
        options: Options,
        stopped: () -> Bool
    ) throws -> Result {
        let began = Date()

        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&outPipe) == 0 else {
            throw Refused("Failed to create stdout pipe (errno \(errno)).")
        }
        guard Darwin.pipe(&errPipe) == 0 else {
            Darwin.close(outPipe[0])
            Darwin.close(outPipe[1])
            throw Refused("Failed to create stderr pipe (errno \(errno)).")
        }
        for fd in [outPipe[0], outPipe[1], errPipe[0], errPipe[1]] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }

        var fileActions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            closePipes(outPipe, errPipe)
            throw Refused("Failed to initialize posix_spawn_file_actions.")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
        _ = posix_spawn_file_actions_adddup2(&fileActions, errPipe[1], STDERR_FILENO)
        if let cwd {
            _ = cwd.withCString { cPath in
                darwin_posix_spawn_file_actions_addchdir_np(&fileActions, cPath)
            }
        }

        var attr: posix_spawnattr_t? = nil
        guard posix_spawnattr_init(&attr) == 0 else {
            closePipes(outPipe, errPipe)
            throw Refused("Failed to initialize posix_spawnattr.")
        }
        defer { posix_spawnattr_destroy(&attr) }

        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        _ = posix_spawnattr_setflags(&attr, flags)
        _ = posix_spawnattr_setpgroup(&attr, 0)

        var cArgs: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        cArgs.append(nil)
        defer { for p in cArgs { if let p { free(p) } } }

        var cEnv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer { for p in cEnv { if let p { free(p) } } }

        var pid: pid_t = 0
        let spawnStatus = executable.withCString { exePtr in
            posix_spawn(&pid, exePtr, &fileActions, &attr, &cArgs, &cEnv)
        }

        Darwin.close(outPipe[1])
        Darwin.close(errPipe[1])

        guard spawnStatus == 0 else {
            Darwin.close(outPipe[0])
            Darwin.close(errPipe[0])
            throw Refused("posix_spawn failed with errno \(spawnStatus).")
        }

        _ = fcntl(outPipe[0], F_SETFL, fcntl(outPipe[0], F_GETFL) | O_NONBLOCK)
        _ = fcntl(errPipe[0], F_SETFL, fcntl(errPipe[0], F_GETFL) | O_NONBLOCK)

        var outFD = outPipe[0]
        var errFD = errPipe[0]
        defer {
            if outFD >= 0 { Darwin.close(outFD) }
            if errFD >= 0 { Darwin.close(errFD) }
        }

        var stdoutData = Data()
        var stderrData = Data()
        var stdoutBytes = 0
        var stderrBytes = 0
        var stdoutTruncated = false
        var stderrTruncated = false
        var hardCapExceeded = false
        var timedOut = false
        var cancelled = false
        var stderrHasher = SHA256()

        var childReaped = false
        var waitStatus: Int32 = 0
        var terminating = false
        var termSentAt: Date? = nil
        var sigkillSent = false

        let deadline = began.addingTimeInterval(options.timeoutSeconds)
        var readBuf = [UInt8](repeating: 0, count: 16 * 1024)

        func beginTerminate() {
            guard !terminating else { return }
            terminating = true
            termSentAt = Date()
            _ = Darwin.kill(-pid, SIGTERM)
        }

        func drain(isStderr: Bool) {
            while true {
                let fd = isStderr ? errFD : outFD
                guard fd >= 0 else { return }
                let n = Darwin.read(fd, &readBuf, readBuf.count)
                if n > 0 {
                    let remainingHard = max(0, options.hardReadCapBytes - (stdoutBytes + stderrBytes))
                    let accepted = min(n, remainingHard)
                    if accepted > 0 {
                        if isStderr {
                            readBuf.withUnsafeBytes { raw in
                                stderrHasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: accepted))
                            }
                            let keep = min(accepted, max(0, options.returnCapBytes - stderrData.count))
                            if keep > 0 { stderrData.append(readBuf, count: keep) }
                            if keep < accepted { stderrTruncated = true }
                            stderrBytes += accepted
                        } else {
                            let keep = min(accepted, max(0, options.returnCapBytes - stdoutData.count))
                            if keep > 0 { stdoutData.append(readBuf, count: keep) }
                            if keep < accepted { stdoutTruncated = true }
                            stdoutBytes += accepted
                        }
                    }
                    if accepted < n {
                        hardCapExceeded = true
                        if isStderr { stderrTruncated = true } else { stdoutTruncated = true }
                        if outFD >= 0 { Darwin.close(outFD); outFD = -1 }
                        if errFD >= 0 { Darwin.close(errFD); errFD = -1 }
                        beginTerminate()
                        return
                    }
                } else if n == 0 {
                    Darwin.close(fd)
                    if isStderr { errFD = -1 } else { outFD = -1 }
                    return
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    Darwin.close(fd)
                    if isStderr { errFD = -1 } else { outFD = -1 }
                    return
                }
            }
        }

        func pgrpStillAlive() -> Bool {
            Darwin.kill(-pid, 0) == 0 || errno == EPERM
        }

        while outFD >= 0 || errFD >= 0 || !childReaped || (terminating && !sigkillSent && pgrpStillAlive()) {
            let now = Date()
            if !terminating {
                if stopped() {
                    cancelled = true
                    beginTerminate()
                } else if now >= deadline {
                    timedOut = true
                    beginTerminate()
                }
            }

            if terminating && !sigkillSent, let sentAt = termSentAt,
               now.timeIntervalSince(sentAt) >= options.killGraceSeconds {
                sigkillSent = true
                _ = Darwin.kill(-pid, SIGKILL)
                if outFD >= 0 { Darwin.close(outFD); outFD = -1 }
                if errFD >= 0 { Darwin.close(errFD); errFD = -1 }
            }

            if outFD >= 0 || errFD >= 0 {
                var pfds: [pollfd] = []
                if outFD >= 0 { pfds.append(pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)) }
                if errFD >= 0 { pfds.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0)) }

                let timeoutMs: Int32
                if terminating {
                    timeoutMs = 20
                } else {
                    let remMs = Int(ceil(deadline.timeIntervalSince(now) * 1000))
                    timeoutMs = Int32(max(1, min(50, remMs)))
                }

                let rc = Darwin.poll(&pfds, nfds_t(pfds.count), timeoutMs)
                if rc > 0 {
                    for p in pfds where (p.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                        if p.fd == outFD {
                            drain(isStderr: false)
                        } else if p.fd == errFD {
                            drain(isStderr: true)
                        }
                    }
                }
            } else if !childReaped || (terminating && !sigkillSent && pgrpStillAlive()) {
                usleep(10_000)
            }

            if !childReaped {
                let w = Darwin.waitpid(pid, &waitStatus, WNOHANG)
                if w == pid {
                    childReaped = true
                } else if w < 0 && errno != EINTR {
                    childReaped = true
                }
            }

            if childReaped && (terminating || hardCapExceeded) {
                // Ensure any grandchild in the process group is terminated if we timed out, cancelled, or capped out.
                if sigkillSent {
                    _ = Darwin.kill(-pid, SIGKILL)
                    if outFD >= 0 { Darwin.close(outFD); outFD = -1 }
                    if errFD >= 0 { Darwin.close(errFD); errFD = -1 }
                } else if outFD < 0 && errFD < 0 && !pgrpStillAlive() {
                    break
                }
            }
        }

        if sigkillSent {
            _ = Darwin.kill(-pid, SIGKILL)
        }

        let digestHex = stderrHasher.finalize().map { String(format: "%02x", $0) }.joined()
        let low7 = Int(waitStatus & 0x7F)
        let exitCode: Int
        let termSignal: Int?
        if low7 == 0 {
            exitCode = Int((waitStatus >> 8) & 0xFF)
            termSignal = nil
        } else if low7 != 0x7F {
            termSignal = low7
            exitCode = 128 + low7
        } else {
            termSignal = nil
            exitCode = 1
        }

        let elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
        let ok = !timedOut && !cancelled && !hardCapExceeded && termSignal == nil && exitCode == 0

        return Result(
            ok: ok,
            exitCode: exitCode,
            signal: termSignal,
            timedOut: timedOut,
            cancelled: cancelled,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self),
            stdoutBytes: stdoutBytes,
            stderrBytes: stderrBytes,
            stdoutTruncated: stdoutTruncated,
            stderrTruncated: stderrTruncated,
            hardCapExceeded: hardCapExceeded,
            stderrSHA256: digestHex,
            elapsedMs: elapsedMs
        )
    }

    private static func closePipes(_ a: [Int32], _ b: [Int32]) {
        for fd in a + b where fd >= 0 { Darwin.close(fd) }
    }
}

// ---- Safe macOS Notification Helper (argv-only osascript, zero interpolation)

enum Notifier {
    /// Static AppleScript source. Dynamic user values are passed exclusively via argv after "--".
    static let appleScriptSource = """
    on run argv
        set msg to item 1 of argv
        set ttl to item 2 of argv
        set sub to item 3 of argv
        set snd to item 4 of argv
        if sub is not "" and snd is not "" then
            display notification msg with title ttl subtitle sub sound name snd
        else if sub is not "" then
            display notification msg with title ttl subtitle sub
        else if snd is not "" then
            display notification msg with title ttl sound name snd
        else
            display notification msg with title ttl
        end if
    end run
    """

    static func sanitize(_ raw: String, maxLength: Int) -> String {
        let cleaned = raw.replacingOccurrences(of: "\0", with: "")
        guard cleaned.count > maxLength else { return cleaned }
        return String(cleaned.prefix(maxLength))
    }

    static func buildArguments(
        title: String = "computer-use-mac",
        message: String,
        subtitle: String? = nil,
        sound: String? = nil
    ) -> [String] {
        [
            "-e", appleScriptSource,
            "--",
            sanitize(message, maxLength: 1024),
            sanitize(title, maxLength: 256),
            sanitize(subtitle ?? "", maxLength: 256),
            sanitize(sound ?? "", maxLength: 128),
        ]
    }

    static func notify(
        title: String = "computer-use-mac",
        message: String,
        subtitle: String? = nil,
        sound: String? = nil,
        timeoutSeconds: Double = 5.0
    ) throws -> J {
        let safeMessage = sanitize(message, maxLength: 1024)
        guard !safeMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Refused("message must not be empty.")
        }
        let argv = ["/usr/bin/osascript"] + buildArguments(
            title: title,
            message: safeMessage,
            subtitle: subtitle,
            sound: sound
        )
        let res = try ShellRunner.spawnAndCollect(
            executable: "/usr/bin/osascript",
            arguments: argv,
            cwd: nil,
            environment: ProcessInfo.processInfo.environment,
            options: ShellRunner.Options(timeoutSeconds: min(max(timeoutSeconds, 0.5), 30)),
            stopped: { false }
        )
        if !res.ok {
            let reason = res.timedOut ? "Notification timed out." : (res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "osascript exited with status \(res.exitCode)." : res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            throw Refused("Failed to post macOS notification: \(reason)")
        }
        return [
            "ok": true,
            "implemented": true,
            "action": "complete_interaction",
            "delivered": true,
            "message": "Notification sent.",
            "elapsed_ms": res.elapsedMs,
        ]
    }
}

// ---- Privacy-Safe JSONL Audit Logger (0700 dir, 0600 file, length-only for sensitive fields)

final class AuditLog {
    let path: String
    private let lock = NSLock()
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    static func defaultPath(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let xdg = env["XDG_STATE_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           xdg.hasPrefix("/") {
            return (xdg as NSString).appendingPathComponent("computer-use-mac/audit.jsonl")
        }
        let home = env["HOME"] ?? NSHomeDirectory()
        return (home as NSString).appendingPathComponent(".local/state/computer-use-mac/audit.jsonl")
    }

    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) throws -> AuditLog? {
        guard let raw = env["COMPUTER_USE_MAC_AUDIT_LOG"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        switch raw.lowercased() {
        case "0", "false", "no", "off":
            return nil
        case "1", "true", "yes", "on":
            return try AuditLog(path: defaultPath(env: env))
        default:
            let expanded = (raw as NSString).expandingTildeInPath
            return try AuditLog(path: expanded)
        }
    }

    init(path: String) throws {
        guard !path.isEmpty, !path.contains("\0") else {
            throw Refused("Invalid audit log path.")
        }
        self.path = path
        try preparePath()
    }

    private func preparePath() throws {
        let dir = (path as NSString).deletingLastPathComponent
        guard !dir.isEmpty else { throw Refused("Audit log path must include a directory.") }
        var dirStat = stat()
        if Darwin.lstat(dir, &dirStat) == 0 {
            if (dirStat.st_mode & S_IFMT) == S_IFLNK {
                throw Refused("Audit log directory must not be a symbolic link.")
            }
            if (dirStat.st_mode & S_IFMT) != S_IFDIR {
                throw Refused("Audit log parent path is not a directory.")
            }
            if dirStat.st_uid == getuid() && (dirStat.st_mode & S_ISVTX) == 0 {
                _ = Darwin.chmod(dir, 0o700)
            }
        } else {
            do {
                try FileManager.default.createDirectory(
                    atPath: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw Refused("Failed to create audit log directory: \(error.localizedDescription)")
            }
            guard Darwin.lstat(dir, &dirStat) == 0,
                  (dirStat.st_mode & S_IFMT) == S_IFDIR,
                  dirStat.st_uid == getuid() else {
                throw Refused("Audit log directory failed ownership verification.")
            }
            _ = Darwin.chmod(dir, 0o700)
        }

        var st = stat()
        if Darwin.lstat(path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw Refused("Audit log path must not be a symbolic link.")
            }
            if (st.st_mode & S_IFMT) != S_IFREG {
                throw Refused("Audit log path must be a regular file.")
            }
        }

        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else {
            throw Refused("Failed to open audit log file (errno \(errno)).")
        }
        defer { Darwin.close(fd) }
        var fst = stat()
        guard Darwin.fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFREG else {
            throw Refused("Audit log path must be a regular file.")
        }
        _ = Darwin.fchmod(fd, 0o600)
    }

    static func summarizeTarget(from arguments: J) -> String? {
        if let wid = (arguments["window_id"] as? NSNumber)?.intValue {
            return "window_id:\(wid)"
        }
        if let app = arguments["app_id"] as? String, !app.isEmpty {
            return "app_id:\(app)"
        }
        if let pid = (arguments["pid"] as? NSNumber)?.intValue {
            return "pid:\(pid)"
        }
        return nil
    }

    /// Build a strictly allowlisted audit entry. Plaintext values of text, value, and clipboard are never stored.
    static func makeEntry(
        tool: String,
        arguments: J,
        target: String? = nil,
        delivery: String = "focus",
        ok: Bool,
        elapsedMs: Int,
        viaHTTP: Bool = false,
        nested: Bool = false,
        clipboardResultLength: Int? = nil,
        timestamp: Date = Date()
    ) -> J {
        var entry: J = [
            "timestamp": isoFormatter.string(from: timestamp),
            "tool": tool,
            "delivery": delivery,
            "ok": ok,
            "elapsed_ms": max(0, elapsedMs),
            "via_http": viaHTTP,
        ]
        if nested { entry["nested"] = true }
        if let resolvedTarget = target ?? summarizeTarget(from: arguments), !resolvedTarget.isEmpty {
            entry["target"] = resolvedTarget
        }
        if let textVal = arguments["text"] as? String {
            if tool == "clipboard" {
                entry["clipboard_length"] = textVal.count
            } else {
                entry["text_length"] = textVal.count
            }
        }
        if let val = arguments["value"] as? String {
            entry["value_length"] = val.count
        }
        if let clip = arguments["clipboard"] as? String {
            entry["clipboard_length"] = clip.count
        }
        if let clipLen = clipboardResultLength {
            entry["clipboard_length"] = max(0, clipLen)
        }
        return entry
    }

    func record(
        tool: String,
        arguments: J,
        target: String? = nil,
        delivery: String = "focus",
        ok: Bool,
        elapsedMs: Int,
        viaHTTP: Bool = false,
        nested: Bool = false,
        clipboardResultLength: Int? = nil
    ) {
        let entry = Self.makeEntry(
            tool: tool,
            arguments: arguments,
            target: target,
            delivery: delivery,
            ok: ok,
            elapsedMs: elapsedMs,
            viaHTTP: viaHTTP,
            nested: nested,
            clipboardResultLength: clipboardResultLength
        )
        let line = Data((text(entry) + "\n").utf8)

        lock.lock()
        defer { lock.unlock() }
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var fst = stat()
        guard Darwin.fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFREG else { return }
        _ = Darwin.fchmod(fd, 0o600)
        line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                written += n
            }
        }
    }
}
