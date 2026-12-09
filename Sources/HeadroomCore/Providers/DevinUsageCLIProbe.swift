import Foundation
import Darwin

/// Typed failure returned by `DevinUsageSource`. Never carries raw CLI output, credentials,
/// account emails or paths.
public enum DevinUsageFailure: Sendable, Equatable {
    case cliNotFound
    case signedOut
    case unknownUI
    case formatChanged
    case transient

    public var outcome: ProviderSetupOutcome {
        switch self {
        case .cliNotFound: .devinCLIMissing
        case .signedOut: .devinSignedOut
        case .unknownUI: .devinUnknownUI
        case .formatChanged: .devinFormatChanged
        case .transient: .devinTransientCapture
        }
    }

    public var failureReason: FailureReason {
        .providerSetup(outcome)
    }
}

public enum DevinCaptureResult: Sendable, Equatable {
    case usage(ParsedDevinUsage, authPlanLabel: String?, email: String?)
    case noQuotaData(authPlanLabel: String?, email: String?)
    case failed(DevinUsageFailure)
}

public protocol DevinUsageSource: Sendable {
    func capture(home: DevinAccountHome) async -> DevinCaptureResult
}

/// Drives the official `devin` CLI only far enough to check `devin auth status` and open
/// `/usage` in a PTY. Neither step submits a model prompt or spends quota; `devin auth status`
/// short-circuits signed-out accounts before the TUI ever starts.
public struct DevinUsageCLIProbe: DevinUsageSource {
    public let executablePath: String?
    public let workingDirectory: String
    public let authTimeout: TimeInterval
    public let bootTimeout: TimeInterval
    public let panelTimeout: TimeInterval
    private let executableResolver: @Sendable () -> String?
    private let now: @Sendable () -> Date

    public init(
        executablePath: String? = nil,
        workingDirectory: String = DevinCLI.defaultWorkingDirectory.path,
        authTimeout: TimeInterval = 10,
        bootTimeout: TimeInterval = 15,
        panelTimeout: TimeInterval = 15,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.executablePath = executablePath
        self.workingDirectory = workingDirectory
        self.authTimeout = authTimeout
        self.bootTimeout = bootTimeout
        self.panelTimeout = panelTimeout
        self.executableResolver = { DevinCLI.resolveExecutable() }
        self.now = now
    }

    init(
        executableResolver: @escaping @Sendable () -> String?,
        workingDirectory: String = DevinCLI.defaultWorkingDirectory.path,
        authTimeout: TimeInterval = 10,
        bootTimeout: TimeInterval = 15,
        panelTimeout: TimeInterval = 15,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.executablePath = nil
        self.workingDirectory = workingDirectory
        self.authTimeout = authTimeout
        self.bootTimeout = bootTimeout
        self.panelTimeout = panelTimeout
        self.executableResolver = executableResolver
        self.now = now
    }

    public func capture(home: DevinAccountHome) async -> DevinCaptureResult {
        return await CLIProcessThread.run { [executablePath, executableResolver, workingDirectory, authTimeout, bootTimeout, panelTimeout, now] in
            let resolvedPath = executablePath ?? executableResolver()
            guard let devinPath = resolvedPath,
                  FileManager.default.isExecutableFile(atPath: devinPath)
            else { return .failed(.cliNotFound) }

            do {
                try FileManager.default.createDirectory(
                    atPath: workingDirectory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o700],
                    ofItemAtPath: workingDirectory
                )
            } catch {
                return .failed(.transient)
            }

            let loginPath = CLIExecutableResolver.resolveLoginPath(
                fallback: "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            )
            let environment = DevinCLI.environment(
                inherited: ProcessInfo.processInfo.environment,
                home: home,
                loginPath: loginPath
            )

            switch Self.runAuthStatus(
                devinPath: devinPath,
                environment: environment,
                workingDirectory: workingDirectory,
                deadline: authTimeout
            ) {
            case .loggedOut:
                return .failed(.signedOut)
            case .transient:
                return .failed(.transient)
            case .loggedIn(let planLabel, let email):
                return Self.runPanelProbe(
                    devinPath: devinPath,
                    environment: environment,
                    workingDirectory: workingDirectory,
                    bootTimeout: bootTimeout,
                    panelTimeout: panelTimeout,
                    authPlanLabel: planLabel,
                    email: email,
                    now: now
                )
            }
        }
    }

    /// Runs `devin auth status` non-interactively via `StdioChildProcess` with `/dev/null`
    /// stdin and stderr discarded.
    static func runAuthStatus(
        devinPath: String,
        environment: [String: String],
        workingDirectory: String,
        deadline: TimeInterval,
        interpreter: String? = nil
    ) -> DevinAuthStatus {
        let arguments = (interpreter.map { [$0, devinPath] } ?? [devinPath]) + ["auth", "status"]
        guard let process = StdioChildProcess.spawn(
            path: interpreter ?? devinPath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            stdin: .nullDevice
        ) else { return .transient }
        defer { process.terminate() }

        let end = Date().addingTimeInterval(deadline)
        var output = Data()
        while Date() < end, output.count < 32_768, process.readOutput(into: &output, deadline: end) {}
        guard process.exitCode(within: max(0, end.timeIntervalSinceNow)) == 0 else {
            return .transient
        }
        return DevinAuthStatusParser.parse(String(decoding: output, as: UTF8.self))
    }

    private static func runPanelProbe(
        devinPath: String,
        environment baseEnvironment: [String: String],
        workingDirectory: String,
        bootTimeout: TimeInterval,
        panelTimeout: TimeInterval,
        authPlanLabel: String?,
        email: String?,
        now: @Sendable () -> Date
    ) -> DevinCaptureResult {
        var master: Int32 = -1
        var slave: Int32 = -1
        var window = winsize(ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &window) == 0 else { return .failed(.transient) }

        var actions = posix_spawn_file_actions_t(bitPattern: 0)
        posix_spawn_file_actions_init(&actions)
        if #available(macOS 26.0, *) {
            posix_spawn_file_actions_addchdir(&actions, workingDirectory)
        } else {
            posix_spawn_file_actions_addchdir_np(&actions, workingDirectory)
        }
        posix_spawn_file_actions_adddup2(&actions, slave, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, slave, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, slave, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&actions, master)

        var attributes = posix_spawnattr_t(bitPattern: 0)
        posix_spawnattr_init(&attributes)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        // `--process-model in-process` avoids spawning or mutating the user's background
        // daemon; `--respect-workspace-trust false` covers only Headroom's own empty,
        // owner-only probe folder so no user directory is ever auto-trusted.
        let arguments = [
            devinPath,
            "--process-model", "in-process",
            "--respect-workspace-trust", "false",
        ]
        var env = baseEnvironment
        env["TERM"] = "xterm-256color"
        env["COLUMNS"] = "120"
        env["LINES"] = "40"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["PWD"] = workingDirectory

        let cArguments = arguments.map { strdup($0) } + [nil]
        let cEnvironment = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            cArguments.forEach { free($0) }
            cEnvironment.forEach { free($0) }
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, devinPath, &actions, &attributes, cArguments, cEnvironment)
        close(slave)
        guard spawnStatus == 0 else {
            close(master)
            return .failed(.transient)
        }

        // Close the master descriptor before killing the process group (#273) so the child
        // does not block flushing pending output and become a zombie.
        func teardown() {
            close(master)
            terminateProcessGroup(pid)
        }

        var bootBuffer = Data()
        _ = drainUntil(
            master: master,
            maxSeconds: bootTimeout,
            into: &bootBuffer,
            condition: isBootScreen
        )
        let bootText = ANSI.strip(String(decoding: bootBuffer, as: UTF8.self))
        if isLoginPrompt(bootText) {
            teardown()
            return .failed(.signedOut)
        }
        guard isReadyPrompt(bootText) else {
            teardown()
            return bootText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .failed(.transient)
                : .failed(.unknownUI)
        }

        // Let the initial TUI session bootstrap finish before typing `/usage`.
        drain(master: master, maxSeconds: 2.0, quiet: 0.8, into: &bootBuffer)
        let settledText = ANSI.strip(String(decoding: bootBuffer, as: UTF8.self))
        if isLoginPrompt(settledText) {
            teardown()
            return .failed(.signedOut)
        }

        writeText("/usage", to: master)
        var autocompleteBuffer = Data()
        _ = drainUntil(
            master: master,
            maxSeconds: 3.0,
            into: &autocompleteBuffer,
            condition: isUsageAutocompleteSelected
        )
        let autocompleteText = ANSI.strip(String(decoding: autocompleteBuffer, as: UTF8.self))
        guard isUsageAutocompleteSelected(autocompleteText) else {
            teardown()
            return .failed(.unknownUI)
        }

        // One CR invokes the positively matched `/usage` slash command without ever
        // submitting a model prompt.
        writeText("\r", to: master)
        var panelBuffer = Data()
        let panelAppeared = drainUntil(
            master: master,
            maxSeconds: panelTimeout,
            into: &panelBuffer,
            condition: isUsagePanel
        )
        if panelAppeared {
            drain(master: master, maxSeconds: 2.0, quiet: 0.4, into: &panelBuffer)
        }
        teardown()

        let captured = ANSI.strip(String(decoding: panelBuffer, as: UTF8.self))
        guard isUsagePanel(captured) else {
            return .failed(.transient)
        }

        switch DevinUsageParser.parse(captured, now: now()) {
        case .usage(let parsed):
            return .usage(parsed, authPlanLabel: authPlanLabel, email: email)
        case .noQuotaData:
            return .noQuotaData(authPlanLabel: authPlanLabel, email: email)
        case .unparseable:
            return .failed(.formatChanged)
        }
    }

    // MARK: - Positive TUI screen gates

    static func isReadyPrompt(_ strippedText: String) -> Bool {
        guard !isLoginPrompt(strippedText) else { return false }
        return strippedText.localizedCaseInsensitiveContains("Devin CLI")
            && strippedText.localizedCaseInsensitiveContains("Ask Devin")
    }

    static func isLoginPrompt(_ strippedText: String) -> Bool {
        strippedText.localizedCaseInsensitiveContains("Not logged in.")
            || strippedText.localizedCaseInsensitiveContains("Please authenticate to continue")
            || strippedText.localizedCaseInsensitiveContains("Run `devin auth login`")
    }

    static func isBootScreen(_ strippedText: String) -> Bool {
        isReadyPrompt(strippedText) || isLoginPrompt(strippedText)
    }

    /// Positive allowlist for the `/usage` slash-command autocomplete row so the single CR
    /// we send cannot accidentally dispatch arbitrary prompt text.
    static func isUsageAutocompleteSelected(_ strippedText: String) -> Bool {
        strippedText.firstMatch(
            of: /\/usage\s+Show session usage/.ignoresCase()
        ) != nil
    }

    static func isUsagePanel(_ strippedText: String) -> Bool {
        if strippedText.localizedCaseInsensitiveContains("No quota data available") {
            return true
        }
        let hasRow = strippedText.firstMatch(
            of: /(?:Daily|Weekly)\b.*?\d+(?:\.\d+)?%\s+used\b/.ignoresCase()
        ) != nil
        let hasSessionFooter = strippedText.localizedCaseInsensitiveContains("No usage yet in this session")
            || strippedText.localizedCaseInsensitiveContains("This session")
        return hasRow && hasSessionFooter
    }

    // MARK: - PTY I/O and process teardown

    private static let dsrCursorQuery = Data("\u{1B}[6n".utf8)
    private static let oscBackgroundQuery = Data("\u{1B}]11;?".utf8)
    private static let maxQueryOverlap = 8

    /// Scans the newly appended bytes together with a short overlap from the prior buffer tail
    /// so queries split across two `read()` chunks are answered without replying twice.
    private static func answerTerminalQueries(
        previousTail: Data,
        newChunk: Data,
        master: Int32
    ) {
        var window = Data(capacity: previousTail.count + newChunk.count)
        window.append(previousTail)
        window.append(newChunk)
        let boundary = previousTail.count
        if let match = window.range(of: dsrCursorQuery), match.upperBound > boundary {
            writeText("\u{1B}[1;1R", to: master)
        }
        if let match = window.range(of: oscBackgroundQuery), match.upperBound > boundary {
            writeText("\u{1B}]11;rgb:0000/0000/0000\u{07}", to: master)
        }
    }

    private static func writeText(_ text: String, to fd: Int32) {
        _ = text.withCString { write(fd, $0, strlen($0)) }
    }

    private static func drain(
        master: Int32,
        maxSeconds: TimeInterval,
        quiet: TimeInterval,
        into buffer: inout Data
    ) {
        let deadline = Date().addingTimeInterval(maxSeconds)
        var lastData = Date()
        var descriptor = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
        while Date() < deadline {
            let quietRemaining = quiet - Date().timeIntervalSince(lastData)
            if !(quietRemaining > 0) { return }
            let timeoutMS = Int32(min(100, max(10, quietRemaining * 1000)))
            let ready = poll(&descriptor, 1, timeoutMS)
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if ready == 0 { continue }
            var chunk = [UInt8](repeating: 0, count: 8_192)
            let count = read(master, &chunk, chunk.count)
            if count <= 0 { return }
            let previousTail = buffer.suffix(maxQueryOverlap)
            let bytes = Data(chunk.prefix(count))
            buffer.append(bytes)
            lastData = Date()
            answerTerminalQueries(previousTail: previousTail, newChunk: bytes, master: master)
        }
    }

    private static func drainUntil(
        master: Int32,
        maxSeconds: TimeInterval,
        into buffer: inout Data,
        condition: (String) -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(maxSeconds)
        var descriptor = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
        while Date() < deadline {
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if ready == 0 { continue }
            var chunk = [UInt8](repeating: 0, count: 8_192)
            let count = read(master, &chunk, chunk.count)
            if count <= 0 { return false }
            let previousTail = buffer.suffix(maxQueryOverlap)
            let bytes = Data(chunk.prefix(count))
            buffer.append(bytes)
            answerTerminalQueries(previousTail: previousTail, newChunk: bytes, master: master)
            let stripped = ANSI.strip(String(decoding: buffer, as: UTF8.self))
            if condition(stripped) { return true }
        }
        return false
    }

    private static func terminateProcessGroup(_ pid: pid_t) {
        guard pid > 0 else { return }
        var status: Int32 = 0
        var leaderReaped = false
        let initial = waitpid(pid, &status, WNOHANG)
        if initial == pid || (initial == -1 && errno == ECHILD) {
            leaderReaped = true
            if kill(-pid, 0) != 0 { return }
        }

        kill(-pid, SIGTERM)
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            if !leaderReaped {
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid || (result == -1 && errno == ECHILD) { leaderReaped = true }
            }
            if leaderReaped, kill(-pid, 0) != 0 { return }
            usleep(20_000)
        }
        kill(-pid, SIGKILL)
        let killDeadline = Date().addingTimeInterval(0.5)
        while Date() < killDeadline {
            if !leaderReaped {
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid || (result == -1 && errno == ECHILD) { leaderReaped = true }
            }
            if leaderReaped, kill(-pid, 0) != 0 { return }
            usleep(20_000)
        }
        if !leaderReaped {
            ChildProcessReaper.reapWhenExited(pid)
        }
    }
}
