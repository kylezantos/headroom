import Foundation

// Issue #314: Grok Build 2.x ("unified") keeps its login as a Cursor session
// (`cursor::session` in `auth.json`) and no longer answers ACP `x.ai/billing` (-32601 on
// 2.0.21, as on 1.0.112). The 1.x HTTP fallback would need that Cursor session token, which
// Headroom never sends anywhere. On 2.x the official client's own `grok usage --json` makes
// the request and Headroom reads its stdout. Evidence and what is still unverified:
// `docs/solutions/grok-build-usage-feasibility.md`.

/// `grok --version` in both captured forms: `grok 1.0.112 (87734434fd21)` and
/// `grok 2.0.21 (87734434fd21, public 1.0.112) [unified]`. Anchored at the start of the
/// trimmed output, so a warning printed first is unreadable rather than guessed past.
public struct GrokVersion: Sendable, Equatable, Comparable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init?(versionOutput: String) {
        let text = versionOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.firstMatch(of: /^grok (\d+)\.(\d+)\.(\d+)/),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3)
        else { return nil }
        self.init(major: major, minor: minor, patch: patch)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    /// The first version whose plan usage Headroom reads with `grok usage --json`.
    public static let usageCommandFloor = GrokVersion(major: 2, minor: 0, patch: 0)
}

/// The closed set of commands Headroom runs on the Grok CLI outside the 1.x ACP path. Keep
/// it closed: `grok` treats unknown words as a prompt (`grok [OPTIONS] [PROMPT]...`), so any
/// other argument list risks a model turn.
public enum GrokCommand: Sendable, Equatable {
    /// `grok --version`: a local print.
    case version
    /// `grok usage --json` with no session ID: the plan's usage limit, read by the client's
    /// background service. The CLI's own documentation calls it a read of the plan's usage;
    /// it starts no session and sends no prompt.
    case planUsage

    public var arguments: [String] {
        switch self {
        case .version: ["--version"]
        case .planUsage: ["usage", "--json"]
        }
    }

    var sizeCap: Int {
        switch self {
        case .version: 4_096
        case .planUsage: 64 * 1_024
        }
    }
}

/// One finished run. Stderr is never captured: classification reads exit status and stdout.
public struct GrokRunOutput: Sendable, Equatable {
    public let exitCode: Int32?
    public let stdout: Data
    public let overflowed: Bool
    public let timedOut: Bool

    public init(exitCode: Int32?, stdout: Data, overflowed: Bool = false, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.overflowed = overflowed
        self.timedOut = timedOut
    }
}

/// Fixed copy for the 2.x states (no provider output ever reaches a message).
public enum GrokUsageCommandCopy {
    public static let unrecognized = "Headroom can’t read this Grok Build version’s usage yet"
    public static let newerClient = "Couldn’t read Grok Build 2 usage. Headroom tries again on its next check."
    public static let managedByTeam = "Your team manages Grok usage limits"
    /// The CLI's documented answer when a deployment meters its own turns (2.0.21 docs).
    static let managedByTeamOutput = "Usage limits are managed by your team."
}

enum GrokUsageCommandClassifier {
    /// Exit status and stdout only. 2.0.21 documents that a signed-out `grok usage` exits 1
    /// with nothing on stdout (its sentence goes to stderr), and so do the "background service
    /// can't report usage yet" and "shell route" answers. Those cannot be told apart from
    /// stdout, so exit 1 with empty stdout is signed out only when this account's `auth.json`
    /// holds no 2.x `cursor::session` record (missing, unreadable, or only a 1.x `auth.x.ai`
    /// record, which 2.x does not read), and transient when it holds one: never a sign-in
    /// prompt for a working 2.x login, and never a dead end for a 1.x login after an upgrade.
    static func classifyUsage(_ output: GrokRunOutput?, hasNewerClientLogin: Bool) -> GrokUsageSourceResult {
        guard let output else { return .failure(.transient("Couldn’t start Grok usage probe")) }
        guard !output.timedOut, !output.overflowed, let exitCode = output.exitCode else {
            return .failure(.providerSetup(.grokTransientCapture))
        }
        let text = String(decoding: output.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch exitCode {
        case 0:
            if text == GrokUsageCommandCopy.managedByTeamOutput {
                return .failure(.transient(GrokUsageCommandCopy.managedByTeam))
            }
            guard let object = try? JSONSerialization.jsonObject(with: output.stdout),
                  object is [String: Any]
            else { return .failure(.decode(GrokUsageCommandCopy.unrecognized)) }
            return .payload(output.stdout, transport: .usageCommand)
        case 1 where text.isEmpty:
            return hasNewerClientLogin ? .failure(.providerSetup(.grokTransientCapture)) : .authAbsent
        default:
            return .failure(.providerSetup(.grokTransientCapture))
        }
    }
}

/// Decodes `grok usage --json`. UNVERIFIED SHAPE: no signed-in 2.x capture exists yet. The
/// field names are the ones Grok Build 2.0.21 itself carries for its plan-usage record
/// (`usedPercent`, 0–100; `resetsAtMs`, Unix milliseconds; `period`, `weekly` or `monthly`),
/// read from the binary's serializer strings and its background service's
/// `includedUsage(...)`; the envelope around them (a tag key, a nesting level) is not known.
/// So the record is taken from the top-level object or from exactly one of its direct child
/// objects, and anything else, including two candidate records, is refused as unrecognised.
/// Replace this with the real shape after one signed-in capture (BUGS.md).
///
/// Also refused: a record whose `partialFailure` is anything but absent, null or false (the
/// reading may be incomplete); a `resetsAtMs` outside plausible Unix milliseconds (a
/// seconds-scale value would read as January 1970); and a reset not after `now`. A
/// `usedPercent` above 100 is kept as reported, like every other provider's utilization:
/// `UsageWindow.percentUsed` clamps it for display.
enum GrokUsageCommandParser {
    /// 2001-09-09 and 5138-11-16 in Unix milliseconds: any seconds-scale value is below the floor.
    static let plausibleMilliseconds: ClosedRange<Double> = 1e12...1e14

    static func window(from data: Data, now: Date) -> UsageWindow? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var candidates: [[String: Any]] = []
        if isPlanUsage(root) { candidates.append(root) }
        for key in root.keys.sorted() {
            if let child = root[key] as? [String: Any], isPlanUsage(child) { candidates.append(child) }
        }
        guard candidates.count == 1, let record = candidates.first,
              let usedPercent = number(record["usedPercent"]), usedPercent.isFinite, usedPercent >= 0,
              let resetsAtMs = number(record["resetsAtMs"]), plausibleMilliseconds.contains(resetsAtMs),
              !hasPartialFailure(record)
        else { return nil }
        let resetsAt = Date(timeIntervalSince1970: resetsAtMs / 1_000)
        guard resetsAt > now else { return nil }
        // Scheduled reset evidence requires a genuine date (AGENTS.md Grok gotcha); a missing
        // or zero `resetsAtMs` is refused above rather than given a manufactured deadline.
        return UsageWindow(
            kind: BillingPeriodWindowClassifier.kind(
                periodType: record["period"] as? String,
                durationSeconds: nil
            ),
            utilization: usedPercent,
            resetsAt: resetsAt
        )
    }

    private static func hasPartialFailure(_ record: [String: Any]) -> Bool {
        switch record["partialFailure"] {
        case nil, is NSNull: false
        case let flag as NSNumber where CFGetTypeID(flag) == CFBooleanGetTypeID(): flag.boolValue
        default: true
        }
    }

    private static func isPlanUsage(_ object: [String: Any]) -> Bool {
        object["usedPercent"] != nil && object["resetsAtMs"] != nil
    }

    /// A JSON number, or a string of digits (an int64 may be written either way).
    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.doubleValue
        }
        if let string = value as? String, !string.isEmpty, string.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return Double(string)
        }
        return nil
    }
}

/// The path `GrokCLIUsageSource` took. Diagnostic only (`--probe-grok`).
public enum GrokReadRoute: String, Sendable, Equatable {
    /// 2.x: `grok usage --json`.
    case usageCommand
    /// Older than 2.0: ACP `x.ai/billing`, then the CLI billing HTTP path.
    case legacy
    /// `--version` gave nothing readable, so the 1.x path ran.
    case legacyVersionUnreadable
}

/// Picks the transport by the installed client's version: 2.x reads `grok usage --json`,
/// anything else (1.x, or a version that cannot be read) keeps the 1.x path unchanged. One
/// instance per account, wired in `AppComposition`.
public actor GrokCLIUsageSource: GrokUsageSource {
    public typealias Runner = @Sendable (
        _ command: GrokCommand,
        _ executable: String,
        _ environment: [String: String]
    ) -> GrokRunOutput?

    public static let defaultDeadline: TimeInterval = 30
    public static let defaultVersionDeadline: TimeInterval = 10

    private let legacy: any GrokUsageSource
    private let resolveExecutable: @Sendable () -> String?
    private let resolveLoginPath: @Sendable () -> String
    private let inheritedEnvironment: @Sendable () -> [String: String]
    private let environmentOverrides: [String: String]
    private let hasNewerClientLogin: @Sendable () -> Bool
    private let runner: Runner
    private let memoKey: @Sendable (String) -> AnyHashable?

    /// The binary last read as older than 2.0. Timer polls reuse it (the 1.x path runs no
    /// `usage`, so a swap behind an unchanged file costs at most a transient reading); a user
    /// request always asks again. A 2.x verdict is never reused (see `fetchUsage`).
    private var legacyVersion: AnyHashable?
    private var resolved: (String, String)?
    /// Which path the last read took, for `--probe-grok` only. Nil until a CLI was found.
    public private(set) var lastRoute: GrokReadRoute?

    public init(
        legacy: any GrokUsageSource,
        environmentOverrides: [String: String] = [:],
        authFile: URL,
        resolveExecutable: @escaping @Sendable () -> String? = { GrokACPUsageSource.resolveGrokPath() },
        resolveLoginPath: @escaping @Sendable () -> String = {
            CLIExecutableResolver.resolveLoginPath(
                fallback: "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            )
        },
        inheritedEnvironment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        runner: @escaping Runner = GrokCLIUsageSource.defaultRunner
    ) {
        self.init(
            legacy: legacy,
            environmentOverrides: environmentOverrides,
            hasNewerClientLogin: { GrokAuthFileReader(path: authFile).hasNewerClientLogin() },
            resolveExecutable: resolveExecutable,
            resolveLoginPath: resolveLoginPath,
            inheritedEnvironment: inheritedEnvironment,
            runner: runner,
            memoKey: { Self.fileMemoKey(for: $0) }
        )
    }

    init(
        legacy: any GrokUsageSource,
        environmentOverrides: [String: String],
        hasNewerClientLogin: @escaping @Sendable () -> Bool,
        resolveExecutable: @escaping @Sendable () -> String?,
        resolveLoginPath: @escaping @Sendable () -> String,
        inheritedEnvironment: @escaping @Sendable () -> [String: String],
        runner: @escaping Runner,
        memoKey: @escaping @Sendable (String) -> AnyHashable?
    ) {
        self.legacy = legacy
        self.environmentOverrides = environmentOverrides
        self.hasNewerClientLogin = hasNewerClientLogin
        self.resolveExecutable = resolveExecutable
        self.resolveLoginPath = resolveLoginPath
        self.inheritedEnvironment = inheritedEnvironment
        self.runner = runner
        self.memoKey = memoKey
    }

    public func fetchUsage() async -> GrokUsageSourceResult {
        let isUserRequested = UserRequestedProbeContext.isUserRequested
        guard let (executable, loginPath) = await resolvedExecutable(isUserRequested: isUserRequested) else {
            return .cliNotFound
        }

        let key = memoKey(executable)
        if let key, !isUserRequested, key == legacyVersion { return await readLegacy() }

        let environment = GrokACPUsageSource.environment(
            inherited: inheritedEnvironment(),
            overrides: environmentOverrides,
            loginPath: loginPath
        )
        // The usage run is never memoized: 1.0.13 has no `usage` subcommand (`grok [PROMPT]
        // [COMMAND]`), so a shim that swaps an old 1.x in behind an unchanged file would turn
        // `usage --json` into a prompt. `--version` is read right before every usage run.
        do {
            legacyVersion = nil
            let runner = runner
            let output = await CLIProcessThread.run { runner(.version, executable, environment) }
            guard let output, output.exitCode == 0,
                  let version = GrokVersion(versionOutput: String(decoding: output.stdout, as: UTF8.self))
            else {
                // Unmemoized: an unreadable version is transient by definition. The 1.x path
                // never sends a 2.x login anywhere (`.authFromNewerClient`).
                return await readLegacy(versionUnreadable: true)
            }
            guard !(version < GrokVersion.usageCommandFloor) else {
                legacyVersion = key
                return await readLegacy()
            }
        }
        lastRoute = .usageCommand

        let runner = runner
        let usage = await CLIProcessThread.run { runner(.planUsage, executable, environment) }
        return GrokUsageCommandClassifier.classifyUsage(usage, hasNewerClientLogin: hasNewerClientLogin())
    }

    private func readLegacy(versionUnreadable: Bool = false) async -> GrokUsageSourceResult {
        lastRoute = versionUnreadable ? .legacyVersionUnreadable : .legacy
        return await legacy.fetchUsage()
    }

    /// Resolution runs a login shell, so a routine poll reuses the last path, as OpenCode's
    /// source does. A user request or a path that is no longer executable searches again. A
    /// missing CLI is never cached.
    private func resolvedExecutable(isUserRequested: Bool) async -> (String, String)? {
        if let resolved, !isUserRequested, FileManager.default.isExecutableFile(atPath: resolved.0) {
            return resolved
        }
        resolved = nil
        let resolveExecutable = resolveExecutable
        let resolveLoginPath = resolveLoginPath
        let found: ResolvedLaunch? = await CLIProcessThread.run {
            guard let path = resolveExecutable(), FileManager.default.isExecutableFile(atPath: path) else {
                return nil
            }
            return ResolvedLaunch(executable: path, loginPath: resolveLoginPath())
        }
        guard let found else { return nil }
        resolved = (found.executable, found.loginPath)
        return resolved
    }

    private struct ResolvedLaunch: Sendable {
        let executable: String
        let loginPath: String
    }

    private static func fileMemoKey(for executable: String) -> AnyHashable? {
        let target = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
        guard let modified = (try? FileManager.default.attributesOfItem(atPath: target))?[.modificationDate] as? Date
        else { return nil }
        return AnyHashable("\(target)\u{0}\(modified.timeIntervalSinceReferenceDate)")
    }

    public static let defaultRunner: Runner = { command, executable, environment in
        GrokProcessRunner.run(
            command,
            executable: executable,
            environment: environment,
            workingDirectory: GrokCLI.defaultWorkingDirectory.path,
            deadline: command == .version ? defaultVersionDeadline : defaultDeadline
        )
    }
}

/// One spawn of the client through `StdioChildProcess`, as `OpenCodeProcessRunner`: its own
/// session, stdin from `/dev/null` (a signed-out 2.0.21 `grok usage --json` exits 1 at once
/// and opens no browser), stderr discarded, a size cap and a whole-group terminate.
enum GrokProcessRunner {
    static func run(
        _ command: GrokCommand,
        executable: String,
        interpreter: String? = nil,
        environment: [String: String],
        workingDirectory: String,
        deadline: TimeInterval
    ) -> GrokRunOutput? {
        try? FileManager.default.createDirectory(atPath: workingDirectory, withIntermediateDirectories: true)
        let launchPath = interpreter ?? executable
        let arguments = (interpreter.map { [$0, executable] } ?? [executable]) + command.arguments
        guard let process = StdioChildProcess.spawn(
            path: launchPath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            stdin: .nullDevice
        ) else { return nil }
        defer { process.terminate() }

        let end = Date().addingTimeInterval(deadline)
        var output = Data()
        var chunk = Data()
        var overflowed = false
        while Date() < end, process.readOutput(into: &chunk, deadline: end) {
            if !overflowed {
                output.append(chunk)
                if output.count > command.sizeCap {
                    overflowed = true
                    output = Data()
                }
            }
            chunk.removeAll(keepingCapacity: true)
        }
        let exitCode = process.exitCode(within: max(0, end.timeIntervalSinceNow))
        return GrokRunOutput(
            exitCode: exitCode,
            stdout: output,
            overflowed: overflowed,
            timedOut: exitCode == nil && !(Date() < end)
        )
    }
}
