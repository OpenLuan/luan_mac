import Foundation
import Network
import Combine

/// Native Chrome MCP server, implemented in Swift.
///
/// Serves an MCP endpoint (JSON-RPC 2.0 over HTTP POST) on 127.0.0.1 that is
/// backed by Chrome DevTools (CDP). It is owned by the app process — not by
/// the Lua service — so it stays alive for the lifetime of the app regardless
/// of Lua start/stop cycles.
///
/// The builtin `chrome-devtools` MCP entry forwards to this endpoint (see
/// agent_tools_mcp.lua) when `NATIVE_CHROME_MCP_ENABLED=1`, so agents share
/// the same app-managed Chrome session.
@MainActor
final class NativeChromeMCP: ObservableObject {
    static let defaultPort = 9323
    static let chromeDebugPort = 9222

    @Published private(set) var isRunning = false
    @Published private(set) var currentPort = 0
    @Published private(set) var lastError: String?

    /// Whether the app-managed Chrome should be killed when the app quits.
    /// Mirrors AppSettings.terminateChromeOnQuit (synced by the UI); the
    /// lifecycle delegate reads this in `applicationWillTerminate`. Defaults to
    /// true — keep the old behavior unless the user opts out.
    var terminateChromeOnQuit = true

    private var listener: NWListener?
    private var chromeProcess: Process?
    private let browserWS = BrowserWSPool()
    /// Bearer token required on every MCP request (ephemeral, per app session).
    private var token: String = ""

    private let debugEndpoint = URL(string: "http://127.0.0.1:\(NativeChromeMCP.chromeDebugPort)")!

    private static let logFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private func log(_ msg: String) {
        print("[NativeChromeMCP] \(Self.logFormatter.string(from: Date())) \(msg)")
    }

    // MARK: - Lifecycle

    /// Start (or restart on a different port) the loopback MCP listener.
    /// Requests must carry `Authorization: Bearer <token>`.
    func start(port: Int, token: String) {
        let clamped = min(max(port, 1024), 65535)
        guard !token.isEmpty else {
            lastError = "MCP requires an auth token"
            log("start aborted: empty token")
            return
        }
        // Idempotent: a listener already exists for this port+token (even if
        // it has not reached .ready yet) — keep it. Without this, a second
        // start() cancels the pending listener and immediately re-binds the
        // same port, racing the asynchronous port release ("Address already
        // in use", errno 48).
        if listener != nil && currentPort == clamped && self.token == token { return }
        // Restarting the listener (for example after a port change) must not
        // tear down the long-lived app-managed Chrome session.
        stop(killChrome: false)
        self.token = token

        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamped)) else {
            lastError = "invalid MCP port: \(clamped)"
            log("start aborted: invalid port \(clamped)")
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // Loopback-only listener: requiredLocalEndpoint pins host+port (do NOT
        // also pass `on:` to NWListener — combining both yields EINVAL).
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)

        guard let listener = try? NWListener(using: params) else {
            lastError = "failed to create MCP listener on port \(clamped)"
            log("start aborted: NWListener create failed on port \(clamped)")
            return
        }
        log("start: creating listener on port \(clamped)")
        currentPort = clamped
        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .main)
            Task { @MainActor in
                self?.log("newConnection accepted")
                self?.accept(conn)
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                self.log("listener state: \(state)")
                switch state {
                case .ready:
                    self.isRunning = true
                    self.lastError = nil
                    self.log("listener ready on port \(clamped)")
                case .failed(let err):
                    self.isRunning = false
                    self.currentPort = 0
                    self.lastError = "MCP listener failed: \(err.localizedDescription)"
                    self.listener = nil
                    self.log("listener failed: \(err.localizedDescription) — port \(clamped) may be in use by another process")
                default:
                    break
                }
            }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    func stop(killChrome: Bool = true) {
        listener?.cancel()
        listener = nil
        for entry in incoming.values {
            entry.1.cancel()
            entry.0.cancel()
        }
        incoming.removeAll()
        if killChrome {
            Task { await browserWS.close() }
        }
        isRunning = false
        currentPort = 0
        if killChrome {
            terminateChrome()
        }
        log("stopped")
    }

    /// Terminate the Chrome instance this manager spawned itself (app-managed,
    /// dedicated `--user-data-dir` profile). A Chrome already listening on the
    /// debug port before us (reused, `chromeProcess == nil`) is left alone —
    /// it belongs to the user / other tooling, not to us. Mirrors the Lua CDP
    /// client, whose `launch_chrome` child dies with the Lua service.
    private func terminateChrome() {
        guard let proc = chromeProcess else { return }
        chromeProcess = nil
        if proc.isRunning {
            log("terminating app-managed chrome pid \(proc.processIdentifier)")
            proc.terminate() // SIGTERM; Chrome exits on it
        }
    }

    /// Open `urlString` in Chrome: activate an existing same-origin tab, reuse
    /// a blank startup tab, or create a new one. Used by the SwiftUI "Open in
    /// Browser" action.
    @discardableResult
    func open(urlString: String) async -> Bool {
        log("open(origin: \(originOf(urlString)))")
        do {
            try await ensureChrome()
            let origin = originOf(urlString)
            let pages = try await fetchPages()
            if let existing = pages.first(where: { originOf($0["url"] as? String ?? "") == origin }),
               let id = existing["id"] as? String {
                _ = try await cdpPut("json/activate/\(id)")
                log("open: activated existing tab \(id)")
                return true
            }
            // A fresh Chrome creates a blank startup tab. Navigate that tab
            // instead of creating a second one; this also keeps sensitive URLs
            // (such as registration links) out of Chrome's process arguments.
            if let blank = pages.first(where: { Self.isBlankPage($0) }),
               let ws = blank["webSocketDebuggerUrl"] as? String {
                _ = try await wsCommand(wsURL: ws, method: "Page.navigate", params: ["url": urlString])
                log("open: navigated blank tab to target")
                return true
            }
            let created = try await cdpCreatePage(urlString)
            log("open: created new tab \(created.targetID)")
            return true
        } catch {
            lastError = String(describing: error)
            log("open FAILED: \(error)")
            return false
        }
    }

    /// A startup/new-tab page with no real content — safe to navigate instead
    /// of creating another tab.
    private static func isBlankPage(_ entry: [String: Any]) -> Bool {
        let u = (entry["url"] as? String) ?? ""
        return u.isEmpty
            || u == "about:blank"
            || u == "chrome://newtab/"
            || u.hasPrefix("chrome://newtab")
            || u == "chrome://new-tab-page/"
    }

    // MARK: - HTTP plumbing

    private var incoming: [UUID: (NWConnection, Task<Void, Never>)] = [:]
    static let maximumIncomingConnections = 32
    static let requestReadTimeout: Double = 10

    private func accept(_ conn: NWConnection) {
        guard incoming.count < Self.maximumIncomingConnections else {
            conn.cancel()
            return
        }
        let id = UUID()
        var parser = HTTPParser()
        let deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(Self.requestReadTimeout * 1_000_000_000)) }
            catch { return }
            guard let self, let entry = self.incoming.removeValue(forKey: id) else { return }
            entry.0.cancel()
        }
        incoming[id] = (conn, deadline)
        func finish() {
            incoming.removeValue(forKey: id)?.1.cancel()
        }
        func pump() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                Task { @MainActor in
                    guard let self else { conn.cancel(); return }
                    guard self.incoming[id] != nil else { conn.cancel(); return }
                    switch parser.append(data ?? Data(), token: self.token) {
                    case .request(let request):
                        finish()
                        self.process(conn, request)
                    case .reject(let status):
                        finish()
                        self.reply(conn, status: status, body: nil)
                    case .incomplete:
                        if error != nil || isComplete {
                            finish()
                            conn.cancel()
                        } else {
                            pump()
                        }
                    }
                }
            }
        }
        pump()
    }

    private func process(_ conn: NWConnection, _ req: HTTPRequest) {
        let authPresent = req.headers["authorization"]?.hasPrefix("Bearer ") ?? false
        log("process: method=\(req.method) auth=\(authPresent ? "present" : "missing")")
        guard req.method == "POST" else {
            reply(conn, status: 405, body: nil)
            return
        }
        // Bearer auth: only the app (and the Lua service it started, which
        // receives the token via env) can call this endpoint.
        guard req.headers["authorization"] == "Bearer \(token)" else {
            reply(conn, status: 401, body: Data(#"{"error":"unauthorized"}"#.utf8))
            return
        }
        guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] else {
            reply(conn, status: 400, body: Data(#"{"error":"invalid JSON body"}"#.utf8))
            return
        }
        Task {
            let (status, body) = await handleRequest(obj)
            reply(conn, status: status, body: body)
        }
    }

    private func reply(_ conn: NWConnection, status: Int, body: Data?) {
        let body = body ?? Data()
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        log("reply: status=\(status) bytes=\(out.count)")
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    struct HTTPRequest {
        let method: String
        let headers: [String: String]
        let body: Data
    }

    /// Incremental, bounded parser. Authenticate once headers are complete,
    /// before accepting the body. This endpoint does not support pipelining.
    struct HTTPParser {
        static let maximumHeaderBytes = 64 * 1024
        static let maximumBodyBytes = 8 * 1024 * 1024
        enum Result {
            case incomplete, reject(Int), request(HTTPRequest)
        }
        private var buffer = Data()
        private var head: (method: String, headers: [String: String], length: Int)?
        private var terminal = false
        var bufferedBytes: Int { buffer.count }

        private mutating func reject(_ status: Int) -> Result {
            terminal = true
            buffer.removeAll(keepingCapacity: false)
            head = nil
            return .reject(status)
        }

        mutating func append(_ data: Data, token: String) -> Result {
            guard !terminal else { return .reject(400) }
            let limit = head == nil ? Self.maximumHeaderBytes + Self.maximumBodyBytes
                                    : Self.maximumBodyBytes
            guard data.count <= limit - buffer.count else { return reject(413) }
            buffer.append(data)
            if head == nil {
                guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                    return buffer.count > Self.maximumHeaderBytes ? reject(431) : .incomplete
                }
                guard end.upperBound <= Self.maximumHeaderBytes else { return reject(431) }
                guard let text = String(data: buffer[..<end.lowerBound], encoding: .utf8) else {
                    return reject(400)
                }
                let lines = text.components(separatedBy: "\r\n")
                let parts = (lines.first ?? "").split(separator: " ")
                guard parts.count == 3, parts[2] == "HTTP/1.1" else { return reject(400) }
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { return reject(400) }
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    guard !key.isEmpty, headers[key] == nil else { return reject(400) }
                    headers[key] = value
                }
                guard parts[0] == "POST" else { return reject(405) }
                guard !token.isEmpty, headers["authorization"] == "Bearer \(token)" else { return reject(401) }
                guard headers["transfer-encoding"] == nil,
                      let rawLength = headers["content-length"], !rawLength.isEmpty,
                      rawLength.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return reject(400) }
                guard let length = Int(rawLength), length <= Self.maximumBodyBytes else { return reject(413) }
                head = (String(parts[0]), headers, length)
                buffer.removeSubrange(..<end.upperBound)
            }
            guard let head else { return reject(400) }
            guard buffer.count <= head.length else { return reject(400) }
            guard buffer.count == head.length else { return .incomplete }
            let request = HTTPRequest(method: head.method, headers: head.headers, body: buffer)
            buffer = Data()
            self.head = nil
            terminal = true
            return .request(request)
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        default: return "Error"
        }
    }

    // MARK: - JSON-RPC dispatch

    private func handleRequest(_ request: [String: Any]) async -> (status: Int, body: Data?) {
        guard let method = request["method"] as? String else {
            return (400, jsonData(["jsonrpc": "2.0", "id": request["id"] ?? NSNull(),
                                   "error": ["code": -32600, "message": "Invalid Request"]]))
        }
        let id = request["id"] ?? NSNull()
        let params = (request["params"] as? [String: Any]) ?? [:]

        switch method {
        case "initialize":
            return (200, jsonData(["jsonrpc": "2.0", "id": id, "result": [
                "protocolVersion": "2024-11-05",
                "capabilities": [String: Any](),
                "serverInfo": ["name": "native-chrome-mcp", "version": "1.0.0"],
            ]]))
        case "notifications/initialized":
            return (204, nil)
        case "ping":
            return (200, jsonData(["jsonrpc": "2.0", "id": id, "result": [String: Any]()]))
        case "tools/list":
            return (200, jsonData(["jsonrpc": "2.0", "id": id, "result": ["tools": Self.tools]]))
        case "tools/call":
            guard let name = params["name"] as? String else {
                return (200, jsonData(["jsonrpc": "2.0", "id": id,
                                       "error": ["code": -32602, "message": "name required"]]))
            }
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            let result = await callTool(name, args)
            return (200, jsonData(["jsonrpc": "2.0", "id": id, "result": result]))
        default:
            return (200, jsonData(["jsonrpc": "2.0", "id": id,
                                   "error": ["code": -32601, "message": "Method not found: \(method)"]]))
        }
    }

    private func jsonData(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    // MARK: - Tools
    //
    // Only the generic CDP passthrough tools are exposed. The full 50-tool
    // Lua client (mcp_client_chrome_devtools + native_chrome_backend) is the
    // single consumer and implements all convenience operations (version,
    // new_page, navigate, evaluate, ...) on top of these three primitives.
    // NativeChromeMCP's own job is long-lived Chrome management, not a
    // convenience API surface.

    private static let tools: [[String: Any]] = [
        ["name": "page_command",
         "description": "Send an arbitrary CDP command to a page target (Page.*, DOM.*, Runtime.*, Network.*, ...).",
         "inputSchema": ["type": "object",
                         "properties": [
                            "id": ["type": "string", "description": "targetId"],
                            "method": ["type": "string", "description": "CDP method, e.g. Page.captureScreenshot"],
                            "params": ["type": "object", "description": "CDP method params"],
                            "sessionId": ["type": "string", "description": "persistent connection routing session id"],
                            "cdpSessionId": ["type": "string", "description": "CDP top-level session id"]],
                         "required": ["id", "method"]]],
        ["name": "browser_command",
         "description": "Send an arbitrary CDP command to the browser target (Target.*, Extensions.*, ...).",
         "inputSchema": ["type": "object",
                         "properties": [
                            "method": ["type": "string", "description": "CDP method, e.g. Target.createTarget"],
                            "params": ["type": "object", "description": "CDP method params"],
                            "sessionId": ["type": "string", "description": "persistent connection routing session id"],
                            "cdpSessionId": ["type": "string", "description": "CDP top-level session id"]],
                         "required": ["method"]]],
        ["name": "http_command",
         "description": "Call a Chrome DevTools HTTP endpoint: GET /json/version, GET /json/list, PUT /json/new?url=..., PUT /json/activate/{id}, PUT /json/close/{id}.",
         "inputSchema": ["type": "object",
                         "properties": [
                            "method": ["type": "string", "description": "GET or PUT"],
                            "path": ["type": "string", "description": "endpoint path, e.g. /json/list"]],
                         "required": ["path"]]],
    ]

    private func callTool(_ name: String, _ arguments: [String: Any]) async -> [String: Any] {
        do {
            switch name {
            case "page_command":
                try await ensureChrome()
                guard let id = arguments["id"] as? String,
                      let method = arguments["method"] as? String else {
                    return toolError("id (targetId) and method required")
                }
                guard let page = try await findPage(id), let ws = page["webSocketDebuggerUrl"] as? String else {
                    return toolError("page not found: \(id)")
                }
                let params = (arguments["params"] as? [String: Any]) ?? [:]
                let sessionId = arguments["sessionId"] as? String
                let cdpSessionId = arguments["cdpSessionId"] as? String
                let r = try await wsCommand(wsURL: ws, method: method, params: params,
                                            sessionId: sessionId, cdpSessionId: cdpSessionId)
                return toolResult(r)
            case "browser_command":
                try await ensureChrome()
                guard let method = arguments["method"] as? String else {
                    return toolError("method required")
                }
                let ws = try await browserWSURL()
                let params = (arguments["params"] as? [String: Any]) ?? [:]
                let sessionId = arguments["sessionId"] as? String
                let cdpSessionId = arguments["cdpSessionId"] as? String
                let r = try await browserWS.run(wsURL: ws, method: method, params: params,
                                                 sessionId: sessionId, cdpSessionId: cdpSessionId)
                return toolResult(r)
            case "http_command":
                try await ensureChrome()
                guard let path = arguments["path"] as? String, !path.isEmpty else {
                    return toolError("path required")
                }
                let httpMethod = (arguments["method"] as? String) ?? "GET"
                let r = try await cdpHTTP(method: httpMethod, path: path)
                return toolResult(r)
            default:
                return toolError("unknown tool: \(name)")
            }
        } catch {
            return toolError(String(describing: error))
        }
    }

    private func toolResult(_ value: Any) -> [String: Any] {
        let text = (try? String(data: JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
                                encoding: .utf8)) ?? "{}"
        return ["content": [["type": "text", "text": text]]]
    }

    private func toolError(_ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": message]], "isError": true]
    }

    // MARK: - Chrome (CDP)

    private enum ChromeError: LocalizedError {
        case unreachable, noExecutable, invalidTarget, cdpFailed, wsFailed, timeout, cdpError(String)
        var errorDescription: String? {
            switch self {
            case .unreachable: return NSLocalizedString("native.chrome.unreachable", value: "Chrome DevTools endpoint unreachable", comment: "CDP transport error")
            case .noExecutable: return NSLocalizedString("native.chrome.noExecutable", value: "Chrome executable not found", comment: "CDP transport error")
            case .invalidTarget: return NSLocalizedString("native.chrome.invalidTarget", value: "invalid CDP target", comment: "CDP transport error")
            case .cdpFailed: return NSLocalizedString("native.chrome.cdpFailed", value: "CDP request failed", comment: "CDP transport error")
            case .wsFailed: return NSLocalizedString("native.chrome.wsFailed", value: "CDP WebSocket failed", comment: "CDP transport error")
            case .timeout: return NSLocalizedString("native.chrome.timeout", value: "CDP command timed out", comment: "CDP transport error")
            case .cdpError(let m): return m
            }
        }
    }

    /// One continuous reader owns each browser socket, including while idle.
    /// Replies are dispatched by ID; events are discarded without retaining history.
    actor BrowserWSPool {
        struct Connection {
            let send: (Data) async throws -> Void
            let receive: () async throws -> Data
            let close: () -> Void
        }

        private struct Pending {
            let continuation: CheckedContinuation<[String: Any], Error>
            let deadline: Task<Void, Never>
            var sender: Task<Void, Never>?
        }

        private let connect: (String) throws -> Connection
        private var connection: Connection?
        private var reader: Task<Void, Never>?
        private var generation = UUID()
        private var wsURL = ""
        private var nextID = 0
        private var pending: [Int: Pending] = [:]
        static let maximumMessageBytes = 64 * 1024 * 1024
        static let maximumPendingCommands = 64

        init(connect: @escaping (String) throws -> Connection = BrowserWSPool.open) {
            self.connect = connect
        }

        deinit {
            reader?.cancel()
            connection?.close()
        }
        private static func open(_ wsURL: String) throws -> Connection {
            guard let url = URL(string: wsURL),
                  ["ws", "wss"].contains(url.scheme?.lowercased() ?? "") else {
                throw ChromeError.invalidTarget
            }
            let socket = URLSession.shared.webSocketTask(with: url)
            socket.maximumMessageSize = maximumMessageBytes
            socket.resume()
            return Connection(send: { data in
                try await socket.send(.string(String(decoding: data, as: UTF8.self)))
            }, receive: {
                switch try await socket.receive() {
                case .string(let text): return Data(text.utf8)
                case .data(let data): return data
                @unknown default: throw ChromeError.wsFailed
                }
            }, close: { socket.cancel(with: .goingAway, reason: nil) })
        }

        func close() {
            drop(ChromeError.wsFailed)
        }

        private func drop(_ error: Error) {
            generation = UUID()
            reader?.cancel()
            reader = nil
            connection?.close()
            connection = nil
            wsURL = ""
            let waiting = pending
            pending.removeAll()
            for entry in waiting.values {
                entry.deadline.cancel()
                entry.sender?.cancel()
                entry.continuation.resume(throwing: error)
            }
        }

        private func received(_ data: Data, generation: UUID) {
            guard self.generation == generation else { return }
            guard data.count <= Self.maximumMessageBytes else {
                drop(ChromeError.wsFailed)
                return
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? Int,
                  let entry = pending.removeValue(forKey: id) else { return }
            entry.deadline.cancel()
            if let error = obj["error"] as? [String: Any] {
                entry.continuation.resume(throwing: ChromeError.cdpError(
                    (error["message"] as? String) ?? "CDP error"))
            } else {
                entry.continuation.resume(returning: (obj["result"] as? [String: Any]) ?? [:])
            }
        }

        private func sendFailed(_ id: Int, generation: UUID) {
            guard self.generation == generation, pending[id] != nil else { return }
            drop(ChromeError.wsFailed)
        }

        private func failed(_ generation: UUID) {
            guard self.generation == generation else { return }
            drop(ChromeError.wsFailed)
        }

        private func expired(_ id: Int, generation: UUID) {
            guard self.generation == generation, pending[id] != nil else { return }
            // A timed-out command may have changed CDP session state. Reconnect
            // rather than let its late response or session leak into later calls.
            drop(ChromeError.timeout)
        }

        private func cancelled(_ id: Int, generation: UUID) {
            guard self.generation == generation, pending[id] != nil else { return }
            drop(CancellationError())
        }

        func run(wsURL: String, method: String, params: [String: Any],
                 sessionId: String?, cdpSessionId: String? = nil, timeout: Double = 20) async throws -> [String: Any] {
            let clock = ContinuousClock()
            guard timeout.isFinite, timeout > 0, timeout <= 3600 else { throw ChromeError.timeout }
            let deadline = clock.now.advanced(by: .seconds(timeout))
            try Task.checkCancellation()
            guard pending.count < Self.maximumPendingCommands else { throw ChromeError.wsFailed }
            if connection == nil || self.wsURL != wsURL {
                drop(ChromeError.wsFailed)
                let newConnection = try connect(wsURL)
                connection = newConnection
                self.wsURL = wsURL
                let currentGeneration = generation
                reader = Task { [weak self] in
                    do {
                        while !Task.isCancelled {
                            let data = try await newConnection.receive()
                            await self?.received(data, generation: currentGeneration)
                        }
                    } catch {
                        await self?.failed(currentGeneration)
                    }
                }
            }
            guard let connection else { throw ChromeError.wsFailed }
            nextID += 1
            let id = nextID
            let currentGeneration = generation
            var payload: [String: Any] = ["id": id, "method": method, "params": params]
            if let cdpSessionId, !cdpSessionId.isEmpty { payload["sessionId"] = cdpSessionId }
            let data = try JSONSerialization.data(withJSONObject: payload)
            guard clock.now < deadline else {
                drop(ChromeError.timeout)
                throw ChromeError.timeout
            }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let timer = Task { [weak self] in
                        do {
                            try await clock.sleep(until: deadline)
                            await self?.expired(id, generation: currentGeneration)
                        } catch { /* Cancelled after response or disconnect. */ }
                    }
                    pending[id] = Pending(continuation: continuation, deadline: timer)
                    pending[id]?.sender = Task { [weak self] in
                        do { try await connection.send(data) }
                        catch { await self?.sendFailed(id, generation: currentGeneration) }
                    }
                    if Task.isCancelled { cancelled(id, generation: currentGeneration) }
                }
            } onCancel: {
                Task { await self.cancelled(id, generation: currentGeneration) }
            }
        }
    }

    private var chromeExecutableURL: URL? {
        let candidates = [
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
            "/Applications/Chromium.app/Contents/MacOS/Chromium",
            "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    private var chromeDataDir: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/luan-chrome-devtools/profile").path
    }

    /// Make sure Chrome is listening on the debug port; launch it if needed.
    private func ensureChrome() async throws {
        if (try? await cdpGet("json/version") as? [String: Any]) != nil { return }
        guard let exe = chromeExecutableURL else { throw ChromeError.noExecutable }
        try FileManager.default.createDirectory(atPath: chromeDataDir, withIntermediateDirectories: true)
        let proc = Process()
        proc.executableURL = exe
        proc.arguments = [
            "--remote-debugging-port=\(NativeChromeMCP.chromeDebugPort)",
            "--user-data-dir=\(chromeDataDir)",
            "--hide-crash-restore-bubble",
            "--no-first-run",
            "--no-default-browser-check",
        ]
        proc.terminationHandler = { [weak self] p in
            Task { @MainActor in
                if self?.chromeProcess === p { self?.chromeProcess = nil }
            }
        }
        try proc.run()
        chromeProcess = proc
        for _ in 0..<60 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if (try? await cdpGet("json/version") as? [String: Any]) != nil { return }
        }
        throw ChromeError.unreachable
    }

    private func fetchPages() async throws -> [[String: Any]] {
        let list = try await cdpGet("json/list")
        guard let arr = list as? [[String: Any]] else { return [] }
        return arr.filter { ($0["type"] as? String) == "page" }
    }

    private func findPage(_ id: String) async throws -> [String: Any]? {
        let pages = try await fetchPages()
        return pages.first { ($0["id"] as? String) == id }
    }

    private struct CreatedPage {
        let targetID: String
        let url: String
    }

    nonisolated static let maximumCDPHTTPResponseBytes = 8 * 1024 * 1024

    /// Delegate-based accumulation enforces limits before copying each chunk.
    /// A lock arbitrates completion, timeout and transport cancellation exactly once.
    private final class HTTPReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var response: URLResponse?
        private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        private var finished = false
        private var timer: Task<Void, Never>?

        func installTimer(_ timer: Task<Void, Never>) {
            lock.lock()
            if finished { lock.unlock(); timer.cancel() }
            else { self.timer = timer; lock.unlock() }
        }

        func install(_ continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }

        func finish(_ error: Error?) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let continuation = continuation
            self.continuation = nil
            let result = data
            data = Data()
            let response = response
            self.response = nil
            let timer = timer
            self.timer = nil
            lock.unlock()
            timer?.cancel()
            if let error { continuation?.resume(throwing: error) }
            else if let response { continuation?.resume(returning: (result, response)) }
            else { continuation?.resume(throwing: ChromeError.cdpFailed) }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            lock.lock()
            let allowed = !finished && response.expectedContentLength <= Int64(maximumCDPHTTPResponseBytes)
            if allowed { self.response = response }
            lock.unlock()
            completionHandler(allowed ? .allow : .cancel)
            if !allowed { finish(ChromeError.cdpFailed); session.invalidateAndCancel() }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            guard chunk.count <= maximumCDPHTTPResponseBytes - data.count else {
                lock.unlock()
                finish(ChromeError.cdpFailed)
                session.invalidateAndCancel()
                return
            }
            data.append(chunk)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(error)
        }
    }

    static func boundedHTTP(_ request: URLRequest,
                            configuration: URLSessionConfiguration = .ephemeral) async throws -> (Data, URLResponse) {
        let reader = HTTPReader()
        let session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(request.timeoutInterval))
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reader.install(continuation)
                let timer = Task {
                    do { try await clock.sleep(until: deadline) }
                    catch { return }
                    reader.finish(ChromeError.timeout)
                    session.invalidateAndCancel()
                }
                let task = session.dataTask(with: request)
                reader.installTimer(timer)
                if Task.isCancelled {
                    reader.finish(CancellationError())
                    timer.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            reader.finish(CancellationError())
            session.invalidateAndCancel()
        }
    }

    private func cdpCreatePage(_ url: String) async throws -> CreatedPage {
        var comps = URLComponents(url: debugEndpoint, resolvingAgainstBaseURL: false)!
        comps.path = "/json/new"
        comps.query = url
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "PUT"
        req.timeoutInterval = 10
        let (data, resp) = try await Self.boundedHTTP(req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["id"] as? String
        else { throw ChromeError.cdpFailed }
        return CreatedPage(targetID: id, url: (obj["url"] as? String) ?? url)
    }

    private func cdpGet(_ path: String) async throws -> Any {
        var req = URLRequest(url: debugEndpoint.appendingPathComponent(path))
        req.timeoutInterval = 10
        let (data, resp) = try await Self.boundedHTTP(req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { throw ChromeError.unreachable }
        return try JSONSerialization.jsonObject(with: data)
    }

    private func cdpPut(_ path: String) async throws -> Any {
        var req = URLRequest(url: debugEndpoint.appendingPathComponent(path))
        req.httpMethod = "PUT"
        req.timeoutInterval = 10
        let (data, resp) = try await Self.boundedHTTP(req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { throw ChromeError.cdpFailed }
        return try JSONSerialization.jsonObject(with: data)
    }

    /// Generic CDP HTTP endpoint call (GET/PUT). Returns the decoded JSON.
    private func cdpHTTP(method: String, path: String) async throws -> Any {
        // /json/new takes the URL as a query param on the raw path (may already
        // contain '?'), so build the request URL without percent-encoding the query.
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = NativeChromeMCP.chromeDebugPort
        if let qIdx = path.firstIndex(of: "?") {
            comps.path = String(path[..<qIdx])
            comps.query = String(path[path.index(after: qIdx)...])
        } else {
            comps.path = path
        }
        guard let url = comps.url else { throw ChromeError.invalidTarget }
        var req = URLRequest(url: url)
        req.httpMethod = method.uppercased()
        req.timeoutInterval = 15
        let (data, resp) = try await Self.boundedHTTP(req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { throw ChromeError.cdpFailed }
        return try JSONSerialization.jsonObject(with: data)
    }

    /// Browser-level WebSocket URL from /json/version.
    private func browserWSURL() async throws -> String {
        let v = try await cdpGet("json/version")
        guard let obj = v as? [String: Any], let ws = obj["webSocketDebuggerUrl"] as? String, !ws.isEmpty else {
            throw ChromeError.invalidTarget
        }
        return ws
    }

    /// Send one CDP command over WebSocket and wait for its matching reply.
    /// CDP speaks JSON **text** frames (binary frames are ignored by Chrome),
    /// so both send and receive use text; binary frames are also accepted on
    /// receive for robustness.
    private func wsCommand(wsURL: String, method: String, params: [String: Any],
                           sessionId: String? = nil, cdpSessionId: String? = nil) async throws -> [String: Any] {
        let pool = BrowserWSPool()
        do {
            let result = try await pool.run(wsURL: wsURL, method: method, params: params,
                                            sessionId: sessionId, cdpSessionId: cdpSessionId)
            await pool.close()
            return result
        } catch {
            await pool.close()
            throw error
        }
    }


    private func originOf(_ urlString: String) -> String {
        guard let u = URL(string: urlString), let scheme = u.scheme, let host = u.host else {
            return urlString
        }
        let defaultPort = scheme == "https" ? 443 : (scheme == "http" ? 80 : nil)
        let port: String
        if let p = u.port, p != defaultPort {
            port = ":\(p)"
        } else {
            port = ""
        }
        return scheme + "://" + host + port
    }
}
