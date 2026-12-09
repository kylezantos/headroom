import Foundation
import Testing
@testable import HeadroomCore

struct DevinUsageParserTests {
    private static let anchor = Date(timeIntervalSince1970: 1_800_000_000)

    private static func fixture(_ name: String) throws -> String {
        let url = try #require(
            Bundle.module.url(forResource: name, withExtension: "stdout"),
            "missing fixture \(name)"
        )
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test func parsesAuthStatusSignedInWithPlanAndEmail() throws {
        let text = try Self.fixture("devin-auth-status-max")
        #expect(DevinAuthStatusParser.parse(text) == .loggedIn(planLabel: "Max", email: "personal@example.com"))
    }

    @Test func parsesAuthStatusFallsBackToTierWhenPlanAbsent() {
        let text = """
        Logged in (via Devin).
        User:
          Email: USER@Example.COM
        Account:
          Tier: Devin Pro
        """
        #expect(DevinAuthStatusParser.parse(text) == .loggedIn(planLabel: "Pro", email: "user@example.com"))
    }

    @Test func parsesAuthStatusSignedOutAndUnrecognized() throws {
        let signedOut = try Self.fixture("devin-auth-status-signed-out")
        #expect(DevinAuthStatusParser.parse(signedOut) == .loggedOut)
        #expect(DevinAuthStatusParser.parse("") == .transient)
        #expect(DevinAuthStatusParser.parse("connection refused") == .transient)
    }

    @Test func parsesMaxWeeklyUsageAndKeepsExtraUsageSeparate() throws {
        let text = try Self.fixture("devin-usage-max")
        guard case .usage(let parsed) = DevinUsageParser.parse(text, now: Self.anchor) else {
            Issue.record("expected live usage parse")
            return
        }
        #expect(parsed.planLabel == "Max")
        #expect(parsed.extraUsageBalanceDollars == 25.0)
        #expect(parsed.windows.count == 1)
        let weekly = try #require(parsed.windows.first)
        #expect(weekly.kind == .weekly)
        #expect(weekly.percentUsed == 11)
        #expect(weekly.resetLabel == "Resets in 5d 10h")
        let expectedReset = Self.anchor.addingTimeInterval(5 * 86_400 + 10 * 3_600)
        #expect(weekly.resetsAt == expectedReset)
    }

    @Test func parsesProDailyAndWeeklyWindowsInOrder() throws {
        let text = try Self.fixture("devin-usage-pro")
        guard case .usage(let parsed) = DevinUsageParser.parse(text, now: Self.anchor) else {
            Issue.record("expected live usage parse")
            return
        }
        #expect(parsed.planLabel == "Pro")
        #expect(parsed.extraUsageBalanceDollars == nil)
        #expect(parsed.windows.count == 2)
        #expect(parsed.windows[0].kind == DevinUsageParser.dailyWindowKind)
        #expect(parsed.windows[0].percentUsed == 42)
        #expect(parsed.windows[0].resetsAt == Self.anchor.addingTimeInterval(14 * 3_600 + 30 * 60))
        #expect(parsed.windows[1].kind == .weekly)
        #expect(parsed.windows[1].percentUsed == 19)
        #expect(parsed.windows[1].resetsAt == Self.anchor.addingTimeInterval(4 * 86_400 + 8 * 3_600))
    }

    @Test func parsesNoQuotaDataExplicitlyInsteadOfZero() throws {
        let text = try Self.fixture("devin-usage-no-quota")
        #expect(DevinUsageParser.parse(text, now: Self.anchor) == .noQuotaData)
    }

    @Test func parsesCountdownDurationsAndAbsoluteTimestamps() {
        #expect(DevinUsageParser.parseCountdownSeconds("5d 10h") == TimeInterval(5 * 86_400 + 10 * 3_600))
        #expect(DevinUsageParser.parseCountdownSeconds("2d 3h 15m") == TimeInterval(2 * 86_400 + 3 * 3_600 + 15 * 60))
        #expect(DevinUsageParser.parseCountdownSeconds("45m") == TimeInterval(45 * 60))
        #expect(DevinUsageParser.parseCountdownSeconds("< 1m") == TimeInterval(60))
        #expect(DevinUsageParser.parseCountdownSeconds("soon") == nil)

        let absolute = """
        Usage
        Weekly 19% used · resets Nov 8, 8:00 AM UTC
        No usage yet in this session.
        """
        guard case .usage(let parsed) = DevinUsageParser.parse(absolute, now: Self.anchor) else {
            Issue.record("expected absolute timestamp parse")
            return
        }
        #expect(parsed.windows.first?.resetsAt != nil)
        #expect(parsed.windows.first?.resetLabel == "Resets Nov 8, 8:00 AM UTC")
    }

    @Test func failsSafeOnMalformedOrEmptyOutput() {
        #expect(DevinUsageParser.parse("", now: Self.anchor) == .unparseable)
        #expect(DevinUsageParser.parse("Usage\nNo usage yet in this session.", now: Self.anchor) == .unparseable)
        #expect(DevinUsageParser.parse("Welcome to Devin CLI", now: Self.anchor) == .unparseable)
    }

    @Test func positiveTUIScreenGatesRejectUnrecognizedScreens() {
        #expect(DevinUsageCLIProbe.isReadyPrompt("Devin CLI v3000.14.30821\nAsk Devin to build features"))
        #expect(!DevinUsageCLIProbe.isReadyPrompt("Devin CLI v3000.14.30821"))
        #expect(!DevinUsageCLIProbe.isReadyPrompt("Devin CLI\nAsk Devin\nNot logged in."))
        #expect(DevinUsageCLIProbe.isLoginPrompt("Not logged in.\nRun `devin auth login` to authenticate."))
        #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected("○ /usage Show session usage of credits / ACUs"))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected("/usage"))
        #expect(DevinUsageCLIProbe.isUsagePanel("Usage\nWeekly 11% used · resets in 5d 10h\nNo usage yet in this session."))
        #expect(DevinUsageCLIProbe.isUsagePanel("Usage\nNo quota data available."))
        #expect(!DevinUsageCLIProbe.isUsagePanel("Fetching account usage…"))
    }
}
