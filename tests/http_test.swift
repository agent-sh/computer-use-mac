// Built with Plan.swift, AXQuery.swift and HTTP.swift.
import CryptoKit
import Darwin
import Foundation

var failed = false
func expect(_ ok: Bool, _ what: String) {
    print(ok ? "ok  " : "FAIL", what)
    if !ok { failed = true }
}

func why(_ act: () throws -> Any?) -> String? {
    do { _ = try act(); return nil } catch { return (error as? Refused)?.why ?? error.localizedDescription }
}

struct HTTPResponse {
    let status: Int
    let headers: [String: String]
    let body: Data
    var bodyText: String { String(decoding: body, as: UTF8.self) }
    var json: J? { (try? JSONSerialization.jsonObject(with: body)) as? J }
}

/// Minimal raw TCP HTTP/1.1 client so tests control Host, Origin, and framing verbatim.
func sendRawHTTP(host: String = "127.0.0.1", port: UInt16, raw: Data) -> HTTPResponse? {
    let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard sock >= 0 else { return nil }
    defer { Darwin.close(sock) }

    var one: Int32 = 1
    _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: 5, tv_usec: 0)
    _ = setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return nil }

    let connRC = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connRC == 0 else { return nil }

    var sentOK = true
    raw.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return }
        var sent = 0
        while sent < buf.count {
            let n = Darwin.write(sock, base.advanced(by: sent), buf.count - sent)
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EPIPE || errno == ECONNRESET {
                    // Server may have already sent 413/431 and closed while client was writing.
                    break
                }
                sentOK = false
                break
            }
            if n == 0 { sentOK = false; break }
            sent += n
        }
    }
    if !sentOK { return nil }

    var resp = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = Darwin.read(sock, &chunk, chunk.count)
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 { break }
        resp.append(chunk, count: n)
    }

    let delim = Data([0x0D, 0x0A, 0x0D, 0x0A])
    guard let r = resp.range(of: delim),
          let headStr = String(data: resp[..<r.lowerBound], encoding: .utf8) else { return nil }
    let lines = headStr.components(separatedBy: "\r\n")
    guard let statusLine = lines.first else { return nil }
    let parts = statusLine.split(separator: " ", maxSplits: 2)
    guard parts.count >= 2, let code = Int(parts[1]) else { return nil }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
        if let colon = line.firstIndex(of: ":") {
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }
    }
    return HTTPResponse(status: code, headers: headers, body: Data(resp[r.upperBound...]))
}

func request(
    port: UInt16,
    method: String,
    path: String,
    host: String? = nil,
    headers: [String: String] = [:],
    body: String? = nil
) -> HTTPResponse? {
    let bodyData = body.map { Data($0.utf8) } ?? Data()
    var wire = "\(method) \(path) HTTP/1.1\r\n"
    wire += "Host: \(host ?? "127.0.0.1:\(port)")\r\n"
    for (k, v) in headers {
        wire += "\(k): \(v)\r\n"
    }
    if body != nil {
        wire += "Content-Length: \(bodyData.count)\r\n"
    }
    wire += "\r\n"
    var raw = Data(wire.utf8)
    raw.append(bodyData)
    return sendRawHTTP(port: port, raw: raw)
}

func makeTempDir() -> URL {
    let base = FileManager.default.temporaryDirectory
    let dir = base.appendingPathComponent("cu-mac-http-test-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@main enum Run {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        tokenAndConfig()
        httpSecurityAndLifecycle()
        httpSessionTTL()
        shellRunnerTests()
        notifierTests()
        auditLogTests()
        auditRegressions()
        if failed { exit(1) }
    }

    static func tokenAndConfig() {
        let tmp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let tokenFile = tmp.appendingPathComponent("token.txt")
        try! "file-secret-token-123\n".write(to: tokenFile, atomically: true, encoding: .utf8)

        expect((try? HTTPServer.loadToken(env: ["COMPUTER_USE_MAC_MCP_TOKEN": "env-tok"])) == "env-tok",
               "loadToken reads COMPUTER_USE_MAC_MCP_TOKEN")
        expect((try? HTTPServer.loadToken(env: [
            "COMPUTER_USE_MAC_MCP_TOKEN_FILE": tokenFile.path,
            "COMPUTER_USE_MAC_MCP_TOKEN": "env-tok",
        ])) == "file-secret-token-123",
               "loadToken prefers COMPUTER_USE_MAC_MCP_TOKEN_FILE and trims whitespace")
        expect(why { try HTTPServer.loadToken(env: [:]) } != nil,
               "loadToken refuses when no token is configured")

        let emptyFile = tmp.appendingPathComponent("empty.txt")
        try! "   \n".write(to: emptyFile, atomically: true, encoding: .utf8)
        expect(why { try HTTPServer.loadToken(env: ["COMPUTER_USE_MAC_MCP_TOKEN_FILE": emptyFile.path]) } != nil,
               "loadToken refuses empty token file")

        let p1 = try? HTTPServer.parseListenAddress("127.0.0.1:8765")
        expect(p1?.host == "127.0.0.1" && p1?.port == 8765, "parseListenAddress parses IPv4 host:port")
        let p2 = try? HTTPServer.parseListenAddress("[::1]:9000")
        expect(p2?.host == "::1" && p2?.port == 9000, "parseListenAddress parses bracketed IPv6")
        let p3 = try? HTTPServer.parseListenAddress(":4321")
        expect(p3?.host == "127.0.0.1" && p3?.port == 4321, "parseListenAddress defaults empty host to 127.0.0.1")
        expect(why { try HTTPServer.parseListenAddress("127.0.0.1:99999") } != nil,
               "parseListenAddress rejects out-of-range port")
        expect(why { try HTTPServer.parseListenAddress("::1:8765") } != nil,
               "parseListenAddress rejects unbracketed IPv6")

        expect(HTTPServer.isLoopbackHost("127.0.0.1") && HTTPServer.isLoopbackHost("localhost") && HTTPServer.isLoopbackHost("::1") && HTTPServer.isLoopbackHost("[::1]"),
               "isLoopbackHost accepts loopback addresses")
        expect(!HTTPServer.isLoopbackHost("0.0.0.0") && !HTTPServer.isLoopbackHost("192.168.1.5") && !HTTPServer.isLoopbackHost("example.com"),
               "isLoopbackHost rejects non-loopback addresses")

        expect(HTTPServer.constantTimeEquals("abc123", "abc123"), "constantTimeEquals matches equal strings")
        expect(!HTTPServer.constantTimeEquals("abc123", "abc124"), "constantTimeEquals rejects differing strings")
        expect(!HTTPServer.constantTimeEquals("abc123", "abc1234"), "constantTimeEquals rejects differing lengths")

        let hosts: Set<String> = ["127.0.0.1", "localhost", "[::1]", "::1", "custom.local"]
        expect(HTTPServer.isHostAllowed("127.0.0.1:8765", allowedHosts: hosts), "isHostAllowed accepts loopback with port")
        expect(HTTPServer.isHostAllowed("[::1]:8765", allowedHosts: hosts), "isHostAllowed accepts bracketed IPv6 with port")
        expect(HTTPServer.isHostAllowed("CUSTOM.LOCAL:9090", allowedHosts: hosts), "isHostAllowed accepts configured host case-insensitively")
        expect(!HTTPServer.isHostAllowed("evil.example", allowedHosts: hosts), "isHostAllowed rejects unknown host")
        expect(!HTTPServer.isHostAllowed("127.0.0.1@evil.example", allowedHosts: hosts), "isHostAllowed rejects userinfo injection")
        expect(!HTTPServer.isHostAllowed("127.0.0.1:70000", allowedHosts: hosts), "isHostAllowed rejects invalid port")

        let nonLoopback = HTTPServer(config: .init(host: "0.0.0.0", port: 0, token: "t")) { _, _ in nil }
        expect(why { try nonLoopback.start() } != nil, "HTTPServer refuses non-loopback bind by default")

        let emptyTok = HTTPServer(config: .init(host: "127.0.0.1", port: 0, token: "  ")) { _, _ in nil }
        expect(why { try emptyTok.start() } != nil, "HTTPServer refuses empty token")

        // Tool policy checks
        expect(why { try HTTPServer.checkToolPolicy(name: "run_shell", arguments: ["command": "id"], viaHTTP: true) } != nil,
               "checkToolPolicy blocks run_shell over HTTP")
        expect(why { try HTTPServer.checkToolPolicy(name: "run_shell", arguments: ["command": "id"], viaHTTP: false) } == nil,
               "checkToolPolicy allows run_shell over stdio")
        expect(why { try HTTPServer.checkToolPolicy(name: "screenshot", arguments: ["screenshot_file_path": "/somewhere/a.png"], viaHTTP: true) } != nil,
               "checkToolPolicy blocks screenshot_file_path over HTTP")
        expect(why { try HTTPServer.checkToolPolicy(name: "run_batch", arguments: ["steps": [["tool": "run_shell", "args": ["command": "id"]]] as [J]], viaHTTP: true) } != nil,
               "checkToolPolicy blocks run_shell nested inside run_batch over HTTP")
        expect(why { try HTTPServer.checkToolPolicy(name: "run_batch", arguments: ["steps": [["tool": "screenshot", "args": ["screenshot_file_path": "/x.png"]]] as [J]], viaHTTP: true) } != nil,
               "checkToolPolicy blocks screenshot_file_path nested inside run_batch over HTTP")
        expect(why { try HTTPServer.checkToolPolicy(name: "get_app_state", arguments: ["visible_only": true], viaHTTP: true) } == nil,
               "checkToolPolicy allows ordinary tools over HTTP")
    }

    static func httpSecurityAndLifecycle() {
        let secretToken = "test-bearer-token-9f8e7d6c"
        let sessionLock = NSLock()
        var received: [HTTPServer.Session] = []

        let server = HTTPServer(
            config: .init(
                host: "127.0.0.1",
                port: 0,
                token: secretToken,
                allowedHosts: ["allowed.local"],
                sessionTTL: 3600,
                maxHeaderBytes: 2048,
                maxBodyBytes: 1024
            )
        ) { msg, session in
            sessionLock.lock()
            received.append(session)
            sessionLock.unlock()

            guard let id = msg["id"] else { return nil }
            let method = msg["method"] as? String ?? ""
            switch method {
            case "initialize":
                return [
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["protocolVersion": "2025-06-18", "capabilities": [:] as J] as J,
                ]
            case "ping":
                return ["jsonrpc": "2.0", "id": id, "result": ["pong": true] as J]
            case "tools/call":
                let params = msg["params"] as? J ?? [:]
                let toolName = params["name"] as? String ?? ""
                let toolArgs = params["arguments"] as? J ?? [:]
                do {
                    try HTTPServer.checkToolPolicy(name: toolName, arguments: toolArgs, viaHTTP: true)
                    return ["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": "ok"]]] as J]
                } catch let err as Refused {
                    return ["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": err.why]], "isError": true] as J]
                } catch {
                    return ["jsonrpc": "2.0", "id": id, "result": ["isError": true] as J]
                }
            default:
                return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Unknown method."] as J]
            }
        }

        do {
            try server.start()
        } catch {
            expect(false, "HTTPServer started cleanly: \(error)")
            return
        }
        defer { server.stop() }

        let port = server.boundPort
        expect(port > 0, "HTTPServer bound ephemeral loopback port \(port)")

        // Health endpoint
        let hOK = request(port: port, method: "GET", path: "/health")
        expect(hOK?.status == 200 && hOK?.json?["ok"] as? Bool == true, "GET /health returns 200 with ok=true")

        let hCustomHost = request(port: port, method: "GET", path: "/health", host: "allowed.local:\(port)")
        expect(hCustomHost?.status == 200, "GET /health accepts --allowed-host")

        // 403 Host rejection
        let badHostHealth = request(port: port, method: "GET", path: "/health", host: "evil.example:\(port)")
        expect(badHostHealth?.status == 403, "disallowed Host returns 403 on /health")

        let badHostMCP = request(
            port: port,
            method: "POST",
            path: "/mcp",
            host: "evil.example:\(port)",
            headers: ["Authorization": "Bearer \(secretToken)", "Content-Type": "application/json"],
            body: #"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#
        )
        expect(badHostMCP?.status == 403, "disallowed Host returns 403 on /mcp even with valid token")

        // 403 Origin rejection (DNS rebinding / CSRF)
        let badOrigin = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: [
                "Authorization": "Bearer \(secretToken)",
                "Origin": "https://evil.example",
                "Content-Type": "application/json",
            ],
            body: #"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#
        )
        expect(badOrigin?.status == 403, "Origin header returns 403 even with valid token")

        let badOriginLocal = request(
            port: port,
            method: "GET",
            path: "/health",
            headers: ["Origin": "http://localhost"]
        )
        expect(badOriginLocal?.status == 403, "Origin header returns 403 even for localhost origin")

        // 401 Auth rejection
        let noAuth = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: ["Content-Type": "application/json"],
            body: #"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#
        )
        expect(noAuth?.status == 401 && noAuth?.headers["www-authenticate"]?.contains("Bearer") == true,
               "missing Authorization returns 401 with WWW-Authenticate")

        let badAuth = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: ["Authorization": "Bearer wrong-token", "Content-Type": "application/json"],
            body: #"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#
        )
        expect(badAuth?.status == 401, "wrong bearer token returns 401")

        let authHeaders = ["Authorization": "Bearer \(secretToken)", "Content-Type": "application/json"]

        // Non-initialize without session ID -> 400
        let missingSID = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: authHeaders,
            body: #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
        )
        expect(missingSID?.status == 400, "non-initialize request without Mcp-Session-Id returns 400")

        // Unknown session ID -> 404
        let unknownSID = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: authHeaders.merging(["Mcp-Session-Id": "deadbeef"]) { $1 },
            body: #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
        )
        expect(unknownSID?.status == 404, "unknown Mcp-Session-Id returns 404")

        // Full session lifecycle: initialize -> notification -> ping -> policy check -> chunked -> DELETE -> 404
        let initResp = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: authHeaders,
            body: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#
        )
        let sid = initResp?.headers["mcp-session-id"] ?? ""
        expect(initResp?.status == 200 && !sid.isEmpty && (initResp?.json?["result"] as? J)?["protocolVersion"] as? String == "2025-06-18",
               "initialize succeeds with 200 and issues Mcp-Session-Id")

        let sessHeaders = authHeaders.merging(["Mcp-Session-Id": sid]) { $1 }

        // Notification returns 202 Accepted
        let notifResp = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: sessHeaders,
            body: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        )
        expect(notifResp?.status == 202, "JSON-RPC notification returns 202 Accepted")

        // Ping JSON-RPC round-trip
        let pingResp = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: sessHeaders,
            body: #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
        )
        expect(pingResp?.status == 200 && (pingResp?.json?["result"] as? J)?["pong"] as? Bool == true,
               "ping round-trip succeeds with session")

        // Verify viaHTTP == true blocks run_shell and screenshot_file_path
        let shellResp = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: sessHeaders,
            body: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run_shell","arguments":{"command":"echo hi"}}}"#
        )
        expect(shellResp?.status == 200 && (shellResp?.json?["result"] as? J)?["isError"] as? Bool == true,
               "run_shell is refused over HTTP via viaHTTP=true")

        let fileShotResp = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: sessHeaders,
            body: #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"screenshot","arguments":{"screenshot_file_path":"/some/file.png"}}}"#
        )
        expect(fileShotResp?.status == 200 && (fileShotResp?.json?["result"] as? J)?["isError"] as? Bool == true,
               "screenshot_file_path is refused over HTTP via viaHTTP=true")

        // Chunked Transfer-Encoding round-trip
        let chunkBody = #"{"jsonrpc":"2.0","id":5,"method":"ping"}"#
        let chunkHex = String(chunkBody.utf8.count, radix: 16)
        let chunkWire = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(secretToken)\r\nMcp-Session-Id: \(sid)\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n\(chunkHex)\r\n\(chunkBody)\r\n0\r\n\r\n"
        let chunkResp = sendRawHTTP(port: port, raw: Data(chunkWire.utf8))
        expect(chunkResp?.status == 200 && (chunkResp?.json?["result"] as? J)?["pong"] as? Bool == true,
               "chunked Transfer-Encoding JSON-RPC round-trip succeeds")

        // Oversized body -> 413
        let bigBody = String(repeating: "a", count: 1200)
        let bigResp = request(port: port, method: "POST", path: "/mcp", headers: sessHeaders, body: bigBody)
        expect(bigResp?.status == 413, "body exceeding maxBodyBytes returns 413")

        // Oversized headers -> 431
        let bigHeaderVal = String(repeating: "x", count: 2500)
        let bigHdrResp = request(port: port, method: "GET", path: "/health", headers: ["X-Pad": bigHeaderVal])
        expect(bigHdrResp?.status == 431, "headers exceeding maxHeaderBytes returns 431")

        // Method not allowed & 404
        let getMCP = request(port: port, method: "GET", path: "/mcp", headers: sessHeaders)
        expect(getMCP?.status == 405, "GET /mcp returns 405 Method Not Allowed")
        let notFound = request(port: port, method: "GET", path: "/does-not-exist")
        expect(notFound?.status == 404, "unknown path returns 404")

        // DELETE /mcp terminates session
        let delResp = request(port: port, method: "DELETE", path: "/mcp", headers: sessHeaders)
        expect(delResp?.status == 204, "DELETE /mcp terminates active session with 204")

        // Session is now gone
        let afterDel = request(
            port: port,
            method: "POST",
            path: "/mcp",
            headers: sessHeaders,
            body: #"{"jsonrpc":"2.0","id":6,"method":"ping"}"#
        )
        expect(afterDel?.status == 404, "terminated session returns 404 on subsequent POST")

        let delAgain = request(port: port, method: "DELETE", path: "/mcp", headers: sessHeaders)
        expect(delAgain?.status == 404, "terminated session returns 404 on subsequent DELETE")

        let other = request(port: port, method: "POST", path: "/mcp", headers: authHeaders,
                            body: #"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#)
        sessionLock.lock()
        let first = received.first!, last = received.last!
        let reused = received.dropLast().allSatisfy { $0 === first }
        sessionLock.unlock()
        expect(reused && first.id == sid, "requests reuse their session until deletion")
        expect(last.id == other?.headers["mcp-session-id"] && first !== last, "new client gets its own session")
        first.snapshots.record(windowID: 1, pid: 2, nodes: [])
        expect(last.snapshots.latestID == nil, "one session cannot resolve another session's snapshot")
        let inbox = Inbox()
        _ = inbox.beginExternalCall(id: last.requestKey(1 as NSNumber))
        inbox.cancelRequest(first.requestKey(1 as NSNumber))
        expect(!inbox.stopped, "identical request IDs in different sessions cannot cancel each other")
        inbox.cancelRequest(last.requestKey(1 as NSNumber))
        expect(inbox.stopped, "a client can cancel its own request")
    }

    static func httpSessionTTL() {
        let token = "ttl-test-token"
        let server = HTTPServer(
            config: .init(host: "127.0.0.1", port: 0, token: token, sessionTTL: 0.18)
        ) { msg, _ in
            guard let id = msg["id"] else { return nil }
            return ["jsonrpc": "2.0", "id": id, "result": ["ok": true] as J]
        }
        try! server.start()
        defer { server.stop() }

        let port = server.boundPort
        let auth = ["Authorization": "Bearer \(token)", "Content-Type": "application/json"]
        let initResp = request(port: port, method: "POST", path: "/mcp", headers: auth, body: #"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#)
        let sid = initResp?.headers["mcp-session-id"] ?? ""
        expect(initResp?.status == 200 && !sid.isEmpty, "TTL test initialized session")

        let sessAuth = auth.merging(["Mcp-Session-Id": sid]) { $1 }
        let liveResp = request(port: port, method: "POST", path: "/mcp", headers: sessAuth, body: #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        expect(liveResp?.status == 200, "session is active before idle TTL expires")

        usleep(260_000)
        let expiredResp = request(port: port, method: "POST", path: "/mcp", headers: sessAuth, body: #"{"jsonrpc":"2.0","id":3,"method":"ping"}"#)
        expect(expiredResp?.status == 404 && server.activeSessionCount == 0,
               "idle session is evicted after TTL expires")
    }

    static func shellRunnerTests() {
        let tmp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Basic stdout, stderr, exit code, SHA-256 stderr digest, cwd, env
        let basic = try! ShellRunner.run(
            "printf 'hello stdout'; printf 'err-payload' >&2; pwd; printf '%s' \"$CUSTOM_VAR\"",
            options: .init(cwd: tmp.path, env: ["CUSTOM_VAR": "val42"])
        )
        let expectedHash = SHA256.hash(data: Data("err-payload".utf8)).map { String(format: "%02x", $0) }.joined()
        expect(basic.ok && basic.exitCode == 0 && basic.signal == nil, "ShellRunner basic command succeeds")
        expect(basic.stdout.contains("hello stdout") && basic.stdout.contains("val42"), "ShellRunner captures stdout and custom env")
        expect(basic.stderr == "err-payload" && basic.stderrSHA256 == expectedHash, "ShellRunner captures stderr and exact SHA-256 digest")
        expect(basic.toJSON()["stderr_sha256"] as? String == expectedHash, "ShellRunner toJSON includes stderr_sha256")

        // Non-zero exit code
        let failExit = try! ShellRunner.run("exit 42")
        expect(!failExit.ok && failExit.exitCode == 42, "ShellRunner reports non-zero exit code")

        // Argument validation
        expect(why { try ShellRunner.run("") } != nil, "ShellRunner rejects empty command")
        expect(why { try ShellRunner.run("echo hi", options: .init(timeoutSeconds: 121)) } != nil,
               "ShellRunner rejects timeout_seconds > 120")
        expect(why { try ShellRunner.run("echo hi", options: .init(timeoutSeconds: 0)) } != nil,
               "ShellRunner rejects timeout_seconds <= 0")
        expect(why { try ShellRunner.run("echo hi", options: .init(cwd: tmp.appendingPathComponent("missing").path)) } != nil,
               "ShellRunner rejects missing cwd")

        // Per-stream return cap (continues draining without deadlock, hashes full stderr)
        let capped = try! ShellRunner.run(
            "awk 'BEGIN { for (i = 0; i < 2048; i++) printf \"0123456789\" }'; awk 'BEGIN { for (i = 0; i < 1024; i++) printf \"abcdefghij\" > \"/dev/stderr\" }'",
            options: .init(timeoutSeconds: 10, returnCapBytes: 4096, hardReadCapBytes: 128 * 1024)
        )
        let fullStderr = String(repeating: "abcdefghij", count: 1024)
        let fullStderrHash = SHA256.hash(data: Data(fullStderr.utf8)).map { String(format: "%02x", $0) }.joined()
        expect(capped.ok && capped.stdoutBytes == 20480 && capped.stdout.utf8.count == 4096 && capped.stdoutTruncated,
               "ShellRunner caps returned stdout at returnCapBytes while draining full stream")
        expect(capped.stderrBytes == 10240 && capped.stderr.utf8.count == 4096 && capped.stderrTruncated && capped.stderrSHA256 == fullStderrHash,
               "ShellRunner caps returned stderr while hashing full stderr stream")
        expect(!capped.hardCapExceeded, "ShellRunner does not flag hardCapExceeded below hard cap")

        // Hard read cap terminates runaway output process
        let hardCapped = try! ShellRunner.run(
            "while true; do printf '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'; done",
            options: .init(timeoutSeconds: 10, returnCapBytes: 1024, hardReadCapBytes: 16 * 1024, killGraceSeconds: 0.25)
        )
        expect(!hardCapped.ok && hardCapped.hardCapExceeded && hardCapped.stdoutBytes <= 16 * 1024 && hardCapped.stdout.utf8.count <= 1024,
               "ShellRunner enforces hardReadCapBytes and terminates runaway output")

        // Timeout with SIGTERM
        let timedOut = try! ShellRunner.run(
            "sleep 10",
            options: .init(timeoutSeconds: 0.25, killGraceSeconds: 0.3)
        )
        expect(!timedOut.ok && timedOut.timedOut && timedOut.elapsedMs < 2500,
               "ShellRunner times out and terminates process group")

        // Timeout escalating from SIGTERM -> SIGKILL when SIGTERM is ignored
        let sigkillEscalation = try! ShellRunner.run(
            "trap '' TERM; sleep 10",
            options: .init(timeoutSeconds: 0.2, killGraceSeconds: 0.25)
        )
        expect(!sigkillEscalation.ok && sigkillEscalation.timedOut && sigkillEscalation.signal == Int(SIGKILL) && sigkillEscalation.elapsedMs < 3000,
               "ShellRunner escalates SIGTERM to SIGKILL when process ignores SIGTERM")

        // Cancellation callback
        var cancelFlag = false
        let started = Date()
        let cancelled = try! ShellRunner.run(
            "sleep 10",
            options: .init(timeoutSeconds: 10, killGraceSeconds: 0.25),
            stopped: {
                if Date().timeIntervalSince(started) > 0.15 { cancelFlag = true }
                return cancelFlag
            }
        )
        expect(!cancelled.ok && cancelled.cancelled && !cancelled.timedOut && cancelled.elapsedMs < 2500,
               "ShellRunner stops promptly when stopped() becomes true")
    }

    static func notifierTests() {
        let hostileTitle = #"Title " & (do shell script "touch /should-not-run") & ""#
        let hostileMsg = "Line1\n$(whoami) `uname -a` \"quoted\" \\backslash\0hidden"
        let args = Notifier.buildArguments(title: hostileTitle, message: hostileMsg, subtitle: "sub\"quote", sound: "Glass")

        expect(args.count == 7 && args[0] == "-e" && args[2] == "--",
               "Notifier builds static -e script with -- argv separator")
        expect(args[1] == Notifier.appleScriptSource,
               "Notifier never interpolates dynamic text into AppleScript source")
        expect(!args[1].contains("do shell script") && !args[1].contains("whoami"),
               "AppleScript source contains zero untrusted payload")
        expect(!args[3].contains("\0") && args[3].contains("$(whoami)") && args[4] == hostileTitle,
               "Notifier strips NUL bytes and passes raw strings strictly in argv")

        expect(why { try Notifier.notify(message: "   ") } != nil,
               "Notifier rejects empty message")
    }

    static func auditLogTests() {
        let tmp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        expect((try? AuditLog.fromEnvironment([:])) == nil, "AuditLog disabled when env var unset")
        expect((try? AuditLog.fromEnvironment(["COMPUTER_USE_MAC_AUDIT_LOG": "0"])) == nil, "AuditLog disabled when env var is 0")

        let logDir = tmp.appendingPathComponent("audit-state", isDirectory: true)
        let logFile = logDir.appendingPathComponent("audit.jsonl")

        let audit = try! AuditLog.fromEnvironment(["COMPUTER_USE_MAC_AUDIT_LOG": logFile.path])!
        expect(audit.path == logFile.path, "AuditLog enabled with custom path from COMPUTER_USE_MAC_AUDIT_LOG")

        // Verify 0700 dir and 0600 file permissions
        var dirStat = stat()
        var fileStat = stat()
        expect(Darwin.lstat(logDir.path, &dirStat) == 0 && (dirStat.st_mode & 0o777) == 0o700,
               "AuditLog creates parent directory with 0700 permissions")
        expect(Darwin.lstat(logFile.path, &fileStat) == 0 && (fileStat.st_mode & 0o777) == 0o600,
               "AuditLog creates JSONL file with 0600 permissions")

        // Symlink refusal
        let symTarget = tmp.appendingPathComponent("real.jsonl")
        let symLink = tmp.appendingPathComponent("link.jsonl")
        try! Data().write(to: symTarget)
        try! FileManager.default.createSymbolicLink(at: symLink, withDestinationURL: symTarget)
        expect(why { try AuditLog(path: symLink.path) } != nil, "AuditLog refuses symlink path")

        let secretTyped = "SUPER_SECRET_PASSWORD_987654321"
        let secretValue = "TOP_SECRET_API_KEY_XYZ"
        let secretClipboard = "CLIPBOARD_SECRET_TOKEN_ABC"

        audit.record(
            tool: "type_text",
            arguments: ["window_id": 101, "text": secretTyped],
            delivery: "focus",
            ok: true,
            elapsedMs: 18,
            viaHTTP: false
        )
        audit.record(
            tool: "set_value",
            arguments: ["app_id": "com.example.App", "value": secretValue],
            delivery: "background",
            ok: true,
            elapsedMs: 7,
            viaHTTP: true
        )
        audit.record(
            tool: "clipboard",
            arguments: ["action": "write", "text": secretClipboard],
            delivery: "focus",
            ok: true,
            elapsedMs: 3,
            viaHTTP: false
        )
        audit.record(
            tool: "clipboard",
            arguments: ["action": "read"],
            delivery: "focus",
            ok: true,
            elapsedMs: 2,
            viaHTTP: false,
            clipboardResultLength: 42
        )

        let rawDisk = try! String(contentsOf: logFile, encoding: .utf8)
        expect(!rawDisk.contains(secretTyped) && !rawDisk.contains("SUPER_SECRET"),
               "AuditLog never writes plaintext typed text to disk")
        expect(!rawDisk.contains(secretValue) && !rawDisk.contains("TOP_SECRET"),
               "AuditLog never writes plaintext set_value string to disk")
        expect(!rawDisk.contains(secretClipboard) && !rawDisk.contains("CLIPBOARD_SECRET"),
               "AuditLog never writes plaintext clipboard text to disk")

        let lines = rawDisk.split(separator: "\n").map(String.init)
        expect(lines.count == 4, "AuditLog wrote 4 JSONL records")

        let parsed: [J] = lines.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? J }
        expect(parsed.count == 4, "all AuditLog lines are valid JSON objects")

        if parsed.count == 4 {
            let e0 = parsed[0]
            expect(e0["tool"] as? String == "type_text"
                && e0["target"] as? String == "window_id:101"
                && e0["delivery"] as? String == "focus"
                && e0["ok"] as? Bool == true
                && e0["elapsed_ms"] as? Int == 18
                && e0["text_length"] as? Int == secretTyped.count
                && e0["text"] == nil
                && (e0["timestamp"] as? String)?.isEmpty == false,
                   "type_text audit record stores metadata and text_length only")

            let e1 = parsed[1]
            expect(e1["tool"] as? String == "set_value"
                && e1["target"] as? String == "app_id:com.example.App"
                && e1["delivery"] as? String == "background"
                && e1["via_http"] as? Bool == true
                && e1["value_length"] as? Int == secretValue.count
                && e1["value"] == nil,
                   "set_value audit record stores metadata and value_length only")

            let e2 = parsed[2]
            expect(e2["tool"] as? String == "clipboard"
                && e2["clipboard_length"] as? Int == secretClipboard.count
                && e2["text"] == nil && e2["clipboard"] == nil,
                   "clipboard write audit record stores clipboard_length only")

            let e3 = parsed[3]
            expect(e3["tool"] as? String == "clipboard"
                && e3["clipboard_length"] as? Int == 42,
                   "clipboard read audit record stores clipboard_length only")
        }
    }

    static func auditRegressions() {
        // CONC-01 + FD-01: immediate dealloc after start() must never deadlock or trap.
        for _ in 0..<5 {
            do {
                let s = HTTPServer(config: HTTPServer.Config(host: "127.0.0.1", port: 0, token: "tok")) { _, _ in nil }
                try! s.start()
            }
        }
        expect(true, "CONC-01/FD-01: HTTPServer start() followed by immediate deinit never deadlocks")

        // SEC-005 / F11 / SEC-007 / SEC-015: HTTP parser hardening & slow-drip deadline & connection cap
        do {
            let tok = "sec-tok-123"
            let cfg = HTTPServer.Config(host: "127.0.0.1", port: 0, token: tok, readTimeoutSeconds: 1, maxConcurrentConnections: 2)
            let server = HTTPServer(config: cfg) { msg, _ in
                ["jsonrpc": "2.0", "id": msg["id"] ?? 1, "result": ["ok": true] as J]
            }
            try! server.start()
            defer { server.stop() }
            let port = server.boundPort

            // Initialize session
            let initResp = request(
                port: port, method: "POST", path: "/mcp",
                headers: ["Authorization": "Bearer \(tok)", "Content-Type": "application/json"],
                body: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#
            )
            let sid = initResp?.headers["mcp-session-id"] ?? ""
            expect(initResp?.status == 200 && !sid.isEmpty, "SEC-005 setup: HTTP session initialized")

            // SEC-005 / F11: chunked size Int.max overflow after 1-byte chunk returns 413 without crashing server
            let overflowWire = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(tok)\r\nMcp-Session-Id: \(sid)\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n7fffffffffffffff\r\n"
            let overflowResp = sendRawHTTP(port: port, raw: Data(overflowWire.utf8))
            expect(overflowResp?.status == 413, "SEC-005/F11: chunked Int.max overflow returns 413 without crashing (got \(overflowResp?.status ?? -1))")

            // SEC-005: leading '+' in chunk size rejected with 400
            let plusChunkWire = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(tok)\r\nMcp-Session-Id: \(sid)\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n+1\r\na\r\n0\r\n\r\n"
            let plusResp = sendRawHTTP(port: port, raw: Data(plusChunkWire.utf8))
            expect(plusResp?.status == 400, "SEC-005: leading '+' in chunk size rejected with 400 (got \(plusResp?.status ?? -1))")

            // SEC-007: whitespace before colon in header name rejected with 400
            let wsHeaderWire = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length : 2\r\n\r\n{}"
            let wsResp = sendRawHTTP(port: port, raw: Data(wsHeaderWire.utf8))
            expect(wsResp?.status == 400, "SEC-007: whitespace before colon rejected with 400 (got \(wsResp?.status ?? -1))")

            // SEC-007: bare LF inside header line rejected with 400 (prevents embedded Origin smuggling)
            let bareLFWire = "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nX-A: 1\nOrigin: https://evil.example\r\n\r\n"
            let lfResp = sendRawHTTP(port: port, raw: Data(bareLFWire.utf8))
            expect(lfResp?.status == 400, "SEC-007: bare LF in header line rejected with 400 (got \(lfResp?.status ?? -1))")

            // SEC-007: isHostAllowed rejects CR/LF even at edges
            let hosts: Set<String> = ["127.0.0.1", "localhost"]
            expect(!HTTPServer.isHostAllowed("127.0.0.1\r\n", allowedHosts: hosts) && !HTTPServer.isHostAllowed("\n127.0.0.1", allowedHosts: hosts),
                   "SEC-007: isHostAllowed rejects CR/LF characters")

            // Verify server is still healthy after malformed requests
            let healthAfter = request(port: port, method: "GET", path: "/health")
            expect(healthAfter?.status == 200, "HTTP server remains healthy after malformed/overflow requests")
        }

        // SEC-014: exact hardReadCapBytes boundary and SIGTERM-ignoring grandchild cleanup
        do {
            let exact = try! ShellRunner.run("printf 1234", options: ShellRunner.Options(returnCapBytes: 4, hardReadCapBytes: 4))
            expect(exact.ok && !exact.hardCapExceeded && exact.stdout == "1234", "SEC-014: exact hardReadCapBytes output succeeds without false hardCapExceeded")

            let tmp = makeTempDir()
            defer { try? FileManager.default.removeItem(at: tmp) }
            let pidFile = tmp.appendingPathComponent("grandchild.pid").path
            let cmd = "sh -c 'trap \"\" TERM; echo $$ > \"\(pidFile)\"; exec sleep 30 >/dev/null 2>&1' & sleep 5"
            let res = try! ShellRunner.run(cmd, options: ShellRunner.Options(timeoutSeconds: 0.3, killGraceSeconds: 0.2))
            usleep(100_000)
            let gcPidStr = (try? String(contentsOfFile: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let gcPid = pid_t(gcPidStr) ?? 0
            let alive = gcPid > 0 && (Darwin.kill(gcPid, 0) == 0 || errno == EPERM)
            if alive { _ = Darwin.kill(gcPid, SIGKILL) }
            expect(res.timedOut && gcPid > 0 && !alive, "SEC-014: SIGTERM-ignoring grandchild is terminated via SIGKILL")
        }

        // SEC-016: AuditLog refuses symlink parent dir and FIFO path, and supports nested entries
        do {
            let tmp = makeTempDir()
            defer { try? FileManager.default.removeItem(at: tmp) }
            let realDir = tmp.appendingPathComponent("real")
            try! FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
            let symDir = tmp.appendingPathComponent("symdir")
            try! FileManager.default.createSymbolicLink(atPath: symDir.path, withDestinationPath: realDir.path)
            expect(why { try AuditLog(path: symDir.appendingPathComponent("audit.jsonl").path) } != nil, "SEC-016: AuditLog refuses symlink parent directory")

            let fifoPath = tmp.appendingPathComponent("audit.fifo").path
            _ = mkfifo(fifoPath, 0o600)
            expect(why { try AuditLog(path: fifoPath) } != nil, "SEC-016: AuditLog refuses FIFO path")

            let nestedLog = tmp.appendingPathComponent("nested/audit.jsonl")
            let log = try! AuditLog(path: nestedLog.path)
            log.record(tool: "type_text", arguments: ["text": "abc"], ok: true, elapsedMs: 5, nested: true)
            let disk = try! String(contentsOf: nestedLog, encoding: .utf8)
            expect(disk.contains("\"nested\":true") && disk.contains("\"text_length\":3") && !disk.contains("\"abc\""),
                   "SEC-016: AuditLog records nested run_batch steps with length-only metadata")
        }
    }
}
