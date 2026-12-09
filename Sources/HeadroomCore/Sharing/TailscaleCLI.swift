#if os(macOS)
import Foundation

/// Failure categories mapped from `tailscale` stderr without ever logging raw stderr or auth
/// keys (`tskey-*`). Mirrors T3 Code's `TailscaleStderrDiagnostic` (`packages/tailscale/src/tailscale.ts`).
public enum TailscaleStderrDiagnostic: String, Codable, Equatable, Sendable {
    case noExistingHandler = "no-existing-handler"
    case notLoggedIn = "not-logged-in"
    case notRunning = "not-running"
    case permissionDenied = "permission-denied"
    case unsupportedTarget = "unsupported-target"
    case notInstalled = "not-installed"
    case timedOut = "timed-out"
    case funnelEnabled = "funnel-enabled"
    case portConflict = "port-conflict"
    case unknown = "unknown"

    /// Human-readable neutral status message for Mac Settings.
    public var userMessage: String {
        switch self {
        case .notInstalled: "Tailscale isn’t installed on this Mac."
        case .notRunning: "Tailscale isn’t running."
        case .notLoggedIn: "Sign in to Tailscale to advertise your tailnet address."
        case .permissionDenied: "Tailscale refused permission for Serve."
        case .unsupportedTarget: "Tailscale Serve only proxies localhost targets on this Mac."
        case .funnelEnabled: "Tailscale Funnel is active on this port. Disable Funnel before turning on Serve."
        case .portConflict: "Another service already uses this Tailscale Serve port."
        case .noExistingHandler: "Tailscale Serve isn’t configured on this port."
        case .timedOut: "Tailscale took too long to answer."
        case .unknown: "Tailscale reported an unexpected error."
        }
    }
}

/// Parsed subset of `tailscale status --json`.
public struct TailscaleStatus: Equatable, Sendable {
    public let running: Bool
    public let backendState: String
    /// MagicDNS hostname with trailing dot removed (e.g. `my-mac.tail99.ts.net`).
    public let dnsName: String?
    public let tailnetIPv4Addresses: [String]
    public let tailnetIPv6Addresses: [String]

    public init(
        running: Bool,
        backendState: String,
        dnsName: String?,
        tailnetIPv4Addresses: [String],
        tailnetIPv6Addresses: [String]
    ) {
        self.running = running
        self.backendState = backendState
        self.dnsName = dnsName
        self.tailnetIPv4Addresses = tailnetIPv4Addresses
        self.tailnetIPv6Addresses = tailnetIPv6Addresses
    }

    public func httpsBaseURL(servePort: UInt16 = DirectSyncProtocol.defaultTailscaleServePort) -> String? {
        guard running, let dnsName, !dnsName.isEmpty else { return nil }
        if servePort == 443 {
            return "https://\(dnsName)"
        }
        return "https://\(dnsName):\(servePort)"
    }
}

/// Parsed subset of `tailscale serve status --json` for one HTTPS port (P1-4, P1-5).
public struct TailscaleServePortStatus: Equatable, Sendable {
    public let hasFunnelEnabled: Bool
    /// The root (`/`) proxy target if one exists on this HTTPS port.
    public let existingProxyTarget: String?
    /// Anything else on the port: a TCP forward, plain HTTP, a file or text handler, a
    /// non-root path, a second proxy target, or a foreground `tailscale serve` session.
    public let hasOtherHandler: Bool

    public init(hasFunnelEnabled: Bool, existingProxyTarget: String?, hasOtherHandler: Bool = false) {
        self.hasFunnelEnabled = hasFunnelEnabled
        self.existingProxyTarget = existingProxyTarget
        self.hasOtherHandler = hasOtherHandler
    }

    /// True if anything on this port is not exactly Headroom's own proxy to `localPort`.
    /// Fails closed: an unrecognized handler is someone else's.
    public func conflictsWithLocalPort(_ localPort: UInt16) -> Bool {
        if hasOtherHandler { return true }
        guard let existingProxyTarget else { return false }
        return !Self.isLoopbackProxy(existingProxyTarget, to: localPort)
    }

    /// True only when the port holds Headroom's own route and nothing else, so turning it off
    /// can never remove a route the user made.
    public func isHeadroomRoute(localPort: UInt16) -> Bool {
        guard !hasOtherHandler, let existingProxyTarget else { return false }
        return Self.isLoopbackProxy(existingProxyTarget, to: localPort)
    }

    static func isLoopbackProxy(_ target: String, to localPort: UInt16) -> Bool {
        let expected = [
            "http://127.0.0.1:\(localPort)",
            "http://localhost:\(localPort)",
            "http://[::1]:\(localPort)",
        ]
        return expected.contains(DirectSyncEndpoint.normalizeBaseURL(target).lowercased())
    }
}

public enum TailscaleCLIResult<Value: Sendable>: Sendable {
    case success(Value)
    case failure(TailscaleStderrDiagnostic)
}

/// Bounded wrapper around the local `tailscale` CLI (no persistent daemon, strict timeouts,
/// process reaping, and redacted stderr classification).
public enum TailscaleCLI {
    public static let statusTimeout: TimeInterval = 3.5
    public static let serveTimeout: TimeInterval = 10.0

    /// The shared locator behind `TailscaleCLIRunner.live`.
    public static func locateExecutable() async -> URL? {
        await TailscaleExecutableLocator.shared.locate()
    }

    /// Classifies raw stderr without ever returning or logging the original text (prevents
    /// accidental `tskey-*` or node-name leakage).
    public static func classifyStderr(_ stderr: String) -> TailscaleStderrDiagnostic {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unknown }
        let low = trimmed.lowercased()
        if low.contains("handler does not exist") { return .noExistingHandler }
        if low.contains("not logged in") || low.contains("logged out") || low.contains("need login")
            || low.contains("needs login")
        {
            return .notLoggedIn
        }
        if low.contains("doesn't appear to be running") || low.contains("tailscale is stopped")
            || low.contains("tailscaled.service not running")
            || (low.contains("failed to connect to local tailscale")
                && (low.contains("connection refused") || low.contains("no such file")))
        {
            return .notRunning
        }
        if low.contains("permission denied") || low.contains("access denied")
            || low.contains("must be root") || low.contains("operation not permitted")
        {
            return .permissionDenied
        }
        if low.contains("doesn't support connecting to remote destinations") {
            return .unsupportedTarget
        }
        return .unknown
    }

    /// Parses `tailscale status --json` output into `TailscaleStatus`.
    public static func parseStatusJSON(_ data: Data) -> TailscaleStatus? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let backendState = (root["BackendState"] as? String) ?? ""
        let running = backendState == "Running"
        let selfNode = root["Self"] as? [String: Any]
        let rawDNS = (selfNode?["DNSName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        let dnsName = (rawDNS?.isEmpty == false) ? rawDNS : nil
        let ips = (selfNode?["TailscaleIPs"] as? [String]) ?? []
        let ipv4s = running ? ips.filter { TailscaleHostClassification.isTailscaleIPv4($0) } : []
        let ipv6s = running ? ips.filter { TailscaleHostClassification.isTailscaleIPv6($0) } : []
        return TailscaleStatus(
            running: running,
            backendState: backendState,
            dnsName: running ? dnsName : nil,
            tailnetIPv4Addresses: ipv4s,
            tailnetIPv6Addresses: ipv6s)
    }

    /// Parses `tailscale serve status --json` for `AllowFunnel` and existing handlers on
    /// `httpsPort` (P1-4, P1-5). Reads `TCP` (port → `HTTPS`/`HTTP`/`TCPForward`), `Web`
    /// (`host:port` → `Handlers` → path → `Proxy`/`Path`/`Text`) and `Foreground` sessions.
    public static func parseServeStatusJSON(_ data: Data, httpsPort: UInt16) -> TailscaleServePortStatus {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return TailscaleServePortStatus(hasFunnelEnabled: false, existingProxyTarget: nil)
        }
        return parseServeConfig(root, httpsPort: httpsPort)
    }

    private static func parseServeConfig(_ root: [String: Any], httpsPort: UInt16) -> TailscaleServePortStatus {
        let portSuffix = ":\(httpsPort)"
        var funnelEnabled = false
        if let allowFunnel = root["AllowFunnel"] as? [String: Any] {
            for (hostPort, enabledValue) in allowFunnel {
                if let enabled = enabledValue as? Bool, enabled, hostPort.hasSuffix(portSuffix) {
                    funnelEnabled = true
                }
            }
        }

        var proxyTargets: Set<String> = []
        var other = false

        if let tcp = root["TCP"] as? [String: Any], let entryValue = tcp[String(httpsPort)] {
            // Headroom's own route is HTTPS termination with nothing else on the port.
            let entry = entryValue as? [String: Any] ?? [:]
            let terminatesHTTPS = entry["HTTPS"] as? Bool == true
            let forwards = (entry["TCPForward"] as? String).map { !$0.isEmpty } ?? false
            let plainHTTP = entry["HTTP"] as? Bool == true
            if !terminatesHTTPS || forwards || plainHTTP { other = true }
        }

        if let web = root["Web"] as? [String: Any] {
            for (hostPort, entryValue) in web where hostPort.hasSuffix(portSuffix) {
                guard let entry = entryValue as? [String: Any],
                    let handlers = entry["Handlers"] as? [String: Any]
                else {
                    other = true
                    continue
                }
                for (path, handlerValue) in handlers {
                    guard path == "/", let handler = handlerValue as? [String: Any],
                        let proxy = handler["Proxy"] as? String, !proxy.isEmpty,
                        handler["Path"] == nil, handler["Text"] == nil
                    else {
                        other = true
                        continue
                    }
                    proxyTargets.insert(DirectSyncEndpoint.normalizeBaseURL(proxy).lowercased())
                }
            }
        }

        // A foreground `tailscale serve` (no `--bg`) is never Headroom's, which always uses `--bg`.
        if let foreground = root["Foreground"] as? [String: Any] {
            for (_, sessionValue) in foreground {
                guard let session = sessionValue as? [String: Any] else { continue }
                let nested = parseServeConfig(session, httpsPort: httpsPort)
                if nested.hasFunnelEnabled { funnelEnabled = true }
                if nested.hasOtherHandler || nested.existingProxyTarget != nil { other = true }
            }
        }

        if proxyTargets.count > 1 { other = true }
        return TailscaleServePortStatus(
            hasFunnelEnabled: funnelEnabled, existingProxyTarget: proxyTargets.sorted().first,
            hasOtherHandler: other)
    }

    /// Reads current Tailscale daemon status with a bounded timeout.
    public static func readStatus(runner: TailscaleCLIRunner = .live) async -> TailscaleCLIResult<TailscaleStatus> {
        guard let executable = await runner.locate() else { return .failure(.notInstalled) }
        let outcome = await runner.run(executable, ["status", "--json"], statusTimeout)
        switch outcome {
        case .timedOut:
            return .failure(.timedOut)
        case .completed(let exitCode, let stdout, let stderr):
            guard exitCode == 0 else { return .failure(classifyStderr(stderr)) }
            guard let status = parseStatusJSON(stdout) else { return .failure(.unknown) }
            if !status.running {
                return .failure(status.backendState == "NeedsLogin" ? .notLoggedIn : .notRunning)
            }
            return .success(status)
        }
    }

    /// Reads current Serve status for `httpsPort`.
    public static func readServeStatus(
        httpsPort: UInt16, runner: TailscaleCLIRunner = .live
    ) async -> TailscaleCLIResult<TailscaleServePortStatus> {
        guard let executable = await runner.locate() else { return .failure(.notInstalled) }
        let outcome = await runner.run(executable, ["serve", "status", "--json"], statusTimeout)
        switch outcome {
        case .timedOut:
            return .failure(.timedOut)
        case .completed(let exitCode, let stdout, let stderr):
            guard exitCode == 0 else { return .failure(classifyStderr(stderr)) }
            return .success(parseServeStatusJSON(stdout, httpsPort: httpsPort))
        }
    }

    /// Configures `tailscale serve --bg --https=<httpsPort> http://127.0.0.1:<localPort>` after
    /// verifying Funnel is off and nothing but Headroom's own route owns `httpsPort` (P1-4,
    /// P1-5). A route Headroom left behind (a crash skips `disableServe`) is adopted as it is.
    /// Fails closed when `serve status` cannot be verified (P2-6).
    public static func enableServe(
        httpsPort: UInt16, localPort: UInt16, runner: TailscaleCLIRunner = .live
    ) async -> TailscaleCLIResult<Void> {
        guard let executable = await runner.locate() else { return .failure(.notInstalled) }
        switch await readServeStatus(httpsPort: httpsPort, runner: runner) {
        case .success(let serveStatus):
            if serveStatus.hasFunnelEnabled { return .failure(.funnelEnabled) }
            if serveStatus.conflictsWithLocalPort(localPort) { return .failure(.portConflict) }
            if serveStatus.isHeadroomRoute(localPort: localPort) { return .success(()) }
        case .failure(.noExistingHandler):
            break
        case .failure(let diagnostic):
            return .failure(diagnostic)
        }
        let outcome = await runner.run(
            executable, ["serve", "--bg", "--https=\(httpsPort)", "http://127.0.0.1:\(localPort)"], serveTimeout)
        switch outcome {
        case .timedOut:
            return .failure(.timedOut)
        case .completed(let exitCode, _, let stderr):
            return exitCode == 0 ? .success(()) : .failure(classifyStderr(stderr))
        }
    }

    /// Removes Headroom's Tailscale Serve route on `httpsPort`. `serve --https=<port> off`
    /// clears everything on that port, so it runs only when the current status shows the port
    /// holds Headroom's own proxy to `localPort` and nothing else; anything else is left alone.
    public static func disableServe(
        httpsPort: UInt16, localPort: UInt16, runner: TailscaleCLIRunner = .live
    ) async -> TailscaleCLIResult<Void> {
        guard let executable = await runner.locate() else { return .failure(.notInstalled) }
        switch await readServeStatus(httpsPort: httpsPort, runner: runner) {
        case .success(let serveStatus):
            guard serveStatus.isHeadroomRoute(localPort: localPort) else { return .success(()) }
        case .failure(.noExistingHandler):
            return .success(())
        case .failure(let diagnostic):
            return .failure(diagnostic)
        }
        let outcome = await runner.run(executable, ["serve", "--https=\(httpsPort)", "off"], serveTimeout)
        switch outcome {
        case .timedOut:
            return .failure(.timedOut)
        case .completed(let exitCode, _, let stderr):
            if exitCode == 0 { return .success(()) }
            let diagnostic = classifyStderr(stderr)
            return diagnostic == .noExistingHandler ? .success(()) : .failure(diagnostic)
        }
    }

    // MARK: - Bounded Process Runner

    static func runProcess(executable: URL, arguments: [String], timeout: TimeInterval) async -> TailscaleProcessOutcome {
        await withCheckedContinuation { continuation in
            let workQueue = DispatchQueue(label: "com.kylezantos.headroom.tailscaleCLI.work")
            let timerQueue = DispatchQueue(label: "com.kylezantos.headroom.tailscaleCLI.timer")
            let ioQueue = DispatchQueue(label: "com.kylezantos.headroom.tailscaleCLI.io", attributes: .concurrent)

            workQueue.async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let finishLock = NSLock()
                var resumed = false
                func resumeOnce(_ outcome: TailscaleProcessOutcome) {
                    finishLock.lock()
                    defer { finishLock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: outcome)
                }

                // P1-2: timer runs on its own queue so blocking reads/waitUntilExit never starve it.
                let timer = DispatchSource.makeTimerSource(queue: timerQueue)
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    if process.isRunning {
                        process.terminate()
                        let pid = process.processIdentifier
                        timerQueue.asyncAfter(deadline: .now() + 0.5) {
                            if process.isRunning { kill(pid, SIGKILL) }
                        }
                    }
                    resumeOnce(.timedOut)
                }
                timer.resume()

                do {
                    try process.run()
                    // P1-2: drain stdout and stderr concurrently so large stderr never deadlocks.
                    let group = DispatchGroup()
                    final class DataBox: @unchecked Sendable { var data = Data() }
                    let stdoutBox = DataBox()
                    let stderrBox = DataBox()

                    group.enter()
                    ioQueue.async {
                        stdoutBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }
                    group.enter()
                    ioQueue.async {
                        stderrBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }

                    process.waitUntilExit()
                    group.wait()
                    timer.cancel()
                    let stderrText = String(data: stderrBox.data, encoding: .utf8) ?? ""
                    resumeOnce(.completed(
                        exitCode: process.terminationStatus,
                        stdout: stdoutBox.data,
                        stderr: stderrText))
                } catch {
                    timer.cancel()
                    resumeOnce(.completed(exitCode: -1, stdout: Data(), stderr: ""))
                }
            }
        }
    }
}

/// How one `tailscale` invocation ended.
public enum TailscaleProcessOutcome: Sendable, Equatable {
    case completed(exitCode: Int32, stdout: Data, stderr: String)
    case timedOut
}

/// Where `TailscaleCLI` finds and runs `tailscale`; tests replace both so nothing spawns.
public struct TailscaleCLIRunner: Sendable {
    public var locate: @Sendable () async -> URL?
    public var run: @Sendable (_ executable: URL, _ arguments: [String], _ timeout: TimeInterval) async
        -> TailscaleProcessOutcome

    public init(
        locate: @escaping @Sendable () async -> URL?,
        run: @escaping @Sendable (URL, [String], TimeInterval) async -> TailscaleProcessOutcome
    ) {
        self.locate = locate
        self.run = run
    }

    public static let live = TailscaleCLIRunner(
        locate: { await TailscaleExecutableLocator.shared.locate() },
        run: { executable, arguments, timeout in
            await TailscaleCLI.runProcess(executable: executable, arguments: arguments, timeout: timeout)
        })
}

/// The Tailscale operations `DirectSyncCoordinator` uses, injectable so tests never spawn
/// `tailscale`.
public struct TailscaleClient: Sendable {
    public var readStatus: @Sendable () async -> TailscaleCLIResult<TailscaleStatus>
    public var readServeStatus: @Sendable (_ httpsPort: UInt16) async -> TailscaleCLIResult<TailscaleServePortStatus>
    public var enableServe: @Sendable (_ httpsPort: UInt16, _ localPort: UInt16) async -> TailscaleCLIResult<Void>
    public var disableServe: @Sendable (_ httpsPort: UInt16, _ localPort: UInt16) async -> TailscaleCLIResult<Void>

    public init(
        readStatus: @escaping @Sendable () async -> TailscaleCLIResult<TailscaleStatus>,
        readServeStatus: @escaping @Sendable (UInt16) async -> TailscaleCLIResult<TailscaleServePortStatus>,
        enableServe: @escaping @Sendable (UInt16, UInt16) async -> TailscaleCLIResult<Void>,
        disableServe: @escaping @Sendable (UInt16, UInt16) async -> TailscaleCLIResult<Void>
    ) {
        self.readStatus = readStatus
        self.readServeStatus = readServeStatus
        self.enableServe = enableServe
        self.disableServe = disableServe
    }

    public static let live = TailscaleClient(
        readStatus: { await TailscaleCLI.readStatus() },
        readServeStatus: { await TailscaleCLI.readServeStatus(httpsPort: $0) },
        enableServe: { await TailscaleCLI.enableServe(httpsPort: $0, localPort: $1) },
        disableServe: { await TailscaleCLI.disableServe(httpsPort: $0, localPort: $1) })
}

/// Finds `tailscale` through the shared login-shell resolver, so a Finder launch sees the
/// same Homebrew or version-manager install Terminal does. The App Store build ships no CLI on
/// `PATH`, so its in-bundle binary is the last fallback. An actor, so the login shell never
/// runs on the main actor; a found path is kept while it stays executable, and a miss is
/// retried only after `missRetryInterval`, so a later install is noticed without a login shell
/// on every network change.
public actor TailscaleExecutableLocator {
    public static let shared = TailscaleExecutableLocator()
    public static let appBundlePath = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    public static let fallbackPaths = [
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
        appBundlePath,
    ]
    static let missRetryInterval: TimeInterval = 60

    private let resolve: @Sendable () -> String?
    private let isExecutable: @Sendable (String) -> Bool
    private let now: @Sendable () -> Date
    private var cached: String?
    private var missedAt: Date?

    public init(
        resolve: @escaping @Sendable () -> String? = {
            CLIExecutableResolver.resolve(named: "tailscale", fallbackPaths: TailscaleExecutableLocator.fallbackPaths)
        },
        isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.resolve = resolve
        self.isExecutable = isExecutable
        self.now = now
    }

    public func locate() -> URL? {
        if let cached, isExecutable(cached) { return URL(fileURLWithPath: cached) }
        cached = nil
        if let missedAt, now().timeIntervalSince(missedAt) < Self.missRetryInterval { return nil }
        guard let path = resolve() else {
            missedAt = now()
            return nil
        }
        cached = path
        missedAt = nil
        return URL(fileURLWithPath: path)
    }
}
#endif
