import Foundation
import Testing
@testable import HeadroomCore

struct DevinProbeGateTests {
    private static func selected(_ command: String, spaces: String = " ", marker: String = "│") -> String {
        "\u{1B}[38;5;231m\(marker)\u{1B}[0m\u{1B}[48;5;234m\(spaces)\u{1B}[38;5;231m\u{1B}[48;5;234m\(command)\u{1B}[0m"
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

    @Test func aRealCLI3000_17_20BootWithKittyKeyboardPushReachesTheReadyScreenAndTheUsageRow() throws {
        // Real capture, `devin 3000.17.20 (5f23852263c1)`, Free, 2026-12-17: the probe's replies,
        // then `/usage` typed with no Enter. Sanitized: the working-folder line names the probe's
        // folder; the capture held no email, account, organization or session identifier.
        // After the `ESC[?u` reply the CLI sends `ESC[>1u` (Kitty keyboard push), which used to
        // make the whole screen unreadable, so every live read failed as transient.
        let url = try #require(Bundle.module.url(
            forResource: "devin-real-3000.17.20-boot-autocomplete", withExtension: "stdout"))
        let output = try String(contentsOf: url, encoding: .utf8)
        #expect(output.contains("\u{1B}[?u\u{1B}[c\u{1B}[?2004h\u{1B}[>1u"))
        // The boot screen is everything before the typed command's echo, up to the end of the
        // last complete synchronized frame (what the probe judges before it types).
        let echo = try #require(output.range(of: "/usage"))
        let frameEnd = try #require(output[..<echo.lowerBound].range(of: "\u{1B}[?2026l", options: .backwards))
        let boot = String(output[..<frameEnd.upperBound])
        #expect(boot.contains("\u{1B}[>1u"))
        #expect(DevinUsageCLIProbe.isBootScreen(boot))
        #expect(DevinUsageCLIProbe.isReadyPrompt(boot))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(boot))
        #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected(output))
        #expect(DevinTerminalScreen(output).text.contains("Free plan, use /upgrade"))
    }

    @Test func aRealCLI3000_18_2BootSelectsUsageWithTheHeavyMarker() throws {
        // Real capture, `devin 3000.18.2 (b22fc24837bd)`, Max, 2026-12-23: the probe's replies,
        // then `/usage` typed with no Enter. Sanitized: the working-folder line names the probe
        // folder, the plan line uses a synthetic remaining value, and later autocomplete rows
        // replace local skill names with generic commands. The capture held no email, account,
        // organization or session identifier.
        // 3000.18.2 paints the selected row as `┃ /usage` on background `48;5;234`. Headroom
        // 1.9 accepted only `│`, so a signed-in read stopped as an unrecognized screen.
        let url = try #require(Bundle.module.url(
            forResource: "devin-real-3000.18.2-boot-autocomplete", withExtension: "stdout"))
        let output = try String(contentsOf: url, encoding: .utf8)
        #expect(output.contains("┃ /usage") || output.contains("\u{1B}[38;5;255m┃"))
        #expect(!output.contains("│"))
        let echo = try #require(output.range(of: "/usage"))
        let frameEnd = try #require(output[..<echo.lowerBound].range(of: "\u{1B}[?2026l", options: .backwards))
        let boot = String(output[..<frameEnd.upperBound])
        #expect(DevinUsageCLIProbe.isBootScreen(boot))
        #expect(DevinUsageCLIProbe.isReadyPrompt(boot))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(boot))
        #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected(output))
    }

    /// The selected row as 3000.18.2 paints it under each `theme_mode` and `unicode_mode`,
    /// copied from live captures (Free, 2026-12-23) of the official CLI. On 1.9 only the
    /// 3000.17 dark-theme row was accepted.
    private static let capturedRows: [(marker: String, background: String)] = [
        ("\u{1B}[38;5;255m┃", "\u{1B}[48;5;234m"), // dark, and auto-detect
        ("\u{1B}[38;5;234m┃", "\u{1B}[48;5;255m"), // light
        ("\u{1B}[97m┃", "\u{1B}[40m"), // terminal-dark
        ("\u{1B}[30m┃", "\u{1B}[107m"), // terminal-light
        ("\u{1B}[38;5;255m|", "\u{1B}[48;5;234m"), // dark, unicode_mode ascii
    ]

    @Test(arguments: 0..<5)
    func everyDevinThemeSelectsUsageAndOnlyUsage(_ index: Int) {
        let (marker, background) = Self.capturedRows[index]
        func highlighted(_ command: String) -> String {
            "\(marker)\u{1B}[0m\(background) \u{1B}[0m\(background)\(command)\u{1B}[0m\(background)\u{1B}[K\u{1B}[0m\r\n"
        }
        let usage = "/usage              Show session usage of credits / ACUs"
        let model = "/model              Select a model"
        #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected(highlighted(usage) + "  \(model)"))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(highlighted(model) + "  \(usage)"))
        // Two rows on a background: nothing says which one Enter would run.
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(highlighted(usage) + highlighted(model)))
        // The marker alone, without the highlight, is not a selection.
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected("\(marker)\u{1B}[0m \(usage)"))
    }

    @Test func onlyABackgroundColourHighlightsNotATextColourWithTheSameNumber() {
        let usage = "/usage   Show session usage of credits / ACUs\u{1B}[0m"
        for textColour in ["38;5;40", "38;5;107", "38;5;48", "38;2;40;48;107", "97"] {
            #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected("┃ \u{1B}[\(textColour)m" + usage))
        }
        for background in ["48;5;40", "48;2;30;30;30", "38;5;40;48;5;234"] {
            #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected("┃ \u{1B}[\(background)m" + usage))
        }
        // A truncated colour is not evidence of a highlight.
        for truncated in ["48", "48;5", "48;2;30"] {
            #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected("┃ \u{1B}[\(truncated)m" + usage))
        }
    }

    @Test(arguments: ["▌ ", "❯ ", "> ", "• ", ""])
    func aNewSelectionSymbolDoesNotStopTheReadButTextBeforeTheCommandDoes(_ marker: String) {
        let row = "\u{1B}[48;5;234m/usage   Show session usage of credits / ACUs\u{1B}[0m"
        #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected(marker + row))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected("Run " + marker + row))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(marker + "\u{1B}[48;5;234m/usage   Buy more credits\u{1B}[0m"))
    }

    @Test func theHeavySelectionMarkerAuthorizesOnlyAHighlightedUsageRow() {
        let usage = "/usage                       Show session usage of credits / ACUs"
        #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected(Self.selected(usage, marker: "┃")))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected("┃ \(usage)"))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(
            Self.selected("/model Select a model", marker: "┃") + "\n  /usage Show session usage of credits / ACUs"))
    }

    @Test(arguments: ["\u{1B}[>1u", "\u{1B}[>u", "\u{1B}[>31u", "\u{1B}[<u", "\u{1B}[<1u", "\u{1B}[<3u",
                      "\u{1B}[=1u", "\u{1B}[=1;1u", "\u{1B}[=5;2u", "\u{1B}[=0;3u"])
    func kittyKeyboardModeChangesPaintNothingAndKeepTheScreen(_ change: String) {
        let usage = Self.selected("/usage Show session usage of credits / ACUs")
        let ready = "Devin CLI\r\nAsk Devin to build features\r\n"
        #expect(DevinUsageCLIProbe.isReadyPrompt(change + ready))
        #expect(DevinUsageCLIProbe.isReadyPrompt(ready + change))
        #expect(DevinUsageCLIProbe.isUsageAutocompleteSelected(ready + usage + change))
        // A mode change never moves the cursor: text after it lands where it would have.
        #expect(DevinTerminalScreen("ab" + change + "c").text.hasPrefix("abc"))
    }

    @Test(arguments: ["\u{1B}[>1;2u", "\u{1B}[>1;u", "\u{1B}[>-1u", "\u{1B}[>1:2u", "\u{1B}[>1 u", "\u{1B}[<1;2u",
                      "\u{1B}[=1;4u", "\u{1B}[=u", "\u{1B}[=1;2;3u", "\u{1B}[=;1u", "\u{1B}[>>1u", "\u{1B}[>1H",
                      "\u{1B}[>1J", "\u{1B}[<1K", "\u{1B}[=1m", "\u{1B}[>4;1m", "\u{1B}[>9999999999999999999999u"])
    func lookAlikesOfKittyKeyboardChangesStillRefuseInput(_ operation: String) {
        // Same prefixes or final byte, but not a documented keyboard mode change: a sequence
        // that could move, erase or style cells and is not understood keeps the screen unread.
        let usage = Self.selected("/usage Show session usage of credits / ACUs")
        let ready = "Devin CLI\r\nAsk Devin to build features\r\n"
        #expect(!DevinUsageCLIProbe.isReadyPrompt(ready + operation))
        #expect(!DevinUsageCLIProbe.isUsageAutocompleteSelected(ready + usage + operation))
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
        for reset in ["\u{1B}[0m", "\u{1B}[49m"] {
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
        // A colour reply claims a theme and can raise the CLI's "Switch?" screen.
        for query in ["\u{1B}]10;?\u{07}", "\u{1B}]11;?\u{07}", "\u{1B}]10;?\u{1B}\\", "\u{1B}]11;?\u{1B}\\"] {
            #expect(DevinUsageCLIProbe.terminalQueryReplies(previousTail: Data(), newChunk: Data(query.utf8)).isEmpty)
        }
    }
}
