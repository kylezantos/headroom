import Foundation
import Testing
import HeadroomCore
@testable import Headroom

/// Antigravity registration: one provider per account on its own CLI lane, one shared read
/// path, the launches that never start `agy`, and the Terminal sign-in handoff's scripts.
@MainActor
struct AntigravityCompositionTests {
    private let realLaunch: [String: String] = [:]

    @Test func theRegistryListsAntigravityDirectlyAboveCopilotWithTheTestedEnvelope() throws {
        let registry = AppComposition.subscriptionProviderRegistry
        let ids = registry.map(\.id)
        let index = try #require(ids.firstIndex(of: .antigravity))
        #expect(ids[index + 1] == .copilot)
        #expect(ids == [.claude, .codex, .grok, .cursor, .antigravity, .copilot, .opencode])
        let antigravity = try #require(registry.first { $0.id == .antigravity })
        #expect(antigravity.accountCapacity == AccountRegistry.testedEnvelope)
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-antigravity-\(UUID().uuidString)/ClaudeProbe", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace.deletingLastPathComponent()) }
        let provider = AppComposition.provider(
            for: .builtIn(for: .antigravity), credentials: CredentialStore(), builtInClaudeWorkspace: workspace
        )
        #expect(provider is AntigravityProvider)
        #expect(provider.accountCapacity == antigravity.accountCapacity)
        #expect(provider.pollingLane == .serial("antigravity-cli"))
        #expect(provider.accountKey == AccountKey(providerID: .antigravity, accountID: .primary))
    }

    @Test func anExtraAccountReadsItsOwnHomeNeverTheDefaultLogin() throws {
        let extra = ProviderAccount(id: AccountID("work"), providerID: .antigravity, label: "Work")
        let provider = AppComposition.provider(for: extra, credentials: CredentialStore())
        #expect(provider is AntigravityProvider)
        #expect(provider.accountKey == AccountKey(providerID: .antigravity, accountID: AccountID("work")))
        let home = try #require(ProviderAccountConfiguration.make(for: extra).antigravityHome)
        #expect(home == .isolated(root: AccountStorage.accountDirectoryURL(for: extra).path))
        #expect(ProviderAccountConfiguration.make(for: .builtIn(for: .antigravity)).antigravityHome == .builtIn)
    }

    @Test func demosHarnessesAndTheTestHostNeverStartAgy() {
        for arguments in [
            ["Headroom", "--demo"],
            ["Headroom", "--demo", "six-providers"],
            ["Headroom", "--render-popover", "/tmp/out"],
            ["Headroom", "--render-widgets", "/tmp/out"],
            ["Headroom", "--render-loading-preview", "/tmp/out"],
            ["Headroom", "--bench-ui", "settings"],
        ] {
            #expect(AppComposition.usesInertAntigravity(arguments: arguments, environment: realLaunch), "\(arguments)")
            #expect(AppComposition.makeAntigravityCLISource(arguments: arguments, environment: realLaunch)
                is InertAntigravityUsageSource)
        }
        let testHost = ["XCTestConfigurationFilePath": "/tmp/probe.xctestconfiguration"]
        #expect(AppComposition.makeAntigravityCLISource(arguments: ["Headroom"], environment: testHost)
            is InertAntigravityUsageSource)
        // This process is the XCTest host, so the launch's shared source is inert too.
        #expect(AppComposition.usesInertAntigravity())
        #expect(AppComposition.antigravityUsageSource is InertAntigravityUsageSource)
        #expect(!AppComposition.usesInertAntigravity(arguments: ["Headroom"], environment: realLaunch))
    }

    @Test func aRealLaunchReadsThroughTheOfficialClient() {
        #expect(AppComposition.makeAntigravityCLISource(arguments: ["Headroom"], environment: realLaunch)
            is AntigravityCLIUsageSource)
    }

    @Test func theInertSourceStartsNothing() async {
        #expect(await InertAntigravityUsageSource().capture() == .failed(.transient(.spawnFailed)))
        // A provider over the inert source is a "will retry" row, never signed out or missing.
        let snapshot = await AntigravityProvider(source: InertAntigravityUsageSource(), home: .builtIn).fetchSnapshot()
        #expect(snapshot.freshness == .stale(.providerSetup(.antigravityTransientCapture)))
    }

    @Test func signInAndInstallRouteThroughTheSharedHandoff() {
        #expect(SetupSessions.recoveryRoute(for: .connectAntigravity) == .setup(.standard))
        #expect(SetupSessions.recoveryRoute(for: .installAntigravityCLI)
            == .documentation(AntigravityCLI.installationURL))
        #expect(neverSignedInOutcome(for: .antigravity) == .antigravitySignedOut)
    }

    @Test func theSignInScriptRunsOnlyTheCLIsOwnLogin() {
        let script = AntigravityCLI.loginScript(executablePath: "/opt/homebrew/bin/agy")
        #expect(script.contains("exec '/opt/homebrew/bin/agy' acp --login"))
        #expect(!script.contains("/usage"))
        #expect(!script.contains(" -p "))
        #expect(AntigravityCLI.manualLoginCommand(executablePath: "/opt/homebrew/bin/agy")
            == "'/opt/homebrew/bin/agy' acp --login")
        let missing = AntigravityCLI.loginScript(executablePath: nil)
        #expect(missing.contains("Antigravity CLI was not found"))
        #expect(missing.contains("exit 127"))
        // The built-in sign-in keeps the Keychain login: no file-storage switch, no folder.
        for name in AntigravityAccountHome.fileStorageVariables.keys {
            #expect(!script.contains(name), "\(name)")
        }
        #expect(!script.contains("--gemini-dir"))
    }

    /// An extra account signs in to its own folder, and only with file token storage forced:
    /// without the switches `agy acp --login` would replace the Keychain login.
    @Test func anExtraAccountsSignInForcesFileStorageIntoItsOwnFolder() throws {
        let home = AntigravityAccountHome.isolated(root: "/tmp/Headroom Accounts/antigravity/work")
        let script = AntigravityCLI.loginScript(executablePath: "/opt/homebrew/bin/agy", home: home)
        let exportCLI = try #require(script.range(of: "export AGY_CLI_FORCE_FILE_TOKEN_STORAGE='1'"))
        let exportACP = try #require(script.range(of: "export AGY_ACP_FORCE_FILE_STORAGE='1'"))
        let check = try #require(script.range(of: #"[[ "${AGY_CLI_FORCE_FILE_TOKEN_STORAGE}" == "1" ]] || exit 78"#))
        let login = try #require(script.range(
            of: "exec '/opt/homebrew/bin/agy' 'acp' '--gemini-dir' '/tmp/Headroom Accounts/antigravity/work/home/.gemini' "
                + "'--app-data-dir' 'antigravity-acp' '--login'"
        ))
        #expect(exportCLI.upperBound < login.lowerBound)
        #expect(exportACP.upperBound < login.lowerBound)
        #expect(check.upperBound < login.lowerBound)
        #expect(!script.contains("/usage"))
        #expect(AntigravityCLI.manualLoginCommand(executablePath: "/opt/homebrew/bin/agy", home: home)
            == "env AGY_ACP_FORCE_FILE_STORAGE=1 AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1 '/opt/homebrew/bin/agy' 'acp' "
                + "'--gemini-dir' '/tmp/Headroom Accounts/antigravity/work/home/.gemini' '--app-data-dir' 'antigravity-acp' '--login'")
    }

    @Test func theProbeTakesAnExtraAccountsFolder() {
        #expect(AntigravityLaunchArguments.probeHome(arguments: ["Headroom", "--probe-antigravity"]) == .builtIn)
        #expect(AntigravityLaunchArguments.probeHome(
            arguments: ["Headroom", "--probe-antigravity", "--antigravity-home", "/tmp/agy/x/"]
        ) == .isolated(root: "/tmp/agy/x"))
    }
}
