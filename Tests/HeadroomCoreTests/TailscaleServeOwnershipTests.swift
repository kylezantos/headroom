#if os(macOS)
import Foundation
import Testing

@testable import HeadroomCore

/// Tailscale Serve never touches a route the user made: anything on the HTTPS port that is not
/// exactly Headroom's own proxy is a conflict, turning Serve off removes only Headroom's own
/// route, and a route Headroom left behind is adopted on relaunch. Nothing here runs
/// `tailscale`; a fake runner answers `serve status --json` and records every command.
@Suite
struct TailscaleServeOwnershipTests {
    private static let host = "studio.tail1234.ts.net"
    private static let localPort: UInt16 = 48712

    private static let ownRoute = """
        {
          "TCP": { "443": { "HTTPS": true } },
          "Web": { "\(host):443": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:48712" } } } }
        }
        """

    private func parse(_ json: String, port: UInt16 = 443) -> TailscaleServePortStatus {
        TailscaleCLI.parseServeStatusJSON(Data(json.utf8), httpsPort: port)
    }

    // MARK: - Parsing (fail closed)

    @Test func headroomsOwnRouteIsNotAConflict() {
        let status = parse(Self.ownRoute)
        #expect(!status.conflictsWithLocalPort(Self.localPort))
        #expect(status.isHeadroomRoute(localPort: Self.localPort))
        #expect(!status.isHeadroomRoute(localPort: 9999))
    }

    @Test func aTCPForwardOnThePortIsAConflict() {
        let status = parse(#"{ "TCP": { "443": { "TCPForward": "127.0.0.1:22" } } }"#)
        #expect(status.conflictsWithLocalPort(Self.localPort))
        #expect(!status.isHeadroomRoute(localPort: Self.localPort))
    }

    @Test func plainHTTPOnThePortIsAConflict() {
        #expect(parse(#"{ "TCP": { "443": { "HTTP": true } } }"#).conflictsWithLocalPort(Self.localPort))
    }

    @Test func aTextHandlerIsAConflict() {
        let json = """
            { "TCP": { "443": { "HTTPS": true } },
              "Web": { "\(Self.host):443": { "Handlers": { "/": { "Text": "hello" } } } } }
            """
        #expect(parse(json).conflictsWithLocalPort(Self.localPort))
    }

    @Test func aFileHandlerIsAConflict() {
        let json = """
            { "TCP": { "443": { "HTTPS": true } },
              "Web": { "\(Self.host):443": { "Handlers": { "/": { "Path": "/Users/me/site" } } } } }
            """
        #expect(parse(json).conflictsWithLocalPort(Self.localPort))
    }

    @Test func aSecondPathBesideHeadroomsProxyIsAConflict() {
        let json = """
            { "TCP": { "443": { "HTTPS": true } },
              "Web": { "\(Self.host):443": { "Handlers": {
                "/": { "Proxy": "http://127.0.0.1:48712" },
                "/grafana": { "Proxy": "http://127.0.0.1:3000" } } } } }
            """
        let status = parse(json)
        #expect(status.conflictsWithLocalPort(Self.localPort))
        #expect(!status.isHeadroomRoute(localPort: Self.localPort))
    }

    @Test func anotherProxyTargetIsAConflict() {
        let json = """
            { "TCP": { "443": { "HTTPS": true } },
              "Web": { "\(Self.host):443": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:3000" } } } } }
            """
        #expect(parse(json).conflictsWithLocalPort(Self.localPort))
    }

    @Test func aForegroundServeSessionOnThePortIsAConflict() {
        let json = """
            { "Foreground": { "session-1": {
                "TCP": { "443": { "HTTPS": true } },
                "Web": { "\(Self.host):443": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:48712" } } } } } } }
            """
        #expect(parse(json).conflictsWithLocalPort(Self.localPort))
    }

    @Test func handlersOnOtherPortsAreNotThisPortsBusiness() {
        let json = """
            { "TCP": { "8443": { "TCPForward": "127.0.0.1:22" } },
              "Web": { "\(Self.host):8443": { "Handlers": { "/": { "Text": "hi" } } } } }
            """
        let status = parse(json)
        #expect(!status.conflictsWithLocalPort(Self.localPort))
        #expect(!status.isHeadroomRoute(localPort: Self.localPort))
    }

    @Test func anEmptyConfigHasNoConflictAndNoRouteToRemove() {
        let status = parse("{}")
        #expect(!status.conflictsWithLocalPort(Self.localPort))
        #expect(!status.isHeadroomRoute(localPort: Self.localPort))
    }

    // MARK: - enableServe / disableServe

    @Test func relaunchAdoptsHeadroomsLeftoverRouteWithoutRewritingIt() async {
        let runner = FakeTailscale(serveStatus: Self.ownRoute)
        let result = await TailscaleCLI.enableServe(httpsPort: 443, localPort: Self.localPort, runner: runner.runner)
        guard case .success = result else {
            Issue.record("Expected Headroom's own leftover route to be adopted")
            return
        }
        #expect(runner.commands == [["serve", "status", "--json"]])
    }

    @Test func enableRefusesAPortSomeoneElseUses() async {
        let runner = FakeTailscale(serveStatus: #"{ "TCP": { "443": { "TCPForward": "127.0.0.1:22" } } }"#)
        let result = await TailscaleCLI.enableServe(httpsPort: 443, localPort: Self.localPort, runner: runner.runner)
        guard case .failure(.portConflict) = result else {
            Issue.record("Expected a port conflict")
            return
        }
        #expect(runner.commands == [["serve", "status", "--json"]])
    }

    @Test func enableWritesTheRouteOnAFreePort() async {
        let runner = FakeTailscale(serveStatus: "{}")
        let result = await TailscaleCLI.enableServe(httpsPort: 443, localPort: Self.localPort, runner: runner.runner)
        guard case .success = result else {
            Issue.record("Expected success")
            return
        }
        #expect(runner.commands.last == ["serve", "--bg", "--https=443", "http://127.0.0.1:48712"])
    }

    @Test func disableRemovesOnlyHeadroomsOwnRoute() async {
        let runner = FakeTailscale(serveStatus: Self.ownRoute)
        _ = await TailscaleCLI.disableServe(httpsPort: 443, localPort: Self.localPort, runner: runner.runner)
        #expect(runner.commands.last == ["serve", "--https=443", "off"])
    }

    @Test func disableLeavesAUserRouteAlone() async {
        let userRoute = """
            { "TCP": { "443": { "HTTPS": true } },
              "Web": { "\(Self.host):443": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:3000" } } } } }
            """
        let runner = FakeTailscale(serveStatus: userRoute)
        let result = await TailscaleCLI.disableServe(httpsPort: 443, localPort: Self.localPort, runner: runner.runner)
        guard case .success = result else {
            Issue.record("Expected success with nothing of Headroom's to remove")
            return
        }
        #expect(!runner.commands.contains(["serve", "--https=443", "off"]))
    }

    @Test func disableLeavesThePortAloneWhenStatusCannotBeRead() async {
        let runner = FakeTailscale(serveStatus: nil)
        _ = await TailscaleCLI.disableServe(httpsPort: 443, localPort: Self.localPort, runner: runner.runner)
        #expect(!runner.commands.contains(["serve", "--https=443", "off"]))
    }

    // MARK: - Executable lookup

    @Test func lookupUsesTheResolverAndKeepsTheAppBundleFallback() async {
        #expect(TailscaleExecutableLocator.fallbackPaths.last == TailscaleExecutableLocator.appBundlePath)
        let calls = TailscaleTestCounter()
        let locator = TailscaleExecutableLocator(
            resolve: { calls.increment(); return "/opt/homebrew/bin/tailscale" },
            isExecutable: { _ in true })
        #expect(await locator.locate()?.path == "/opt/homebrew/bin/tailscale")
        #expect(await locator.locate()?.path == "/opt/homebrew/bin/tailscale")
        #expect(calls.value == 1)
    }

    @Test func aMissIsRetriedOnlyAfterTheRetryInterval() async {
        let calls = TailscaleTestCounter()
        let clock = TailscaleTestCounter()
        let locator = TailscaleExecutableLocator(
            resolve: { calls.increment(); return nil },
            isExecutable: { _ in true },
            now: { Date(timeIntervalSince1970: TimeInterval(clock.value)) })
        #expect(await locator.locate() == nil)
        #expect(await locator.locate() == nil)
        #expect(calls.value == 1)
        clock.add(Int(TailscaleExecutableLocator.missRetryInterval) + 1)
        #expect(await locator.locate() == nil)
        #expect(calls.value == 2)
    }

    @Test func aPathThatStopsBeingExecutableIsLookedUpAgain() async {
        let calls = TailscaleTestCounter()
        let present = TailscaleTestCounter()
        present.add(1)
        let locator = TailscaleExecutableLocator(
            resolve: { calls.increment(); return "/usr/local/bin/tailscale" },
            isExecutable: { _ in present.value > 0 })
        _ = await locator.locate()
        present.add(-1)
        _ = await locator.locate()
        #expect(calls.value == 2)
    }
}

final class TailscaleTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { add(1) }
    func add(_ n: Int) { lock.withLock { count += n } }
}

/// Answers `serve status --json` with a fixed config (or a failure when nil) and succeeds every
/// other command, recording each one.
final class FakeTailscale: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    private let serveStatus: String?

    init(serveStatus: String?) { self.serveStatus = serveStatus }

    var commands: [[String]] { lock.withLock { recorded } }

    var runner: TailscaleCLIRunner {
        TailscaleCLIRunner(
            locate: { URL(fileURLWithPath: "/fake/tailscale") },
            run: { [self] _, arguments, _ in
                lock.withLock { recorded.append(arguments) }
                if arguments == ["serve", "status", "--json"] {
                    guard let serveStatus else {
                        return .completed(exitCode: 1, stdout: Data(), stderr: "Tailscale doesn't appear to be running")
                    }
                    return .completed(exitCode: 0, stdout: Data(serveStatus.utf8), stderr: "")
                }
                return .completed(exitCode: 0, stdout: Data(), stderr: "")
            })
    }
}
#endif
