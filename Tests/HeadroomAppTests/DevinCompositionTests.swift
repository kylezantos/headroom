import Foundation
import Testing
import HeadroomCore
@testable import Headroom

/// Devin registration: one provider per account on its own CLI lane, XDG-isolated extra
/// accounts, inert demo/test launches, and Terminal sign-in handoff routing.
@MainActor
struct DevinCompositionTests {
    private let realLaunch: [String: String] = [:]

    @Test func theRegistryIncludesDevinWithTheTestedEnvelope() throws {
        let registry = AppComposition.subscriptionProviderRegistry
        let ids = registry.map(\.id)
        #expect(ids == [.claude, .codex, .grok, .cursor, .antigravity, .copilot, .opencode, .devin])
        let devin = try #require(registry.first { $0.id == .devin })
        #expect(devin.accountCapacity == AccountRegistry.testedEnvelope)
        let provider = AppComposition.provider(for: .builtIn(for: .devin), credentials: CredentialStore())
        #expect(provider is DevinProvider)
        #expect(provider.accountCapacity == devin.accountCapacity)
        #expect(provider.pollingLane == .serial("devin-cli"))
        #expect(provider.accountKey == AccountKey(providerID: .devin, accountID: .primary))
    }

    @Test func anExtraAccountReadsItsOwnXDGHomeNeverTheDefaultLogin() throws {
        let extra = ProviderAccount(id: AccountID("work"), providerID: .devin, label: "Work")
        let provider = AppComposition.provider(for: extra, credentials: CredentialStore())
        #expect(provider is DevinProvider)
        #expect(provider.accountKey == AccountKey(providerID: .devin, accountID: AccountID("work")))
        let home = try #require(ProviderAccountConfiguration.make(for: extra).devinHome)
        #expect(home == .isolated(root: AccountStorage.accountDirectoryURL(for: extra).path))
        #expect(ProviderAccountConfiguration.make(for: .builtIn(for: .devin)).devinHome == .builtIn)
    }

    @Test func demosHarnessesAndTheTestHostNeverStartDevin() {
        for arguments in [
            ["Headroom", "--demo"],
            ["Headroom", "--demo", "six-providers"],
            ["Headroom", "--render-popover", "/tmp/out"],
            ["Headroom", "--render-widgets", "/tmp/out"],
            ["Headroom", "--render-loading-preview", "/tmp/out"],
            ["Headroom", "--bench-ui", "settings"],
        ] {
            #expect(AppComposition.usesInertDevin(arguments: arguments, environment: realLaunch), "\(arguments)")
            #expect(AppComposition.makeDevinCLISource(arguments: arguments, environment: realLaunch)
                is InertDevinUsageSource)
        }
        let testHost = ["XCTestConfigurationFilePath": "/tmp/probe.xctestconfiguration"]
        #expect(AppComposition.makeDevinCLISource(arguments: ["Headroom"], environment: testHost)
            is InertDevinUsageSource)
        #expect(AppComposition.usesInertDevin())
        #expect(AppComposition.devinUsageSource is InertDevinUsageSource)
        #expect(!AppComposition.usesInertDevin(arguments: ["Headroom"], environment: realLaunch))
    }

    @Test func aRealLaunchReadsThroughTheOfficialClient() {
        #expect(AppComposition.makeDevinCLISource(arguments: ["Headroom"], environment: realLaunch)
            is DevinUsageCLIProbe)
    }

    @Test func theInertSourceStartsNothing() async {
        #expect(await InertDevinUsageSource().capture(home: .builtIn) == .failed(.transient))
        let snapshot = await DevinProvider(source: InertDevinUsageSource(), home: .builtIn).fetchSnapshot()
        #expect(snapshot.freshness == .stale(.providerSetup(.devinTransientCapture)))
    }

    @Test func signInAndInstallRouteThroughTheSharedHandoff() {
        #expect(SetupSessions.recoveryRoute(for: .connectDevin) == .setup(.standard))
        #expect(SetupSessions.recoveryRoute(for: .installDevinCLI) == .documentation(DevinCLI.installationURL))
        #expect(neverSignedInOutcome(for: .devin) == .devinSignedOut)
    }
}
