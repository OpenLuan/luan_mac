import Foundation
import Darwin

private final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [String] = []
    func append(_ text: String) { lock.lock(); chunks.append(text); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return chunks.joined() }
}

@main
struct ChildOutputTests {
    static func main() throws {
        let pipe = Pipe()
        let capture = Capture()
        let reader = ChildOutputStream(handle: pipe.fileHandleForReading) { capture.append($0) }
        let expected = "!! lua 加载失败 🧪\nLuaError: 最后一行"
        for byte in expected.utf8 {
            try pipe.fileHandleForWriting.write(contentsOf: Data([byte]))
            usleep(300)
        }
        try pipe.fileHandleForWriting.close()
        let drained = DispatchSemaphore(value: 0)
        reader.finish { drained.signal() }
        precondition(drained.wait(timeout: .now() + 2) == .success, "reader drain completion timed out")
        precondition(capture.text == expected, "split UTF-8 / diagnostic prefix / trailing line corrupted")
        let drainedAgain = DispatchSemaphore(value: 0)
        reader.finish { drainedAgain.signal() }
        precondition(drainedAgain.wait(timeout: .now() + 1) == .success, "repeated finish did not complete")
        precondition(capture.text == expected, "drain must be idempotent")

        let inherited = Pipe()
        let inheritedCapture = Capture()
        let inheritedReader = ChildOutputStream(handle: inherited.fileHandleForReading) { inheritedCapture.append($0) }
        try inherited.fileHandleForWriting.write(contentsOf: Data("tail without EOF".utf8))
        let inheritedDone = DispatchSemaphore(value: 0)
        let start = DispatchTime.now().uptimeNanoseconds
        inheritedReader.finish(timeout: 0.03) { inheritedDone.signal() }
        let callerWait = DispatchTime.now().uptimeNanoseconds - start
        precondition(callerWait < 50_000_000, "finish caller waited for drain work")
        precondition(inheritedDone.wait(timeout: .now() + 1) == .success, "bounded inherited-writer drain timed out")
        precondition(inheritedCapture.text == "tail without EOF", "bounded drain lost trailing output")
        try inherited.fileHandleForWriting.close()

        let slowPipe = Pipe()
        let slowDone = DispatchSemaphore(value: 0)
        let slowReader = ChildOutputStream(handle: slowPipe.fileHandleForReading) { _ in
            Thread.sleep(forTimeInterval: 0.25)
        }
        try slowPipe.fileHandleForWriting.write(contentsOf: Data("slow callback tail".utf8))
        try slowPipe.fileHandleForWriting.close()
        let slowStart = DispatchTime.now().uptimeNanoseconds
        slowReader.finish { slowDone.signal() }
        let slowCallerWait = DispatchTime.now().uptimeNanoseconds - slowStart
        precondition(slowCallerWait < 50_000_000, "slow receive blocked finish caller")
        precondition(slowDone.wait(timeout: .now() + 2) == .success, "slow receive completion timed out")
        precondition(DispatchTime.now().uptimeNanoseconds - slowStart >= 200_000_000,
                     "completion fired before slow receive finished")

        let large = Pipe()
        let largeCapture = Capture()
        let largeReader = ChildOutputStream(handle: large.fileHandleForReading) { largeCapture.append($0) }
        let largeText = String(repeating: "汉🧪", count: 30000)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try! large.fileHandleForWriting.write(contentsOf: Data(largeText.utf8))
            try! large.fileHandleForWriting.close()
            done.signal()
        }
        precondition(done.wait(timeout: .now() + 5) == .success, "large writer blocked")
        let largeDone = DispatchSemaphore(value: 0)
        largeReader.finish { largeDone.signal() }
        precondition(largeDone.wait(timeout: .now() + 5) == .success, "large output drain timed out")
        precondition(largeCapture.text == largeText, "bounded line split corrupted UTF-8")

        let child = Process()
        let childPipe = Pipe()
        let childCapture = Capture()
        let childReader = ChildOutputStream(handle: childPipe.fileHandleForReading) { childCapture.append($0) }
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Keep the final diagnostic on the stderr pipe captured by this fixture.
        child.arguments = ["-c", "printf '!! final child diagnostic 最后' >&2; exit 7"]
        child.standardError = childPipe
        try child.run()
        child.waitUntilExit()
        let childDone = DispatchSemaphore(value: 0)
        childReader.finish { childDone.signal() }
        precondition(childDone.wait(timeout: .now() + 2) == .success, "child output drain timed out")
        precondition(child.terminationStatus == 7 && childCapture.text == "!! final child diagnostic 最后",
                     "short-lived process lost final diagnostic")
        try testLaunchLog()
        print("PASS ChildOutputStream: UTF-8, idempotent async drain, bounded inherited writer, slow-receive caller wait, long lines, child exit tail")
    }

    private static func testLaunchLog() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("luan-launch-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = LaunchLog(documentRoot: root.path)
        log.suspendWritesForTesting()
        let recordedAt = Date(timeIntervalSince1970: 1_700_000_000)
        log.append("started fixture", snapshot: "fixture-snapshot", at: recordedAt)
        let pipes = [Pipe(), Pipe()]
        let readers = pipes.enumerated().map { index, pipe in
            ChildOutputStream(handle: pipe.fileHandleForReading) { text in
                log.output(text, stream: index == 0 ? "stdout" : "stderr")
            }
        }
        for (index, pipe) in pipes.enumerated() {
            try pipe.fileHandleForWriting.write(contentsOf: Data("tail-\(index)-最后".utf8))
            try pipe.fileHandleForWriting.close()
        }
        let drains = DispatchGroup()
        for reader in readers { drains.enter(); reader.finish { drains.leave() } }
        precondition(drains.wait(timeout: .now() + 2) == .success, "paired pipe drain timed out")
        let finished = DispatchSemaphore(value: 0)
        let start = DispatchTime.now().uptimeNanoseconds
        log.finish(pid: 42, status: 7, reason: "exit", at: recordedAt) { finished.signal() }
        precondition(DispatchTime.now().uptimeNanoseconds - start < 50_000_000, "slow disk blocked finish caller")
        precondition(finished.wait(timeout: .now() + .milliseconds(200)) == .timedOut,
                     "finish completed before suspended writes drained")
        let repeated = DispatchGroup()
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            repeated.enter()
            log.finish(pid: 99, status: 99, reason: "duplicate", at: Date()) { repeated.leave() }
        }
        log.resumeWritesForTesting()
        precondition(finished.wait(timeout: .now() + 5) == .success, "final log completion timed out")
        precondition(repeated.wait(timeout: .now() + 2) == .success, "duplicate final callbacks lost")
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        let lines = text.split(separator: "\n")
        precondition(lines.count == 4 && lines.last!.contains("exited pid=42 reason=exit status=7"),
                     "pipe tails must precede the one final record")
        precondition(text.contains("tail-0-最后") && text.contains("tail-1-最后"), "paired tails lost")
        precondition(text.components(separatedBy: "exited pid=").count == 2 && !text.contains("duplicate"),
                     "final record was not idempotent")
        precondition(lines.last!.contains("2023-11-14T22:13:20.000Z") && text.contains("fixture-snapshot"),
                     "final record did not preserve exit observation time or snapshot")
        let again = DispatchSemaphore(value: 0)
        log.finish(pid: 42, status: 7, reason: "exit", at: recordedAt) { again.signal() }
        precondition(again.wait(timeout: .now() + 1) == .success, "completed final callback lost")

        let bounded = LaunchLog(documentRoot: root.path)
        bounded.suspendWritesForTesting()
        for index in 0..<200 { bounded.output("chunk-\(index)", stream: "stdout") }
        bounded.output(String(repeating: "x", count: 512 * 1024), stream: "stderr")
        let boundedDone = DispatchSemaphore(value: 0)
        bounded.finish(pid: 43, status: 0, reason: "exit", at: recordedAt) { boundedDone.signal() }
        bounded.resumeWritesForTesting()
        precondition(boundedDone.wait(timeout: .now() + 5) == .success, "bounded log finalization timed out")
        let boundedText = try String(contentsOfFile: bounded.path, encoding: .utf8)
        let boundedLines = boundedText.split(separator: "\n")
        precondition(boundedLines.count == 130 && boundedText.contains("droppedChunks=73"), "queue limit/drop count mismatch")
        precondition(!boundedText.contains("chunk-0\n") && boundedText.contains("chunk-199"), "bounded tail selection failed")
        precondition(boundedLines.last!.contains("exited pid=43"), "truncation summary must precede final record")

        let failed = LaunchLog(documentRoot: root.appendingPathComponent("missing").path)
        let failedDone = DispatchSemaphore(value: 0)
        failed.append("write should fail")
        failed.finish(pid: 44, status: 1, reason: "exit", at: recordedAt) { failedDone.signal() }
        precondition(failedDone.wait(timeout: .now() + 2) == .success, "write failure lost final completion")
        print("PASS LaunchLog: paired tails, suspended disk caller budget, exit timestamp, concurrent idempotent finish, bounded tail/drop accounting, write failure completion")
    }
}
