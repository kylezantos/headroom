import Foundation
import Testing
@testable import HeadroomCore

/// Issue #314: Grok Build 2.x. Every fixture here is synthetic (no signed-in 2.x capture
/// exists); the CLI strings in `versionOutputs` are the real 1.0.112 and 2.0.21 prints.
/// Nothing here starts a CLI, opens a socket or reads a real credential file.
@Suite struct GrokBuild2Tests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Login overrides (verified: GROK_AUTH_PATH and GROK_AUTH outrank GROK_HOME)

    @Test func readEnvironmentClearsLoginOverridesForEveryAccount() {
        let inherited = [
            "GROK_AUTH_PATH": "/tmp/main/auth.json",
            "GROK_AUTH": "{}",
            "GROK_HOME": "/tmp/wrong",
            "KEEP": "yes",
        ]
        for overrides in [[:], ["GROK_HOME": "/tmp/headroom-account"]] {
            let environment = GrokACPUsageSource.environment(
                inherited: inherited,
                overrides: overrides,
                loginPath: "/usr/bin:/bin"
            )
            #expect(environment["GROK_AUTH_PATH"] == nil)
            #expect(environment["GROK_AUTH"] == nil)
            #expect(environment["GROK_HOME"] == overrides["GROK_HOME"])
            #expect(environment["KEEP"] == "yes")
        }
    }

    @Test func loginScriptsUnsetLoginOverrides() {
        for home in [nil, "/tmp/grok-home"] as [String?] {
            let script = GrokCLI.loginScript(executablePath: "/opt/homebrew/bin/grok", grokHome: home)
            #expect(script.contains("unset GROK_AUTH_PATH GROK_AUTH\n"))
        }
    }

    @Test func loginScriptRunsGrokWithoutInheritedOverrides() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-grok2-login-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("grok")
        try """
        #!/bin/zsh
        [[ "$1" == login && -z "${GROK_AUTH_PATH+set}" && -z "${GROK_AUTH+set}" ]]
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        for (name, home) in [("built-in", nil as String?), ("extra", root.appendingPathComponent("account").path)] {
            let script = root.appendingPathComponent("\(name).command")
            try GrokCLI.loginScript(executablePath: executable.path, grokHome: home)
                .write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = [script.path]
            process.environment = [
                "TERM": "xterm-256color",
                "GROK_AUTH_PATH": "/tmp/main-account/auth.json",
                "GROK_AUTH": "{}",
            ]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
    }

    // MARK: - Version

    @Test func versionOutputs() {
        #expect(GrokVersion(versionOutput: "grok 1.0.112 (87734434fd21)\n") == GrokVersion(major: 1, minor: 0, patch: 112))
        #expect(GrokVersion(versionOutput: "grok 2.0.21 (87734434fd21, public 1.0.112) [unified]\n")
            == GrokVersion(major: 2, minor: 0, patch: 21))
        #expect(GrokVersion(versionOutput: "warning: something\ngrok 2.0.21") == nil)
        #expect(GrokVersion(versionOutput: "") == nil)
        #expect(GrokVersion(major: 1, minor: 99, patch: 999) < GrokVersion.usageCommandFloor)
        #expect(!(GrokVersion(major: 2, minor: 0, patch: 0) < GrokVersion.usageCommandFloor))
    }

    @Test func commandSetIsClosed() {
        #expect(GrokCommand.version.arguments == ["--version"])
        #expect(GrokCommand.planUsage.arguments == ["usage", "--json"])
    }

    // MARK: - Classification (exit status and stdout only)

    private func output(_ exit: Int32?, _ stdout: String = "", timedOut: Bool = false, overflowed: Bool = false) -> GrokRunOutput {
        GrokRunOutput(exitCode: exit, stdout: Data(stdout.utf8), overflowed: overflowed, timedOut: timedOut)
    }

    @Test func signedOutIsSignInOnlyWhenTheAccountHasNoLoginFile() {
        // 2.0.21, signed out, scratch home: exit 1, nothing on stdout.
        #expect(GrokUsageCommandClassifier.classifyUsage(output(1), authFileExists: false) == .authAbsent)
        #expect(GrokUsageCommandClassifier.classifyUsage(output(1), authFileExists: true)
            == .failure(.providerSetup(.grokTransientCapture)))
    }

    @Test func unmatchedOutcomesAreTransientNeverSignIn() {
        let cases: [GrokRunOutput?] = [
            nil,
            output(nil, timedOut: true),
            output(0, overflowed: true),
            output(2),
            output(1, "something"),
            output(137),
        ]
        for run in cases {
            let result = GrokUsageCommandClassifier.classifyUsage(run, authFileExists: false)
            #expect(result != .authAbsent)
            #expect(result != .authMalformed)
            guard case .failure(let reason) = result else {
                Issue.record("expected a failure, got \(result)")
                continue
            }
            #expect(!reason.isPermanent)
        }
    }

    @Test func exitZeroJSONIsAPayloadAndAnythingElseIsUnrecognized() {
        let json = #"{"usedPercent":12.5,"resetsAtMs":1800600000000}"#
        #expect(GrokUsageCommandClassifier.classifyUsage(output(0, json), authFileExists: true)
            == .payload(Data(json.utf8), transport: .usageCommand))
        #expect(GrokUsageCommandClassifier.classifyUsage(output(0, "12% used"), authFileExists: true)
            == .failure(.decode(GrokUsageCommandCopy.unrecognized)))
        #expect(GrokUsageCommandClassifier.classifyUsage(output(0, "[1]"), authFileExists: true)
            == .failure(.decode(GrokUsageCommandCopy.unrecognized)))
        #expect(GrokUsageCommandClassifier.classifyUsage(output(0, "Usage limits are managed by your team.\n"), authFileExists: true)
            == .failure(.transient(GrokUsageCommandCopy.managedByTeam)))
    }

    // MARK: - Parser (synthetic shapes; the real envelope is unverified)

    private func provider(_ json: String) -> GrokProvider {
        GrokProvider(source: MockGrokSource(result: .payload(Data(json.utf8), transport: .usageCommand)), now: { now })
    }

    @Test func syntheticTopLevelRecordDecodes() async throws {
        let snapshot = await provider(#"{"period":"weekly","usedPercent":12.5,"resetsAtMs":1800600000000}"#).fetchSnapshot()
        #expect(snapshot.freshness == .live)
        let window = try #require(snapshot.windows.first)
        #expect(snapshot.windows.count == 1)
        #expect(window.kind == .billingPeriod(label: "Weekly", duration: 7 * 24 * 60 * 60))
        #expect(window.utilization == 12.5)
        #expect(window.resetSchedule == .scheduled(Date(timeIntervalSince1970: 1_800_600_000)))
        #expect(snapshot.planLabel == nil)
    }

    @Test func syntheticRecordOneLevelDownDecodes() async {
        let snapshot = await provider(
            #"{"kind":"planUsage","included":{"period":"monthly","usedPercent":40,"resetsAtMs":"1800600000000"}}"#
        ).fetchSnapshot()
        #expect(snapshot.freshness == .live)
        #expect(snapshot.windows.first?.kind == .billingPeriod(label: "Monthly", duration: 30 * 24 * 60 * 60))
        #expect(snapshot.windows.first?.utilization == 40)
    }

    @Test func unrecognizedShapesFailSafeAsTransient() async {
        let shapes = [
            #"{}"#,
            #"{"kind":"managedByTeam"}"#,
            // No genuine period end: never a manufactured deadline.
            #"{"usedPercent":10}"#,
            #"{"usedPercent":10,"resetsAtMs":0}"#,
            #"{"usedPercent":true,"resetsAtMs":1800600000000}"#,
            #"{"usedPercent":-1,"resetsAtMs":1800600000000}"#,
            // Two candidate records: ambiguous, refused.
            #"{"a":{"usedPercent":1,"resetsAtMs":1800600000000},"b":{"usedPercent":2,"resetsAtMs":1800600000000}}"#,
            // Deeper than one level is not searched.
            #"{"a":{"b":{"usedPercent":1,"resetsAtMs":1800600000000}}}"#,
        ]
        for shape in shapes {
            let snapshot = await provider(shape).fetchSnapshot()
            #expect(snapshot.freshness == .stale(.decode(GrokUsageCommandCopy.unrecognized)), "\(shape)")
            #expect(snapshot.windows.isEmpty)
        }
    }

    // MARK: - auth.json written by 2.x

    private let cursorSessionOnly = Data("""
    {"cursor::session":{"key":"session-token-must-not-leave","auth_mode":"oidc","user_id":"u","email":"Person@Example.com","refresh_token":"r","expires_at":1,"oidc_issuer":"https://cursor.com","api_origin":"https://api2.cursor.sh"}}
    """.utf8)

    @Test func cursorSessionLoginIsNotMalformedAndItsTokenIsNeverTaken() throws {
        #expect(throws: GrokAuthFormatError.newerClientLogin) { try GrokAuthBlob.parse(cursorSessionOnly) }
        #expect(try GrokAuthBlob.accountEmail(cursorSessionOnly) == "person@example.com")
    }

    @Test func firstPartyRecordStillWinsForEmail() throws {
        let both = Data("""
        {"cursor::session":{"email":"cursor@example.com"},"https://auth.x.ai::client":{"auth_mode":"oidc","key":"k","user_id":"u","email":"xai@example.com"}}
        """.utf8)
        #expect(try GrokAuthBlob.accountEmail(both) == "xai@example.com")
        #expect(try GrokAuthBlob.parse(both).email == "xai@example.com")
        #expect(throws: CredentialError.malformed) { try GrokAuthBlob.accountEmail(Data(#"{"other":{}}"#.utf8)) }
    }

    @Test func httpFallbackNeverSendsACursorSession() async {
        let http = MockFetcher(status: 200, body: "{}")
        let reader = GrokAuthFileReader(
            path: URL(fileURLWithPath: "/nonexistent/auth.json"),
            readData: { [cursorSessionOnly] _ in cursorSessionOnly },
            permissionsAreSafe: { _ in true }
        )
        let result = await GrokHTTPUsageSource(authReader: reader, http: http).fetchUsage()
        #expect(result == .authFromNewerClient)
        #expect(http.requestCount == 0)
    }

    @Test func newerClientLoginOnTheOldPathIsTransientNotUnreadable() async {
        let snapshot = await GrokProvider(source: MockGrokSource(result: .authFromNewerClient), now: { now }).fetchSnapshot()
        #expect(snapshot.freshness == .stale(.transient(GrokUsageCommandCopy.newerClient)))
        #expect(snapshot.freshness != .stale(.providerSetup(.grokMalformedAuth)))
        if case .stale(let reason) = snapshot.freshness { #expect(!reason.isPermanent) }
    }

    @Test func emailReaderReadsTheCursorSessionEmailOnly() {
        let reader = GrokCredentialEmailReader(authReader: GrokAuthFileReader(
            path: URL(fileURLWithPath: "/nonexistent/auth.json"),
            readData: { [cursorSessionOnly] _ in cursorSessionOnly },
            permissionsAreSafe: { _ in true }
        ))
        #expect(reader.readAccountEmail() == "person@example.com")
        guard case .identity(_, let email) = reader.readAccountIdentity() else {
            Issue.record("expected an identity")
            return
        }
        #expect(email == "person@example.com")
    }

    // MARK: - Routing

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _commands: [GrokCommand] = []
        private var _environments: [[String: String]] = []
        var commands: [GrokCommand] { lock.withLock { _commands } }
        var environments: [[String: String]] { lock.withLock { _environments } }
        func record(_ command: GrokCommand, _ environment: [String: String]) {
            lock.withLock {
                _commands.append(command)
                _environments.append(environment)
            }
        }
    }

    private func source(
        version: String?,
        usage: GrokRunOutput? = GrokRunOutput(exitCode: 0, stdout: Data(#"{"usedPercent":1,"resetsAtMs":1800600000000}"#.utf8)),
        legacy: CountingGrokSource = CountingGrokSource(.methodUnavailable),
        recorder: Recorder,
        overrides: [String: String] = [:],
        inherited: [String: String] = [:]
    ) -> GrokCLIUsageSource {
        GrokCLIUsageSource(
            legacy: legacy,
            environmentOverrides: overrides,
            authFileExists: { true },
            resolveExecutable: { "/bin/sh" },
            resolveLoginPath: { "/usr/bin:/bin" },
            inheritedEnvironment: { inherited },
            runner: { command, _, environment in
                recorder.record(command, environment)
                switch command {
                case .version: return version.map { GrokRunOutput(exitCode: 0, stdout: Data($0.utf8)) }
                case .planUsage: return usage
                }
            },
            memoKey: { AnyHashable($0) }
        )
    }

    @Test func grok2ReadsTheUsageCommandAndNeverTheLegacyPath() async {
        let recorder = Recorder()
        let legacy = CountingGrokSource(.methodUnavailable)
        let source = source(
            version: "grok 2.0.21 (87734434fd21, public 1.0.112) [unified]\n",
            legacy: legacy,
            recorder: recorder,
            overrides: ["GROK_HOME": "/tmp/extra"],
            inherited: ["GROK_AUTH_PATH": "/tmp/main/auth.json", "GROK_AUTH": "{}"]
        )
        let result = await source.fetchUsage()
        guard case .payload(_, .usageCommand) = result else {
            Issue.record("expected a usage-command payload, got \(result)")
            return
        }
        #expect(recorder.commands == [.version, .planUsage])
        #expect(legacy.fetchCount == 0)
        #expect(await source.lastRoute == .usageCommand)
        for environment in recorder.environments {
            #expect(environment["GROK_HOME"] == "/tmp/extra")
            #expect(environment["GROK_AUTH_PATH"] == nil)
            #expect(environment["GROK_AUTH"] == nil)
        }
    }

    @Test func grok1KeepsTheLegacyPathAndNeverRunsTheUsageCommand() async {
        let recorder = Recorder()
        let legacy = CountingGrokSource(.methodUnavailable)
        let source = source(version: "grok 1.0.112 (87734434fd21)\n", legacy: legacy, recorder: recorder)
        #expect(await source.fetchUsage() == .methodUnavailable)
        #expect(await source.fetchUsage() == .methodUnavailable)
        // The verdict is memoized for timer polls: one version read for two polls.
        #expect(recorder.commands == [.version])
        #expect(legacy.fetchCount == 2)
        #expect(await source.lastRoute == .legacy)
    }

    @Test func unreadableVersionFallsBackToLegacyUnmemoized() async {
        let recorder = Recorder()
        let legacy = CountingGrokSource(.methodUnavailable)
        let source = source(version: nil, legacy: legacy, recorder: recorder)
        _ = await source.fetchUsage()
        _ = await source.fetchUsage()
        #expect(recorder.commands == [.version, .version])
        #expect(legacy.fetchCount == 2)
        #expect(await source.lastRoute == .legacyVersionUnreadable)
    }

    @Test func userRequestReadsTheVersionAgain() async {
        let recorder = Recorder()
        let source = source(version: "grok 2.0.21 (x) [unified]", recorder: recorder)
        _ = await source.fetchUsage()
        _ = await source.fetchUsage()
        await UserRequestedProbeContext.$isUserRequested.withValue(true) {
            _ = await source.fetchUsage()
        }
        #expect(recorder.commands == [.version, .planUsage, .planUsage, .version, .planUsage])
    }

    @Test func missingCLIStartsNothing() async {
        let recorder = Recorder()
        let source = GrokCLIUsageSource(
            legacy: CountingGrokSource(.methodUnavailable),
            environmentOverrides: [:],
            authFileExists: { false },
            resolveExecutable: { nil },
            resolveLoginPath: { "/usr/bin:/bin" },
            inheritedEnvironment: { [:] },
            runner: { command, _, environment in
                recorder.record(command, environment)
                return nil
            },
            memoKey: { AnyHashable($0) }
        )
        #expect(await source.fetchUsage() == .cliNotFound)
        #expect(recorder.commands.isEmpty)
    }
}
