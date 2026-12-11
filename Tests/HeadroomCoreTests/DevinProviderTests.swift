import Foundation
import Testing
@testable import HeadroomCore

private struct StubDevinUsageSource: DevinUsageSource {
    let result: DevinCaptureResult
    func capture(home _: DevinAccountHome) async -> DevinCaptureResult { result }
}

struct DevinProviderTests {
    private static let anchor = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func mapsLiveMaxReadingWithIdentityAndPlanLabel() async throws {
        let resetDate = Self.anchor.addingTimeInterval(5 * 86_400 + 10 * 3_600)
        let parsed = ParsedDevinUsage(
            windows: [
                ParsedDevinWindow(kind: .weekly, percentUsed: 11, resetsAt: resetDate, resetLabel: "Resets in 5d 10h"),
            ],
            planLabel: "Max",
            extraUsageBalanceDollars: 25.0
        )
        let provider = DevinProvider(
            source: StubDevinUsageSource(result: .usage(parsed, authPlanLabel: "Max", email: "personal@example.com")),
            home: .builtIn,
            now: { Self.anchor }
        )

        #expect(provider.id == .devin)
        #expect(provider.displayName == "Devin")
        #expect(provider.pollingLane == .serial("devin-cli"))
        #expect(provider.accountCapacity == AccountRegistry.testedEnvelope)

        let snapshot = await provider.fetchSnapshot()
        #expect(snapshot.providerID == .devin)
        #expect(snapshot.freshness == .live)
        #expect(snapshot.planLabel == "Max")
        #expect(snapshot.accountEmail == "personal@example.com")
        #expect(snapshot.identity == .known(try #require(AccountIdentity.devin(email: "personal@example.com"))))
        #expect(snapshot.windows.count == 1)
        #expect(snapshot.windows[0].kind == .weekly)
        #expect(snapshot.windows[0].utilization == 11)
        #expect(snapshot.windows[0].resetSchedule == .scheduled(resetDate))
    }

    @Test func carriesCountdownProvenanceOntoTheWindowForContinuity() async {
        let resetDate = Self.anchor.addingTimeInterval(5 * 86_400 + 10 * 3_600)
        let parsed = ParsedDevinUsage(
            windows: [
                ParsedDevinWindow(
                    kind: .weekly, percentUsed: 11, resetsAt: resetDate,
                    resetLabel: "Resets in 5d 10h", resetIsCountdownDerived: true
                ),
            ],
            planLabel: "Max"
        )
        let provider = DevinProvider(
            source: StubDevinUsageSource(result: .usage(parsed, authPlanLabel: "Max", email: nil)),
            home: .builtIn,
            now: { Self.anchor }
        )
        let snapshot = await provider.fetchSnapshot()
        #expect(snapshot.windows[0].resetIsCountdownDerived)

        // An absolute reset (provenance false) is carried through unflagged.
        let absolute = ParsedDevinUsage(windows: [
            ParsedDevinWindow(kind: .weekly, percentUsed: 11, resetsAt: resetDate, resetLabel: nil),
        ])
        let absProvider = DevinProvider(
            source: StubDevinUsageSource(result: .usage(absolute, authPlanLabel: nil, email: nil)),
            home: .builtIn, now: { Self.anchor }
        )
        #expect(await absProvider.fetchSnapshot().windows[0].resetIsCountdownDerived == false)
    }

    @Test func mapsNoQuotaDataToLiveUnavailablePlaceholderWithoutFakingZero() async {
        let provider = DevinProvider(
            source: StubDevinUsageSource(result: .noQuotaData(authPlanLabel: "Teams", email: "team@example.com")),
            home: .builtIn,
            now: { Self.anchor }
        )
        let snapshot = await provider.fetchSnapshot()
        #expect(snapshot.freshness == .live)
        #expect(snapshot.planLabel == "Teams")
        #expect(snapshot.windows.count == 1)
        #expect(snapshot.windows[0].kind == .weekly)
        #expect(snapshot.windows[0].freshness.isUnavailable)
    }

    @Test(arguments: [
        (DevinUsageFailure.cliNotFound, ProviderSetupOutcome.devinCLIMissing),
        (.signedOut, .devinSignedOut),
        (.unknownUI, .devinUnknownUI),
        (.formatChanged, .devinFormatChanged),
        (.transient, .devinTransientCapture),
    ])
    func mapsEveryFailureToItsTypedOutcome(_ pair: (DevinUsageFailure, ProviderSetupOutcome)) async {
        let provider = DevinProvider(
            source: StubDevinUsageSource(result: .failed(pair.0)),
            home: .builtIn,
            now: { Self.anchor }
        )
        let snapshot = await provider.fetchSnapshot()
        #expect(snapshot.freshness == .stale(.providerSetup(pair.1)))
    }

    @Test func environmentClearsDevinAndXDGVariablesAndIsolatesExtraAccounts() {
        let inherited = [
            "HOME": "/Users/example",
            "DEVIN_API_URL": "https://custom.invalid",
            "DEVIN_MODEL": "opus",
            "XDG_DATA_HOME": "/custom/data",
            "XDG_CONFIG_HOME": "/custom/config",
            "XDG_CACHE_HOME": "/custom/cache",
            "XDG_STATE_HOME": "/custom/state",
            "LANG": "en_US.UTF-8",
        ]

        let builtInEnv = DevinCLI.environment(inherited: inherited, home: .builtIn, loginPath: "/opt/homebrew/bin:/usr/bin")
        #expect(!builtInEnv.keys.contains { $0.hasPrefix("DEVIN_") })
        #expect(!builtInEnv.keys.contains { $0.hasPrefix("XDG_") })
        #expect(builtInEnv["PATH"] == "/opt/homebrew/bin:/usr/bin")
        #expect(builtInEnv["LANG"] == "en_US.UTF-8")

        let isolated = DevinAccountHome.isolated(root: "/tmp/headroom-devin-work")
        let isolatedEnv = DevinCLI.environment(inherited: inherited, home: isolated, loginPath: "/opt/homebrew/bin:/usr/bin")
        #expect(!isolatedEnv.keys.contains { $0.hasPrefix("DEVIN_") })
        #expect(isolatedEnv["XDG_DATA_HOME"] == "/tmp/headroom-devin-work/data")
        #expect(isolatedEnv["XDG_CONFIG_HOME"] == "/tmp/headroom-devin-work/config")
        #expect(isolatedEnv["XDG_CACHE_HOME"] == "/tmp/headroom-devin-work/cache")
        #expect(isolatedEnv["XDG_STATE_HOME"] == "/tmp/headroom-devin-work/state")
    }

    @Test func loginScriptAndManualCommandRouteBuiltInIsolatedAndReset() throws {
        let builtInScript = DevinCLI.loginScript(executablePath: "/opt/homebrew/bin/devin", home: .builtIn)
        #expect(builtInScript.contains("unset XDG_DATA_HOME XDG_CONFIG_HOME XDG_CACHE_HOME XDG_STATE_HOME"))
        #expect(builtInScript.contains("'/opt/homebrew/bin/devin' auth login"))
        #expect(!builtInScript.contains("export XDG_DATA_HOME="))

        let isolatedHome = DevinAccountHome.isolated(root: "/tmp/Headroom's Accounts/devin/work")
        let isolatedScript = DevinCLI.loginScript(executablePath: "/opt/homebrew/bin/devin", home: isolatedHome, purpose: .reset)
        #expect(isolatedScript.contains("export XDG_DATA_HOME='/tmp/Headroom'\\''s Accounts/devin/work/data'"))
        #expect(isolatedScript.contains("{ '/opt/homebrew/bin/devin' auth logout || true; '/opt/homebrew/bin/devin' auth login; }"))
        #expect(!isolatedScript.contains("exec {"))

        // Every generated script (setup, reset, with and without completionMarker, and paths
        // with single quotes) must parse cleanly under `zsh -n`.
        let marker = SetupCompletionMarker(
            pendingPath: "/tmp/Headroom's Marker/pending.status",
            completedPath: "/tmp/Headroom's Marker/done.status"
        )
        for script in [
            builtInScript,
            isolatedScript,
            DevinCLI.loginScript(executablePath: "/opt/homebrew/bin/devin", home: isolatedHome, purpose: .setup, completionMarker: marker),
            DevinCLI.loginScript(executablePath: "/opt/homebrew/bin/devin", home: isolatedHome, purpose: .reset, completionMarker: marker),
            DevinCLI.loginScript(executablePath: nil),
        ] {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/bin/zsh")
            check.arguments = ["-n", "-c", script]
            try check.run()
            check.waitUntilExit()
            #expect(check.terminationStatus == 0, "zsh -n failed for script:\n\(script)")
        }

        let manual = DevinCLI.manualLoginCommand(executablePath: "/opt/homebrew/bin/devin", home: isolatedHome)
        #expect(manual.contains("XDG_DATA_HOME"))
        #expect(manual.contains("auth login"))

        let missing = DevinCLI.loginScript(executablePath: nil)
        #expect(missing.contains("Devin CLI was not found"))
        #expect(missing.contains("exit 127"))
    }

    @Test func accountConfigurationAndStorageIsolateExtraDevinAccounts() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-devin-storage-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let builtIn = ProviderAccount.builtIn(for: .devin)
        let extra = ProviderAccount(id: AccountID("work"), providerID: .devin, label: "Work")

        #expect(ProviderAccountConfiguration.make(for: builtIn, accountsBase: base).devinHome == .builtIn)
        let extraHome = try #require(ProviderAccountConfiguration.make(for: extra, accountsBase: base).devinHome)
        #expect(extraHome == .isolated(root: base.appendingPathComponent("devin/work").path))

        let root = try AccountStorage.ensureDirectories(for: extra, baseDirectoryURL: base)
        for folder in ["data", "config", "cache", "state"] {
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(folder).path, isDirectory: &isDirectory))
            #expect(isDirectory.boolValue)
        }
    }

    @Test func authStatusSubprocessClassifiesSignedOutAndSignedInScripts() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-devin-auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let signedOutScript = dir.appendingPathComponent("devin-out")
        try Data("echo 'Not logged in.'\n".utf8).write(to: signedOutScript)
        #expect(DevinUsageCLIProbe.runAuthStatus(
            devinPath: signedOutScript.path,
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectory: dir.path,
            deadline: 5,
            interpreter: "/bin/sh"
        ) == .loggedOut)

        let signedInScript = dir.appendingPathComponent("devin-in")
        try Data("printf 'Logged in (via Devin).\\nUser:\\n  Email: test@example.com\\nAccount:\\n  Plan: Max\\n'\n".utf8)
            .write(to: signedInScript)
        #expect(DevinUsageCLIProbe.runAuthStatus(
            devinPath: signedInScript.path,
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectory: dir.path,
            deadline: 5,
            interpreter: "/bin/sh"
        ) == .loggedIn(planLabel: "Max", email: "test@example.com"))
    }

    // MARK: - Fake-CLI and PTY probe integration tests

    private struct FakeDevin {
        let root: URL
        let executable: URL
        let probeDirectory: URL
        let traceFile: URL

        init(script: String) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("headroom-fake-devin-\(UUID().uuidString)", isDirectory: true)
            probeDirectory = root.appendingPathComponent("probe", isDirectory: true)
            executable = root.appendingPathComponent("devin")
            traceFile = root.appendingPathComponent("trace.log")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let body = script.replacingOccurrences(of: "__TRACE__", with: traceFile.path)
            try Data(body.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func probe(
            authTimeout: TimeInterval = 5,
            bootTimeout: TimeInterval = 5,
            panelTimeout: TimeInterval = 5,
            now: @escaping @Sendable () -> Date = { DevinProviderTests.anchor }
        ) -> DevinUsageCLIProbe {
            DevinUsageCLIProbe(
                executablePath: executable.path,
                workingDirectory: probeDirectory.path,
                authTimeout: authTimeout,
                bootTimeout: bootTimeout,
                panelTimeout: panelTimeout,
                now: now
            )
        }

        func traceLines() -> [String] {
            guard let text = try? String(contentsOf: traceFile, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").map(String.init)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test func captureReturnsCLIMissingWhenExecutableDoesNotExist() async {
        let probe = DevinUsageCLIProbe(
            executablePath: "/nonexistent/headroom-missing-devin-\(UUID().uuidString)",
            workingDirectory: FileManager.default.temporaryDirectory.path
        )
        #expect(await probe.capture(home: .builtIn) == .failed(.cliNotFound))
    }

    @Test func captureShortCircuitsSignedOutWithoutStartingPTY() async throws {
        let fake = try FakeDevin(script: """
        #!/bin/zsh
        print -r -- "argv:$*" >> "__TRACE__"
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Not logged in.'
          exit 0
        fi
        print -r -- "pty-started" >> "__TRACE__"
        exit 0
        """)
        defer { fake.remove() }

        let result = await fake.probe().capture(home: .builtIn)
        #expect(result == .failed(.signedOut))
        let trace = fake.traceLines()
        #expect(trace.contains("argv:auth status"))
        #expect(!trace.contains("pty-started"))
    }

    @Test func captureReturnsTransientOnAuthNonZeroExitOrTimeout() async throws {
        let failing = try FakeDevin(script: """
        #!/bin/zsh
        exit 2
        """)
        defer { failing.remove() }
        #expect(await failing.probe().capture(home: .builtIn) == .failed(.transient))

        let hanging = try FakeDevin(script: """
        #!/bin/zsh
        sleep 10
        """)
        defer { hanging.remove() }
        #expect(await hanging.probe(authTimeout: 0.8).capture(home: .builtIn) == .failed(.transient))
    }

    @Test func captureDrivesPTYUsagePanelAnswersSplitQueriesAndIsolatesXDG() async throws {
        let fake = try FakeDevin(script: """
        #!/bin/zsh
        stty -echo -icanon 2>/dev/null || true
        print -r -- "argv:$*" >> "__TRACE__"
        print -r -- "xdg:${XDG_DATA_HOME:-unset}" >> "__TRACE__"
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          print 'User:'
          print '  Email: personal@example.com'
          print 'Account:'
          print '  Plan: Max'
          exit 0
        fi
        # Emit DSR and OSC 11 split across writes to exercise cross-chunk query detection.
        printf '\\033[6'
        sleep 0.05
        printf 'n'
        printf '\\033]11;'
        sleep 0.05
        printf '?\\007'
        print 'Devin CLI v3000.14.30821'
        print 'Ask Devin to build features'
        # Consume query replies + /usage command.
        buf=""
        while read -r -k 1 -t 4 ch; do
          buf="${buf}${ch}"
          if [[ "$buf" == *"/usage"* ]]; then
            print -r -- "got-usage-typing" >> "__TRACE__"
            break
          fi
        done
        if [[ "$buf" == *$'\\033[1;1R'* ]]; then
          print -r -- "got-dsr-reply" >> "__TRACE__"
        fi
        if [[ "$buf" == *$'\\033]11;rgb:0000/0000/0000'* ]]; then
          print -r -- "got-osc-reply" >> "__TRACE__"
        fi
        print '○ /usage Show session usage of credits / ACUs'
        if read -r -k 1 -t 4 enter; then
          print -r -- "got-enter" >> "__TRACE__"
          print 'Max · 89% remaining (resets in 5d 10h)'
          print 'Usage'
          print 'Weekly  11% used · resets in 5d 10h'
          print 'Extra usage balance  $25.00'
          print 'No usage yet in this session.'
        fi
        sleep 5
        """)
        defer { fake.remove() }

        let xdgRoot = fake.root.appendingPathComponent("isolated-home", isDirectory: true)
        let result = await fake.probe().capture(home: .isolated(root: xdgRoot.path))
        guard case .usage(let parsed, let authPlan, let email) = result else {
            Issue.record("expected .usage, got \(result)")
            return
        }
        #expect(authPlan == "Max")
        #expect(email == "personal@example.com")
        #expect(parsed.planLabel == "Max")
        #expect(parsed.windows.count == 1)
        #expect(parsed.windows[0].kind == .weekly)
        #expect(parsed.windows[0].percentUsed == 11)
        #expect(parsed.windows[0].resetsAt == Self.anchor.addingTimeInterval(5 * 86_400 + 10 * 3_600))

        let trace = fake.traceLines()
        #expect(trace.contains("argv:--process-model in-process --respect-workspace-trust false"))
        #expect(trace.contains("xdg:\(xdgRoot.appendingPathComponent("data").path)"))
        #expect(trace.contains("got-dsr-reply"))
        #expect(trace.contains("got-osc-reply"))
        #expect(trace.contains("got-usage-typing"))
        #expect(trace.contains("got-enter"))
    }

    @Test func captureAbortsWithoutSendingInputOnUnknownBootOrMissingAutocomplete() async throws {
        let unknownBoot = try FakeDevin(script: """
        #!/bin/zsh
        stty -echo -icanon 2>/dev/null || true
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          exit 0
        fi
        print 'Welcome to a brand new onboarding screen'
        if read -r -k 1 -t 2 ch; then
          print -r -- "unexpected-input" >> "__TRACE__"
        fi
        """)
        defer { unknownBoot.remove() }
        #expect(await unknownBoot.probe(bootTimeout: 1.2).capture(home: .builtIn) == .failed(.unknownUI))
        #expect(!unknownBoot.traceLines().contains("unexpected-input"))

        let missingAutocomplete = try FakeDevin(script: """
        #!/bin/zsh
        stty -echo -icanon 2>/dev/null || true
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          exit 0
        fi
        print 'Devin CLI v3000.14.30821'
        print 'Ask Devin to build features'
        buf=""
        while read -r -k 1 -t 4 ch; do
          buf="${buf}${ch}"
          if [[ "$buf" == *"/usage"* ]]; then
            print 'No matching slash commands'
            break
          fi
        done
        if read -r -k 1 -t 4 ch; then
          if [[ "$ch" == $'\\r' || "$ch" == $'\\n' ]]; then
            print -r -- "sent-cr" >> "__TRACE__"
          fi
        fi
        """)
        defer { missingAutocomplete.remove() }
        #expect(await missingAutocomplete.probe().capture(home: .builtIn) == .failed(.unknownUI))
        #expect(!missingAutocomplete.traceLines().contains("sent-cr"))
    }

    @Test func captureClassifiesNoQuotaDataAndUnparseablePanels() async throws {
        let noQuota = try FakeDevin(script: """
        #!/bin/zsh
        stty -echo -icanon 2>/dev/null || true
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          print 'User:'
          print '  Email: team@example.com'
          print 'Account:'
          print '  Plan: Teams'
          exit 0
        fi
        print 'Devin CLI v3000.14.30821'
        print 'Ask Devin to build features'
        buf=""
        while read -r -k 1 -t 4 ch; do
          buf="${buf}${ch}"
          [[ "$buf" == *"/usage"* ]] && break
        done
        print '○ /usage Show session usage of credits / ACUs'
        read -r -k 1 -t 4 _ || true
        print 'Usage'
        print 'No quota data available.'
        sleep 5
        """)
        defer { noQuota.remove() }
        #expect(await noQuota.probe().capture(home: .builtIn) == .noQuotaData(authPlanLabel: "Teams", email: "team@example.com"))

        let unparseable = try FakeDevin(script: """
        #!/bin/zsh
        stty -echo -icanon 2>/dev/null || true
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          exit 0
        fi
        print 'Devin CLI v3000.14.30821'
        print 'Ask Devin to build features'
        buf=""
        while read -r -k 1 -t 4 ch; do
          buf="${buf}${ch}"
          [[ "$buf" == *"/usage"* ]] && break
        done
        print '○ /usage Show session usage of credits / ACUs'
        read -r -k 1 -t 4 _ || true
        print 'Usage'
        print 'Summary: Weekly 11% used · resets in 5d 10h'
        print 'No usage yet in this session.'
        sleep 5
        """)
        defer { unparseable.remove() }
        #expect(await unparseable.probe().capture(home: .builtIn) == .failed(.formatChanged))
    }
}
