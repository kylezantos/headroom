import Foundation
import Testing
@testable import HeadroomCore

/// U8: the phone card's pure decisions. The phone renders the popover's own rows, so these
/// pin only what the phone decides on its own: titles, row order, Spark filtering, the body
/// each account state gets, the capsule's critical auto-open, the widget glyph and the KTD7
/// ladder lines. AP1/P19: there is no "Low" chip decision left to pin — critical is the red
/// numeral the shared row paints (`UsageMeterReading.usesCriticalInk`).
struct MirrorPresentationTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Copy (R8, KTD7, R2C6)

    @Test func phoneCopyIsPinned() {
        #expect(CompanionCardCopy.noSubscriptions == "Your Mac isn’t tracking any subscriptions")
        #expect(CompanionCardCopy.firstReading == "Waiting for your Mac’s first reading")
        #expect(CompanionCardCopy.waitingForMac == "Waiting for your Mac")
        #expect(CompanionCardCopy.noUsageData == "No usage data")
        #expect(CompanionCardCopy.modelRowsOnMac == "Model rows are on your Mac")
        #expect(CompanionCardCopy.moreOnMac(3) == "3 more on your Mac")
        #expect(CompanionCardCopy.widgetFollows
            == "Your widgets follow this account. Change it with Make Main on your Mac.")
    }

    /// R2C6/R2B1: curly apostrophes, no straight quotes, no retired "connect" verb.
    @Test func phoneCopyFollowsTheHouseRules() {
        let lines = [
            CompanionCardCopy.noSubscriptions, CompanionCardCopy.firstReading,
            CompanionCardCopy.waitingForMac, CompanionCardCopy.noUsageData,
            CompanionCardCopy.modelRowsOnMac, CompanionCardCopy.moreOnMac(2),
            CompanionCardCopy.widgetFollows,
        ]
        for line in lines {
            #expect(!line.contains("'"), "\(line)")
            #expect(!line.localizedCaseInsensitiveContains("connect"), "\(line)")
        }
    }

    // MARK: Titles (KTD9, R15)

    @Test func aSurfaceWithOneAccountPerProviderNamesProviders() {
        let providers = [
            provider("claude", main: account("primary", title: "Personal")),
            provider("codex", main: account("primary", title: "Work")),
        ]
        #expect(CompanionCardPresentation.usesAccountRows(providers) == false)
        #expect(CompanionCardPresentation.title(
            for: providers[1].accounts[0], in: providers[1], usesAccountRows: false) == "Codex")
    }

    /// One provider with two accounts flips every card to account titles; a lone default
    /// label still reads as its provider, exactly like the Mac's `rowTitle`.
    @Test func oneMultiAccountProviderFlipsEveryCardToAccountTitles() {
        let claude = provider(
            "claude", main: account("primary", title: "Personal"),
            extras: [account("work", title: "Work · 2", isMain: false)])
        let grok = provider("grok", main: account("primary", title: "Main"))
        let codex = provider("codex", main: account("primary", title: "Northwind"))
        let all = [claude, grok, codex]
        #expect(CompanionCardPresentation.usesAccountRows(all))
        #expect(claude.accounts.map { CompanionCardPresentation.title(for: $0, in: claude, usesAccountRows: true) }
            == ["Personal", "Work · 2"])
        #expect(CompanionCardPresentation.title(for: grok.accounts[0], in: grok, usesAccountRows: true) == "Grok")
        #expect(CompanionCardPresentation.title(for: codex.accounts[0], in: codex, usesAccountRows: true) == "Northwind")
    }

    // MARK: Rows (R3, KTD11)

    @Test func rowsReadFiveHourFirstThenWeeklyAndPoolsThenModelRows() {
        let fable = window(.other("Weekly (Fable)"))
        let weekly = window(.weekly)
        let fiveHour = window(.fiveHour)
        let pool = window(.other("Cursor Models"), billing: 30 * 86_400)
        let rows = CompanionCardPresentation.rows(account("primary", windows: [fable, weekly, pool, fiveHour]).windows)
        #expect(rows.map(\.kind) == [.fiveHour, .weekly, .other("Cursor Models"), .other("Weekly (Fable)")])
    }

    @Test func sparkRowsFollowTheResolvedSwitch() {
        let spark = CompanionResolvedWindow(summary: window(.other("GPT-5.3-Codex-Spark Weekly")), isSpark: true)
        let acct = CompanionResolvedAccount(
            accountID: "primary", title: "Personal", planName: nil, freshness: .live, attention: nil,
            bankedResets: nil, capturedAt: now,
            windows: [CompanionResolvedWindow(summary: window(.fiveHour), isSpark: false), spark], isMain: true)
        func display(spark: Bool) -> ResolvedPhoneDisplay {
            PhoneDisplayPreferences.resolve(
                mac: CompanionDisplayBlock(appSparkEnabled: spark), phone: .default)
        }
        #expect(CompanionCardPresentation.rows(display(spark: false).appWindows(acct.windows)).map(\.kind) == [.fiveHour])
        #expect(CompanionCardPresentation.rows(display(spark: true).appWindows(acct.windows)).count == 2)
    }

    // MARK: Bodies (R4, R8, KTD10)

    @Test func liveAndTransientStaleKeepTheirMeters() {
        #expect(CompanionCardPresentation.body(for: account("a"), title: "A") == .meters(dimmed: false))
        let stale = account("a", freshness: .stale(message: "x", needsAttention: false), attention: .retrying)
        #expect(CompanionCardPresentation.body(for: stale, title: "A") == .meters(dimmed: true))
        #expect(CompanionCardPresentation.showsStaleChip(stale))
        #expect(CompanionCardPresentation.showsStaleChip(account("a")) == false)
    }

    /// V12: a never-signed-in extra reads one typed line naming the account, never a
    /// skeleton forever, and never the provider's own error text.
    @Test func aSignedOutAccountReadsATypedLineNamingTheAccount() {
        let signedOut = account(
            "account-2", title: "Account 2", freshness: .stale(message: "Not logged in", needsAttention: true),
            attention: .neverOnboarded, windows: [])
        #expect(CompanionCardPresentation.body(for: signedOut, title: "Account 2")
            == .attention("Sign in to Account 2 on your Mac", keepsMeters: false))
        #expect(CompanionCardPresentation.showsStaleChip(signedOut) == false)
    }

    @Test func aPermanentProblemWithRetainedRowsKeepsThemDimmedUnderTheLine() {
        let denied = account(
            "a", freshness: .stale(message: "x", needsAttention: true), attention: .accessDenied,
            windows: [window(.fiveHour)])
        #expect(CompanionCardPresentation.body(for: denied, title: "Work")
            == .attention("Review this account’s access on your Mac", keepsMeters: true))
    }

    /// A lifted v3 row carries no typed attention, so it reads the generic line rather than
    /// guessing "sign in" from the Mac's message (KTD10).
    @Test func untypedAttentionReadsTheGenericLine() {
        let lifted = account("a", freshness: .stale(message: "Token expired", needsAttention: true), attention: nil)
        #expect(CompanionCardPresentation.body(for: lifted, title: "Claude")
            == .attention("Needs attention on your Mac", keepsMeters: true))
    }

    @Test func aTransientStaleAccountWithNothingToShowReadsItsLine() {
        let empty = account(
            "a", freshness: .stale(message: "x", needsAttention: false), attention: .retrying, windows: [])
        #expect(CompanionCardPresentation.body(for: empty, title: "Work")
            == .attention("Couldn’t read usage. Your Mac will try again.", keepsMeters: false))
    }

    @Test func pendingAccountsWaitForTheFirstReadingThenForTheMac() {
        let pending = account("a", freshness: .pending, windows: [])
        #expect(CompanionCardPresentation.body(for: pending, title: "A") == .pending)
        #expect(CompanionCardPresentation.pendingLine(surfaceDimmed: false) == "Waiting for your Mac’s first reading")
        #expect(CompanionCardPresentation.pendingLine(surfaceDimmed: true) == "Waiting for your Mac")
    }

    // MARK: Plan capsule (R5)

    @Test func theCapsuleAutoOpensOnlyForALiveCriticalFiveHourOrWeekly() {
        let critical = account("a", windows: [window(.fiveHour, remaining: 12)], banked: 1)
        let modelOnly = account("a", windows: [window(.other("Weekly (Fable)"), remaining: 5)], banked: 1)
        let staleCritical = account(
            "a", freshness: .stale(message: "x", needsAttention: false),
            windows: [window(.weekly, remaining: 5, freshness: .stale(observedAt: now))], banked: 1)
        #expect(CompanionCardPresentation.autoOpensPlanCapsule(critical))
        #expect(CompanionCardPresentation.autoOpensPlanCapsule(modelOnly) == false)
        #expect(CompanionCardPresentation.autoOpensPlanCapsule(staleCritical) == false)
        #expect(CompanionCardPresentation.autoOpensPlanCapsule(account("a", windows: [window(.weekly, remaining: 16)])) == false)
    }

    // MARK: Widget glyph (U3-A note, spec-flow M4)

    @Test func theWidgetGlyphMarksOnlyTheMainAccountOfAWidgetProviderTitledByName() {
        let claude = provider(
            "claude", main: account("primary", title: "Personal"),
            extras: [account("work", title: "Work", isMain: false)])
        let codex = provider("codex", main: account("primary", title: "Personal"))
        let grok = provider("grok", main: account("primary", title: "Personal"))
        let widgetIDs = ["claude", "codex"]
        func glyph(_ account: CompanionResolvedAccount, _ provider: CompanionResolvedProvider, rows: Bool = true) -> Bool {
            CompanionCardPresentation.showsWidgetGlyph(
                account: account, in: provider,
                title: CompanionCardPresentation.title(for: account, in: provider, usesAccountRows: rows),
                usesAccountRows: rows, widgetProviderIDs: widgetIDs)
        }
        #expect(glyph(claude.accounts[0], claude))
        #expect(glyph(claude.accounts[1], claude) == false)
        #expect(glyph(codex.accounts[0], codex))
        #expect(glyph(grok.accounts[0], grok) == false)
        // Titled by provider name: the card already says which account the widgets follow.
        #expect(glyph(codex.accounts[0], codex, rows: false) == false)
    }

    /// The glyph follows what the widgets actually show: the Mac's selection, else the first
    /// two providers, exactly like `WidgetSnapshotEnvelope.widgetProviders`.
    @Test func widgetProvidersComeFromTheResolvedProjection() throws {
        let multi = try #require(CompanionDemoData.snapshot(.multiAccount, now: now).content)
        #expect(CompanionCardPresentation.widgetProviderIDs(multi) == ["claude", "codex"])
        let states = try #require(CompanionDemoData.snapshot(.accountStates, now: now).content)
        #expect(CompanionCardPresentation.widgetProviderIDs(states) == ["codex"])
    }

    // MARK: Ladder lines (KTD7)

    @Test func aCappedStackEndsWithTheOmittedCount() {
        let capped = provider("claude", main: account("primary"), extras: [account("b", isMain: false)], omitted: 60)
        #expect(CompanionCardPresentation.footerLines(for: capped, ladder: .accountCap) == ["60 more on your Mac"])
        let withModelRows = provider(
            "claude", main: account("primary", windows: [window(.fiveHour), window(.other("Weekly (Fable)"))]),
            extras: [account("b", isMain: false)], omitted: 60)
        #expect(CompanionCardPresentation.footerLines(for: withModelRows, ladder: .accountCap)
            == ["Model rows are on your Mac", "60 more on your Mac"])
    }

    @Test func modelRowsLineNeedsTrimmedExtrasOfAProviderThatHasModelRows() {
        let main = account("primary", windows: [window(.fiveHour), window(.other("Weekly (Fable)"))])
        let withExtras = provider("claude", main: main, extras: [account("b", isMain: false)])
        let alone = provider("claude", main: main)
        let pools = provider(
            "grok", main: account("primary", windows: [window(.other("Weekly"), billing: 7 * 86_400)]),
            extras: [account("b", isMain: false)])
        #expect(CompanionCardPresentation.footerLines(for: withExtras, ladder: .modelRowsDropped)
            == ["Model rows are on your Mac"])
        #expect(CompanionCardPresentation.footerLines(for: withExtras, ladder: .full).isEmpty)
        #expect(CompanionCardPresentation.footerLines(for: alone, ladder: .modelRowsDropped).isEmpty)
        #expect(CompanionCardPresentation.footerLines(for: pools, ladder: .modelRowsDropped).isEmpty)
    }

    /// The above-envelope demo reaches the account cap on its own (KTD7 level 2).
    @Test func theAboveEnvelopeDemoShowsTheCap() throws {
        let content = try #require(CompanionDemoData.snapshot(.aboveEnvelope, now: now).content)
        let claude = try #require(content.providers.first)
        let omitted = CompanionDemoData.aboveEnvelopeCount - CompanionSyncBudget.accountEnvelope
        #expect(CompanionCardPresentation.footerLines(for: claude, ladder: content.ladder).last
            == "\(omitted) more on your Mac")
    }

    // MARK: Remembered accounts (default-login plan U9, R7, R8, R12, R21, KTD14)

    private let utc = TimeZone(identifier: "UTC")!
    private let enUS = Locale(identifier: "en_US")

    /// `now` is Friday 15 Jan 2027, 8:00 AM UTC.
    private func rememberedProvider(_ id: String) throws -> (CompanionResolvedContent, CompanionResolvedProvider) {
        let content = try #require(CompanionDemoData.snapshot(.remembered, now: now).content)
        return (content, try #require(content.providers.first { $0.id == id }))
    }

    private func numbers(_ rows: [CompanionMeterRow]) -> [Double?] {
        rows.map { CompanionFreshnessRule.visiblePercentRemaining($0.window, at: now) }
    }

    private func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }

    /// Scenario A on a current phone, through the real codec and resolver: a live main, a
    /// dimmed "Work" with its numbers and "Last read 2 min ago", and a "Studio" whose
    /// resets both passed, so it shows no number and says when each window reset.
    @Test(arguments: ["claude", "codex"])
    func theRememberedDemoDrawsScenarioAOnACurrentPhone(_ id: String) throws {
        let (_, provider) = try rememberedProvider(id)
        #expect(provider.accounts.map(\.title) == ["Personal", "Work", "Studio"])
        #expect(provider.accounts.map(\.isRemembered) == [false, true, true])
        let personal = provider.accounts[0], work = provider.accounts[1], studio = provider.accounts[2]

        #expect(personal.isMain)
        #expect(CompanionCardPresentation.lastReadLabel(for: personal, now: now) == nil)
        #expect(CompanionCardPresentation.body(for: personal, title: "Personal") == .meters(dimmed: false))
        #expect(numbers(CompanionCardPresentation.meterRows(personal.windows, now: now)) == [96, 69])

        #expect(CompanionCardPresentation.lastReadLabel(for: work, now: now) == "Last read 2 min ago")
        #expect(CompanionCardPresentation.body(for: work, title: "Work") == .meters(dimmed: true))
        #expect(CompanionCardPresentation.showsStaleChip(work) == false)
        let workRows = CompanionCardPresentation.meterRows(work.windows, now: now, isRemembered: true)
        #expect(numbers(workRows) == [22, 10])
        #expect(workRows.allSatisfy { $0.pastResetAt == nil })

        #expect(CompanionCardPresentation.lastReadLabel(for: studio, now: now) == "Last read 2 days ago")
        #expect(CompanionCardPresentation.body(for: studio, title: "Studio") == .meters(dimmed: true))
        let studioRows = CompanionCardPresentation.meterRows(studio.windows, now: now, isRemembered: true)
        #expect(numbers(studioRows) == [nil, nil])
        let lines = studioRows.compactMap(\.pastResetAt).map {
            plain(CompanionCardPresentation.pastResetLine($0, now: now, isRemembered: true, timeZone: utc, locale: enUS))
        }
        #expect(lines == [
            "Reset Wednesday at 11:00 AM · not read since",
            "Reset today at 2:00 AM · not read since",
        ])
        // R21: the Mac's own wording, from the one shared function.
        let resetAt = try #require(studioRows.first?.pastResetAt)
        #expect(lines.first == plain(Countdown.resetNotReadLine(resetAt: resetAt, now: now, timeZone: utc, locale: enUS)))
    }

    /// KTD14 on a phone that predates the flag: the bytes still decode, and the row reads
    /// as an ordinary stale extra — dimmed, the Stale chip, no "Last read", and a reset
    /// window still shows no number.
    @Test func anOlderPhoneReadsARememberedRowAsAnOrdinaryStaleExtra() throws {
        let publication = try CompanionDemoData.publication(.remembered, now: now)
        let raw = try #require(publication.providerKeys["claude"])
        #expect(String(decoding: raw, as: UTF8.self).contains("\"k\":true"))

        // A frozen copy of the account record as a pre-U9 phone decodes it.
        let legacy = try JSONDecoder().decode(LegacyProviderPayload.self, from: raw)
        #expect(legacy.x.map(\.t) == ["Work", "Studio"])
        #expect(legacy.x.allSatisfy { $0.f == "stale" && $0.h == false })
        #expect(legacy.x[1].w.map(\.f) == ["unavailable", "unavailable"])

        // The same rows with the flag unknown, as that phone presents them.
        let (_, provider) = try rememberedProvider("claude")
        var work = provider.accounts[1], studio = provider.accounts[2]
        work.isRemembered = false
        studio.isRemembered = false
        #expect(CompanionCardPresentation.body(for: work, title: "Work") == .meters(dimmed: true))
        #expect(CompanionCardPresentation.showsStaleChip(work))
        #expect(CompanionCardPresentation.lastReadLabel(for: work, now: now) == nil)
        #expect(numbers(CompanionCardPresentation.meterRows(studio.windows, now: now)) == [nil, nil])
        #expect(CompanionCardPresentation.pastResetLine(now, now: now, isRemembered: false, timeZone: utc, locale: enUS)
            .hasSuffix("· waiting for your Mac"))
    }

    /// R7, R8, R21 (review #12): a remembered row draws on the phone as on the Mac. Before
    /// its reset: the meter with its number and no per-window "Last known"; past its reset:
    /// one "Reset … · not read since" line in the meter's place, with no gauge and no number.
    @Test func aRememberedRowDrawsItsMeterOrOneResetLineWithNoStateLabel() throws {
        let (_, provider) = try rememberedProvider("claude")
        let work = provider.accounts[1], studio = provider.accounts[2]

        let workRows = CompanionCardPresentation.meterRows(work.windows, now: now, isRemembered: true)
        let workLayouts = workRows.map {
            CompanionCardPresentation.meterRowLayout($0, isRemembered: true, now: now, timeZone: utc, locale: enUS)
        }
        #expect(numbers(workRows) == [22, 10])
        #expect(workLayouts.allSatisfy { $0.showsMeter && !$0.showsWindowState && $0.pastResetLine == nil })

        let studioRows = CompanionCardPresentation.meterRows(studio.windows, now: now, isRemembered: true)
        let studioLayouts = studioRows.map {
            CompanionCardPresentation.meterRowLayout($0, isRemembered: true, now: now, timeZone: utc, locale: enUS)
        }
        #expect(numbers(studioRows) == [nil, nil])
        #expect(studioLayouts.allSatisfy { !$0.showsMeter && !$0.showsWindowState && $0.pastResetLine == nil })
        #expect(studioLayouts.compactMap(\.resetNotReadLine).map(plain) == [
            "Reset Wednesday at 11:00 AM · not read since",
            "Reset today at 2:00 AM · not read since",
        ])
        let resetAt = try #require(studioRows.first?.pastResetAt)
        #expect(studioLayouts.first?.resetNotReadLine
            == Countdown.resetNotReadLine(resetAt: resetAt, now: now, timeZone: utc, locale: enUS))
    }

    /// Review #12: an ordinary stale extra is drawn as before — its meter, its state label,
    /// and past its reset the separate "waiting for your Mac" line under the meter.
    @Test func anOrdinaryStaleExtraKeepsItsMeterStateLabelAndWaitingLine() throws {
        let (_, provider) = try rememberedProvider("claude")
        var work = provider.accounts[1], studio = provider.accounts[2]
        work.isRemembered = false
        studio.isRemembered = false

        let workLayouts = CompanionCardPresentation.meterRows(work.windows, now: now).map {
            CompanionCardPresentation.meterRowLayout($0, isRemembered: false, now: now, timeZone: utc, locale: enUS)
        }
        #expect(workLayouts.allSatisfy {
            $0 == CompanionMeterRowLayout(showsWindowState: true, resetNotReadLine: nil, pastResetLine: nil)
        })

        let studioRows = CompanionCardPresentation.meterRows(studio.windows, now: now)
        let studioLayouts = studioRows.map {
            CompanionCardPresentation.meterRowLayout($0, isRemembered: false, now: now, timeZone: utc, locale: enUS)
        }
        #expect(studioLayouts.allSatisfy { $0.showsMeter && $0.showsWindowState && $0.resetNotReadLine == nil })
        #expect(studioLayouts.map(\.pastResetLine) == studioRows.map { row in
            row.pastResetAt.map {
                CompanionCardPresentation.pastResetLine($0, now: now, isRemembered: false, timeZone: utc, locale: enUS)
            }
        })

        // A stale extra's window with a number, past its reset and grace: an empty meter and
        // the waiting line under it, exactly as before.
        let reset = now.addingTimeInterval(-1_200)
        let read = now.addingTimeInterval(-3_600)
        let summary = WidgetWindowSummary(
            kind: .fiveHour, label: "5-hour", percentRemaining: 22, resetSchedule: .scheduled(reset),
            resetLabel: nil, observedAt: read,
            severity: WidgetUsageSeverity(UsageSeverity(percentRemaining: 22)),
            freshness: .stale(observedAt: read))
        let row = try #require(CompanionCardPresentation.meterRows(
            [CompanionResolvedWindow(summary: summary, isSpark: false)], now: now).first)
        #expect(row.pastResetAt == reset && row.window.displayPercentRemaining == nil)
        let layout = CompanionCardPresentation.meterRowLayout(row, isRemembered: false, now: now, timeZone: utc, locale: enUS)
        #expect(layout.showsMeter && layout.showsWindowState && layout.resetNotReadLine == nil)
        #expect(layout.pastResetLine?.hasSuffix("· waiting for your Mac") == true)
    }

    /// R8: a remembered window hides at its reset with no grace; a live account's keeps
    /// the ten-minute grace. The rule reads only the row, never the manifest.
    @Test func aRememberedWindowHidesAtItsResetWithNoGrace() {
        let reset = now.addingTimeInterval(-60)
        let read = now.addingTimeInterval(-3_600)
        let summary = WidgetWindowSummary(
            kind: .fiveHour, label: "5-hour", percentRemaining: 22, resetSchedule: .scheduled(reset),
            resetLabel: nil, observedAt: read,
            severity: WidgetUsageSeverity(UsageSeverity(percentRemaining: 22)),
            freshness: .stale(observedAt: read))
        #expect(CompanionFreshnessRule.pastResetTime(summary, at: now, isRemembered: true) == reset)
        #expect(CompanionFreshnessRule.pastResetTime(summary, at: now) == nil)
        let rows = CompanionCardPresentation.meterRows(
            [CompanionResolvedWindow(summary: summary, isSpark: false)], now: now, isRemembered: true)
        #expect(rows.first?.pastResetAt == reset)
        #expect(rows.first?.window.displayPercentRemaining == nil)
    }

    /// R12: remembered rows never dim the surface or hide a live row, and never anchor the
    /// freshness line. "Work" was read 2 minutes ago, after "Personal"'s 2 min 15 s reading,
    /// so counting it would move the newest check.
    @Test func rememberedRowsNeitherDimTheScreenNorAnchorItsStamp() throws {
        let (content, provider) = try rememberedProvider("claude")
        let shown: (CompanionResolvedAccount) -> [WidgetWindowSummary] = { $0.widgetWindows }
        #expect(!MirrorPresentation.freshness(content, shownWindows: shown, now: now).isDimmed)
        let anchors = MirrorPresentation.stampAnchors(content, shownWindows: shown, now: now)
        let personalRead = try #require(provider.mainAccount?.capturedAt)
        #expect(anchors.oldestLive == personalRead)
        #expect(anchors.newestCheck == personalRead)
        #expect(numbers(CompanionCardPresentation.meterRows(provider.accounts[0].windows, now: now)) == [96, 69])
    }

    /// R12: a check never reads a remembered row, so finishing one never reports it as "not
    /// updated", and the demo's replay never lands one.
    @Test func aCheckNeverCountsOrLandsARememberedRow() throws {
        let snapshot = CompanionDemoData.snapshot(.remembered, now: now)
        let content = try #require(snapshot.content)
        let state = CheckNowRequestState(
            requestID: CompanionDemoData.requestID, sourceID: try #require(content.sourceID), askedAt: now,
            largestLaneAccountCount: 3)
        let received = CheckNowMachine.receive(snapshot, into: state, now: now)
        #expect(received.assembledGeneration == content.assembledGeneration)
        #expect(received.assembledGeneration != nil)
        #expect(received.notUpdatedCount == 0)
        let steps = CompanionDemoData.checkNowSteps(
            .remembered, requestID: CompanionDemoData.requestID, startedAt: now)
        let landed = try steps.dropFirst().dropLast().map { try $0.build(now).receipt.lastLanded?.accountID }
        #expect(landed == ["primary", "primary"])
    }

    // MARK: Phone scale (KTD3)

    @Test func phoneScaleStopsGrowingAtXXXLarge() {
        #expect(PhoneScale.clamped(PhoneScale.defaultFactor) == PhoneScale.defaultFactor)
        #expect(abs(PhoneScale.maximumFactor - 1.15 * 23 / 17) < 0.0001)
        #expect(PhoneScale.clamped(1.15 * 53 / 17) == PhoneScale.maximumFactor)
        #expect(PhoneScale.clamped(0.5) == PhoneScale.popover)
        #expect(PhoneScale.clamped(.nan) == PhoneScale.defaultFactor)
    }

    // MARK: Updated label

    @Test func updatedLabelWrapsCountdown() {
        #expect(MirrorPresentation.updatedLabel(generatedAt: nil, now: now) == nil)
        #expect(MirrorPresentation.updatedLabel(generatedAt: now, now: now) == "just now")
        #expect(MirrorPresentation.updatedLabel(generatedAt: now.addingTimeInterval(-300), now: now) == "5 min ago")
    }

    // MARK: Colab line (Colab refill plan R8–R10, KTD4, KTD6)

    private static let colabCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }()
    private static let us = Locale(identifier: "en_US")

    private func pacific(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        Self.colabCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func colabAccount(units: Int?, refill: Date?) -> CompanionResolvedAccount {
        var account = account("primary", title: "Antigravity")
        account.colabComputeUnits = units
        account.colabNextRefillDay = refill
        return account
    }

    private func colabRecipe(_ account: CompanionResolvedAccount, now: Date, dimmed: Bool = false)
        -> ColabBalanceRecipe?
    {
        CompanionCardPresentation.colabRecipe(
            for: account, dimmed: dimmed, now: now, calendar: Self.colabCalendar, locale: Self.us)
    }

    @Test func aBalanceWithNoRefillDayShowsTheNumberAndNoCountdown() throws {
        let r = try #require(colabRecipe(colabAccount(units: 2_349, refill: nil), now: pacific(2026, 12, 7)))
        #expect(r.numberText == "2,349")
        #expect(r.countdownText == nil)
        #expect(r.tooltipText == nil)
        #expect(r.spokenText == "Colab GPU balance, 2,349 compute units")
    }

    /// KTD4: the phone's countdown is the Mac's for the same billing day and moment.
    @Test func theCountdownMatchesTheMacsForTheSameBillingDay() throws {
        let now = pacific(2026, 12, 7, 9)
        let refill = try #require(
            ColabRefillSchedule.nextRefillDay(billingDay: 10, now: now, calendar: Self.colabCalendar))
        let phone = try #require(colabRecipe(colabAccount(units: 87, refill: refill), now: now))
        let snapshot = UsageSnapshot(
            providerID: .antigravity, windows: [], planLabel: nil, capturedAt: now,
            freshness: .live, colabComputeUnits: 87)
        let mac = try #require(ColabBalanceRecipe(
            snapshot: snapshot, billingDay: 10, dimmed: false, now: now,
            calendar: Self.colabCalendar, locale: Self.us))
        #expect(phone == mac)
        #expect(phone.countdownText == "3d")
        #expect(phone.tooltipText == "Refills Dec 10. Unused units carry over.")
    }

    /// AE5: refill day Dec 5 reads "today" at Dec 5 15:00 and nothing on Dec 6, with no
    /// refill sentence left in the tooltip or the spoken text (KTD6).
    @Test func aRefillDayBeforeTodayShowsNoCountdownAndNoRefillSentence() throws {
        let refill = Self.colabCalendar.startOfDay(for: pacific(2026, 12, 5))
        let account = colabAccount(units: 87, refill: refill)

        let onTheDay = try #require(colabRecipe(account, now: pacific(2026, 12, 5, 15)))
        #expect(onTheDay.countdownText == "today")
        #expect(onTheDay.spokenText.contains("Refills Dec 5"))

        let dayAfter = try #require(colabRecipe(account, now: pacific(2026, 12, 6, 9)))
        #expect(dayAfter.countdownText == nil)
        #expect(dayAfter.tooltipText == nil)
        #expect(!dayAfter.spokenText.contains("Refills"))
        #expect(dayAfter.spokenText == "Colab GPU balance, 87 compute units")
    }

    /// R9/R10: no balance means no line, even with a date present; a v3 lift (an older Mac)
    /// carries neither field.
    @Test func noBalanceMeansNoColabLine() throws {
        #expect(colabRecipe(colabAccount(units: nil, refill: nil), now: pacific(2026, 12, 7)) == nil)
        #expect(colabRecipe(
            colabAccount(units: nil, refill: pacific(2026, 12, 10)), now: pacific(2026, 12, 7)) == nil)
        let v3 = try #require(CompanionDemoData.snapshot(.oldMac, now: now).content)
        #expect(!v3.providers.isEmpty)
        for account in v3.providers.flatMap(\.accounts) {
            #expect(CompanionCardPresentation.colabRecipe(for: account, dimmed: false, now: now) == nil)
        }
    }

    /// The phone pose (`--demo-variant sixProviders`) carries the Colab line with its refill
    /// three days out; no other provider in it carries one.
    @Test func theSixProvidersDemoCarriesAColabLineOnAntigravityOnly() throws {
        let content = try #require(CompanionDemoData.snapshot(.sixProviders, now: now).content)
        #expect(content.providers.contains { $0.id == "antigravity" })
        for provider in content.providers {
            for account in provider.accounts {
                let recipe = CompanionCardPresentation.colabRecipe(for: account, dimmed: false, now: now)
                if provider.id == "antigravity" {
                    let r = try #require(recipe)
                    #expect(r.numberText == "87")
                    #expect(r.countdownText == "3d")
                } else {
                    #expect(recipe == nil)
                }
            }
        }
    }

    // MARK: Fixtures

    private func window(
        _ kind: WidgetWindowKind, remaining: Double = 42, billing: TimeInterval? = nil,
        freshness: WidgetWindowFreshness = .live
    ) -> WidgetWindowSummary {
        WidgetWindowSummary(
            kind: kind, label: kind.id, percentRemaining: remaining,
            resetSchedule: .scheduled(now.addingTimeInterval(3_600)), resetLabel: nil,
            severity: WidgetUsageSeverity(UsageSeverity(percentRemaining: remaining)), freshness: freshness,
            billingPeriodDuration: billing)
    }

    private func account(
        _ id: String, title: String = "Personal", freshness: WidgetProviderFreshness = .live,
        attention: CompanionAttention? = nil, windows: [WidgetWindowSummary]? = nil, banked: Int? = nil,
        isMain: Bool = true
    ) -> CompanionResolvedAccount {
        CompanionResolvedAccount(
            accountID: id, title: title, planName: "Max", freshness: freshness, attention: attention,
            bankedResets: banked, capturedAt: now,
            windows: (windows ?? [window(.fiveHour)]).map { CompanionResolvedWindow(summary: $0, isSpark: false) },
            isMain: isMain)
    }

    /// A frozen copy of the v4 account record as a phone built before KTD14 decodes it.
    private struct LegacyProviderPayload: Decodable {
        struct Account: Decodable {
            let i: String
            let t: String
            let f: String?
            let h: Bool?
            let w: [Window]
        }
        struct Window: Decodable {
            let k: String
            let f: String?
        }
        let a: Account
        let x: [Account]
    }

    private func provider(
        _ id: String, main: CompanionResolvedAccount, extras: [CompanionResolvedAccount] = [], omitted: Int = 0
    ) -> CompanionResolvedProvider {
        CompanionResolvedProvider(
            id: id, displayName: ProviderID(id).displayName, source: .v4(.manifestDigestMatched),
            capabilityAttention: nil, mainAccount: main, extraAccounts: extras, omittedAccountCount: omitted,
            lag: .current, payloadGeneration: 1, effectiveIntervalSeconds: 300)
    }
}
