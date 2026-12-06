import Foundation
import Security
import Darwin

// Standalone builds share the app translations through a sibling bundle.
// The app-embedded CLI uses Contents/Resources instead; no duplicate strings.
private let cliLocalizationBundle: Bundle = {
    let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).standardizedFileURL
    let sibling = executable.deletingLastPathComponent().appendingPathComponent("LuanLocalization.bundle")
    if let bundle = Bundle(url: sibling) { return bundle }
    let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (app.pathExtension == "app" ? Bundle(url: app) : nil) ?? .main
}()

private var documentRootLockFD: Int32 = -1

private enum DocumentRootLockResult {
    case acquired
    case alreadyRunning
    case failed(String)
}

private func acquireDocumentRootLock(_ documentRoot: String) -> DocumentRootLockResult {
    let lockPath = (documentRoot as NSString).appendingPathComponent(".luan.lock")
    let fd = Darwin.open(lockPath, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
    guard fd >= 0 else {
        return .failed(String(cString: strerror(errno)))
    }
    if Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC) == -1 {
        let errorMessage = String(cString: strerror(errno))
        Darwin.close(fd)
        return .failed(errorMessage)
    }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        let lockError = errno
        Darwin.close(fd)
        if lockError == EWOULDBLOCK || lockError == EAGAIN {
            return .alreadyRunning
        }
        return .failed(String(cString: strerror(lockError)))
    }
    documentRootLockFD = fd
    return .acquired
}

// A closed parent/Xcode pipe must not terminate this host process with SIGPIPE.
// Individual writes still report EPIPE to their callers.
signal(SIGPIPE, SIG_IGN)

// MARK: - Argument Parsing

struct Config {
    var documentRoot: String = ""
    var host: String = "127.0.0.1"
    var port: Int = 8080
    var sqliteSoftHeapMB: Int = 8
    var debug: Bool = false
    var sandboxUnrestricted: Bool = false
    var sslSkipVerify: Bool = false
    var jwtSecret: String = ""
    var activationKey: String = ""
    var wsToken: String = ""
    var purgeToken: String = ""
    var execCode: String = ""
    var execScript: String = ""
    var scriptArgs: [String] = []
}

func printUsage() {
    let usage = """
    luan — Lua runtime and luan service CLI

    Usage:
      luan [options]                          Start the HTTP service
      luan [options] -e <code> [-- args...]    Execute Lua code
      luan [options] --script <file> [args...] Execute a Lua script and exit

    Runtime execution uses the same embedded Lua, luafan, native modules, and
    merged runtime module tree as the service.

    Options:
      -d, --document-root <path>   Document root directory (default: current directory)
      -e, --eval <code>            Execute Lua code and exit
          --script <path>          Execute a Lua script and exit
          --host <addr>            Bind address (default: 127.0.0.1)
      -p, --port <port>            HTTP port (default: 8080)
          --sqlite-soft-heap-mb <n> SQLite soft heap limit in MB (default: 8)
          --debug                  Enable debug logging
          --sandbox-unrestricted   Allow sandbox escape for root users
          --ssl-skip-verify        Skip SSL certificate verification
          --jwt-secret <secret>    JWT secret
          --activation-key <key>   Activation key
          --ws-token <token>       WebSocket token
          --purge-token <token>    Purge token
      -h, --help                   Show this help
    """
    print(usage)
}

func parseArgs() -> Config? {
    var config = Config()
    let args = CommandLine.arguments
    var i = 1

    while i < args.count {
        let arg = args[i]
        if arg == "--" {
            if i + 1 < args.count { config.scriptArgs = Array(args[(i + 1)..<args.count]) }
            break
        }
        switch arg {
        case "-h", "--help":
            printUsage()
            return nil
        case "-e", "--eval":
            i += 1
            guard i < args.count else { fputs("error: \(arg) requires a value\n", stderr); return nil }
            config.execCode = args[i]
        case "--script":
            i += 1
            guard i < args.count else { fputs("error: \(arg) requires a value\n", stderr); return nil }
            config.execScript = args[i]
        case "-d", "--document-root":
            i += 1
            guard i < args.count else { fputs("error: \(arg) requires a value\n", stderr); return nil }
            config.documentRoot = args[i]
        case "-p", "--port":
            i += 1
            guard i < args.count, let p = Int(args[i]) else { fputs("error: \(arg) requires a numeric value\n", stderr); return nil }
            config.port = p
        case "--host":
            i += 1
            guard i < args.count else { fputs("error: \(arg) requires a value\n", stderr); return nil }
            config.host = args[i]
        case "--sqlite-soft-heap-mb":
            i += 1
            guard i < args.count, let mb = Int(args[i]) else { fputs("error: \(arg) requires a numeric value\n", stderr); return nil }
            config.sqliteSoftHeapMB = mb
        case "--debug": config.debug = true
        case "--sandbox-unrestricted": config.sandboxUnrestricted = true
        case "--ssl-skip-verify": config.sslSkipVerify = true
        case "--jwt-secret":
            i += 1
            guard i < args.count else { fputs("error: \(arg) requires a value\n", stderr); return nil }
            config.jwtSecret = args[i]
        case "--activation-key":
            i += 1
            guard i < args.count else { fputs("error: \(arg) requires a value\n", stderr); return nil }
            config.activationKey = args[i]
        case "--ws-token":
            i += 1
            guard i < args.count else { fputs("error: \(arg) requires a value\n", stderr); return nil }
            config.wsToken = args[i]
        case "--purge-token":
            i += 1
            guard i < args.count else { fputs("error: \(arg) requires a value\n", stderr); return nil }
            config.purgeToken = args[i]
        default:
            if arg.hasSuffix(".lua") && config.execScript.isEmpty {
                config.execScript = arg
            } else if arg.hasPrefix("-") {
                fputs("error: unknown option \(arg)\n", stderr)
                return nil
            } else if !config.execScript.isEmpty {
                config.scriptArgs.append(arg)
            } else if config.documentRoot.isEmpty {
                config.documentRoot = arg
            } else {
                fputs("error: unexpected argument \(arg)\n", stderr)
                return nil
            }
        }
        i += 1
    }

    if !config.execCode.isEmpty && !config.execScript.isEmpty {
        fputs("error: --eval and --script are mutually exclusive\n", stderr)
        return nil
    }

    if config.documentRoot.isEmpty {
        // Try current directory as default
        config.documentRoot = FileManager.default.currentDirectoryPath
        fputs("warning: no --document-root specified, using current directory: \(config.documentRoot)\n", stderr)
    }

    return config
}

// MARK: - Random hex string for auto-generated secrets

func randomHex(bytes: Int) -> String {
    var data = [UInt8](repeating: 0, count: bytes)
    _ = SecRandomCopyBytes(nil, bytes, &data)
    return data.map { String(format: "%02x", $0) }.joined()
}

// MARK: - .luanmac.json config merge

func loadSavedConfig(documentRoot: String) -> [String: Any]? {
    let configPath = (documentRoot as NSString).appendingPathComponent(".luanmac.json")
    guard let data = FileManager.default.contents(atPath: configPath) else { return nil }
    let obj = try? JSONSerialization.jsonObject(with: data)
    return obj as? [String: Any]
}

// MARK: - Main

// Set the native warning bundle before any bridge log file can be opened.
LuanSetLocalizationBundle(cliLocalizationBundle)

guard var config = parseArgs() else {
    exit(EXIT_FAILURE)
}

// Expand tilde
if config.documentRoot.hasPrefix("~") {
    config.documentRoot = (config.documentRoot as NSString).expandingTildeInPath
}

// Ensure absolute path
if !config.documentRoot.hasPrefix("/") {
    config.documentRoot = FileManager.default.currentDirectoryPath + "/" + config.documentRoot
}
try? FileManager.default.createDirectory(atPath: config.documentRoot, withIntermediateDirectories: true)
switch acquireDocumentRootLock(config.documentRoot) {
case .acquired:
    break
case .alreadyRunning:
    fputs("!! LUAN_ALREADY_RUNNING\n", stderr)
    exit(73)
case .failed(let message):
    fputs("!! cannot lock document root: \(message)\n", stderr)
    exit(74)
}

// Only the CLI writes/rotates luan.log; the GUI owns per-launch parent logs.
// Retention is explicit: keep all evidence, never automatically delete it.
// Warn at 512 MiB total log size or less than 256 MiB free disk space.
let logDirectory = URL(fileURLWithPath: config.documentRoot)
var retainedLogBytes: Int64 = 0
if let logs = try? FileManager.default.contentsOfDirectory(at: logDirectory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
    for url in logs where url.lastPathComponent == "luan.log" || (url.lastPathComponent.hasPrefix("luan-") && url.pathExtension == "log") {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true {
            retainedLogBytes += Int64(values.fileSize ?? 0)
        }
    }
}
let freeBytes = (try? FileManager.default.attributesOfFileSystem(forPath: config.documentRoot)[.systemFreeSize] as? NSNumber)?.int64Value
if retainedLogBytes >= 512 * 1024 * 1024 || (freeBytes.map { $0 < 256 * 1024 * 1024 } ?? false) {
    let format = NSLocalizedString("native.log.capacityWarning", bundle: cliLocalizationBundle,
        value: "Log storage warning in %@: retained %.1f MiB, free %@ MiB. All logs are kept; archive or remove them manually after preserving evidence.", comment: "Log retention warning")
    let message = String(format: format, config.documentRoot, Double(retainedLogBytes) / 1048576,
        freeBytes.map { String(format: "%.1f", Double($0) / 1048576) }
            ?? NSLocalizedString("native.common.unavailable", bundle: cliLocalizationBundle, value: "unavailable", comment: "Unavailable disk capacity"))
    NSLog("%@", message)
    fputs("!! \(message)\n", stderr)
}
// Preserve the previous process log only after acquiring the workspace lock.
// Append on rotation failure: never truncate evidence from an abnormal exit.
let previousLogURL = URL(fileURLWithPath: config.documentRoot).appendingPathComponent("luan.log")
if FileManager.default.fileExists(atPath: previousLogURL.path) {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyyMMdd'T'HHmmssSSS'Z'"
    let archiveName = "luan-\(formatter.string(from: Date()))-\(UUID().uuidString).log"
    let archiveURL = previousLogURL.deletingLastPathComponent().appendingPathComponent(archiveName)
    do {
        try FileManager.default.moveItem(at: previousLogURL, to: archiveURL)
        fputs("[LuanMac lifecycle] previous-log archived=\(archiveName) pid=\(ProcessInfo.processInfo.processIdentifier)\n", stderr)
    } catch {
        let format = NSLocalizedString("native.log.archiveFailed", bundle: cliLocalizationBundle,
            value: "Cannot archive previous luan.log; preserving and appending: %@", comment: "Archive failure")
        let message = String(format: format, error.localizedDescription)
        NSLog("%@", message)
        fputs("!! \(message)\n", stderr)
    }
}

// Merge with .luanmac.json (CLI args override saved values). Environment
// secrets are accepted from the SwiftUI parent so unsaved UI settings still
// apply to the child process without exposing them in process arguments.
let saved = loadSavedConfig(documentRoot: config.documentRoot)
let savedInt: (String) -> Int? = { key in (saved?[key] as? NSNumber)?.intValue }
let savedStr: (String) -> String? = { key in saved?[key] as? String }
let inheritedEnv = ProcessInfo.processInfo.environment

func mergeSecret(_ current: String, envKey: String, savedKey: String) -> String {
    if !current.isEmpty { return current }
    if let value = inheritedEnv[envKey], !value.isEmpty { return value }
    if let value = savedStr(savedKey), !value.isEmpty { return value }
    return randomHex(bytes: 32)
}

var dirty = false
let originalSecrets = (config.jwtSecret, config.activationKey, config.wsToken, config.purgeToken)
config.jwtSecret = mergeSecret(config.jwtSecret, envKey: "JWT_SECRET", savedKey: "jwtSecret")
config.activationKey = mergeSecret(config.activationKey, envKey: "ACTIVATION_KEY", savedKey: "activationKey")
config.wsToken = mergeSecret(config.wsToken, envKey: "WS_TOKEN", savedKey: "wsToken")
config.purgeToken = mergeSecret(config.purgeToken, envKey: "PURGE_TOKEN", savedKey: "purgeToken")
dirty = originalSecrets.0 != config.jwtSecret || originalSecrets.1 != config.activationKey
    || originalSecrets.2 != config.wsToken || originalSecrets.3 != config.purgeToken

// Persist generated or inherited secrets so subsequent launches remain stable.
if dirty {
    let cfgPath = (config.documentRoot as NSString).appendingPathComponent(".luanmac.json")
    var cfg: [String: Any] = saved ?? [:]
    cfg["jwtSecret"] = config.jwtSecret
    cfg["activationKey"] = config.activationKey
    cfg["wsToken"] = config.wsToken
    cfg["purgeToken"] = config.purgeToken
    cfg["port"] = config.port
    if let data = try? JSONSerialization.data(withJSONObject: cfg, options: .prettyPrinted) {
        try? data.write(to: URL(fileURLWithPath: cfgPath))
    }
}

// Read port from saved config only if not explicitly set via CLI
// (parseArgs uses defaults, so check if saved has values)
if let savedPort = savedInt("port"), CommandLine.arguments.firstIndex(where: { $0 == "-p" || $0 == "--port" }) == nil {
    config.port = savedPort
}

// Set environment variables
func setEnv(_ key: String, _ value: String) { setenv(key, value, 1) }
if !config.execCode.isEmpty { setEnv("LUAN_EXEC_CODE", config.execCode) }
if !config.execScript.isEmpty {
    setEnv("LUAN_EXEC_SCRIPT", config.execScript)
    setEnv("LUAN_ARGC", String(config.scriptArgs.count))
    for (index, value) in config.scriptArgs.enumerated() {
        setEnv("LUAN_ARG_\(index)", value)
    }
}
setEnv("SERVICE_HOST", config.host)
setEnv("SERVICE_PORT", String(config.port))
setEnv("SQLITE_SOFT_HEAP_MB", String(config.sqliteSoftHeapMB))
setEnv("HTTP_USING_CORE", "true")
setEnv("HTTPD_USING_CORE", "true")
setEnv("JWT_SECRET", config.jwtSecret)
setEnv("ACTIVATION_KEY", config.activationKey)
setEnv("WS_TOKEN", config.wsToken)
setEnv("PURGE_TOKEN", config.purgeToken)
if config.debug { setEnv("DEBUG", "1") }
if config.sandboxUnrestricted { setEnv("SANDBOX_UNRESTRICTED", "1") }
if config.sslSkipVerify { setEnv("SSL_SKIP_VERIFY", "1") }

// Print non-sensitive startup info
print("luan runtime")
print("  document root: \(config.documentRoot)")
print("  listening on:  \(config.host):\(config.port)")

// Find runtime directory (plain Lua tree; entry core.lua from build.sh).
let exeDir = (CommandLine.arguments[0] as NSString).deletingLastPathComponent
let fm = FileManager.default
var runtimeDir = ""

func runtimeDirLooksValid(_ path: String) -> Bool {
    return fm.fileExists(atPath: path + "/core.lua")
}

// Primary: documentRoot/runtime (build.sh deploys here or symlinked).
let docRuntime = config.documentRoot + "/runtime"
let candidates = [
    // Inside .app bundle (binary at Contents/MacOS/luan)
    (exeDir as NSString).appendingPathComponent("../Resources/runtime"),
    // Alongside .app in Build/Products/Debug/ (Xcode dev layout)
    exeDir + "/LuanMac.app/Contents/Resources/runtime",
    // Development: xcodebuild output, runtime next to .app parent
    (exeDir as NSString).appendingPathComponent("../../../runtime"),
    // Fallback: next to binary
    exeDir + "/runtime",
]

var sourceDir = ""
for c in candidates {
    let resolved = (c as NSString).standardizingPath
    if runtimeDirLooksValid(resolved) {
        sourceDir = resolved
        break
    }
}

// A symlink may still resolve to a valid but stale runtime from another build.
// When a current build output is available, recreate the link unconditionally.
let docRuntimeIsSymlink = (try? fm.destinationOfSymbolicLink(atPath: docRuntime)) != nil
if docRuntimeIsSymlink && !sourceDir.isEmpty {
    try? fm.removeItem(atPath: docRuntime)
    try? fm.createSymbolicLink(atPath: docRuntime, withDestinationPath: sourceDir)
}

if runtimeDirLooksValid(docRuntime) {
    runtimeDir = docRuntime
} else if !sourceDir.isEmpty {
    // Create symlink so documentRoot/runtime always exists for next launch.
    try? fm.createDirectory(atPath: config.documentRoot, withIntermediateDirectories: true)
    if fm.fileExists(atPath: docRuntime) {
        try? fm.removeItem(atPath: docRuntime)
    }
    try? fm.createSymbolicLink(atPath: docRuntime, withDestinationPath: sourceDir)
    if runtimeDirLooksValid(docRuntime) {
        runtimeDir = docRuntime
    } else {
        runtimeDir = sourceDir
    }
}
if runtimeDir.isEmpty {
    fputs("error: cannot find runtime/ directory containing core.lua\n", stderr)
    fputs("  exe: \(exeDir)\n", stderr)
    fputs("  doc: \(config.documentRoot)\n", stderr)
    exit(EXIT_FAILURE)
}
print("  runtime dir:   \(runtimeDir)")


// Create and run LuaBridge inside this CLI child process. The SwiftUI app
// manages this process and never shares its Lua state or libevent bases.
let bridge = LuaBridge()

// A GUI-managed CLI exits when its parent closes the keepalive pipe. The
// parent-owned write end receives EOF after a crash or SIGKILL.
let parentPipeEnabled = inheritedEnv["LUAN_PARENT_PIPE"] == "1"
if parentPipeEnabled {
    let standardInput = FileHandle.standardInput
    standardInput.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty {
            handle.readabilityHandler = nil
            bridge.stop()
        }
    }
}

// CLI: output logs to stderr instead of NSLog.
LuanSetLogToStderr(true)
bridge.outputHandler = { chunk in
    fputs(chunk, stderr)
    fflush(stderr)
}

// Metrics are exposed through the authenticated Lua /_status endpoint.
// Keep process sampling inside the CLI child and out of stderr/log parsing.

// Signal handling for graceful shutdown.
signal(SIGINT) { _ in
    fputs("\nReceived SIGINT, shutting down...\n", stderr)
    bridge.stop()
}
signal(SIGTERM) { _ in
    fputs("\nReceived SIGTERM, shutting down...\n", stderr)
    bridge.stop()
}

let serviceEnv: [String: String] = [
    "SERVICE_HOST": config.host,
    "SERVICE_PORT": String(config.port),
    "SQLITE_SOFT_HEAP_MB": String(config.sqliteSoftHeapMB),
    "JWT_SECRET": config.jwtSecret,
    "ACTIVATION_KEY": config.activationKey,
    "WS_TOKEN": config.wsToken,
    "PURGE_TOKEN": config.purgeToken,
    "STATUS_TOKEN": inheritedEnv["STATUS_TOKEN"] ?? "",
]
if config.execCode.isEmpty && config.execScript.isEmpty {
    bridge.run(withDocumentRoot: config.documentRoot, env: serviceEnv)
} else {
    var scriptEnv = serviceEnv
    scriptEnv["LUAN_EXEC_CODE"] = config.execCode
    scriptEnv["LUAN_EXEC_SCRIPT"] = config.execScript
    bridge.runScript(withDocumentRoot: config.documentRoot, env: scriptEnv)
}
if parentPipeEnabled {
    FileHandle.standardInput.readabilityHandler = nil
}
if documentRootLockFD >= 0 {
    Darwin.close(documentRootLockFD)
    documentRootLockFD = -1
}

print("luan runtime stopped.")
