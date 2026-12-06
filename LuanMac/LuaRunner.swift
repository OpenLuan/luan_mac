import Foundation
import Darwin
import CoreFoundation
#if !CHILD_OUTPUT_TEST
import Combine
#endif

// One serial reader per pipe. Decode complete lines rather than arbitrary reads,
// and bound both an unterminated line and the post-exit drain.
final class ChildOutputStream: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "luan.child-output")
    private let source: DispatchSourceRead
    private let receive: @Sendable (String) -> Void
    private let finishLock = NSLock()
    private var finishScheduled = false
    private var finishCompleted = false
    private var finishCompletions: [@Sendable () -> Void] = []
    private var pending = Data()
    private var closed = false
    private let lineLimit = 65536

    init(handle: FileHandle, receive: @escaping @Sendable (String) -> Void) {
        self.handle = handle
        self.receive = receive
        let fd = handle.fileDescriptor
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        source.setCancelHandler { try? handle.close() }
        source.resume()
    }

    private func emit(_ count: Int) {
        guard count > 0 else { return }
        let text = String(decoding: pending.prefix(count), as: UTF8.self)
        pending.removeFirst(count)
        receive(text)
    }

    private func accept(_ data: Data) {
        pending.append(data)
        while let end = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            emit(pending.distance(from: pending.startIndex, to: end) + 1)
        }
        if pending.count > lineLimit {
            // Do not cut inside a UTF-8 scalar at the bounded-line boundary.
            var end = lineLimit
            while end > lineLimit - 4 && end < pending.count
                && pending[pending.index(pending.startIndex, offsetBy: end)] & 0xC0 == 0x80 { end -= 1 }
            emit(end)
        }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        source.cancel()
        emit(pending.count)
    }

    private func readAvailable(deadline: UInt64? = nil) {
        guard !closed else { return }
        var bytes = [UInt8](repeating: 0, count: 8192)
        // Yield under continuous output so finish() can acquire the queue.
        for _ in 0..<32 {
            if let deadline, DispatchTime.now().uptimeNanoseconds >= deadline { return }
            var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, 0)
            if ready == 0 { return }
            if ready < 0 {
                if errno == EINTR { continue }
                close()
                return
            }
            if descriptor.revents & Int16(POLLNVAL) != 0 { close(); return }
            let count = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(handle.fileDescriptor, buffer.baseAddress, buffer.count)
            }
            if count > 0 { accept(Data(bytes.prefix(count))); continue }
            if count == 0 { close(); return }
            if errno == EINTR { continue }
            if errno != EAGAIN && errno != EWOULDBLOCK { close() }
            return
        }
    }

    // Descendants may inherit a writer. Never wait indefinitely for their EOF.
    // Draining and callbacks run on the reader queue; callers never block on it.
    func finish(timeout: TimeInterval = 0.25, completion: (@Sendable () -> Void)? = nil) {
        finishLock.lock()
        if finishCompleted {
            finishLock.unlock()
            completion?()
            return
        }
        if let completion { finishCompletions.append(completion) }
        guard !finishScheduled else { finishLock.unlock(); return }
        finishScheduled = true
        finishLock.unlock()

        let boundedTimeout = max(0, min(timeout, 1.0))
        let deadline = DispatchTime.now().uptimeNanoseconds
            &+ UInt64(boundedTimeout * 1_000_000_000)
        queue.async { [self] in
            while !closed {
                readAvailable(deadline: deadline)
                if closed || DispatchTime.now().uptimeNanoseconds >= deadline { break }
                var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                _ = Darwin.poll(&descriptor, 1, 5)
            }
            close()
            finishLock.lock()
            finishCompleted = true
            let completions = finishCompletions
            finishCompletions.removeAll(keepingCapacity: false)
            finishLock.unlock()
            completions.forEach { $0() }
        }
    }
}

#if !CHILD_OUTPUT_TEST

private enum DocumentRootLockResult {
    case acquired
    case alreadyRunning
    case failed(String)
}

private func acquireDocumentRootLock(_ documentRoot: String) -> DocumentRootLockResult {
    let lockPath = (documentRoot as NSString).appendingPathComponent(".luan.lock")
    let fd = Darwin.open(lockPath, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
    guard fd >= 0 else { return .failed(String(cString: strerror(errno))) }
    if Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC) == -1 {
        let errorMessage = String(cString: strerror(errno))
        Darwin.close(fd)
        return .failed(errorMessage)
    }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        let lockError = errno
        Darwin.close(fd)
        if lockError == EWOULDBLOCK || lockError == EAGAIN { return .alreadyRunning }
        return .failed(String(cString: strerror(lockError)))
    }
    _ = flock(fd, LOCK_UN)
    Darwin.close(fd)
    return .acquired
}
#endif

// Each launch owns a separate parent log. Only the CLI rotates/writes luan.log.
// Admission is bounded; accepted records are serialized before the final exit record.
final class LaunchLog: @unchecked Sendable {
    let id = UUID().uuidString
    let path: String
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "luan.launch-log")
    private var snapshot = "metrics=unavailable"
    private var snapshotAt = Date()
    private var finished = false
    private var finalWritten = false
    private var finalPID: Int32 = 0
    private var finalStatus: Int32 = 0
    private var finalReason = "exit"
    private var finalDate = Date()
    private var finishCompletions: [@Sendable () -> Void] = []
    private var warned = false
    private var pendingOutputs: [(message: String, byteCount: Int, date: Date)] = []
    private var pendingOutputBytes = 0
    private var outputDrainScheduled = false
    private var droppedOutputCount = 0
    private var droppedOutputBytes = 0
    private let outputQueueLimit = 128
    private let outputByteLimit = 512 * 1024

#if CHILD_OUTPUT_TEST
    // Test-only scheduling control; no runtime hook exists in the app build.
    func suspendWritesForTesting() { queue.suspend() }
    func resumeWritesForTesting() { queue.resume() }
#endif

    init(documentRoot: String) {
        path = (documentRoot as NSString).appendingPathComponent("luan-parent-\(id).log")
    }

    private func write(_ message: String, at date: Date) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let text = "[LuanMac lifecycle] \(formatter.string(from: date)) parentPid=\(ProcessInfo.processInfo.processIdentifier) launch=\(id) \(message)\n"
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, S_IRUSR | S_IWUSR)
        do {
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        } catch {
            lock.lock()
            let shouldWarn = !warned
            warned = true
            lock.unlock()
            if shouldWarn {
                NSLog("%@", String(format: String(localized: "native.log.writeFailed"), path, error.localizedDescription))
            }
        }
    }

    func append(_ message: String, snapshot: String? = nil, at date: Date = Date()) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        if let snapshot { self.snapshot = snapshot; snapshotAt = date }
        lock.unlock()
        enqueue(message, at: date)
    }

    // Buffered output stays isolated to this launch. A single drain worker and a
    // bounded tail buffer prevent slow disk writes from accumulating callbacks.
    func output(_ text: String, stream: String) {
        enqueue("stream=\(stream) \(text)")
    }

    private func enqueue(_ message: String, at date: Date = Date()) {
        let byteCount = message.utf8.count
        lock.lock()
        guard !finished else {
            droppedOutputCount += 1
            droppedOutputBytes += byteCount
            lock.unlock()
            return
        }

        if byteCount > outputByteLimit {
            droppedOutputCount += 1
            droppedOutputBytes += byteCount
            lock.unlock()
            return
        }
        while pendingOutputs.count >= outputQueueLimit || pendingOutputBytes + byteCount > outputByteLimit {
            let removed = pendingOutputs.removeFirst()
            pendingOutputBytes -= removed.byteCount
            droppedOutputCount += 1
            droppedOutputBytes += removed.byteCount
        }
        pendingOutputs.append((message, byteCount, date))
        pendingOutputBytes += byteCount
        let shouldSchedule = !outputDrainScheduled
        outputDrainScheduled = true
        lock.unlock()
        if shouldSchedule { scheduleOutputDrain() }
    }

    private func scheduleOutputDrain() {
        queue.async { [self] in
            while true {
                lock.lock()
                if !pendingOutputs.isEmpty {
                    let next = pendingOutputs.removeFirst()
                    pendingOutputBytes -= next.byteCount
                    lock.unlock()
                    write(next.message, at: next.date)
                    continue
                }
                outputDrainScheduled = false
                let shouldFinalize = finished && !finalWritten
                let finalPID = finalPID
                let finalStatus = finalStatus
                let finalReason = finalReason
                let finalDate = finalDate
                let finalSnapshot = snapshot
                let finalSnapshotAt = snapshotAt
                let droppedCount = droppedOutputCount
                let droppedBytes = droppedOutputBytes
                lock.unlock()

                if shouldFinalize {
                    writeFinal(pid: finalPID, status: finalStatus, reason: finalReason, at: finalDate,
                               snapshot: finalSnapshot, snapshotAt: finalSnapshotAt,
                               droppedCount: droppedCount, droppedBytes: droppedBytes)
                    lock.lock()
                    finalWritten = true
                    let callbacks = finishCompletions
                    finishCompletions.removeAll(keepingCapacity: false)
                    lock.unlock()
                    callbacks.forEach { $0() }
                }
                return
            }
        }
    }

    private func writeFinal(pid: Int32, status: Int32, reason: String, at date: Date, snapshot: String,
                            snapshotAt: Date, droppedCount: Int, droppedBytes: Int) {
        if droppedCount > 0 {
            write("output-truncated droppedChunks=\(droppedCount) droppedBytes=\(droppedBytes)", at: date)
        }
        let age = max(0, date.timeIntervalSince(snapshotAt))
        write("exited pid=\(pid) reason=\(reason) status=\(status) snapshotAgeSec=\(age) snapshot={\(snapshot)}", at: date)
    }

    func updateSnapshot(_ value: String) {
        lock.lock(); defer { lock.unlock() }
        if !finished { snapshot = value; snapshotAt = Date() }
    }

    func finish(pid: Int32, status: Int32, reason: String, at date: Date,
                completion: (@Sendable () -> Void)? = nil) {
        lock.lock()
        if finalWritten {
            lock.unlock()
            completion?()
            return
        }
        if let completion { finishCompletions.append(completion) }
        guard !finished else { lock.unlock(); return }
        finished = true
        finalPID = pid
        finalStatus = status
        finalReason = reason
        finalDate = date
        let shouldSchedule = !outputDrainScheduled
        outputDrainScheduled = true
        lock.unlock()
        if shouldSchedule { scheduleOutputDrain() }
    }
}

#if !CHILD_OUTPUT_TEST
/// Service lifecycle; a new launch is allowed only after child cleanup completes.
enum ServiceState: Equatable {
    case idle           // 未启动 / 已干净停止, 可启动
    case starting       // 正在引导 lua / 编译
    case running        // core.lua 已经把 httpd 绑好, 服务对外可用
    case stopping       // 已请求 fan_loop_break, 等 fan.loop + cleanup 退
    case failed(String) // 启动过程出错
}

@MainActor
final class LuaRunner: ObservableObject {
    static let shared = LuaRunner()

    @Published private(set) var state: ServiceState = .idle
    @Published private(set) var boundHost: String = ""
    @Published private(set) var boundPort: Int = 0
    @Published private(set) var logPath: String = ""

    // Resource samples. nil means unavailable; the UI renders an em dash.
    @Published private(set) var cpuNow: Double? = nil
    @Published private(set) var rssNowMB: Double? = nil
    @Published private(set) var footprintNowMB: Double? = nil
    @Published private(set) var luaNowMB: Double? = nil
    @Published private(set) var refCount: Int = 0

    private var process: Process?
    private var parentPipe: Pipe?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var outputStream: ChildOutputStream?
    private var errorStream: ChildOutputStream?
    @Published private(set) var parentLogPath = ""
    private var healthcheckTask: Task<Void, Never>?
    private var metricsTask: Task<Void, Never>?
    private var stopTimeoutTask: Task<Void, Never>?
    private var lastStopRequest: String?
    private var launchLog: LaunchLog?
    private var processStartedAt: Date?
    private var lastMetricsAt: Date?
    private var lastMetricsSummary: String?
    private var lastMetricsLogAt: Date?
    private var peakRssMB: Double?
    private var peakFootprintMB: Double?
    private var peakLuaMB: Double?
    private var metricsFailures = 0

    private func closeParentPipe() {
        guard let parentPipe else { return }
        try? parentPipe.fileHandleForWriting.close()
        self.parentPipe = nil
    }

    // Startup diagnostics captured from the luan child process. Consumed after
    // the process exits to surface .failed(msg) when healthcheck never succeeds.
    //
    // Perf note: outputHandler runs for EVERY print/stderr chunk (can be
    // very hot once fan.loop starts serving traffic). Capture is gated by
    // a monotonic deadline so scanning only happens during the startup
    // window (~10s from start(), or until healthcheck flips .running).
    // Outside the window captureStartupDiag returns after a lock+read+return,
    // ~10-20ns uncontended — no split/contains/array access.
    private let diagLock = NSLock()
    // startupDiag / captureDeadline are guarded solely by diagLock and are
    // read/written from the bridge thread (nonisolated) as well as MainActor,
    // so they are deliberately not actor-isolated. nonisolated(unsafe) tells
    // the compiler the synchronization is manual (the NSLock above).
    nonisolated(unsafe) private var startupDiag: [String] = []
    // Deadline (DispatchTime.uptimeNanoseconds domain) after which capture
    // is disabled; 0 = disabled. Read/written under diagLock only.
    nonisolated(unsafe) private var captureDeadline: UInt64 = 0
    // How long we scan for startup errors after start() before assuming
    // the service is stable and any later errors are runtime noise (not
    // start failures). Clamped to [1, 60] in openCaptureWindow.
    private static let defaultCaptureWindowSec: Double = 10.0

    var isRunning: Bool { if case .running = state { return true }; return false }
    var canStart: Bool { if case .idle = state { return true }; if case .failed = state { return true }; return false }
    var canStop: Bool { if case .running = state { return true }; return false }

    private init() {}

    // MARK: - Startup diagnostics capture
    //
    // bridge.outputHandler is invoked on the bridge thread for every print()
    // / stderr chunk. We record lines that look like Lua/host errors so we
    // can present them as .failed(msg) if the service never comes up.
    // Called on the bridge thread — must stay cheap. Fast path (post-startup)
    // is one lock+read+return; scanning only happens inside the window.
    nonisolated private func captureStartupDiag(_ chunk: String) {
        // Fast path: read deadline under lock, bail if window closed.
        diagLock.lock()
        let deadline = captureDeadline
        if deadline == 0 {
            diagLock.unlock()
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if now >= deadline {
            // Window expired — close gate so subsequent chunks bail on the
            // first branch above without another clock read.
            captureDeadline = 0
            diagLock.unlock()
            return
        }
        diagLock.unlock()
        // Slow path: inside startup window — scan the chunk.
        // Only keep obvious error lines to avoid dumping the whole log.
        // Matches:
        //   "!! lua 运行时错误 ..."  (LuaBridge.m)
        //   "!! lua 加载失败 ..."    (LuaBridge.m)
        //   "!! ..."                  (any bridge diagnostic)
        //   "LuaError:..."            (fan.utils lua traceback wrapper)
        //   "...:N: attempt to ..."   (raw lua runtime error line)
        for rawLine in chunk.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let isDiag = line.hasPrefix("!! ")
                || line.hasPrefix("LuaError")
                || line.contains(": attempt to ")
                || line.contains("httpd.bind failed")
            if !isDiag { continue }
            diagLock.lock()
            // Cap to avoid unbounded growth if a runaway loop errors.
            // Healthcheck/stop may have closed the window during scanning.
            if captureDeadline == deadline && DispatchTime.now().uptimeNanoseconds < deadline
                && startupDiag.count < 20 {
                startupDiag.append(line)
            }
            diagLock.unlock()
        }
    }

    // Open the diag capture window for `seconds` from now.
    // Called on MainActor from start(); safe across threads (locked).
    private func openCaptureWindow(seconds: Double) {
        let clamped = max(1.0, min(60.0, seconds))
        let deadline = DispatchTime.now().uptimeNanoseconds
            &+ UInt64(clamped * 1_000_000_000)
        diagLock.lock()
        captureDeadline = deadline
        diagLock.unlock()
    }

    // Close the diag capture window immediately. Called when we know the
    // service reached a stable state (healthcheck → .running, or stop()),
    // so subsequent chunks skip scanning entirely.
    nonisolated private func closeCaptureWindow() {
        diagLock.lock()
        captureDeadline = 0
        diagLock.unlock()
    }

    private func consumeStartupDiag() -> String? {
        diagLock.lock()
        let lines = startupDiag
        startupDiag.removeAll(keepingCapacity: false)
        diagLock.unlock()
        if lines.isEmpty { return nil }
        // Deduplicate consecutive dupes; keep at most 6 lines for the UI.
        var seen = Set<String>()
        var out: [String] = []
        for l in lines {
            if seen.insert(l).inserted {
                out.append(l)
                if out.count >= 6 { break }
            }
        }
        return out.joined(separator: "\n")
    }

    func start(documentRoot: String, env: [String: String]) {
        guard canStart, process == nil else { return }
        state = .starting
        lastStopRequest = nil
        processStartedAt = nil
        lastMetricsAt = nil
        lastMetricsSummary = nil
        lastMetricsLogAt = nil
        peakRssMB = nil
        peakFootprintMB = nil
        peakLuaMB = nil
        metricsFailures = 0
        boundHost = ""
        boundPort = 0
        refCount = 0
        cpuNow = nil
        rssNowMB = nil
        footprintNowMB = nil
        luaNowMB = nil
        diagLock.lock(); startupDiag.removeAll(keepingCapacity: false); diagLock.unlock()
        openCaptureWindow(seconds: LuaRunner.defaultCaptureWindowSec)

        let dir = (documentRoot as NSString).expandingTildeInPath
        let host = env["SERVICE_HOST"] ?? "127.0.0.1"
        let port = Int(env["SERVICE_PORT"] ?? "") ?? 0
        logPath = dir + "/luan.log"
        launchLog = nil
        parentLogPath = ""

        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        switch acquireDocumentRootLock(dir) {
        case .acquired:
            break
        case .alreadyRunning:
            state = .failed(String(localized: "native.status.alreadyRunning"))
            closeCaptureWindow()
            return
        case .failed(let message):
            state = .failed(String(localized: "native.status.lockFailed") + ": \(message)")
            closeCaptureWindow()
            return
        }

        guard let executable = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("luan"),
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            state = .failed(String(localized: "native.status.cliMissing"))
            closeCaptureWindow()
            return
        }

        let launch = LaunchLog(documentRoot: dir)
        launchLog = launch
        parentLogPath = launch.path
        let child = Process()
        child.executableURL = executable
        child.arguments = [
            "--document-root", dir,
            "--host", host,
            "--port", String(port),
            "--sqlite-soft-heap-mb", env["SQLITE_SOFT_HEAP_MB"] ?? "0",
        ]
        var childEnv = ProcessInfo.processInfo.environment
        for (key, value) in env { childEnv[key] = value }
        childEnv["LUAN_PARENT_PIPE"] = "1"
        child.environment = childEnv

        let parentPipe = Pipe()
        self.parentPipe = parentPipe
        child.standardInput = parentPipe
        let output = Pipe()
        let errors = Pipe()
        outputPipe = output
        errorPipe = errors
        child.standardOutput = output
        child.standardError = errors
        let stdout = ChildOutputStream(handle: output.fileHandleForReading) { [weak self, launch] text in
            launch.output(text, stream: "stdout")
            self?.captureStartupDiag(text)
        }
        let stderr = ChildOutputStream(handle: errors.fileHandleForReading) { [weak self, launch] text in
            launch.output(text, stream: "stderr")
            self?.captureStartupDiag(text)
        }
        outputStream = stdout
        errorStream = stderr
        child.terminationHandler = { [weak self, launch, stdout, stderr] terminated in
            let observedAt = Date()
            let pid = terminated.processIdentifier
            let status = terminated.terminationStatus
            let wasSignaled = terminated.terminationReason == .uncaughtSignal
            let drains = DispatchGroup()
            drains.enter()
            drains.enter()
            stdout.finish { drains.leave() }
            stderr.finish { drains.leave() }
            drains.notify(queue: DispatchQueue.global(qos: .utility)) { [weak self] in
                launch.finish(pid: pid, status: status, reason: wasSignaled ? "uncaughtSignal" : "exit", at: observedAt) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.childDidTerminate(pid: pid, status: status, wasSignaled: wasSignaled, observedAt: observedAt)
                    }
                }
            }
        }
        do {
            launch.append("launch-request executable=\(executable.path)")
            try child.run()
            process = child
            processStartedAt = Date()
            appendLifecycleLog("started pid=\(child.processIdentifier) pgid=\(Darwin.getpgid(child.processIdentifier)) executable=\(executable.path)")
        } catch {
            appendLifecycleLog("start-failed error=\(error.localizedDescription)")
            stdout.finish(timeout: 0)
            stderr.finish(timeout: 0)
            outputStream = nil
            errorStream = nil
            outputPipe = nil
            errorPipe = nil
            closeParentPipe()
            state = .failed(String(format: String(localized: "native.status.cliLaunchFailed"), error.localizedDescription))
            closeCaptureWindow()
            return
        }

        startHealthcheck(host: host, port: port)
        startMetricsSampling(host: host, port: port, token: env["STATUS_TOKEN"] ?? "")
    }

    func stop() {
        guard canStop, let child = process else { return }
        state = .stopping
        stopHealthcheck()
        closeCaptureWindow()
        requestTermination(child, reason: "user-stop")
        stopTimeoutTask?.cancel()
        stopTimeoutTask = Task { @MainActor [weak self, weak child] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self, let child, child.isRunning else { return }
            self.forceKill(child, reason: "stop-timeout-5s")
            self.stopTimeoutTask = nil
        }
    }

    /// Synchronously terminate the child before the app process exits. Async
    /// cleanup tasks are not reliable once NSApplication is terminating.
    func terminateForAppExit() {
        guard let child = process else { return }
        state = .stopping
        stopHealthcheck()
        stopTimeoutTask?.cancel()
        closeCaptureWindow()
        if child.isRunning {
            requestTermination(child, reason: "app-exit")
            let graceDeadline = DispatchTime.now().uptimeNanoseconds + 250_000_000
            while child.isRunning && DispatchTime.now().uptimeNanoseconds < graceDeadline { usleep(10_000) }
            if child.isRunning { forceKill(child, reason: "app-exit-timeout-250ms") }
            let reapDeadline = DispatchTime.now().uptimeNanoseconds + 250_000_000
            while child.isRunning && DispatchTime.now().uptimeNanoseconds < reapDeadline { usleep(5_000) }
        }
        let observedAt = Date()
        let pid = child.processIdentifier
        if !child.isRunning {
            let status = child.terminationStatus
            let wasSignaled = child.terminationReason == .uncaughtSignal
            let drained = DispatchSemaphore(value: 0)
            let drains = DispatchGroup()
            drains.enter()
            drains.enter()
            if let outputStream { outputStream.finish { drains.leave() } } else { drains.leave() }
            if let errorStream { errorStream.finish { drains.leave() } } else { drains.leave() }
            drains.notify(queue: DispatchQueue.global(qos: .utility)) { [launch = launchLog] in
                guard let launch else { drained.signal(); return }
                launch.finish(pid: pid, status: status, reason: wasSignaled ? "uncaughtSignal" : "exit", at: observedAt) {
                    drained.signal()
                }
            }
            _ = drained.wait(timeout: .now() + .milliseconds(200))
        } else {
            appendLifecycleLog("exit-observation-timeout pid=\(pid) status=unconfirmed")
        }
        stopMetricsSampling()
    }

    private static func signalLabel(_ signal: Int32) -> String {
        switch signal {
        case SIGKILL: return "SIGKILL"
        case SIGTERM: return "SIGTERM"
        case SIGINT: return "SIGINT"
        case SIGSEGV: return "SIGSEGV"
        case SIGABRT: return "SIGABRT"
        case SIGBUS: return "SIGBUS"
        case SIGILL: return "SIGILL"
        case SIGPIPE: return "SIGPIPE"
        default: return "signal-\(signal)"
        }
    }

    private func appendLifecycleLog(_ message: String, at date: Date = Date()) {
        launchLog?.append(message, snapshot: "state=\(state) lastStopRequest=\(lastStopRequest ?? "none") \(resourceSummary(at: date))", at: date)
    }

    private func requestTermination(_ child: Process, reason: String) {
        lastStopRequest = reason
        appendLifecycleLog("stop-request pid=\(child.processIdentifier) signal=SIGTERM reason=\(reason) parentPipe=closing")
        closeParentPipe()
        child.terminate()
    }

    private func forceKill(_ child: Process, reason: String) {
        lastStopRequest = reason
        appendLifecycleLog("kill-request pid=\(child.processIdentifier) signal=SIGKILL reason=\(reason)")
        let result = Darwin.kill(child.processIdentifier, SIGKILL)
        let errorNumber = result == 0 ? 0 : errno
        appendLifecycleLog("kill-result pid=\(child.processIdentifier) result=\(result) errno=\(errorNumber) reason=\(reason)")
    }


    private func metricText(_ value: Double?) -> String {
        value.map { String(format: "%.2f", $0) } ?? "unavailable"
    }

    private func resourceSummary(at date: Date) -> String {
        let uptime = processStartedAt.map { max(0, date.timeIntervalSince($0)) }
        let sampleAge = lastMetricsAt.map { max(0, date.timeIntervalSince($0)) }
        return "uptimeSec=\(metricText(uptime)) lastSampleAgeSec=\(metricText(sampleAge)) lastSample={\(lastMetricsSummary ?? "none")} sampledPeakRssMB=\(metricText(peakRssMB)) sampledPeakFootprintMB=\(metricText(peakFootprintMB)) sampledPeakLuaMB=\(metricText(peakLuaMB)) consecutiveFailures=\(metricsFailures)"
    }

    private func recordMetricsSample(data: Data?, failure: String?) {
        guard let child = process, child.isRunning else { return }
        let now = Date()
        var failureReason = failure
        if let data, failureReason == nil {
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                // Validate independently: CPU's initial baseline or an unavailable
                // footprint must not hide the other valid memory counters.
                func metric(_ key: String) -> Double? {
                    guard let number = object[key] as? NSNumber,
                          CFGetTypeID(number) != CFBooleanGetTypeID(),
                          number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
                    return number.doubleValue
                }
                cpuNow = metric("cpu_percent")
                rssNowMB = metric("rss_bytes").map { $0 / (1024.0 * 1024.0) }
                footprintNowMB = metric("physical_footprint_bytes").map { $0 / (1024.0 * 1024.0) }
                luaNowMB = metric("lua_memory_kb").map { $0 / 1024.0 }
                if cpuNow != nil || rssNowMB != nil || footprintNowMB != nil || luaNowMB != nil {
                    if let rssNowMB { peakRssMB = max(peakRssMB ?? 0, rssNowMB) }
                    if let footprintNowMB { peakFootprintMB = max(peakFootprintMB ?? 0, footprintNowMB) }
                    if let luaNowMB { peakLuaMB = max(peakLuaMB ?? 0, luaNowMB) }
                    lastMetricsAt = now
                    lastMetricsSummary = "cpuPercent=\(metricText(cpuNow)) rssMB=\(metricText(rssNowMB)) physicalFootprintMB=\(metricText(footprintNowMB)) luaMB=\(metricText(luaNowMB))"
                    if metricsFailures > 0 {
                        appendLifecycleLog("metrics-recovered pid=\(child.processIdentifier) previousFailures=\(metricsFailures)")
                    }
                    metricsFailures = 0
                } else {
                    failureReason = "unavailable-metrics"
                }
            } else {
                failureReason = "invalid-metrics"
            }
        } else if failureReason == nil {
            failureReason = "missing-metrics"
        }
        let due = lastMetricsLogAt.map { now.timeIntervalSince($0) >= 30 } ?? true
        if let failureReason {
            metricsFailures += 1
            cpuNow = nil
            rssNowMB = nil
            footprintNowMB = nil
            luaNowMB = nil
            if metricsFailures == 1 || due {
                appendLifecycleLog("metrics-failed pid=\(child.processIdentifier) reason=\(failureReason) \(resourceSummary(at: now))")
                lastMetricsLogAt = now
            }
        } else if due {
            appendLifecycleLog("metrics pid=\(child.processIdentifier) \(resourceSummary(at: now))")
            lastMetricsLogAt = now
        }
        launchLog?.updateSnapshot("snapshotAt=\(now.timeIntervalSince1970) state=\(state) lastStopRequest=\(lastStopRequest ?? "none") \(resourceSummary(at: now))")
    }

    private func childDidTerminate(pid: Int32, status: Int32, wasSignaled: Bool, observedAt: Date) {
        guard process?.processIdentifier == pid else { return }
        launchLog?.finish(pid: pid, status: status, reason: wasSignaled ? "uncaughtSignal" : "exit", at: observedAt)
        let exitMessage: String
        if wasSignaled {
            exitMessage = String(format: String(localized: "native.status.terminatedBySignal"), status, Self.signalLabel(status))
        } else {
            exitMessage = String(format: String(localized: "native.status.exitedWithCode"), status)
        }
        outputStream = nil
        errorStream = nil
        outputPipe = nil
        errorPipe = nil
        closeParentPipe()
        process = nil
        lastStopRequest = nil
        stopTimeoutTask?.cancel()
        stopTimeoutTask = nil
        stopHealthcheck()
        stopMetricsSampling()
        let diag = consumeStartupDiag()
        switch state {
        case .stopping:
            state = .idle
        case .starting:
            if (!wasSignaled && status == 73) || diag?.contains("LUAN_ALREADY_RUNNING") == true {
                state = .failed(String(localized: "native.status.alreadyRunning"))
            } else {
                state = .failed(diag.map { $0 + "\n" + exitMessage } ?? exitMessage)
            }
        case .running:
            state = !wasSignaled && status == 0 ? .idle : .failed(diag.map { $0 + "\n" + exitMessage } ?? exitMessage)
        default:
            break
        }
    }

    // MARK: - Healthcheck (主动 ping 替代 stdout sniff)

    private func startHealthcheck(host: String, port: Int) {
        stopHealthcheck()
        guard port > 0, let launch = launchLog else { return }

        // host 是 bind 地址 (可能是 0.0.0.0 或空); ping 的时候用 127.0.0.1
        let pingHost = (host.isEmpty || host == "0.0.0.0" || host == "::") ? "127.0.0.1" : host
        guard let url = URL(string: "http://\(pingHost):\(port)/") else { return }

        healthcheckTask = Task { [weak self] in
            // 给 lua 一小段时间起来再开始 ping, 避免一上来就刷一堆 ECONNREFUSED
            try? await Task.sleep(nanoseconds: 200_000_000)
            let session = URLSession(configuration: .ephemeral)
            session.configuration.timeoutIntervalForRequest = 1.0
            session.configuration.timeoutIntervalForResource = 1.0
            defer { session.invalidateAndCancel() }

            while !Task.isCancelled {
                var req = URLRequest(url: url)
                req.httpMethod = "HEAD"
                req.timeoutInterval = 1.0

                let alive: Bool
                do {
                    let (_, resp) = try await session.data(for: req)
                    // 只要有响应就算服务活了 — 任何 HTTP 状态码都说明 httpd 已 bind
                    alive = (resp as? HTTPURLResponse) != nil
                } catch {
                    alive = false
                }

                if alive {
                    await MainActor.run {
                        guard !Task.isCancelled, let me = self, me.launchLog === launch else { return }
                        if case .starting = me.state {
                            me.boundHost = pingHost
                            me.boundPort = port
                            me.state = .running
                            // Service came up — close diag capture so
                            // outputHandler stops scanning every chunk.
                            me.closeCaptureWindow()
                        }
                    }
                    return
                }

                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    private func stopHealthcheck() {
        healthcheckTask?.cancel()
        healthcheckTask = nil
    }

    // MARK: - Metrics sampling (authenticated Lua status API)

    private func startMetricsSampling(host: String, port: Int, token: String) {
        stopMetricsSampling()
        guard port > 0, !token.isEmpty, let launch = launchLog else { return }
        let statusHost = (host.isEmpty || host == "0.0.0.0" || host == "::") ? "127.0.0.1" : host
        guard let url = URL(string: "http://\(statusHost):\(port)/_status") else { return }
        metricsTask = Task { [weak self] in
            let session = URLSession(configuration: .ephemeral)
            session.configuration.timeoutIntervalForRequest = 1.0
            session.configuration.timeoutIntervalForResource = 1.0
            defer { session.invalidateAndCancel() }
            while !Task.isCancelled {
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.timeoutInterval = 1.0
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                do {
                    let (data, response) = try await session.data(for: request)
                    guard !Task.isCancelled, self?.launchLog === launch else { return }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if status == 200 {
                        self?.recordMetricsSample(data: data, failure: nil)
                    } else {
                        self?.recordMetricsSample(data: nil, failure: "http-\(status)")
                    }
                } catch {
                    guard !Task.isCancelled, self?.launchLog === launch else { return }
                    self?.recordMetricsSample(data: nil, failure: "transport-\((error as NSError).code)")
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func stopMetricsSampling() {
        metricsTask?.cancel()
        metricsTask = nil
        cpuNow = nil
        rssNowMB = nil
        footprintNowMB = nil
        luaNowMB = nil
        refCount = 0
    }
}
#endif
