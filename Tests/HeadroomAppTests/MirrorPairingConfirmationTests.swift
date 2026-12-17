import Foundation
import XCTest
@testable import Headroom
@testable import HeadroomCore

/// Mirror KTD12 (R16, R17, R18; AE8): an opened pairing link parks a request that
/// Settings confirms, and the tile's code field follows a pasted link.
@MainActor
final class MirrorPairingConfirmationTests: XCTestCase {
    private static let hostA = "http://100.64.0.10:48712"
    private static let hostB = "https://studio.tail99.ts.net"
    private static let codeA = "ABCDEFGHJKLM"
    private static let codeB = "NPQRSTUVWXYZ"

    private static func link(host: String, code: String) -> URL {
        let pairingURL = DirectSyncPairingURL.buildPairingURL(host: host, code: code)
        return URL(string: DirectSyncPairingURL.buildAppDeepLink(pairingURL: pairingURL))!
    }

    private func makeCenter(
        client: FakeMirrorPairingClient?
    ) -> (MirrorPairingConfirmation, OpenCounter) {
        let center = MirrorPairingConfirmation(client: { client })
        let counter = OpenCounter()
        center.installSettingsOpener { counter.count += 1 }
        return (center, counter)
    }

    // MARK: AE8 / R16

    func testAParkedLinkProducesAPendingRequestAndNoPairingCallUntilConfirmed() async {
        let client = FakeMirrorPairingClient()
        let (center, opens) = makeCenter(client: client)

        center.receive([Self.link(host: Self.hostA, code: Self.codeA)])

        let request = try? XCTUnwrap(center.pending)
        XCTAssertEqual(request?.address, Self.hostA)
        XCTAssertEqual(DirectSyncPairingURL.normalizeCode(request?.code ?? ""), Self.codeA)
        XCTAssertEqual(opens.count, 1, "Settings opens to present the confirmation")
        XCTAssertTrue(client.calls.isEmpty, "Nothing pairs before the user confirms")

        guard let request else { return }
        await center.confirm(request)
        XCTAssertNil(center.pending)
        XCTAssertEqual(client.calls.count, 1)
        XCTAssertEqual(client.calls.first?.host, Self.hostA)
        XCTAssertEqual(DirectSyncPairingURL.normalizeCode(client.calls.first?.code ?? ""), Self.codeA)
        XCTAssertNil(center.failureMessage)
    }

    func testCancelClearsTheRequestAndCallsNothing() {
        let current = MirrorPairingCurrentHost(name: "Studio", addresses: [Self.hostB])
        let client = FakeMirrorPairingClient(currentHost: current)
        let (center, _) = makeCenter(client: client)
        center.receive([Self.link(host: Self.hostA, code: Self.codeA)])
        guard let request = center.pending else { return XCTFail("Expected a parked request") }

        center.cancel(request)

        XCTAssertNil(center.pending)
        XCTAssertTrue(client.calls.isEmpty)
        XCTAssertEqual(client.currentHost, current, "Cancel leaves the Mac as it was")
        XCTAssertNil(center.failureMessage)
    }

    func testALinkThatArrivesBeforeCompositionWaitsForTheSettingsOpener() {
        let client = FakeMirrorPairingClient()
        let center = MirrorPairingConfirmation(client: { client })
        center.receive([Self.link(host: Self.hostA, code: Self.codeA)])
        XCTAssertNotNil(center.pending)

        let opens = OpenCounter()
        center.installSettingsOpener { opens.count += 1 }
        XCTAssertEqual(opens.count, 1, "The parked link opens Settings once the scene can")
        center.installSettingsOpener { opens.count += 1 }
        XCTAssertEqual(opens.count, 1, "An opener installed again does not reopen for the same link")
    }

    // MARK: Copy (R16)

    func testUnpairedCopyNamesTheLinksAddress() {
        let copy = MirrorPairingConfirmationCopy.make(address: Self.hostA, currentHost: nil)
        XCTAssertEqual(copy.title, "Mirror another Mac?")
        XCTAssertEqual(copy.message, "This Mac will show the usage of the Mac at \(Self.hostA).")
        XCTAssertEqual(copy.confirmLabel, "Pair Mac")
    }

    func testALinkForTheCurrentHostRepairsAfterConfirmation() async {
        let current = MirrorPairingCurrentHost(name: "Studio", addresses: [Self.hostA])
        let client = FakeMirrorPairingClient(currentHost: current)
        let (center, _) = makeCenter(client: client)
        center.receive([Self.link(host: Self.hostA, code: Self.codeA)])
        guard let request = center.pending else { return XCTFail("Expected a parked request") }

        let copy = center.copy(for: request)
        XCTAssertEqual(copy.title, "Pair with Studio again?")
        XCTAssertEqual(copy.message, "The link is for Studio at \(Self.hostA), the Mac this Mac mirrors.")
        XCTAssertEqual(copy.confirmLabel, "Pair Again")

        await center.confirm(request)
        XCTAssertEqual(client.calls.map(\.host), [Self.hostA])
    }

    func testALinkForAnotherHostNamesBothHosts() {
        let current = MirrorPairingCurrentHost(name: "Studio", addresses: [Self.hostB])
        let client = FakeMirrorPairingClient(currentHost: current)
        let (center, _) = makeCenter(client: client)
        center.receive([Self.link(host: Self.hostA, code: Self.codeA)])
        guard let request = center.pending else { return XCTFail("Expected a parked request") }

        let copy = center.copy(for: request)
        XCTAssertEqual(copy.title, "Mirror a different Mac?")
        XCTAssertEqual(
            copy.message,
            "This Mac mirrors Studio. Pairing with the Mac at \(Self.hostA) replaces it if it is a different Mac.")
        XCTAssertEqual(copy.confirmLabel, "Pair Mac")
    }

    // MARK: Links that produce nothing

    func testAMalformedLinkProducesNoRequest() {
        let client = FakeMirrorPairingClient()
        let (center, opens) = makeCenter(client: client)
        let malformed = [
            "headroom://pair",
            "headroom://pair?pairingUrl=",
            "headroom://pair?pairingUrl=ftp%3A%2F%2Fhost",
            "headroom://pair?pairingUrl=https%3A%2F%2Fmac.tail99.ts.net",
            "headroom://refresh",
            "https://mac.tail99.ts.net/#token=ABCDEFGHJKLM",
        ].map { URL(string: $0)! }

        center.receive(malformed)

        XCTAssertNil(center.pending)
        XCTAssertEqual(opens.count, 0)
        XCTAssertTrue(client.calls.isEmpty)
    }

    /// Review #8: the confirmation would name the trusted-looking host before the `@` while
    /// the exchange went to the host after it.
    func testALinkWhoseHostCarriesUserInfoParksNoRequest() {
        let client = FakeMirrorPairingClient()
        let (center, opens) = makeCenter(client: client)
        let disguised = [
            "http://studio-mac.tail1234.ts.net@203.0.113.5:3773",
            "http://studio-mac.tail1234.ts.net:secret@203.0.113.5:3773",
        ].map { host in
            // Built by hand: `buildPairingURL` itself refuses these hosts.
            let deepLink = DirectSyncPairingURL.buildAppDeepLink(pairingURL: "\(host)/#token=\(Self.codeA)")
            return URL(string: deepLink)!
        }

        center.receive(disguised)

        XCTAssertNil(center.pending)
        XCTAssertEqual(opens.count, 0)
        XCTAssertTrue(client.calls.isEmpty)
    }

    func testANewerLinkReplacesAPendingConfirmation() {
        let client = FakeMirrorPairingClient()
        let (center, _) = makeCenter(client: client)
        center.receive([Self.link(host: Self.hostA, code: Self.codeA)])
        let first = center.pending
        center.receive([Self.link(host: Self.hostB, code: Self.codeB)])

        XCTAssertNotEqual(center.pending?.id, first?.id)
        XCTAssertEqual(center.pending?.address, Self.hostB)
        if let first {
            center.cancel(first)
            XCTAssertEqual(center.pending?.address, Self.hostB, "Dismissing the replaced dialog keeps the newer link")
        }
    }

    func testALinkDuringAnExchangeIsDropped() {
        let client = FakeMirrorPairingClient()
        client.isExchangingPairing = true
        let (center, opens) = makeCenter(client: client)

        center.receive([Self.link(host: Self.hostA, code: Self.codeA)])

        XCTAssertNil(center.pending)
        XCTAssertEqual(opens.count, 0)
    }

    func testAnInertSessionParksNothingAndOpensNothing() {
        let (center, opens) = makeCenter(client: nil)
        center.receive([Self.link(host: Self.hostA, code: Self.codeA)])
        XCTAssertNil(center.pending)
        XCTAssertEqual(opens.count, 0)
    }

    func testTheTestHostsSharedCenterNeverParksALink() {
        XCTAssertNil(AppComposition.directSyncMirrorManager, "The XCTest host composes no mirror manager")
        MirrorPairingConfirmation.shared.receive([Self.link(host: Self.hostA, code: Self.codeA)])
        XCTAssertNil(MirrorPairingConfirmation.shared.pending)
    }

    // MARK: R17

    func testAFailedExchangeSetsOneErrorAndLeavesTheCurrentPairingIntact() async {
        let current = MirrorPairingCurrentHost(name: "Studio", addresses: [Self.hostB])
        let client = FakeMirrorPairingClient(currentHost: current)
        client.failure = .client(.invalidCode)
        let (center, _) = makeCenter(client: client)
        center.receive([Self.link(host: Self.hostA, code: Self.codeA)])
        guard let request = center.pending else { return XCTFail("Expected a parked request") }

        await center.confirm(request)

        XCTAssertEqual(center.failureMessage, MacMirrorPairingError.client(.invalidCode).userMessage)
        XCTAssertEqual(client.calls.count, 1, "One attempt, one error")
        XCTAssertEqual(client.currentHost, current)
        XCTAssertNil(center.pending)

        client.failure = nil
        center.receive([Self.link(host: Self.hostA, code: Self.codeB)])
        if let retry = center.pending { await center.confirm(retry) }
        XCTAssertNil(center.failureMessage, "A later success clears the error")
    }

    // MARK: R18 (tile)

    func testPastingLinkAThenLinkBLeavesBsCodeInTheField() {
        var field = ""
        for text in [
            DirectSyncPairingURL.buildPairingURL(host: Self.hostA, code: Self.codeA),
            DirectSyncPairingURL.buildPairingURL(host: Self.hostB, code: Self.codeB),
        ] {
            if let code = MirrorPairingInput.linkCode(in: text) { field = code }
        }
        XCTAssertEqual(field, DirectSyncPairingURL.formatCodeForDisplay(Self.codeB))
        XCTAssertNil(MirrorPairingInput.linkCode(in: "100.64.0.10:48712"), "A bare host leaves the field alone")
    }

    func testAHandTypedCodeIsUsedOnlyWithABareHost() {
        let typed = "WXYZ-WXYZ-WXYZ"
        let bare = MirrorPairingInput.submission(linkOrHost: "100.64.0.10:48712", typedCode: typed)
        XCTAssertEqual(bare, MirrorPairingInput.Submission(host: Self.hostA, code: typed))

        let link = DirectSyncPairingURL.buildPairingURL(host: Self.hostA, code: Self.codeA)
        let pasted = MirrorPairingInput.submission(linkOrHost: link, typedCode: typed)
        XCTAssertEqual(pasted?.host, Self.hostA)
        XCTAssertEqual(DirectSyncPairingURL.normalizeCode(pasted?.code ?? ""), Self.codeA)

        XCTAssertNil(MirrorPairingInput.submission(linkOrHost: "100.64.0.10:48712", typedCode: " "))
        XCTAssertNil(MirrorPairingInput.submission(linkOrHost: "  ", typedCode: typed))
    }
}

@MainActor
private final class OpenCounter {
    var count = 0
}

@MainActor
private final class FakeMirrorPairingClient: MirrorPairingClient {
    var isExchangingPairing = false
    var currentHost: MirrorPairingCurrentHost?
    var failure: MacMirrorPairingError?
    private(set) var calls: [(host: String, code: String)] = []

    init(currentHost: MirrorPairingCurrentHost? = nil) {
        self.currentHost = currentHost
    }

    func pair(hostInput: String, code: String) async throws(MacMirrorPairingError) {
        calls.append((hostInput, code))
        if let failure { throw failure }
        currentHost = MirrorPairingCurrentHost(name: "Paired", addresses: [hostInput])
    }
}
