import Foundation
import Testing
@testable import HeadroomCore

struct DevinProbeGateTests {
    private static func selected(_ command: String, spaces: String = " ") -> String {
        "\u{1B}[38;5;231m│\u{1B}[0m\u{1B}[48;5;234m\(spaces)\u{1B}[38;5;231m\u{1B}[48;5;234m\(command)\u{1B}[0m"
    }

    @Test func capturedSelectionMarkerDistinguishesUsageFromAnotherSelectedRow() throws {
        // Marker, styling and usage description captured on 3000.17.16 (U1).
        // The other command's description is sanitized test content.
        for (name, expected) in [("devin-autocomplete-selected", true),
                                 ("devin-autocomplete-other-selected", false)] {
            let url = try #require(Bundle.module.url(forResource: name, withExtension: "stdout"))
            let output = try String(contentsOf: url, encoding: .utf8)
            #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected(output) == expected)
        }
    }

    @Test(arguments: [" ", "  ", "       "])
    func onlyTheHighlightedUsageRowAuthorizesEnter(_ spaces: String) {
        #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected(
            Self.selected("/usage                       Show session usage of credits / ACUs", spaces: spaces)))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(
            Self.selected("/usageX                       Show session usage of credits / ACUs", spaces: spaces)))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected("│ /usage Show session usage of credits / ACUs"))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(
            Self.selected("/model Select a model") + "\n  /usage Show session usage of credits / ACUs"))
    }

    @Test func anOldUsageSelectionCannotAuthorizeEnterAfterAnotherSelectionOrErase() {
        let usage = Self.selected("/usage Show session usage of credits / ACUs")
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(
            usage + "\r\n" + Self.selected("/model Select a model")))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(usage + "\r\u{1B}[JAsk Devin"))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(usage + "\u{1B}[2JUnknown screen"))
    }

    @Test func erasingOrOverwritingTheSelectedRowRevokesEnter() {
        let usage = Self.selected("/usage Show session usage of credits / ACUs")
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(usage + "\r\u{1B}[2KAsk Devin to build features"))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(usage + "\r" + String(repeating: " ", count: 90)))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(
            "\u{1B}[?2026h" + usage + "\u{1B}[?2026l\u{1B}[?2026h"))
    }

    @Test func onlyTheCommandsOwnBackgroundCountsAndUnsupportedScreenSwitchesRefuseInput() {
        let padding = "│\u{1B}[48;5;234m "
        for reset in ["\u{1B}[0m", "\u{1B}[40m", "\u{1B}[100m", "\u{1B}[49m"] {
            #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(
                padding + reset + "/usage Show session usage of credits / ACUs"))
        }
        let usage = Self.selected("/usage Show session usage of credits / ACUs")
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(usage + "\u{1B}[?1049h"))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(usage + "\r\u{1B}[7m" + usage))
        // Erase-to-end AFTER a row leaves that row visible; erase FROM its start removes it.
        #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected(usage + "\u{1B}[J"))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(usage + "\r\u{1B}[J"))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(usage + "\r\n" + usage))
    }

    @Test func malformedOrUnsupportedDisplayOperationsCannotAuthorizeInput() {
        let usage = Self.selected("/usage Show session usage of credits / ACUs")
        for operation in ["\u{1B}(0", "\u{1B}[8m", "\u{1B}[8;50;200t", "\u{1B}[9999999999999999999999999C"] {
            #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(usage + operation))
        }
        for final in ["B", "C", "E"] {
            let screen = DevinTerminalScreen("x\r\nx\u{1B}[\(Int.max)\(final)")
            #expect(screen.rows.count == 40)
        }
    }

    @Test func aPartialEraseKeepsTheHeaderThatIsStillOnScreen() {
        let ready = "Devin CLI\r\nAsk Devin to build features"
        #expect(DevinUsageCLIProbe.isReadyPrompt(ready + "\u{1B}[2;1H\u{1B}[JAsk Devin to build features"))
        #expect(!DevinUsageCLIProbe.isReadyPrompt(ready + "\u{1B}[2;1H\u{1B}[JUnknown onboarding"))
    }

    @Test func readyAndLoginGatesUseTheLatestScreenAndRefuseInterruptions() {
        let ready = "Devin CLI\nAsk Devin to build features"
        #expect(DevinUsageCLIProbe.isReadyPrompt(ready))
        for screen in ["Do you trust the files in this folder?", "MCP Server Approval Required", "Unknown onboarding"] {
            #expect(!DevinUsageCLIProbe.isReadyPrompt(ready + "\u{1B}[2J\u{1B}[H" + screen))
        }
        #expect(!DevinUsageCLIProbe.isReadyPrompt(ready + "\nTrust this workspace"))
        #expect(!DevinUsageCLIProbe.isReadyPrompt(ready + "\nMCP Server Approval Required"))
        #expect(DevinUsageCLIProbe.isLoginPrompt("How would you like to log in?\n1 Log in with browser"))
    }

    @Test func everyRequestedTerminalCapabilityIsAnsweredOnceAcrossEverySplit() {
        let pairs = [
            ("\u{1B}[6n", "\u{1B}[1;1R"),
            ("\u{1B}]10;?\u{07}", "\u{1B}]10;rgb:ffff/ffff/ffff\u{07}"),
            ("\u{1B}]11;?\u{07}", "\u{1B}]11;rgb:0000/0000/0000\u{07}"),
            ("\u{1B}]10;?\u{1B}\\", "\u{1B}]10;rgb:ffff/ffff/ffff\u{07}"),
            ("\u{1B}]11;?\u{1B}\\", "\u{1B}]11;rgb:0000/0000/0000\u{07}"),
            ("\u{1B}[?u", "\u{1B}[?0u"),
            ("\u{1B}[c", "\u{1B}[?62;22c"),
        ]
        for (query, reply) in pairs {
            let bytes = Data(query.utf8)
            for split in 1..<bytes.count {
                let first = Data(bytes.prefix(split)), second = Data(bytes.dropFirst(split))
                #expect(DevinUsageCLIProbe.terminalQueryReplies(previousTail: Data(), newChunk: first).isEmpty)
                #expect(DevinUsageCLIProbe.terminalQueryReplies(previousTail: first, newChunk: second) == [reply])
            }
            let storage = Data("prefix".utf8) + bytes
            let suffix = storage.suffix(bytes.count - 1)
            #expect(DevinUsageCLIProbe.terminalQueryReplies(previousTail: suffix, newChunk: bytes).count == 1)
            #expect(DevinUsageCLIProbe.terminalQueryReplies(previousTail: bytes, newChunk: Data()).isEmpty)
            // The probe passes `buffer.suffix(_:)`, a slice whose indices start past zero. A
            // query already answered in that tail must not be answered again by the next read:
            // a second reply is input the CLI never asked for.
            let answeredTail = (Data("prefix".utf8) + bytes).suffix(bytes.count)
            #expect(answeredTail.startIndex > 0)
            #expect(DevinUsageCLIProbe.terminalQueryReplies(previousTail: answeredTail, newChunk: Data("Ask".utf8)).isEmpty)
            #expect(DevinUsageCLIProbe.terminalQueryReplies(previousTail: Data(), newChunk: bytes + bytes) == [reply, reply])
        }
        #expect(DevinUsageCLIProbe.terminalQueryReplies(previousTail: Data(), newChunk: Data("Not logged in.".utf8)).isEmpty)
    }
}
