import Darwin
import Foundation

/// Parsed read-only balance from Google's official `colab` CLI (`colab --auth=oauth2 usage`).
public struct AntigravityGPUCredits: Sendable, Equatable {
    public let balanceUnits: Double
    public let usageRatePerHour: Double?
    public let activeAssignments: Int?

    public init(balanceUnits: Double, usageRatePerHour: Double? = nil, activeAssignments: Int? = nil) {
        self.balanceUnits = balanceUnits
        self.usageRatePerHour = usageRatePerHour
        self.activeAssignments = activeAssignments
    }
}

/// What one `colab usage` check returned. Failures degrade cleanly to `.unavailable` and never
/// fail the Antigravity quota snapshot.
public enum AntigravityGPUCreditsReading: Sendable, Equatable {
    case balance(AntigravityGPUCredits)
    case unavailable
}

/// Injectable seam consumed by `AntigravityProvider` while `showsAntigravityColabCredits` is on.
public protocol AntigravityGPUCreditsSource: Sendable {
    func capture() async -> AntigravityGPUCreditsReading
}

/// Pure parser for Google's official `colab usage` text output:
/// ```
/// Current balance: 2608.04 compute units
/// Usage rate: 0.00/hr
/// Active assignments: 0
/// ```
public enum ColabUsageParser {
    public static func parse(_ output: String) -> AntigravityGPUCredits? {
        var balance: Double?
        var rate: Double?
        var active: Int?

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()

            if lower.hasPrefix("current balance:") {
                let valuePart = line.dropFirst("current balance:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = firstFiniteNumber(in: valuePart), parsed >= 0 {
                    balance = parsed
                }
            } else if lower.hasPrefix("usage rate:") {
                let valuePart = line.dropFirst("usage rate:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = firstFiniteNumber(in: valuePart), parsed >= 0 {
                    rate = parsed
                }
            } else if lower.hasPrefix("active assignments:") {
                let valuePart = line.dropFirst("active assignments:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = firstFiniteNumber(in: valuePart), parsed >= 0 {
                    active = Int(parsed.rounded())
                }
            }
        }

        guard let balance else { return nil }
        return AntigravityGPUCredits(
            balanceUnits: balance,
            usageRatePerHour: rate,
            activeAssignments: active
        )
    }

    private static func firstFiniteNumber(in text: String) -> Double? {
        let token = text.split(whereSeparator: { $0.isWhitespace || $0 == "/" }).first.map(String.init) ?? ""
        let normalized = token.replacingOccurrences(of: ",", with: "")
        guard !normalized.isEmpty, let value = Double(normalized), value.isFinite else { return nil }
        return value
    }
}

/// Official `colab` CLI reader (`google-colab-cli`), strictly read-only (`colab --auth=oauth2 usage`).
/// Owns no credentials, never reads OAuth files or cookies, discards stderr, and bounds both
/// awake runtime and stdout so a broken CLI can never stall Antigravity polling.
public struct ColabCLIGPUCreditsSource: AntigravityGPUCreditsSource {
    public struct CommandOutput: Sendable, Equatable {
        public let exitCode: Int32?
        public let stdout: Data

        public init(exitCode: Int32?, stdout: Data) {
            self.exitCode = exitCode
            self.stdout = stdout
        }
    }

    public typealias ResolveExecutable = @Sendable (_ name: String) -> String?
    public typealias RunCommand = @Sendable (_ executable: String, _ arguments: [String], _ timeout: TimeInterval, _ maxBytes: Int) -> CommandOutput

    private static let timeoutSeconds: TimeInterval = 20
    private static let termGraceSeconds: TimeInterval = 2.0
    private static let stdoutCapBytes = 4_096

    private let resolveExecutable: ResolveExecutable
    private let runCommand: RunCommand
    private let command: @Sendable () -> String?
    private let isBuiltIn: Bool

    /// - Parameters:
    ///   - command: the account's own `colab` command (`Preferences.antigravityColabCommand`),
    ///     read on every capture. A leading `~/` is the user's home.
    ///   - isBuiltIn: whether this is the built-in Antigravity account. Only the built-in one
    ///     falls back to `colab` on `PATH`; an extra account without its own command reads
    ///     nothing, so it never shows the built-in account's balance.
    public init(
        resolveExecutable: @escaping ResolveExecutable = ColabCLIGPUCreditsSource.defaultResolve,
        runCommand: @escaping RunCommand = ColabCLIGPUCreditsSource.defaultRun,
        command: @escaping @Sendable () -> String? = { nil },
        isBuiltIn: Bool = true
    ) {
        self.resolveExecutable = resolveExecutable
        self.runCommand = runCommand
        self.command = command
        self.isBuiltIn = isBuiltIn
    }

    public func capture() async -> AntigravityGPUCreditsReading {
        guard let invocation = resolvedInvocation() else { return .unavailable }
        let output = await Task.detached(priority: .utility) { [runCommand] in
            runCommand(invocation.executable, invocation.arguments, Self.timeoutSeconds, Self.stdoutCapBytes)
        }.value
        guard output.exitCode == 0,
              let text = String(data: output.stdout, encoding: .utf8),
              let parsed = ColabUsageParser.parse(text)
        else { return .unavailable }
        return .balance(parsed)
    }

    func resolvedInvocation() -> (executable: String, arguments: [String])? {
        if let configured = command()?.trimmingCharacters(in: .whitespacesAndNewlines), !configured.isEmpty {
            let path = configured.hasPrefix("~/")
                ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(String(configured.dropFirst(2))).path
                : configured
            // A bare name is looked up like `colab`; a path must be executable as given.
            let executable = path.contains("/")
                ? (FileManager.default.isExecutableFile(atPath: path) ? path : nil)
                : resolveExecutable(path)
            return executable.map { ($0, ["--auth=oauth2", "usage"]) }
        }
        guard isBuiltIn else { return nil }
        // Only an installed `colab`. No `uvx` fallback: it would run whatever version PyPI
        // serves on every poll, under a Python that may not hold the user's Colab login, and
        // the timeout stops `uvx` but not the `colab` it starts.
        return resolveExecutable("colab").map { ($0, ["--auth=oauth2", "usage"]) }
    }

    public static func defaultResolve(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fallbacks = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(home)/.local/bin/\(name)",
        ]
        return CLIExecutableResolver.resolve(named: name, fallbackPaths: fallbacks)
    }

    public static func defaultRun(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        maxBytes: Int
    ) -> CommandOutput {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = CLIExecutableResolver.resolveLoginPath(
            fallback: env["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        )
        return runProcess(
            executable: executable,
            arguments: arguments,
            environment: env,
            timeout: timeout,
            termGrace: termGraceSeconds,
            maxBytes: maxBytes,
            uptime: { ProcessInfo.processInfo.systemUptime }
        )
    }

    /// Runs a child process bounded by awake uptime rather than wall-clock `Date()` so Mac
    /// sleep/wake never falsely times out `colab` mid-OAuth-refresh (where `keyring`'s macOS
    /// backend deletes and re-adds the Keychain item non-atomically). Drains stdout while
    /// running, allows a real `SIGTERM` grace window before `SIGKILL`, and reaps the child.
    static func runProcess(
        executable: String,
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval,
        termGrace: TimeInterval = termGraceSeconds,
        maxBytes: Int,
        uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> CommandOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return CommandOutput(exitCode: nil, stdout: Data())
        }

        // Close the write end in the parent so EOF is observed as soon as the child exits.
        try? stdoutPipe.fileHandleForWriting.close()
        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var captured = Data()
        var pipeOpen = true

        func drainReadable(waitMs: Int32) {
            guard pipeOpen else {
                if waitMs > 0 { Thread.sleep(forTimeInterval: TimeInterval(waitMs) / 1_000) }
                return
            }
            var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, waitMs)
            guard ready > 0 else { return }
            var chunk = [UInt8](repeating: 0, count: 4_096)
            let count = Darwin.read(readFD, &chunk, chunk.count)
            if count > 0 {
                let remaining = max(0, maxBytes - captured.count)
                if remaining > 0 {
                    captured.append(contentsOf: chunk.prefix(min(count, remaining)))
                }
            } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                pipeOpen = false
            }
        }

        let deadline = uptime() + timeout
        while process.isRunning && uptime() < deadline {
            drainReadable(waitMs: 50)
        }

        if process.isRunning {
            process.terminate()
            let graceDeadline = uptime() + max(0, termGrace)
            while process.isRunning && uptime() < graceDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                let reapDeadline = uptime() + 0.5
                while process.isRunning && uptime() < reapDeadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if process.isRunning {
                    Thread.detachNewThread { process.waitUntilExit() }
                }
            }
            try? stdoutPipe.fileHandleForReading.close()
            return CommandOutput(exitCode: nil, stdout: Data())
        }

        // Child exited; drain any bytes already buffered in the pipe without blocking.
        while pipeOpen {
            var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&descriptor, 1, 0) > 0 else { break }
            var chunk = [UInt8](repeating: 0, count: 4_096)
            let count = Darwin.read(readFD, &chunk, chunk.count)
            if count > 0 {
                let remaining = max(0, maxBytes - captured.count)
                if remaining > 0 {
                    captured.append(contentsOf: chunk.prefix(min(count, remaining)))
                }
            } else {
                break
            }
        }
        try? stdoutPipe.fileHandleForReading.close()
        process.waitUntilExit()
        return CommandOutput(exitCode: process.terminationStatus, stdout: captured)
    }
}

/// The words and number the popover's Colab line prints (`UsageSnapshot.colabComputeUnits`).
/// A balance with no limit and no reset, so it has no percentage, meter or countdown.
public enum ColabBalanceText {
    public static let label = "Colab GPU"
    /// Printed after the number in the suffix column, where a meter prints "left".
    public static let term = "units"
    public static let help =
        "Your Google Colab compute-unit balance, read with the colab command-line tool. Colab reports no limit or reset, so there is no meter."

    /// Whole units, rounded down so the line never claims more than the account holds.
    public static func units(_ value: Double, locale: Locale = .current) -> String {
        let whole = max(0, value.rounded(.down))
        return whole.formatted(.number.precision(.fractionLength(0)).grouping(.automatic).locale(locale))
    }

    public static func spoken(_ value: Double, locale: Locale = .current) -> String {
        "\(label) balance, \(units(value, locale: locale)) compute units"
    }
}
