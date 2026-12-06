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
    /// Existing proxy target string if a handler already exists on this HTTPS port.
    public let existingProxyTarget: String?

    public init(hasFunnelEnabled: Bool, existingProxyTarget: String?) {
        self.hasFunnelEnabled = hasFunnelEnabled
        self.existingProxyTarget = existingProxyTarget
    }

    /// True if an existing handler belongs to another service (not our localhost port).
    public func conflictsWithLocalPort(_ localPort: UInt16) -> Bool {
        guard let existingProxyTarget else { return false }
        let expected = [
            "http://127.0.0.1:\(localPort)",
            "http://localhost:\(localPort)",
            "http://[::1]:\(localPort)",
        ]
        let normalized = DirectSyncEndpoint.normalizeBaseURL(existingProxyTarget).lowercased()
        return !expected.contains(normalized)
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

    private static let candidatePaths = [
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]

    public static func locateExecutable() -> URL? {
        let fm = FileManager.default
        for path in candidatePaths where fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/tailscale"
                if fm.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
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

    /// Parses `tailscale serve status --json` for `AllowFunnel` and existing HTTPS handlers on
    /// `httpsPort` (P1-4, P1-5).
    public static func parseServeStatusJSON(_ data: Data, httpsPort: UInt16) -> TailscaleServePortStatus {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return TailscaleServePortStatus(hasFunnelEnabled: false, existingProxyTarget: nil)
        }
        let portSuffix = ":\(httpsPort)"
        var funnelEnabled = false
        if let allowFunnel = root["AllowFunnel"] as? [String: Any] {
            for (hostPort, enabledValue) in allowFunnel {
                if let enabled = enabledValue as? Bool, enabled, hostPort.hasSuffix(portSuffix) {
                    funnelEnabled = true
                }
            }
        }
        var existingProxy: String?
        if let web = root["Web"] as? [String: Any] {
            for (hostPort, entryValue) in web where hostPort.hasSuffix(portSuffix) {
                if let entry = entryValue as? [String: Any],
                    let handlers = entry["Handlers"] as? [String: Any],
                    let rootHandler = (handlers["/"] ?? handlers.values.first) as? [String: Any],
                    let proxy = rootHandler["Proxy"] as? String
                {
                    existingProxy = proxy
                    break
                }
            }
        }
        return TailscaleServePortStatus(hasFunnelEnabled: funnelEnabled, existingProxyTarget: existingProxy)
    }

    /// Reads current Tailscale daemon status with a bounded timeout.
    public static func readStatus() async -> TailscaleCLIResult<TailscaleStatus> {
        guard let executable = locateExecutable() else { return .failure(.notInstalled) }
        let outcome = await run(executable: executable, arguments: ["status", "--json"], timeout: statusTimeout)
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
    public static func readServeStatus(httpsPort: UInt16) async -> TailscaleCLIResult<TailscaleServePortStatus> {
        guard let executable = locateExecutable() else { return .failure(.notInstalled) }
        let outcome = await run(
            executable: executable, arguments: ["serve", "status", "--json"], timeout: statusTimeout)
        switch outcome {
        case .timedOut:
            return .failure(.timedOut)
        case .completed(let exitCode, let stdout, let stderr):
            guard exitCode == 0 else { return .failure(classifyStderr(stderr)) }
            return .success(parseServeStatusJSON(stdout, httpsPort: httpsPort))
        }
    }

    /// Configures `tailscale serve --bg --https=<httpsPort> http://127.0.0.1:<localPort>` after
    /// verifying Funnel is off and no conflicting third-party handler owns `httpsPort` (P1-4, P1-5).
    /// Fails closed when `serve status` cannot be verified (P2-6).
    public static func enableServe(httpsPort: UInt16, localPort: UInt16) async -> TailscaleCLIResult<Void> {
        guard let executable = locateExecutable() else { return .failure(.notInstalled) }
        switch await readServeStatus(httpsPort: httpsPort) {
        case .success(let serveStatus):
            if serveStatus.hasFunnelEnabled { return .failure(.funnelEnabled) }
            if serveStatus.conflictsWithLocalPort(localPort) { return .failure(.portConflict) }
        case .failure(.noExistingHandler):
            break
        case .failure(let diagnostic):
            return .failure(diagnostic)
        }
        let outcome = await run(
            executable: executable,
            arguments: ["serve", "--bg", "--https=\(httpsPort)", "http://127.0.0.1:\(localPort)"],
            timeout: serveTimeout)
        switch outcome {
        case .timedOut:
            return .failure(.timedOut)
        case .completed(let exitCode, _, let stderr):
            return exitCode == 0 ? .success(()) : .failure(classifyStderr(stderr))
        }
    }

    /// Removes our Tailscale Serve handler on `httpsPort`.
    public static func disableServe(httpsPort: UInt16) async -> TailscaleCLIResult<Void> {
        guard let executable = locateExecutable() else { return .failure(.notInstalled) }
        let outcome = await run(
            executable: executable,
            arguments: ["serve", "--https=\(httpsPort)", "off"],
            timeout: serveTimeout)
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

    private enum ProcessOutcome: Sendable {
        case completed(exitCode: Int32, stdout: Data, stderr: String)
        case timedOut
    }

    private static func run(executable: URL, arguments: [String], timeout: TimeInterval) async -> ProcessOutcome {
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
                func resumeOnce(_ outcome: ProcessOutcome) {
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
#endif
