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

            // The folder's project config keeps the user's imported MCP servers from starting
            // on every read; without it, no `devin` process is started.
            do {
                try DevinCLI.ensureProbeWorkspace(at: workingDirectory)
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
        let arguments = (interpreter.map { [$0, devinPath] } ?? [devinPath]) + ["auth", "status", "--process-model", "in-process"]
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
        var window = winsize(ws_row: UInt16(DevinTerminalScreen.height), ws_col: UInt16(DevinTerminalScreen.width), ws_xpixel: 0, ws_ypixel: 0)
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
        // DV-KTD3: selection is a 256-color background. An inherited NO_COLOR (common
        // in terminal harnesses) removes that evidence, so pin the PTY's color contract.
        env["NO_COLOR"] = nil
        env["FORCE_COLOR"] = "2"
        env["COLUMNS"] = String(DevinTerminalScreen.width)
        env["LINES"] = String(DevinTerminalScreen.height)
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
        let repaintAt = Date().addingTimeInterval(2.5)
        var repainted = false
        _ = drainUntil(
            master: master,
            maxSeconds: bootTimeout,
            into: &bootBuffer,
            condition: isBootScreen,
            onWait: {
                // DV-KTD3: CLI 3000.17.16 answers capability negotiation but leaves its
                // first frame empty until a resize. No input bytes authorize this nudge.
                guard !repainted, !(Date() < repaintAt) else { return }
                repainted = true
                nudgeTerminal(master: master, pid: pid)
            }
        )
        let bootText = screenText(String(decoding: bootBuffer, as: UTF8.self))
        if isLoginPrompt(bootText) {
            teardown()
            return .failed(.signedOut)
        }
        guard isReadyText(bootText) else {
            teardown()
            return bootText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .failed(.transient)
                : .failed(.unknownUI)
        }

        // Let the initial TUI session bootstrap finish before typing `/usage`.
        drain(master: master, maxSeconds: 2.0, quiet: 0.8, into: &bootBuffer)
        let settledText = screenText(String(decoding: bootBuffer, as: UTF8.self))
        if isLoginPrompt(settledText) {
            teardown()
            return .failed(.signedOut)
        }

        guard isReadyText(settledText) else {
            teardown()
            return .failed(.unknownUI)
        }

        writeText("/usage", to: master)
        var autocompleteBuffer = bootBuffer
        _ = drainUntil(
            master: master,
            maxSeconds: 3.0,
            into: &autocompleteBuffer,
            condition: isUsageAutocompleteSelected
        )
        // A list may repaint with a different selection after it appears. The selection must
        // survive a settle long enough to cover a late repaint from a busy machine: 150 ms was
        // not (a repaint 50 ms later on a loaded CI runner arrived after it, and Enter went).
        drain(
            master: master,
            maxSeconds: autocompleteSettleMaxSeconds,
            quiet: autocompleteSettleQuietSeconds,
            into: &autocompleteBuffer
        )
        // Last look: anything painted since the settle ended is read and judged before the
        // one Enter, so the decision is made on the newest screen this probe can see.
        drainPending(master: master, into: &autocompleteBuffer)
        let autocompleteRows = DevinTerminalScreen(String(decoding: autocompleteBuffer, as: UTF8.self)).rows
        let autocompleteText = autocompleteRows.map(\.text).joined(separator: "\n")
        if isLoginPrompt(autocompleteText) {
            teardown()
            return .failed(.signedOut)
        }
        guard !isInterruptionPrompt(autocompleteText),
              isUsageAutocompleteSelected(rows: autocompleteRows) else {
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

    private static func screenText(_ output: String) -> String {
        DevinTerminalScreen(output).text
    }

    static func isReadyPrompt(_ output: String) -> Bool {
        isReadyText(screenText(output))
    }

    private static func isReadyText(_ text: String) -> Bool {
        guard !isLoginPrompt(text), !isInterruptionPrompt(text) else { return false }
        return text.localizedCaseInsensitiveContains("Devin CLI")
            && text.localizedCaseInsensitiveContains("Ask Devin")
    }

    static func isLoginPrompt(_ text: String) -> Bool {
        text.localizedCaseInsensitiveContains("Not logged in.")
            || text.localizedCaseInsensitiveContains("Please authenticate to continue")
            || text.localizedCaseInsensitiveContains("Run `devin auth login`")
            || (text.localizedCaseInsensitiveContains("How would you like to log in?")
                && text.localizedCaseInsensitiveContains("Log in with browser"))
    }

    private static func isInterruptionPrompt(_ text: String) -> Bool {
        ["Trust this workspace", "Trust this folder", "Do you trust the files",
         "Workspace Trust Required", "MCP Server Approval", "Allow MCP server",
         "Trust the MCP servers"].contains { text.localizedCaseInsensitiveContains($0) }
    }

    static func isBootScreen(_ output: String) -> Bool {
        let text = screenText(output)
        return isReadyText(text) || isLoginPrompt(text) || isInterruptionPrompt(text)
    }

    /// DV-KTD3: the single Enter needs exactly one slash-command row standing out on its own
    /// background, and that row must be `/usage` with its description. Text elsewhere in the
    /// list, an old selection, or a similarly named command never authorizes it. Keep ANSI
    /// here: stripping loses the highlight.
    ///
    /// The symbol before the command is decoration and is not matched by shape: 3000.17 drew
    /// `│`, 3000.18.2 draws `┃`, and `unicode_mode: "ascii"` draws `|`. Requiring `│` made every
    /// read fail the day 3000.18.2 shipped.
    static func isUsageAutocompleteSelected(_ output: String) -> Bool {
        isUsageAutocompleteSelected(rows: DevinTerminalScreen(output).rows)
    }

    private static func isUsageAutocompleteSelected(rows: [DevinTerminalScreen.Row]) -> Bool {
        let selected = rows.filter {
            $0.highlightedCommand && $0.text.firstMatch(of: /^[ \t]*(?:[^\s\w\/]+[ \t]+)?\/\S+/) != nil
        }
        guard selected.count == 1 else { return false }
        return selected[0].text.firstMatch(
            of: /^[ \t]*(?:[^\s\w\/]+[ \t]+)?\/usage[ \t]+Show session usage(?:[ \t]|$)/
        ) != nil
    }

    static func isUsagePanel(_ output: String) -> Bool {
        let strippedText = ANSI.strip(output)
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

    /// The colour queries (`OSC 10`, `OSC 11`) are left unanswered on purpose. A reply claims a
    /// dark or light terminal, and when that disagrees with the user's Devin theme the CLI stops
    /// at "Detected dark theme but configured for light. Switch?" instead of its prompt, so every
    /// read failed for anyone on the light theme. Unanswered, it uses the configured theme
    /// (checked on 3000.17.16, 3000.17.20 and 3000.18.2, first launch included).
    private static let terminalQueries: [(Data, String)] = [
        (Data("\u{1B}[6n".utf8), "\u{1B}[1;1R"),
        (Data("\u{1B}[?u".utf8), "\u{1B}[?0u"),
        (Data("\u{1B}[c".utf8), "\u{1B}[?62;22c"),
    ]
    private static let maxQueryOverlap = terminalQueries.map { $0.0.count }.max() ?? 0

    /// Only queries completed by new bytes get replies, including repeated queries in
    /// one read. The overlap catches a query split across reads without answering twice.
    static func terminalQueryReplies(previousTail: Data, newChunk: Data) -> [String] {
        // The tail is a `suffix` slice, so `previousTail + newChunk` keeps its offset
        // indices: the boundary is measured from the window's own start, or a query already
        // answered in the tail would be answered again on every later read.
        let window = previousTail + newChunk
        let boundary = window.startIndex + previousTail.count
        var matches: [(Int, String)] = []
        for (query, reply) in terminalQueries {
            var search = window.startIndex..<window.endIndex
            while let match = window.range(of: query, in: search) {
                if match.upperBound > boundary { matches.append((match.lowerBound, reply)) }
                search = match.upperBound..<window.endIndex
            }
        }
        return matches.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private static func answerTerminalQueries(previousTail: Data, newChunk: Data, master: Int32) {
        for reply in terminalQueryReplies(previousTail: previousTail, newChunk: newChunk) {
            writeText(reply, to: master)
        }
    }

    private static func nudgeTerminal(master: Int32, pid: pid_t) {
        var larger = winsize(ws_row: UInt16(DevinTerminalScreen.height + 1), ws_col: UInt16(DevinTerminalScreen.width + 1), ws_xpixel: 0, ws_ypixel: 0)
        var original = winsize(ws_row: UInt16(DevinTerminalScreen.height), ws_col: UInt16(DevinTerminalScreen.width), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, TIOCSWINSZ, &larger)
        kill(pid, SIGWINCH)
        _ = ioctl(master, TIOCSWINSZ, &original)
        kill(pid, SIGWINCH)
    }

    /// After the `/usage` row first shows selected, the probe keeps reading until the screen
    /// has been still this long (or the maximum passes while it keeps changing), then judges
    /// the newest screen. The quiet period is what gives a late repaint time to arrive.
    static let autocompleteSettleQuietSeconds: TimeInterval = 0.6
    static let autocompleteSettleMaxSeconds: TimeInterval = 1.5

    /// Reads whatever is already waiting on the PTY without blocking (bounded, so a CLI that
    /// never stops painting cannot hold the probe here).
    private static func drainPending(master: Int32, into buffer: inout Data) {
        var descriptor = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
        for _ in 0..<64 {
            let ready = poll(&descriptor, 1, 0)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return }
            var chunk = [UInt8](repeating: 0, count: 8_192)
            let count = read(master, &chunk, chunk.count)
            if count <= 0 { return }
            let previousTail = buffer.suffix(maxQueryOverlap)
            let bytes = Data(chunk.prefix(count))
            buffer.append(bytes)
            answerTerminalQueries(previousTail: previousTail, newChunk: bytes, master: master)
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
        condition: (String) -> Bool,
        onWait: (() -> Void)? = nil
    ) -> Bool {
        let deadline = Date().addingTimeInterval(maxSeconds)
        var descriptor = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
        while Date() < deadline {
            onWait?()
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
            let raw = String(decoding: buffer, as: UTF8.self)
            if condition(raw) { return true }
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
