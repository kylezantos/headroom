import Foundation

// MARK: - Capture

/// The two quota pools Antigravity reports, keyed by bucket ID prefix, never by display text.
public enum AntigravityPool: String, Sendable, Equatable {
    /// `gemini-*` buckets: the "Gemini Models" group, which names Gemini 4 Argon among its models.
    case gemini
    /// `3p-*` buckets: the "Claude and GPT models" group.
    case claudeAndGPT
}

/// A bucket's `window` value.
public enum AntigravityWindow: String, Sendable, Equatable {
    case fiveHour
    case weekly
}

/// One bucket as the official client reported it.
public struct AntigravityBucket: Sendable, Equatable {
    public let pool: AntigravityPool
    public let window: AntigravityWindow
    /// `remaining_fraction`, clamped to 0...1.
    public let remainingFraction: Double
    /// Nil when the client gave no readable `reset_time`. A reset is never invented.
    public let resetsAt: Date?

    public init(pool: AntigravityPool, window: AntigravityWindow, remainingFraction: Double, resetsAt: Date?) {
        self.pool = pool
        self.window = window
        self.remainingFraction = remainingFraction
        self.resetsAt = resetsAt
    }
}

/// What one read found: the buckets the client reported, in its order, and the AI-credits
/// balance when `/credits` answered. A bucket the client omits is absent, never filled in.
public struct AntigravityUsage: Sendable, Equatable {
    public let buckets: [AntigravityBucket]
    /// Nil when `/credits` failed or printed something unreadable; that never fails the usage.
    public let credits: Double?
    /// The Google account an extra account signed in as (`AntigravityAccountHome.isolated`),
    /// read from the one non-secret field of the token file in Headroom's own folder. Always
    /// nil for the built-in account, whose login lives in the Keychain and is never read.
    public let email: String?

    public init(buckets: [AntigravityBucket], credits: Double?, email: String? = nil) {
        self.buckets = buckets
        self.credits = credits
        self.email = email
    }
}

/// Where a format-changed result came from. Logged by stage only: never the output.
public enum AntigravityFormatStage: String, Sendable, Equatable {
    /// Exit 0 with no stdout.
    case output
    /// A no-turn answer for a command other than the one asked.
    case commandName
    /// `command.data` that does not decode as the usage payload.
    case usageData
    /// A usage payload with no bucket of a known pool and window.
    case usageValues
}

/// Why a reading is transient. Typed so diagnostics can count causes without any output.
public enum AntigravityTransientCause: String, Sendable, Equatable {
    case spawnFailed
    /// `--version` failed, timed out or printed no recognisable version.
    case unreadableVersion
    case deadline
    /// A nonzero exit or a signal with no usable answer.
    case unexpectedExit
    /// An `ERROR` result whose message says authentication failed or timed out, with no
    /// sign-in prompt seen on stderr. That alone does not prove the account is signed out.
    case authenticationFailed
    /// Any other `ERROR` result.
    case clientError
}

public enum AntigravityCaptureFailure: Sendable, Equatable {
    case cliMissing
    /// Older than `AntigravityCLIUsageSource.minimumVersion`.
    case updateRequired
    /// The client answered a read with a model turn or spent tokens, answered without the
    /// no-turn command payload, or printed an answer that can't show it cost no turn (over the
    /// size cap, or not the JSON result at exit 0). Sticky: no further read spawns the client until its resolved
    /// path, modification date or version changes, so a changed CLI or a user skill that takes
    /// over `/usage` can't turn every poll into a paid agent turn.
    case unsupportedClient
    /// The client printed one of its sign-in lines on stderr (`AntigravitySignInPromptScanner`),
    /// the one positive evidence of a signed-out account. Browser launches are suppressed via an
    /// app-owned `open` -> `/usr/bin/false` shim ahead of `PATH` (plus `BROWSER=/usr/bin/false`),
    /// and the read is ended at the prompt. After a live reading, a single routine-poll prompt is
    /// treated as transient (`keyringAuth` falls into interactive OAuth on a 10 s network timeout
    /// even with a valid Keychain login) and only a second consecutive prompt confirms signed-out.
    /// Once confirmed, it is sticky across routine timer polls and relaunches; an explicit user
    /// refresh (Refresh, Try Again, Check Now, or a completed Headroom sign-in) re-checks safely
    /// with zero browser tabs so external terminal sign-ins recover automatically.
    case signedOut
    case formatChanged(AntigravityFormatStage)
    case transient(AntigravityTransientCause)

    public var outcome: ProviderSetupOutcome {
        switch self {
        case .cliMissing: .antigravityCLIMissing
        case .updateRequired: .antigravityUpdateRequired
        case .unsupportedClient: .antigravityUnsupportedClient
        case .signedOut: .antigravitySignedOut
        case .formatChanged: .antigravityFormatChanged
        case .transient: .antigravityTransientCapture
        }
    }

    public var failureReason: FailureReason { .providerSetup(outcome) }
}

public enum AntigravityCapture: Sendable, Equatable {
    case usage(AntigravityUsage)
    case failed(AntigravityCaptureFailure)
}

/// The seam the Antigravity provider consumes. Each capture names the account home it reads:
/// the built-in Keychain login, or an extra account's Headroom-owned file login.
public protocol AntigravityUsageSource: Sendable {
    func capture(home: AntigravityAccountHome) async -> AntigravityCapture
}

public extension AntigravityUsageSource {
    /// The built-in account's read.
    func capture() async -> AntigravityCapture { await capture(home: .builtIn) }
}

// MARK: - Commands

/// The closed set of client invocations. No caller can supply a prompt, a path or any other
/// argument. `--disable-slash-commands` is never passed: slash expansion is what routes
/// `/usage` and `/credits` to the client's no-turn answer.
enum AntigravityCommand: CaseIterable, Sendable {
    case version
    case usage
    case credits

    var arguments: [String] {
        switch self {
        case .version: ["--version"]
        case .usage: ["-p", "/usage", "--output-format", "json"]
        case .credits: ["-p", "/credits", "--output-format", "json"]
        }
    }

    var sizeCap: Int {
        switch self {
        case .version: 4_096
        case .usage, .credits: 64 * 1_024
        }
    }
}

/// What one spawn produced. `exitCode` is nil when the process was still running at the
/// deadline or died on a signal. Stderr is never kept: only whether it showed the sign-in
/// prompt.
struct AntigravityRunOutput: Sendable, Equatable {
    var exitCode: Int32?
    var stdout: Data
    var overflowed: Bool
    var timedOut: Bool
    /// The run was ended at the client's sign-in prompt (`AntigravitySignInPromptScanner`).
    var showedSignInPrompt = false
}

/// Matches the client's sign-in lines across stderr reads. Holds only a short tail of what
/// it has seen, enough to find a marker split between two reads, and returns nothing else.
struct AntigravitySignInPromptScanner {
    /// The lines agy (1.5.9 to 1.5.13) prints only when it has no usable sign-in:
    /// - "Authentication required. Please visit the URL to log in:" before it opens a Google
    ///   sign-in page,
    /// - "Waiting for authentication..." / "Waiting for authentication (timeout 60s)..." while
    ///   it waits on that page,
    /// - "Error: authentication required. Run '…' to log in" when it gives up without one.
    /// Matching is case-sensitive on purpose: HTTP's "Proxy Authentication Required" and
    /// "Network Authentication Required" are not sign-outs and stay transient.
    static let markers: [Data] = [
        "Authentication required",
        "Please visit the URL to log in",
        "Waiting for authentication",
        "Error: authentication required",
    ].map { Data($0.utf8) }

    private static let keep = (markers.map(\.count).max() ?? 1) - 1

    private var tail = Data()

    /// True once any marker has appeared in everything scanned so far.
    mutating func scan(_ chunk: Data) -> Bool {
        tail.append(chunk)
        if Self.markers.contains(where: { tail.range(of: $0) != nil }) { return true }
        tail = Data(tail.suffix(Self.keep))
        return false
    }
}

/// What `/credits` gave. Only a turn ever fails the reading; anything else leaves no badge.
enum AntigravityCreditsReading: Sendable, Equatable {
    case balance(Double)
    case unavailable
    case unsupportedClient
    case signedOut
}

// MARK: - Classification

/// Pure functions over exit status, stdout and whether stderr showed the sign-in prompt.
enum AntigravityUsageClassifier {
    static let successStatus = "SUCCESS"
    static let authenticationFailurePhrase = "authentication failed"

    /// Nil when the version passes the floor.
    static func classifyVersion(_ output: AntigravityRunOutput?) -> AntigravityCaptureFailure? {
        guard let version = readVersion(output) else { return .transient(.unreadableVersion) }
        return version < AntigravityCLIUsageSource.minimumVersion ? .updateRequired : nil
    }

    static func readVersion(_ output: AntigravityRunOutput?) -> AntigravityVersion? {
        guard let output, output.exitCode == 0, !output.overflowed else { return nil }
        return AntigravityVersion(versionOutput: String(decoding: output.stdout, as: UTF8.self))
    }

    static func showsSignInPrompt(_ stderr: Data) -> Bool {
        var scanner = AntigravitySignInPromptScanner()
        return scanner.scan(stderr)
    }

    static func classifyUsage(_ output: AntigravityRunOutput) -> AntigravityCapture {
        if output.showedSignInPrompt { return .failed(.signedOut) }
        // A started read whose output can't show it cost no turn stops polling, as a turn does.
        if output.overflowed { return .failed(.unsupportedClient) }
        guard let result = decodeResult(output.stdout) else {
            if output.timedOut { return .failed(.transient(.deadline)) }
            guard output.exitCode == 0 else { return .failed(.transient(.unexpectedExit)) }
            return .failed(printedSomething(output.stdout) ? .unsupportedClient : .formatChanged(.output))
        }
        // Checked before the exit status, so a failed turn still stops polling.
        guard result.provesNoTurn else { return .failed(.unsupportedClient) }
        guard result.status == successStatus else {
            let message = result.error?.lowercased() ?? ""
            return .failed(.transient(message.contains(authenticationFailurePhrase) ? .authenticationFailed : .clientError))
        }
        guard let command = result.command else { return .failed(.unsupportedClient) }
        guard command.name == "usage" else { return .failed(.formatChanged(.commandName)) }
        // A client that printed its full answer and then hung still returns it.
        if output.exitCode != 0, !output.timedOut { return .failed(.transient(.unexpectedExit)) }
        guard let payload = decodeLastLine(AntigravityUsageCommandDTO.self, from: output.stdout) else {
            return .failed(.formatChanged(.usageData))
        }
        let buckets = payload.command.data.groups.flatMap(\.buckets).compactMap(bucket)
        guard !buckets.isEmpty else { return .failed(.formatChanged(.usageValues)) }
        return .usage(AntigravityUsage(buckets: buckets, credits: nil))
    }

    static func classifyCredits(_ output: AntigravityRunOutput?) -> AntigravityCreditsReading {
        if output?.showedSignInPrompt == true { return .signedOut }
        guard let output else { return .unavailable }
        if output.overflowed { return .unsupportedClient }
        guard let result = decodeResult(output.stdout) else {
            let unproven = output.exitCode == 0 && !output.timedOut && printedSomething(output.stdout)
            return unproven ? .unsupportedClient : .unavailable
        }
        guard result.provesNoTurn else { return .unsupportedClient }
        guard result.status == successStatus else { return .unavailable }
        guard let command = result.command else { return .unsupportedClient }
        guard command.name == "credits", output.exitCode == 0 || output.timedOut,
              let payload = decodeLastLine(AntigravityCreditsCommandDTO.self, from: output.stdout)
        else { return .unavailable }
        let credits = payload.command.data.remainingCredits
        guard credits.isFinite, !(credits < 0) else { return .unavailable }
        return .balance(credits)
    }

    /// Buckets of an unknown pool or window are skipped rather than guessed into a row, and a
    /// bucket without a finite fraction is absent.
    private static func bucket(_ dto: AntigravityUsageCommandDTO.Bucket) -> AntigravityBucket? {
        guard let id = dto.id, let fraction = dto.remainingFraction, fraction.isFinite else { return nil }
        let pool: AntigravityPool
        if id.hasPrefix("gemini-") {
            pool = .gemini
        } else if id.hasPrefix("3p-") {
            pool = .claudeAndGPT
        } else {
            return nil
        }
        let window: AntigravityWindow
        switch dto.window {
        case "5h": window = .fiveHour
        case "weekly": window = .weekly
        default: return nil
        }
        return AntigravityBucket(
            pool: pool,
            window: window,
            remainingFraction: min(1, max(0, fraction)),
            resetsAt: dto.resetTime.flatMap(DateParsing.iso8601)
        )
    }

    /// Whether stdout holds anything but whitespace. An empty exit-0 answer started nothing.
    static func printedSomething(_ stdout: Data) -> Bool {
        !String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func decodeResult(_ stdout: Data) -> AntigravityResultDTO? {
        decodeLastLine(AntigravityResultDTO.self, from: stdout)
    }

    /// The whole stdout first, then the last non-empty line that decodes, so a line a plugin
    /// prints before the result does not hide it.
    private static func decodeLastLine<T: Decodable>(_ type: T.Type, from stdout: Data) -> T? {
        let decoder = JSONDecoder()
        if let whole = try? decoder.decode(type, from: stdout) { return whole }
        let lines = String(decoding: stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
        for line in lines.reversed() where !line.allSatisfy(\.isWhitespace) {
            if let value = try? decoder.decode(type, from: Data(line.utf8)) { return value }
        }
        return nil
    }
}

// MARK: - CLI

/// The official Antigravity CLI: where to find it and where it runs.
public enum AntigravityCLI {
    public static let executableName = "agy"

    public static func resolveExecutable() -> String? {
        CLIExecutableResolver.resolve(named: executableName, fallbackPaths: fallbackPaths)
    }

    /// A Finder launch has a bare PATH, so these fixed paths still find the binary. Homebrew
    /// installs a plain binary at `/opt/homebrew/bin/agy`.
    static var fallbackPaths: [String] {
        [
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "\(NSHomeDirectory())/.local/bin/agy",
        ]
    }

    /// A Headroom-owned folder, because print mode treats its working folder as the workspace.
    public static var defaultWorkingDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Headroom/AntigravityProbe", isDirectory: true)
    }
}

// MARK: - Account homes

/// Where one Antigravity account's sign-in lives.
public enum AntigravityAccountHome: Sendable, Hashable {
    /// The user's own `agy` login in the macOS Keychain, read exactly as a plain Terminal `agy`
    /// reads it. Its environment is never changed, so this account keeps working as it did when
    /// Antigravity was single-account.
    case builtIn
    /// An extra account under `root` (`…/Accounts/antigravity/<id>`). Its login is a file token
    /// that `agy acp --login` writes with file storage forced, so the shared Keychain entry is
    /// never read or overwritten.
    case isolated(root: String)

    /// The two variables that move `agy` off the Keychain onto a file token, for both the
    /// print-mode read (`AGY_CLI_…`) and the ACP sign-in (`AGY_ACP_…`). Without them an extra
    /// account's sign-in overwrites the Keychain entry and silently replaces the user's main
    /// login, so they are set for every extra-account spawn and never for the built-in one.
    public static let fileStorageVariables = [
        "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1",
        "AGY_ACP_FORCE_FILE_STORAGE": "1",
    ]
    /// The data folder `agy acp --login --app-data-dir` writes the token into, inside `geminiDirectory`.
    public static let loginAppDataDirectory = "antigravity-acp"
    /// The data folder print mode reads, inside `$HOME/.gemini`.
    static let printAppDataDirectory = "antigravity-cli"
    static let tokenFileName = "antigravity-oauth-token"

    private var root: URL? {
        guard case .isolated(let root) = self else { return nil }
        return URL(fileURLWithPath: root, isDirectory: true)
    }

    /// The `HOME` an extra account's reads run with. Print mode ignores `GEMINI_HOME` and finds
    /// its login only under `$HOME/.gemini/antigravity-cli`.
    public var homeDirectory: String? {
        root?.appendingPathComponent("home", isDirectory: true).path
    }

    /// The `--gemini-dir` the sign-in writes under, which is the read's `$HOME/.gemini`.
    public var geminiDirectory: String? {
        root?.appendingPathComponent("home/.gemini", isDirectory: true).path
    }

    /// Where the sign-in leaves the token.
    public var loginTokenFile: String? {
        geminiDirectory.map {
            URL(fileURLWithPath: $0, isDirectory: true)
                .appendingPathComponent(Self.loginAppDataDirectory, isDirectory: true)
                .appendingPathComponent(Self.tokenFileName).path
        }
    }

    /// Where print mode looks for the token: a relative link to `loginTokenFile`. `agy` writes a
    /// refreshed token through the link (live, `agy` 1.5.20), so both names stay one file.
    var printTokenLink: String? {
        geminiDirectory.map {
            URL(fileURLWithPath: $0, isDirectory: true)
                .appendingPathComponent(Self.printAppDataDirectory, isDirectory: true)
                .appendingPathComponent(Self.tokenFileName).path
        }
    }

    static var printTokenLinkTarget: String { "../\(loginAppDataDirectory)/\(tokenFileName)" }

    /// What an extra account's spawns add to the cleaned environment. Empty for the built-in one.
    public var environment: [String: String] {
        guard let homeDirectory else { return [:] }
        return Self.fileStorageVariables.merging(["HOME": homeDirectory]) { $1 }
    }

    /// Creates the extra account's folders (owner-only) and the print-mode link. Safe to call
    /// before every read; a no-op for the built-in account.
    public func prepare() throws {
        guard let geminiDirectory, let printTokenLink else { return }
        let fileManager = FileManager.default
        let base = URL(fileURLWithPath: geminiDirectory, isDirectory: true)
        for folder in [Self.loginAppDataDirectory, Self.printAppDataDirectory] {
            let url = base.appendingPathComponent(folder, isDirectory: true)
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        if (try? fileManager.destinationOfSymbolicLink(atPath: printTokenLink)) == Self.printTokenLinkTarget { return }
        if (try? fileManager.attributesOfItem(atPath: printTokenLink)) != nil {
            try fileManager.removeItem(atPath: printTokenLink)
        }
        try fileManager.createSymbolicLink(atPath: printTokenLink, withDestinationPath: Self.printTokenLinkTarget)
    }

    /// Whether the sign-in has left a token. Without one a read would only start an
    /// interactive sign-in, so no read spawns.
    var hasLoginToken: Bool {
        loginTokenFile.map { FileManager.default.fileExists(atPath: $0) } ?? true
    }

    /// The email the extra account signed in as: only the token file's `id_token_email`
    /// field, decoded on its own so no secret is ever held. Nil for the built-in account,
    /// whose login is in the Keychain and is never read.
    public func readAccountEmail() -> String? {
        guard let loginTokenFile,
              let data = FileManager.default.contents(atPath: loginTokenFile),
              let record = try? JSONDecoder().decode(AntigravityTokenEmailDTO.self, from: data)
        else { return nil }
        return AccountEmail.normalized(record.email)
    }
}

/// The one field of `agy`'s file token Headroom decodes. The token itself is never decoded.
private struct AntigravityTokenEmailDTO: Decodable {
    let email: String?

    enum CodingKeys: String, CodingKey {
        case email = "id_token_email"
    }
}

// MARK: - Memory

/// A client the safety stop holds back: the resolved executable, its modification date and
/// the version it printed. Any of the three changing lifts the stop.
public struct AntigravityStoppedClient: Codable, Sendable, Equatable {
    public let path: String?
    public let modified: Date?
    public let version: AntigravityVersion?

    public init(path: String?, modified: Date?, version: AntigravityVersion?) {
        self.path = path
        self.modified = modified
        self.version = version
    }
}

/// Where the source keeps the two sticky states that must survive a relaunch: the safety
/// stop and the signed-out mark. Without it a relaunch would spawn a client that already
/// spent a turn, or open another browser sign-in.
public struct AntigravityProbeMemory: Sendable {
    public let loadStoppedClient: @Sendable () -> AntigravityStoppedClient?
    public let saveStoppedClient: @Sendable (AntigravityStoppedClient?) -> Void
    public let loadSignedOut: @Sendable () -> Bool
    public let saveSignedOut: @Sendable (Bool) -> Void

    public init(
        loadStoppedClient: @escaping @Sendable () -> AntigravityStoppedClient?,
        saveStoppedClient: @escaping @Sendable (AntigravityStoppedClient?) -> Void,
        loadSignedOut: @escaping @Sendable () -> Bool,
        saveSignedOut: @escaping @Sendable (Bool) -> Void
    ) {
        self.loadStoppedClient = loadStoppedClient
        self.saveStoppedClient = saveStoppedClient
        self.loadSignedOut = loadSignedOut
        self.saveSignedOut = saveSignedOut
    }

    /// Nothing outlives the source: tests and the one-shot `--probe-antigravity` run.
    public static var none: Self {
        Self(loadStoppedClient: { nil }, saveStoppedClient: { _ in }, loadSignedOut: { false }, saveSignedOut: { _ in })
    }

    public static func preferences(_ preferences: Preferences) -> Self {
        Self(
            loadStoppedClient: {
                preferences.antigravityStoppedClientData
                    .flatMap { try? JSONDecoder().decode(AntigravityStoppedClient.self, from: $0) }
            },
            saveStoppedClient: { preferences.antigravityStoppedClientData = $0.flatMap { try? JSONEncoder().encode($0) } },
            loadSignedOut: { preferences.antigravitySignedOut },
            saveSignedOut: { preferences.antigravitySignedOut = $0 }
        )
    }
}

// MARK: - Source

/// Runs the official client's read-only `/usage` answer, then `/credits`, and returns a typed
/// capture. Every answer must show zero turns and zero tokens, or the source stops spawning
/// the client (see `AntigravityCaptureFailure.unsupportedClient`).
public actor AntigravityCLIUsageSource: AntigravityUsageSource {
    public static let defaultDeadline: TimeInterval = 20
    public static let defaultVersionDeadline: TimeInterval = 10
    /// The version the bucket shape was captured on. The no-turn answer exists from 1.1.11,
    /// but older bucket shapes are unverified.
    public static let minimumVersion = AntigravityVersion(major: 1, minor: 5, patch: 9)

    private struct ExecutableKey: Equatable {
        let path: String
        let modified: Date
    }

    private struct Stop {
        let key: ExecutableKey?
        let version: AntigravityVersion?

        init(key: ExecutableKey?, version: AntigravityVersion?) {
            self.key = key
            self.version = version
        }

        init(_ stored: AntigravityStoppedClient) {
            key = stored.path.flatMap { path in stored.modified.map { ExecutableKey(path: path, modified: $0) } }
            version = stored.version
        }

        var stored: AntigravityStoppedClient {
            AntigravityStoppedClient(path: key?.path, modified: key?.modified, version: version)
        }
    }

    /// User-initiated refreshes clear the signed-out mark so signing back into `agy` in a
    /// terminal recovers automatically on Refresh, Try Again, Check Now, or Headroom's own
    /// sign-in flow. Routine timer polls (`origins` empty) stay gated while signed out.
    /// Browser launches are suppressed via `noBrowserBinDirectory` (`open -> /usr/bin/false`)
    /// ahead of `PATH` and `BROWSER=/usr/bin/false`, so re-checking while signed out opens zero
    /// browser tabs.
    static func clearsSignedOut(_ origins: Set<UserRefreshOrigin>) -> Bool {
        origins.contains(.fullRefresh) || origins.contains(.accountAction) || origins.contains(.setupCheck)
    }

    static let nonInteractiveBrowser = "/usr/bin/false"
    static let disableAutoUpdateValue = "true"
    static let isolatedSSHTTY = "/dev/headroom-probe"

    private let resolveExecutable: @Sendable () -> String?
    private let resolveLoginPath: @Sendable () -> String
    private let inheritedEnvironment: @Sendable () -> [String: String]
    private let workingDirectory: String
    private let deadline: TimeInterval
    private let versionDeadline: TimeInterval
    /// Tests only: spawn `interpreter <executable> …` so fake CLIs run as `/bin/sh <script>`
    /// and never hit the "text file busy" race (BUGS.md).
    private let interpreter: String?
    private let memory: AntigravityProbeMemory

    private var resolved: (executable: String, loginPath: String)?
    private var passingVersion: (key: ExecutableKey, version: AntigravityVersion)?
    private var stop: Stop? {
        didSet { if stop?.stored != oldValue?.stored { memory.saveStoppedClient(stop?.stored) } }
    }
    /// Homes whose sign-in prompt was confirmed. Only `clearsSignedOut` origins clear a mark.
    /// The built-in account's mark is kept in `memory` across relaunches; an extra account's
    /// lasts for the launch, since a home with no token never spawns at all.
    private var signedOutHomes: Set<AntigravityAccountHome> {
        didSet {
            let builtIn = signedOutHomes.contains(.builtIn)
            if builtIn != oldValue.contains(.builtIn) { memory.saveSignedOut(builtIn) }
        }
    }
    /// Homes that completed a live capture since launch (cleared on confirmed sign-out).
    private var succeededHomes: Set<AntigravityAccountHome> = []
    /// Homes with one unconfirmed routine-poll sign-in prompt since their last live capture.
    private var unconfirmedSignInHomes: Set<AntigravityAccountHome> = []

    public init(
        resolveExecutable: @escaping @Sendable () -> String? = { AntigravityCLI.resolveExecutable() },
        resolveLoginPath: @escaping @Sendable () -> String = {
            CLIExecutableResolver.resolveLoginPath(
                fallback: "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            )
        },
        inheritedEnvironment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        workingDirectory: String = AntigravityCLI.defaultWorkingDirectory.path,
        deadline: TimeInterval = AntigravityCLIUsageSource.defaultDeadline,
        versionDeadline: TimeInterval = AntigravityCLIUsageSource.defaultVersionDeadline,
        memory: AntigravityProbeMemory = .none
    ) {
        self.init(
            resolveExecutable: resolveExecutable,
            resolveLoginPath: resolveLoginPath,
            inheritedEnvironment: inheritedEnvironment,
            workingDirectory: workingDirectory,
            deadline: deadline,
            versionDeadline: versionDeadline,
            interpreter: nil,
            memory: memory
        )
    }

    init(
        resolveExecutable: @escaping @Sendable () -> String?,
        resolveLoginPath: @escaping @Sendable () -> String,
        inheritedEnvironment: @escaping @Sendable () -> [String: String],
        workingDirectory: String,
        deadline: TimeInterval,
        versionDeadline: TimeInterval,
        interpreter: String?,
        memory: AntigravityProbeMemory = .none
    ) {
        self.resolveExecutable = resolveExecutable
        self.resolveLoginPath = resolveLoginPath
        self.inheritedEnvironment = inheritedEnvironment
        self.workingDirectory = workingDirectory
        self.deadline = deadline
        self.versionDeadline = versionDeadline
        self.interpreter = interpreter
        self.memory = memory
        self.stop = memory.loadStoppedClient().map(Stop.init)
        self.signedOutHomes = memory.loadSignedOut() ? [.builtIn] : []
    }

    public func capture(home: AntigravityAccountHome) async -> AntigravityCapture {
        guard let (executable, loginPath) = await resolvedExecutable() else { return .failed(.cliMissing) }
        if signedOutHomes.contains(home) {
            // Every other read would start another interactive sign-in.
            guard Self.clearsSignedOut(UserRequestedProbeContext.origins) else { return .failed(.signedOut) }
            signedOutHomes.remove(home)
        }
        if case .isolated = home {
            // No token yet (the sign-in never finished, or the folder was cleared): a read would
            // only start an interactive sign-in, so nothing spawns.
            guard home.hasLoginToken else { return .failed(.signedOut) }
            // Without the print-mode link `agy` would find no login and start one.
            guard (try? home.prepare()) != nil else { return .failed(.transient(.spawnFailed)) }
        }
        var environment = inheritedEnvironment()
        for name in Self.strippedEnvironment { environment.removeValue(forKey: name) }
        home.environment.forEach { environment[$0.key] = $0.value }
        if case .isolated = home {
            // Extra accounts already force file storage, so marking the probe as an SSH session
            // keeps `agy` on stderr-only auth prompts even if it ever bypasses the PATH `open`
            // shim. Never set for `.builtIn`, where `SSH_TTY` would move `agy` off macOS Keychain.
            environment["SSH_TTY"] = Self.isolatedSSHTTY
        }
        environment["BROWSER"] = Self.nonInteractiveBrowser
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = Self.disableAutoUpdateValue
        guard let noBrowserDir = prepareNoBrowserBinDirectory() else {
            return .failed(.transient(.spawnFailed))
        }
        environment["PATH"] = "\(noBrowserDir):\(loginPath)"
        var preparedWorkingDirectory = false

        let key = Self.executableKey(for: executable)
        if let stop {
            passingVersion = nil
            if stop.key == key {
                // Routine polls never spawn a stopped client. A user request runs only the local
                // version print, which is the one way a version swapped behind an unchanged file
                // is noticed.
                guard UserRequestedProbeContext.isUserRequested else { return .failed(.unsupportedClient) }
                let output = await spawn(.version, executable: executable, environment: environment, prepared: &preparedWorkingDirectory)
                guard let version = AntigravityUsageClassifier.readVersion(output), version != stop.version else {
                    return .failed(.unsupportedClient)
                }
                if let key { passingVersion = (key, version) }
            }
            self.stop = nil
        }

        let version: AntigravityVersion
        if let key, let passing = passingVersion, passing.key == key {
            version = passing.version
        } else {
            passingVersion = nil
            let output = await spawn(.version, executable: executable, environment: environment, prepared: &preparedWorkingDirectory)
            guard let read = AntigravityUsageClassifier.readVersion(output) else {
                return .failed(.transient(.unreadableVersion))
            }
            if read < Self.minimumVersion { return .failed(.updateRequired) }
            version = read
            if let key { passingVersion = (key, read) }
        }
        if version < Self.minimumVersion { return .failed(.updateRequired) }

        guard let usageOutput = await spawn(.usage, executable: executable, environment: environment, prepared: &preparedWorkingDirectory) else {
            return .failed(.transient(.spawnFailed))
        }
        let usageCapture = AntigravityUsageClassifier.classifyUsage(usageOutput)
        guard case .usage(let usage) = usageCapture else {
            if usageCapture == .failed(.unsupportedClient) { stop = Stop(key: key, version: version) }
            if usageCapture == .failed(.signedOut) { return handleSignInPrompt(home) }
            return usageCapture
        }
        let email = home.readAccountEmail()

        let creditsOutput = await spawn(.credits, executable: executable, environment: environment, prepared: &preparedWorkingDirectory)
        switch AntigravityUsageClassifier.classifyCredits(creditsOutput) {
        case .balance(let credits):
            succeededHomes.insert(home)
            unconfirmedSignInHomes.remove(home)
            return .usage(AntigravityUsage(buckets: usage.buckets, credits: credits, email: email))
        case .unavailable:
            succeededHomes.insert(home)
            unconfirmedSignInHomes.remove(home)
            return .usage(AntigravityUsage(buckets: usage.buckets, credits: nil, email: email))
        case .unsupportedClient:
            stop = Stop(key: key, version: version)
            return .failed(.unsupportedClient)
        case .signedOut:
            return handleSignInPrompt(home)
        }
    }

    /// `agy`'s `keyringAuth` uses a hardcoded 10 s timeout when validating or refreshing a stored
    /// token; a single timeout falls straight into interactive OAuth and prints the sign-in line
    /// on stderr even while the stored Keychain login is still valid (live, `agy` 1.5.15,
    /// 2026-11-23). After a live reading, treat the first unconfirmed routine-poll sign-in prompt
    /// as transient so the next scheduled poll self-heals automatically; a second consecutive
    /// prompt (or an explicit user refresh / never-live source) confirms `signedOut` and stops
    /// routine polls.
    private func handleSignInPrompt(_ home: AntigravityAccountHome) -> AntigravityCapture {
        if !UserRequestedProbeContext.isUserRequested, succeededHomes.contains(home), !unconfirmedSignInHomes.contains(home) {
            unconfirmedSignInHomes.insert(home)
            return .failed(.transient(.authenticationFailed))
        }
        signedOutHomes.insert(home)
        succeededHomes.remove(home)
        unconfirmedSignInHomes.remove(home)
        return .failed(.signedOut)
    }

    /// Resolution runs a login shell, so a routine poll reuses the last path. A user request
    /// or a path that is no longer executable searches again. A missing CLI is never cached.
    /// Variables that move agy off the subscription sign-in onto an API key or Google Cloud
    /// credentials, where `/usage` has no account quota to show (agy 1.5.10 to 1.5.12
    /// changelogs). Without them agy uses its saved sign-in.
    static let strippedEnvironment = [
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "GOOGLE_GEMINI_BASE_URL",
        "AGY_ADC_AUTH",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "CLOUDSDK_CONFIG",
        // An inherited file-storage switch would move the built-in account off its Keychain
        // login. Extra accounts set both again from `AntigravityAccountHome.environment`.
        "AGY_CLI_FORCE_FILE_TOKEN_STORAGE",
        "AGY_ACP_FORCE_FILE_STORAGE",
    ]

    private func resolvedExecutable() async -> (String, String)? {
        if let resolved, !UserRequestedProbeContext.isUserRequested,
           FileManager.default.isExecutableFile(atPath: resolved.executable) {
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
        return (found.executable, found.loginPath)
    }

    private struct ResolvedLaunch: Sendable {
        let executable: String
        let loginPath: String
    }

    private static func executableKey(for executable: String) -> ExecutableKey? {
        let target = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
        guard let modified = (try? FileManager.default.attributesOfItem(atPath: target))?[.modificationDate] as? Date
        else { return nil }
        return ExecutableKey(path: target, modified: modified)
    }

    /// Sibling directory beside `workingDirectory` holding a single `open -> /usr/bin/false`
    /// symlink so `agy`'s macOS `exec.Command("open", url)` cannot launch a browser tab on a
    /// signed-out probe, while leaving `workingDirectory` itself clean and never touching
    /// Keychain or credentials.
    var noBrowserBinDirectoryPath: String {
        URL(fileURLWithPath: workingDirectory)
            .deletingLastPathComponent()
            .appendingPathComponent("AntigravityProbeNoBrowser", isDirectory: true)
            .path
    }

    private func prepareNoBrowserBinDirectory() -> String? {
        let dir = noBrowserBinDirectoryPath
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let linkPath = (dir as NSString).appendingPathComponent("open")
            if let existing = try? fileManager.destinationOfSymbolicLink(atPath: linkPath),
               existing == Self.nonInteractiveBrowser {
                return dir
            }
            if fileManager.fileExists(atPath: linkPath)
                || (try? fileManager.attributesOfItem(atPath: linkPath)) != nil {
                try fileManager.removeItem(atPath: linkPath)
            }
            try fileManager.createSymbolicLink(atPath: linkPath, withDestinationPath: Self.nonInteractiveBrowser)
            return dir
        } catch {
            return nil
        }
    }

    /// Creates the working directory before the first spawn of a capture, without an existence
    /// check, then runs the command.
    private func spawn(
        _ command: AntigravityCommand,
        executable: String,
        environment: [String: String],
        prepared: inout Bool
    ) async -> AntigravityRunOutput? {
        if !prepared {
            prepared = true
            try? FileManager.default.createDirectory(atPath: workingDirectory, withIntermediateDirectories: true)
        }
        return await run(command, executable: executable, environment: environment)
    }

    private func run(
        _ command: AntigravityCommand,
        executable: String,
        environment: [String: String]
    ) async -> AntigravityRunOutput? {
        let interpreter = interpreter
        let workingDirectory = workingDirectory
        let deadline = command == .version ? versionDeadline : deadline
        return await CLIProcessThread.run {
            AntigravityProcessRunner.run(
                command,
                executable: executable,
                interpreter: interpreter,
                environment: environment,
                workingDirectory: workingDirectory,
                deadline: deadline
            )
        }
    }
}

/// One spawn of the client through `StdioChildProcess`: its own session, stdin from
/// `/dev/null`, a size cap and a whole-group terminate. Stderr is watched only for the
/// sign-in prompt, which ends the run at once; its bytes are dropped.
enum AntigravityProcessRunner {
    static func run(
        _ command: AntigravityCommand,
        executable: String,
        interpreter: String?,
        environment: [String: String],
        workingDirectory: String,
        deadline: TimeInterval
    ) -> AntigravityRunOutput? {
        let launchPath = interpreter ?? executable
        let arguments = (interpreter.map { [$0, executable] } ?? [executable]) + command.arguments
        guard let process = StdioChildProcess.spawn(
            path: launchPath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            stdin: .nullDevice,
            stderr: .watch
        ) else { return nil }
        defer { process.terminate() }

        let end = Date().addingTimeInterval(deadline)
        var output = Data()
        var chunk = Data()
        var overflowed = false
        var errorOpen = true
        var scanner = AntigravitySignInPromptScanner()
        var showedSignInPrompt = false
        // Past the cap the rest is drained and dropped rather than left to fill the pipe.
        while Date() < end, process.readOutput(
            into: &chunk,
            errorOpen: &errorOpen,
            deadline: end,
            onError: { if scanner.scan($0) { showedSignInPrompt = true } }
        ) {
            // The client is now waiting on a browser sign-in it opened; the deferred terminate
            // ends it and anything it started.
            if showedSignInPrompt { break }
            if !overflowed {
                output.append(chunk)
                if output.count > command.sizeCap {
                    overflowed = true
                    output = Data()
                }
            }
            chunk.removeAll(keepingCapacity: true)
        }
        if showedSignInPrompt {
            return AntigravityRunOutput(
                exitCode: nil, stdout: Data(), overflowed: false, timedOut: false, showedSignInPrompt: true
            )
        }
        let exitCode = process.exitCode(within: max(0, end.timeIntervalSinceNow))
        return AntigravityRunOutput(
            exitCode: exitCode,
            stdout: output,
            overflowed: overflowed,
            timedOut: exitCode == nil && !(Date() < end)
        )
    }
}

/// `agy --version` prints a bare `1.5.9`.
public struct AntigravityVersion: Codable, Sendable, Equatable, Comparable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Anchored at the start of the trimmed output, so a warning line printed first is
    /// unreadable rather than guessed past.
    public init?(versionOutput: String) {
        let text = versionOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.firstMatch(of: /^v?(\d+)\.(\d+)\.(\d+)/),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3)
        else { return nil }
        self.init(major: major, minor: minor, patch: patch)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}
