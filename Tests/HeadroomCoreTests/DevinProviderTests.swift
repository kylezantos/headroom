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
        #expect(isolatedScript.contains("{ '/opt/homebrew/bin/devin' auth logout --process-model in-process || true; '/opt/homebrew/bin/devin' auth login --process-model in-process; }"))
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
        #expect(trace.contains("argv:auth status --process-model in-process"))
        #expect(!trace.contains("pty-started"))
    }

    @Test func probeWorkspaceCarriesTheImportOptOutAndRestoresIt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-devin-workspace-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("DevinProbe", isDirectory: true)
        let file = workspace.appendingPathComponent(".devin/config.json")

        try DevinCLI.ensureProbeWorkspace(at: workspace.path)
        #expect(try Data(contentsOf: file) == Data(DevinCLI.probeProjectConfig.utf8))
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(Set(json.keys) == ["read_config_from"])
        let imports = try #require(json["read_config_from"] as? [String: Bool])
        // Every import the CLI reference lists for project config, all off.
        #expect(Set(imports.keys) == ["agents_standard", "claude", "codex", "copilot", "cursor",
                                      "kiro", "opencode", "windsurf", "zed"])
        #expect(imports.values.allSatisfy { $0 == false })
        for (path, mode) in [(workspace.path, 0o700), (workspace.appendingPathComponent(".devin").path, 0o700),
                             (file.path, 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == mode)
        }

        try Data("{\"read_config_from\":{\"claude\":true}}".utf8).write(to: file)
        try DevinCLI.ensureProbeWorkspace(at: workspace.path)
        #expect(try Data(contentsOf: file) == Data(DevinCLI.probeProjectConfig.utf8))
    }

    @Test func everyProbeLaunchRunsInTheFolderWithTheImportOptOut() async throws {
        let fake = try FakeDevin(script: """
        #!/bin/zsh
        if [[ -f .devin/config.json ]] && grep -q '"claude": false' .devin/config.json; then
          print -r -- "opt-out:$1" >> "__TRACE__"
        fi
        if [[ "$1" == "auth" ]]; then
          printf 'Logged in (via Devin).\\nAccount:\\n  Plan: Free\\n'
          exit 0
        fi
        exit 0
        """)
        defer { fake.remove() }
        for home in [DevinAccountHome.builtIn, .isolated(root: fake.root.appendingPathComponent("account").path)] {
            // The fake TUI exits at once, so the read fails; what matters is where it ran.
            #expect(await fake.probe(bootTimeout: 1).capture(home: home) == .failed(.transient))
        }
        #expect(fake.traceLines() == ["opt-out:auth", "opt-out:--process-model",
                                      "opt-out:auth", "opt-out:--process-model"])
    }

    @Test func aProbeFolderThatCannotCarryTheOptOutStartsNoCLI() async throws {
        let fake = try FakeDevin(script: """
        #!/bin/zsh
        print -r -- "started" >> "__TRACE__"
        exit 0
        """)
        defer { fake.remove() }
        // A file where the folder should be: neither the folder nor its config can be made.
        try Data().write(to: fake.probeDirectory)
        #expect(await fake.probe().capture(home: .builtIn) == .failed(.transient))
        #expect(fake.traceLines().isEmpty)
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
        # Emit DSR and the kitty query split across writes to exercise cross-chunk query
        # detection, and an OSC 11 colour query, which must go unanswered.
        printf '\\033[6'
        sleep 0.05
        printf 'n'
        printf '\\033]11;?\\007'
        printf '\\033[?'
        sleep 0.05
        printf 'u'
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
        if [[ "$buf" == *$'\\033[?0u'* ]]; then
          print -r -- "got-kitty-reply" >> "__TRACE__"
        fi
        if [[ "$buf" == *'rgb:'* ]]; then
          print -r -- "got-colour-reply" >> "__TRACE__"
        fi
        printf '\\033[38;5;231m│\\033[48;5;234m /usage Show session usage of credits / ACUs\\033[0m\\n'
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
        #expect(trace.contains("got-kitty-reply"))
        #expect(!trace.contains("got-colour-reply"))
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
        printf '\\033[38;5;231m│\\033[48;5;234m /usage Show session usage of credits / ACUs\\033[0m\\n'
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
        printf '\\033[38;5;231m│\\033[48;5;234m /usage Show session usage of credits / ACUs\\033[0m\\n'
        read -r -k 1 -t 4 _ || true
        print 'Usage'
        print 'Summary: Weekly 11% used · resets in 5d 10h'
        print 'No usage yet in this session.'
        sleep 5
        """)
        defer { unparseable.remove() }
        #expect(await unparseable.probe().capture(home: .builtIn) == .failed(.formatChanged))
    }
    @Test(arguments: ["trust", "mcp", "login", "unknown"])
    func captureNeverTypesIntoAnInterruptionAfterTheReadyFrame(_ kind: String) async throws {
        let screens = [
            "trust": "Do you trust the files in this folder?",
            "mcp": "MCP Server Approval Required",
            "login": "Not logged in.",
            "unknown": "A new onboarding screen",
        ]
        let fake = try FakeDevin(script: #"""
        #!/bin/zsh
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          exit 0
        fi
        stty -echo -icanon 2>/dev/null || true
        print 'Devin CLI'
        print 'Ask Devin to build features'
        sleep 0.15
        printf '\033[2J\033[H__SCREEN__\n'
        if read -r -k 1 -t 3 ch; then
          print 'unexpected-input' >> '__TRACE__'
        fi
        """#.replacingOccurrences(of: "__SCREEN__", with: screens[kind]!))
        defer { fake.remove() }
        let result = await fake.probe().capture(home: .builtIn)
        #expect(result == .failed(kind == "login" ? .signedOut : .unknownUI))
        #expect(fake.traceLines().isEmpty)
    }

    /// Zsh that waits until the probe has answered a cursor-position query (`ESC [ 6 n`), so
    /// whatever the fake paints next provably arrives after the probe read everything before
    /// the query. It replaces a fixed `sleep 0.05`, which is an external process: on a loaded
    /// runner its spawn alone outlasted the probe's settle, so the test raced the guard it
    /// checks instead of exercising it.
    static let awaitProbeRead = #"""
    printf '\033[6n'
    reply=''
    while read -r -k 1 -t 3 ch; do reply="${reply}${ch}"; [[ "$reply" == *R ]] && break; done
    """#

    @Test(arguments: [false, true])
    func captureRefusesEnterWhenUsageIsUnselectedOrSelectionChanges(_ changed: Bool) async throws {
        let initial = changed
            ? "printf '\\033[38;5;231m│\\033[48;5;234m /usage Show session usage of credits / ACUs\\033[0m\\n'\n"
                + Self.awaitProbeRead
            : ""
        let fake = try FakeDevin(script: #"""
        #!/bin/zsh
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          exit 0
        fi
        stty -echo -icanon 2>/dev/null || true
        print 'Devin CLI'
        print 'Ask Devin to build features'
        buf=''
        while read -r -k 1 -t 5 ch; do
          buf="${buf}${ch}"
          [[ "$buf" == *'/usage'* ]] && break
        done
        __INITIAL__
        printf '\033[38;5;231m│\033[48;5;234m /model Select a model\033[0m\n'
        print '  /usage Show session usage of credits / ACUs'
        if read -r -k 1 -t 4 ch; then
          print 'unexpected-enter' >> '__TRACE__'
        fi
        """#.replacingOccurrences(of: "__INITIAL__", with: initial))
        defer { fake.remove() }
        #expect(await fake.probe().capture(home: .builtIn) == .failed(.unknownUI))
        #expect(fake.traceLines().isEmpty)
    }

    /// Control for the two refusals above: the same gated script with the selection left in
    /// place does get its one Enter, so they refuse because the row changed, not because the
    /// gate's query spoiled the screen.
    @Test func captureSendsEnterWhenTheSelectionSurvivesTheGatedRead() async throws {
        let fake = try FakeDevin(script: #"""
        #!/bin/zsh
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          exit 0
        fi
        stty -echo -icanon 2>/dev/null || true
        print 'Devin CLI'
        print 'Ask Devin to build features'
        buf=''
        while read -r -k 1 -t 5 ch; do
          buf="${buf}${ch}"
          [[ "$buf" == *'/usage'* ]] && break
        done
        printf '\033[38;5;231m│\033[48;5;234m /usage Show session usage of credits / ACUs\033[0m\n'
        __AWAIT_PROBE_READ__
        if read -r -k 1 -t 4 ch; then
          print 'got-enter' >> '__TRACE__'
          print 'Usage'
          print 'Weekly  11% used · resets in 5d 10h'
          print 'No usage yet in this session.'
        fi
        sleep 5
        """#.replacingOccurrences(of: "__AWAIT_PROBE_READ__", with: Self.awaitProbeRead))
        defer { fake.remove() }
        guard case .usage = await fake.probe().capture(home: .builtIn) else {
            Issue.record("expected a usage reading after the gated read")
            return
        }
        #expect(fake.traceLines() == ["got-enter"])
    }

    @Test func captureRefusesEnterAfterTheSelectedRowIsErased() async throws {
        let fake = try FakeDevin(script: #"""
        #!/bin/zsh
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          exit 0
        fi
        stty -echo -icanon 2>/dev/null || true
        print 'Devin CLI'
        print 'Ask Devin to build features'
        buf=''
        while read -r -k 1 -t 5 ch; do
          buf="${buf}${ch}"
          [[ "$buf" == *'/usage'* ]] && break
        done
        printf '\033[38;5;231m│\033[48;5;234m /usage Show session usage of credits / ACUs\033[0m'
        __AWAIT_PROBE_READ__
        printf '\r\033[2KAsk Devin to build features'
        if read -r -k 1 -t 4 ch; then
          print 'unexpected-enter' >> '__TRACE__'
        fi
        """#.replacingOccurrences(of: "__AWAIT_PROBE_READ__", with: Self.awaitProbeRead))
        defer { fake.remove() }
        #expect(await fake.probe().capture(home: .builtIn) == .failed(.unknownUI))
        #expect(fake.traceLines().isEmpty)
    }

    /// 3000.18.2 on `theme_mode: "light"`: a dark-background reply makes it stop at a theme
    /// question, and its selected row is `┃` on background 255. 1.9 failed on both counts.
    @Test func captureReadsUsageOnTheLightThemeWithTheNewMarker() async throws {
        let fake = try FakeDevin(script: #"""
        #!/bin/zsh
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          exit 0
        fi
        stty -echo -icanon 2>/dev/null || true
        printf '\033]11;?\007\033[6n'
        buf=''
        while read -r -k 1 -t 3 ch; do buf="${buf}${ch}"; [[ "$buf" == *R ]] && break; done
        if [[ "$buf" == *'rgb:0000'* ]]; then
          print 'theme-question' >> '__TRACE__'
          print 'Detected dark theme but configured for light. Switch?'
          sleep 5
          exit 0
        fi
        print 'Devin CLI v3000.18.2'
        print 'Ask Devin to build features'
        buf=''
        while read -r -k 1 -t 5 ch; do
          buf="${buf}${ch}"
          [[ "$buf" == *'/usage'* ]] && break
        done
        printf '\033[38;5;234m┃\033[0m\033[48;5;255m \033[0m\033[38;5;234m\033[48;5;255m/usage   Show session usage of credits / ACUs\033[0m\033[48;5;255m\033[K\033[0m\r\n'
        print '  /help    Show help for Devin commands'
        if read -r -k 1 -t 4 ch; then
          print 'got-enter' >> '__TRACE__'
          print 'Usage'
          print 'Weekly  11% used · resets in 5d 10h'
          print 'No usage yet in this session.'
        fi
        sleep 5
        """#)
        defer { fake.remove() }
        let result = await fake.probe().capture(home: .builtIn)
        guard case .usage(let parsed, _, _) = result else {
            Issue.record("expected a usage reading, got \(result), trace \(fake.traceLines())")
            return
        }
        #expect(parsed.windows.map(\.percentUsed) == [11])
        #expect(fake.traceLines() == ["got-enter"])
    }

    @Test func captureAnswersCurrentCapabilitiesAndRepaintsBeforeTyping() async throws {
        let fake = try FakeDevin(script: #"""
        #!/bin/zsh
        if [[ "$1" == "auth" && "$2" == "status" ]]; then
          print 'Logged in (via Devin).'
          exit 0
        fi
        stty -echo -icanon 2>/dev/null || true
        print -r -- "color:${NO_COLOR:-unset}:${FORCE_COLOR:-unset}" >> '__TRACE__'
        TRAPWINCH() {
          if [[ "$painted" != yes ]]; then
            painted=yes
            print 'Devin CLI'
            print 'Ask Devin to build features'
            printf '\033[2;1H\033[JAsk Devin to build features\n'
            print 'got-repaint' >> '__TRACE__'
          fi
        }
        printf '\033]10;?\007\033]11;?\007\033[6n\033[?u\033[c'
        # zsh read consumes SIGWINCH internally, so wait outside read for the repaint.
        while [[ "$painted" != yes ]] && (( SECONDS < 7 )); do sleep 0.1; done
        buf=''
        while (( SECONDS < 9 )); do
          read -r -k 1 -t 1 ch || continue
          buf="${buf}${ch}"
          [[ "$buf" == *'/usage'* ]] && break
        done
        for response in $'\033[1;1R' $'\033[?0u' $'\033[?62;22c'; do
          if [[ "$buf" != *"${response}"* ]]; then
            print 'missing-capability' >> '__TRACE__'
            exit 2
          fi
        done
        # Any colour reply makes the real CLI ask to switch themes when it disagrees.
        if [[ "$buf" == *'rgb:'* ]]; then
          print 'claimed-a-theme' >> '__TRACE__'
          exit 2
        fi
        printf '\033[38;5;231m│\033[48;5;234m /usage Show session usage of credits / ACUs\033[0m\n'
        if read -r -k 1 -t 4 ch; then
          print 'got-enter' >> '__TRACE__'
          print 'Usage'
          printf '\033[1mDaily\033[0m \033[32m0%%\033[0m used · resets in 14h 39m\n'
          printf '\033[1mWeekly\033[0m \033[32m0%%\033[0m used · resets in 1d 14h\n'
          print 'No usage yet in this session.'
        fi
        sleep 5
        """#)
        defer { fake.remove() }
        let result = await fake.probe().capture(home: .builtIn)
        guard case .usage(let parsed, _, _) = result else {
            Issue.record("expected current-CLI panel, got \(result), trace \(fake.traceLines())")
            return
        }
        #expect(parsed.windows.count == 2)
        #expect(fake.traceLines() == ["color:unset:2", "got-repaint", "got-enter"])
    }

}
