import Foundation
import Network

private final class MockSocket: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data, Error>?
    private var sent: [[String: Any]] = []
    private var closed = false
    private var reads = 0
    var blockSend = false

    func send(_ data: Data) async throws {
        record(data)
        if blockSend { try await Task.sleep(nanoseconds: 5_000_000_000) }
    }
    private func record(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        sent.append(try! JSONSerialization.jsonObject(with: data) as! [String: Any])
    }
    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            reads += 1
            if closed { lock.unlock(); continuation.resume(throwing: CancellationError()) }
            else if !queue.isEmpty { let data = queue.removeFirst(); lock.unlock(); continuation.resume(returning: data) }
            else { precondition(waiter == nil, "concurrent receive"); waiter = continuation; lock.unlock() }
        }
    }
    func emit(_ object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        lock.lock()
        if closed { lock.unlock(); return }
        if let waiter { self.waiter = nil; lock.unlock(); waiter.resume(returning: data) }
        else { queue.append(data); lock.unlock() }
    }
    func close() {
        lock.lock(); closed = true; queue.removeAll(); let waiter = waiter; self.waiter = nil; lock.unlock()
        waiter?.resume(throwing: CancellationError())
    }
    var state: (commands: [[String: Any]], queued: Int, reads: Int, closed: Bool) {
        lock.lock(); defer { lock.unlock() }; return (sent, queue.count, reads, closed)
    }
    var connection: NativeChromeMCP.BrowserWSPool.Connection {
        .init(send: { try await self.send($0) }, receive: { try await self.receive() }, close: { self.close() })
    }
}

private final class MockHTTP: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let mode = request.url!.lastPathComponent
        if mode == "silent" { return }
        let length = mode == "declared-large" ? 8388609 : (mode == "stream-large" ? -1 : 2)
        let headers = length >= 0 ? ["Content-Length": String(length)] : [:]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
            httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        if mode == "stream-large" {
            // Feed an undeclared oversized body to exercise the streaming bound.
            client?.urlProtocol(self, didLoad: Data(repeating: 120, count: 8388609))
        } else if mode != "declared-large" {
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct NativeChromeMCPTests {
    @MainActor static func main() async throws {
        func rejected(_ text: String, _ status: Int) {
            var parser = NativeChromeMCP.HTTPParser()
            guard case .reject(let actual) = parser.append(Data(text.utf8), token: "local-test-token") else {
                preconditionFailure("expected rejection")
            }
            precondition(actual == status && parser.bufferedBytes == 0)
        }
        let header = "POST / HTTP/1.1\r\nAuthorization: Bearer local-test-token\r\nContent-Length: 2\r\n\r\n"
        var parser = NativeChromeMCP.HTTPParser()
        for byte in header.utf8 { guard case .incomplete = parser.append(Data([byte]), token: "local-test-token") else { preconditionFailure("split header") } }
        guard case .incomplete = parser.append(Data("{".utf8), token: "local-test-token") else { preconditionFailure("split body") }
        guard case .request(let request) = parser.append(Data("}".utf8), token: "local-test-token") else { preconditionFailure("missing request") }
        precondition(request.body == Data("{}".utf8) && parser.bufferedBytes == 0)
        rejected("POST / HTTP/1.1\r\nContent-Length: 8388608\r\n\r\n", 401)
        rejected(header.replacingOccurrences(of: "Content-Length: 2", with: "Content-Length: -1"), 400)
        rejected(header.replacingOccurrences(of: "Content-Length: 2", with: "Content-Length: 99999999999999999999999"), 413)
        rejected(header.replacingOccurrences(of: "Content-Length: 2", with: "Content-Length: 8388609"), 413)
        rejected(header.replacingOccurrences(of: "Content-Length: 2", with: "Content-Length: 2\r\nContent-Length: 2"), 400)
        rejected(header.replacingOccurrences(of: "Content-Length: 2", with: "Transfer-Encoding: chunked\r\nContent-Length: 2"), 400)
        rejected(header + "{}x", 400)
        rejected(String(repeating: "x", count: 65537), 431)
        print("PASS HTTP: split input, early auth, length bounds, duplicate headers, transfer encoding, extra body, header limit")

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockHTTP.self]
        for mode in ["small", "declared-large", "stream-large", "silent"] {
            var req = URLRequest(url: URL(string: "https://native-mcp-test.invalid/\(mode)")!)
            req.timeoutInterval = mode == "silent" ? 0.05 : 10
            do {
                let (data, _) = try await NativeChromeMCP.boundedHTTP(req, configuration: config)
                precondition(mode == "small" && data == Data("{}".utf8))
            } catch {
                precondition(mode != "small")
                precondition(error.localizedDescription == (mode == "silent" ? "CDP command timed out" : "CDP request failed"))
            }
        }
        print("PASS HTTP response: small body, declared/undeclared size bounds, total deadline")

        let socket = MockSocket()
        let pool = NativeChromeMCP.BrowserWSPool(connect: { _ in socket.connection })
        let a = Task { try await pool.run(wsURL: "ws://mock", method: "first", params: [:], sessionId: "session", cdpSessionId: "cdp-session") }
        let b = Task { try await pool.run(wsURL: "ws://mock", method: "second", params: [:], sessionId: nil) }
        try await wait { socket.state.commands.count == 2 }
        let commands = socket.state.commands
        for command in commands.reversed() { socket.emit(["id": command["id"]!, "result": ["method": command["method"]!]]) }
        let ar = try await a.value; let br = try await b.value
        precondition(ar["method"] as? String == "first" && br["method"] as? String == "second")
        precondition(commands.contains { command in
            command["sessionId"] as? String == "cdp-session" && command["cdpSessionId"] == nil
        })
        let baseline = socket.state.reads
        for _ in 0..<10000 { socket.emit(["method": "Runtime.consoleAPICalled", "params": ["text": "event"]]) }
        try await wait { socket.state.queued == 0 && socket.state.reads >= baseline + 10000 }
        print("PASS CDP: reverse-order replies, session ID, idle drain of 10000 events, single reader")

        let start = ContinuousClock.now
        let silent = Task { try await pool.run(wsURL: "ws://mock", method: "silent", params: [:], sessionId: nil, timeout: 0.08) }
        let noise = Task {
            for _ in 0..<100 { socket.emit(["method": "event"]); try await Task.sleep(nanoseconds: 2_000_000) }
        }
        do { _ = try await silent.value; preconditionFailure("missing timeout") }
        catch { precondition(error.localizedDescription == "CDP command timed out") }
        noise.cancel()
        precondition(start.duration(to: .now) < .seconds(1) && socket.state.closed)
        let freshSocket = MockSocket()
        var opens = 0
        let reusable = NativeChromeMCP.BrowserWSPool(connect: { _ in
            opens += 1
            return opens == 1 ? socket.connection : freshSocket.connection
        })
        // A closed transport must not prevent the next command from reconnecting.
        do { _ = try await reusable.run(wsURL: "ws://mock", method: "closed", params: [:], sessionId: nil) }
        catch { /* The first transport is already closed. */ }
        let fresh = Task { try await reusable.run(wsURL: "ws://mock", method: "fresh", params: [:], sessionId: nil) }
        try await wait { freshSocket.state.commands.count == 1 }
        freshSocket.emit(["id": freshSocket.state.commands[0]["id"]!, "result": ["ok": true]])
        let freshResult = try await fresh.value
        precondition(freshResult["ok"] as? Bool == true && opens == 2)
        await reusable.close()
        print("PASS CDP: reconnect after transport failure")

        let replacement = MockSocket()
        let reconnect = NativeChromeMCP.BrowserWSPool(connect: { _ in replacement.connection })
        replacement.blockSend = true
        do { _ = try await reconnect.run(wsURL: "ws://mock", method: "blocked-send", params: [:], sessionId: nil, timeout: 0.05); preconditionFailure("send deadline") }
        catch { precondition(error.localizedDescription == "CDP command timed out" && replacement.state.closed) }
        print("PASS CDP: total deadline under event flood and blocked send; disconnect cleanup")

        let cancelledSocket = MockSocket()
        let cancelledPool = NativeChromeMCP.BrowserWSPool(connect: { _ in cancelledSocket.connection })
        let cancelled = Task { try await cancelledPool.run(wsURL: "ws://mock", method: "cancel", params: [:], sessionId: nil) }
        try await wait { cancelledSocket.state.commands.count == 1 }
        cancelled.cancel()
        do { _ = try await cancelled.value; preconditionFailure("missing cancellation") } catch { precondition(error is CancellationError) }
        precondition(cancelledSocket.state.closed)
        await cancelledPool.close(); await pool.close(); await reconnect.close()
        print("PASS CDP: caller cancellation and idempotent close")

        if CommandLine.arguments.contains("--headed") {
            try await verifyHeadedChrome()
        }

        let server = NativeChromeMCP()
        server.start(port: 19327, token: "local-test-token")
        try await wait { server.isRunning }
        var unauthorized = URLRequest(url: URL(string: "http://127.0.0.1:19327/")!)
        unauthorized.httpMethod = "POST"
        unauthorized.httpBody = Data("{}".utf8)
        let (_, unauthorizedResponse) = try await URLSession.shared.data(for: unauthorized)
        precondition((unauthorizedResponse as? HTTPURLResponse)?.statusCode == 401)
        var initialize = unauthorized
        initialize.setValue("Bearer local-test-token", forHTTPHeaderField: "Authorization")
        initialize.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8)
        let (_, initializeResponse) = try await URLSession.shared.data(for: initialize)
        precondition((initializeResponse as? HTTPURLResponse)?.statusCode == 200)
        let slow = NWConnection(host: "127.0.0.1", port: 19327, using: .tcp)
        slow.start(queue: .global())
        slow.send(content: Data("POST / HTTP/1.1\r\nX-Slow:".utf8), completion: .contentProcessed { _ in })
        let slowStart = ContinuousClock.now
        let slowClosed: Bool = await withCheckedContinuation { continuation in
            slow.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, complete, error in
                continuation.resume(returning: complete || error != nil)
            }
        }
        precondition(slowClosed && slowStart.duration(to: .now) < .seconds(12))
        slow.cancel()
        server.stop(killChrome: false)
        print("PASS HTTP listener: slow incomplete header closed by total read deadline")
        print("PASS HTTP listener: real loopback unauthorized and initialize requests; stop cleanup")
    }

    @MainActor private static func verifyHeadedChrome() async throws {
        let chrome = Process()
        chrome.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent("luan-native-cdp-\(UUID())")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        chrome.arguments = ["--remote-debugging-port=19236", "--user-data-dir=\(profile.path)",
                            "--no-first-run", "--no-default-browser-check", "about:blank"]
        chrome.standardOutput = FileHandle.nullDevice
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()
        defer {
            if chrome.isRunning { chrome.terminate(); chrome.waitUntilExit() }
            try? FileManager.default.removeItem(at: profile)
        }
        var version: [String: Any]?
        for _ in 0..<60 {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:19236/json/version")!)
            req.timeoutInterval = 0.5
            if let result = try? await NativeChromeMCP.boundedHTTP(req),
               let object = try? JSONSerialization.jsonObject(with: result.0) as? [String: Any] {
                version = object; break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let ws = version?["webSocketDebuggerUrl"] as? String else { preconditionFailure("headed Chrome unavailable") }
        let pool = NativeChromeMCP.BrowserWSPool()
        let first = Task { try await pool.run(wsURL: ws, method: "Browser.getVersion", params: [:], sessionId: nil) }
        let second = Task { try await pool.run(wsURL: ws, method: "Target.getTargets", params: [:], sessionId: nil) }
        let v = try await first.value; let targets = try await second.value
        precondition(v["product"] != nil && targets["targetInfos"] != nil)
        _ = try await pool.run(wsURL: ws, method: "Target.setDiscoverTargets", params: ["discover": true], sessionId: nil)
        let target = try await pool.run(wsURL: ws, method: "Target.createTarget", params: ["url": "about:blank"], sessionId: nil)
        if let id = target["targetId"] as? String {
            _ = try await pool.run(wsURL: ws, method: "Target.closeTarget", params: ["targetId": id], sessionId: nil)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let afterIdle = try await pool.run(wsURL: ws, method: "Browser.getVersion", params: [:], sessionId: nil)
        precondition(afterIdle["product"] != nil)
        await pool.close()
        print("PASS headed Chrome: concurrent commands, idle target events, post-idle reply, isolated cleanup")
    }

    private static func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate() {
            precondition(ContinuousClock.now < deadline, "test condition timed out")
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}
