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

    @Test func loginScriptAndManualCommandRouteBuiltInIsolatedAndReset() {
        let builtInScript = DevinCLI.loginScript(executablePath: "/opt/homebrew/bin/devin", home: .builtIn)
        #expect(builtInScript.contains("unset XDG_DATA_HOME XDG_CONFIG_HOME XDG_CACHE_HOME XDG_STATE_HOME"))
        #expect(builtInScript.contains("exec '/opt/homebrew/bin/devin' auth login"))
        #expect(!builtInScript.contains("export XDG_DATA_HOME="))

        let isolatedHome = DevinAccountHome.isolated(root: "/tmp/Headroom Accounts/devin/work")
        let isolatedScript = DevinCLI.loginScript(executablePath: "/opt/homebrew/bin/devin", home: isolatedHome, purpose: .reset)
        #expect(isolatedScript.contains("export XDG_DATA_HOME='/tmp/Headroom Accounts/devin/work/data'"))
        #expect(isolatedScript.contains("'/opt/homebrew/bin/devin' auth logout || true; '/opt/homebrew/bin/devin' auth login"))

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
}
