import AppKit
import SwiftUI
import Testing
import HeadroomCore
@testable import Headroom

/// SM3 → PS1: the live arranger shows a pending arrangement while the pointer is down and
/// commits once, on drop, through the store's move/add/remove contract. These pin the pure
/// decisions: where a card lands, where the others sit meanwhile, and what the drop writes.
@Suite(.sharedAppState)
struct MenuBarPillArrangerTests {
    private typealias Arranger = PillShelfModel
    private let ids: [ProviderID] = [.claude, .codex, ProviderID("grok"), ProviderID("cursor")]

    @Test func movingRightLandsBeforeTheCardAfterTheTarget() {
        #expect(Arranger.insertionTarget(in: ids, moving: 0, to: 2) == ProviderID("cursor"))
    }

    @Test func movingLeftLandsBeforeTheCardItDisplaced() {
        #expect(Arranger.insertionTarget(in: ids, moving: 3, to: 0) == .claude)
        #expect(Arranger.insertionTarget(in: ids, moving: 2, to: 1) == .codex)
    }

    @Test func movingToTheLastSlotAppends() {
        #expect(Arranger.insertionTarget(in: ids, moving: 0, to: 3) == nil)
    }

    @Test func everyCommitReproducesTheOrderTheRowShowed() {
        for start in ids.indices {
            for target in ids.indices where target != start {
                var shown = ids
                shown.insert(shown.remove(at: start), at: target)

                let moved = ids[start]
                var committed = ids.filter { $0 != moved }
                let before = Arranger.insertionTarget(in: ids, moving: start, to: target)
                committed.insert(moved, at: before.flatMap(committed.firstIndex(of:)) ?? committed.endIndex)

                #expect(committed == shown, "start \(start) → target \(target)")
            }
        }
    }

    // MARK: - Two shelves (PS1)

    private let grok = ProviderID("grok")
    private let cursor = ProviderID("cursor")
    private let pitch: CGFloat = 108

    private func drop(
        _ id: ProviderID,
        shown: [ProviderID],
        notShown: [ProviderID],
        dx: CGFloat,
        inNotShown: Bool
    ) -> PillShelfSlot? {
        PillShelfModel.drop(
            for: id, shown: shown, notShown: notShown, canonicalOrder: ids,
            translation: dx, pointerInNotShown: inNotShown, pitch: pitch
        )
    }

    @Test func aShelfCardDraggedUpLandsAtTheSlotUnderIt() {
        // Grok is the shelf's first card, under the menu bar's first slot.
        let shown: [ProviderID] = [.claude, .codex]
        let notShown = [grok, cursor]
        #expect(drop(grok, shown: shown, notShown: notShown, dx: 0, inNotShown: false)
            == PillShelfSlot(shelf: .menuBar, index: 0))
        #expect(drop(grok, shown: shown, notShown: notShown, dx: pitch * 0.6, inNotShown: false)
            == PillShelfSlot(shelf: .menuBar, index: 1))
        // Past the last pill it appends, never beyond.
        #expect(drop(grok, shown: shown, notShown: notShown, dx: pitch * 9, inNotShown: false)
            == PillShelfSlot(shelf: .menuBar, index: 2))
        #expect(PillShelfModel.commit(for: grok, shown: shown, notShown: notShown,
                                      drop: PillShelfSlot(shelf: .menuBar, index: 1)) == .add(grok, before: .codex))
        #expect(PillShelfModel.commit(for: grok, shown: shown, notShown: notShown,
                                      drop: PillShelfSlot(shelf: .menuBar, index: 2)) == .add(grok, before: nil))
    }

    @Test func aPillDraggedDownReturnsToItsCanonicalShelfSlot() {
        let shown: [ProviderID] = [cursor, .codex]
        let notShown: [ProviderID] = [.claude, grok]
        // Cursor is last in canonical order, so it lands after Grok wherever it is dropped.
        #expect(drop(cursor, shown: shown, notShown: notShown, dx: -pitch * 3, inNotShown: true)
            == PillShelfSlot(shelf: .notShown, index: 2))
        #expect(drop(.codex, shown: shown, notShown: notShown, dx: 0, inNotShown: true)
            == PillShelfSlot(shelf: .notShown, index: 1))
        #expect(PillShelfModel.commit(for: .codex, shown: shown, notShown: notShown,
                                      drop: PillShelfSlot(shelf: .notShown, index: 1)) == .remove(.codex))
    }

    @Test func theLastPillCannotLeaveTheMenuBar() {
        let shown: [ProviderID] = [.codex]
        let notShown: [ProviderID] = [.claude, grok, cursor]
        #expect(drop(.codex, shown: shown, notShown: notShown, dx: 0, inNotShown: true)
            == PillShelfSlot(shelf: .menuBar, index: 0))
        #expect(PillShelfModel.commit(for: .codex, shown: shown, notShown: notShown,
                                      drop: PillShelfSlot(shelf: .notShown, index: 1)) == .none)
    }

    @Test func releasingWhereTheCardStartedWritesNothing() {
        let shown: [ProviderID] = [.claude, .codex]
        let notShown = [grok, cursor]
        #expect(PillShelfModel.commit(for: .codex, shown: shown, notShown: notShown,
                                      drop: PillShelfSlot(shelf: .menuBar, index: 1)) == .none)
        #expect(PillShelfModel.commit(for: grok, shown: shown, notShown: notShown,
                                      drop: PillShelfSlot(shelf: .notShown, index: 0)) == .none)
        #expect(PillShelfModel.commit(for: .claude, shown: shown, notShown: notShown,
                                      drop: PillShelfSlot(shelf: .menuBar, index: 1)) == .move(.claude, before: nil))
    }

    @Test func theOtherCardsOpenAGapAtTheDropAndCloseTheOneLeft() {
        let shown: [ProviderID] = [.claude, .codex]
        let notShown = [grok, cursor]
        let slots = PillShelfModel.slots(
            shown: shown, notShown: notShown, dragging: cursor,
            drop: PillShelfSlot(shelf: .menuBar, index: 1)
        )
        #expect(slots[.claude] == PillShelfSlot(shelf: .menuBar, index: 0))
        #expect(slots[.codex] == PillShelfSlot(shelf: .menuBar, index: 2))
        #expect(slots[grok] == PillShelfSlot(shelf: .notShown, index: 0))
        // The dragged card keeps its origin; its pointer offset is measured from there.
        #expect(slots[cursor] == PillShelfSlot(shelf: .notShown, index: 1))

        let resting = PillShelfModel.slots(shown: shown, notShown: notShown, dragging: nil, drop: nil)
        #expect(resting[.codex] == PillShelfSlot(shelf: .menuBar, index: 1))
        #expect(resting[cursor] == PillShelfSlot(shelf: .notShown, index: 1))
    }

    /// PS7: a released card is anchored at its drop slot, and that arrangement is exactly
    /// what the store commits, so the commit moves nothing on screen.
    @Test func aLandingCardIsAnchoredWhereTheCommitPutsIt() {
        let shown: [ProviderID] = [.claude, .codex]
        let notShown = [grok, cursor]
        let drop = PillShelfSlot(shelf: .menuBar, index: 1)
        let landing = PillShelfModel.slots(
            shown: shown, notShown: notShown, dragging: cursor, drop: drop, holdsOrigin: false
        )
        #expect(landing[cursor] == drop)
        let committed = PillShelfModel.slots(shown: [.claude, cursor, .codex], notShown: [grok], dragging: nil, drop: nil)
        #expect(landing == committed)
    }

    @Test func fourCardsFitOneRowAtTheWindowFloor() {
        // 720pt window − 216pt sidebar − 40pt pane padding − 26pt tile padding − 2pt inset,
        // less the well's 9pt insets and three 8pt gaps.
        #expect(PillShelfModel.cardWidth(forWidth: 436, count: 4) == 98)
        #expect(PillShelfModel.cardWidth(forWidth: 600, count: 4) == PillShelfModel.maximumCardWidth)
        #expect(PillShelfModel.cardWidth(forWidth: 0, count: 4) == PillShelfModel.minimumCardWidth)
    }

    /// U6 (Copilot plan): five cards share one row at the same 436pt floor.
    @Test func fiveCardsFitOneRowAtTheWindowFloor() {
        let width = PillShelfModel.cardWidth(forWidth: 436, count: 5)
        #expect(width == 77)
        #expect(2 * PillShelfModel.wellPadding + 5 * width + 4 * PillShelfModel.spacing <= 436)
    }

    /// U7 (OpenCode plan): one to five cards keep the widths they had before a sixth provider,
    /// at the 720pt floor (436pt well) and the default 800pt window (516pt well).
    @Test func oneToFiveCardsKeepTheirWidths() {
        let floor: [Int: CGFloat] = [1: 100, 2: 100, 3: 100, 4: 98, 5: 77]
        let standard: [Int: CGFloat] = [1: 100, 2: 100, 3: 100, 4: 100, 5: 93]
        for count in 1...5 {
            #expect(PillShelfModel.cardWidth(forWidth: 436, count: count) == floor[count])
            #expect(PillShelfModel.cardWidth(forWidth: 516, count: count) == standard[count])
            #expect(PillShelfModel.cardWidth(forWidth: 436, count: count) > 62)
        }
    }

    /// U7 (OpenCode plan, KTD14): six cards share one row at the 720pt floor. Each is at
    /// least the 62pt minimum and the row fits the well; at the default window they get 76.
    @Test func sixCardsFitOneRowAtTheWindowFloor() {
        #expect(PillShelfModel.minimumCardWidth == 62)
        let width = PillShelfModel.cardWidth(forWidth: 436, count: 6)
        #expect(width >= PillShelfModel.minimumCardWidth)
        #expect(width == 63)
        #expect(2 * PillShelfModel.wellPadding + 6 * width + 5 * PillShelfModel.spacing <= 436)
        #expect(PillShelfModel.cardWidth(forWidth: 516, count: 6) == 76)
    }

    // MARK: Seven cards: four over three (D1)

    /// Six or fewer cards keep one row: every card's row is the first, so those layouts are
    /// the ones above, unchanged.
    @Test func sixOrFewerCardsNeverWrap() {
        for count in 1...6 {
            #expect(PillShelfModel.columns(forCount: count) == count)
            let slots = Dictionary(uniqueKeysWithValues: (0..<count).map {
                (ProviderID("p\($0)"), PillShelfSlot(shelf: .menuBar, index: $0))
            })
            #expect(PillShelfModel.rowCount(in: .menuBar, slots: slots, columns: count) == 1)
            let shelf = slots.mapValues { PillShelfSlot(shelf: .notShown, index: $0.index) }
            #expect(PillShelfModel.rowCount(in: .notShown, slots: shelf, columns: count) == 1)
        }
    }

    /// D1 (Kyle, 2026-12-08): seven registered cards split evenly, four over three, at the
    /// four-card width, so they draw standard pills with carets and keep their names at the
    /// 720pt floor and the default window. Past six the split is (count + 1) / 2.
    @Test func sevenCardsWrapFourOverThree() {
        let columns = PillShelfModel.columns(forCount: 7)
        #expect(columns == 4)
        #expect(PillShelfModel.columns(forCount: 8) == 4)
        #expect(PillShelfModel.columns(forCount: 9) == 5)
        let shelf = Dictionary(uniqueKeysWithValues: (0..<7).map {
            (ProviderID("p\($0)"), PillShelfSlot(shelf: .notShown, index: $0))
        })
        #expect(PillShelfModel.rowCount(in: .notShown, slots: shelf, columns: columns) == 2)
        // The menu bar's six pills wrap four over two; four keep one row.
        let six = Dictionary(uniqueKeysWithValues: (0..<6).map {
            (ProviderID("p\($0)"), PillShelfSlot(shelf: .menuBar, index: $0))
        })
        #expect(PillShelfModel.rowCount(in: .menuBar, slots: six, columns: columns) == 2)
        let four = six.filter { $0.value.index < 4 }
        #expect(PillShelfModel.rowCount(in: .menuBar, slots: four, columns: columns) == 1)
        // Two pills leave five on the shelf, four over one: the accepted trade-off.
        let five = Dictionary(uniqueKeysWithValues: (0..<5).map {
            (ProviderID("p\($0)"), PillShelfSlot(shelf: .notShown, index: $0))
        })
        #expect(PillShelfModel.rowCount(in: .notShown, slots: five, columns: columns) == 2)

        #expect(PillShelfModel.cardWidth(forWidth: Self.floorWell, count: columns) == 98)
        #expect(PillShelfModel.cardWidth(forWidth: Self.defaultWell, count: columns) == 100)
        for well in [Self.floorWell, Self.defaultWell] {
            let width = PillShelfModel.cardWidth(forWidth: well, count: columns)
            #expect(PillShelfModel.cardGeometry(cardWidth: width, showsPercentage: true)
                == PillCardGeometry(pill: .standard, showsCarets: true))
        }
        for well in stride(from: Self.floorWell, through: 1_200, by: 1) {
            let width = PillShelfModel.cardWidth(forWidth: well, count: columns)
            #expect(2 * PillShelfModel.wellPadding + CGFloat(columns) * width
                + CGFloat(columns - 1) * PillShelfModel.spacing <= well, "well \(well)")
        }
    }

    /// U4 (eighth provider, Devin): eight registered cards split evenly four over four, still
    /// at the four-card width, so each draws a standard pill with carets and keeps its name at
    /// the 720pt floor and the default window. The split past six is (count + 1) / 2 = 4.
    @Test func eightCardsWrapFourOverFour() {
        let columns = PillShelfModel.columns(forCount: 8)
        #expect(columns == 4)
        let shelf = Dictionary(uniqueKeysWithValues: (0..<8).map {
            (ProviderID("p\($0)"), PillShelfSlot(shelf: .notShown, index: $0))
        })
        #expect(PillShelfModel.rowCount(in: .notShown, slots: shelf, columns: columns) == 2)
        // Four over four: the first row fills before the second.
        #expect(shelf.filter { $0.value.index < 4 }.count == 4)
        #expect(shelf.filter { $0.value.index >= 4 }.count == 4)
        // Same four-card width and standard geometry as the seven-card wrap.
        #expect(PillShelfModel.cardWidth(forWidth: Self.floorWell, count: columns) == 98)
        #expect(PillShelfModel.cardWidth(forWidth: Self.defaultWell, count: columns) == 100)
        for well in [Self.floorWell, Self.defaultWell] {
            let width = PillShelfModel.cardWidth(forWidth: well, count: columns)
            #expect(PillShelfModel.cardGeometry(cardWidth: width, showsPercentage: true)
                == PillCardGeometry(pill: .standard, showsCarets: true))
        }
        for well in stride(from: Self.floorWell, through: 1_200, by: 1) {
            let width = PillShelfModel.cardWidth(forWidth: well, count: columns)
            #expect(2 * PillShelfModel.wellPadding + CGFloat(columns) * width
                + CGFloat(columns - 1) * PillShelfModel.spacing <= well, "well \(well)")
        }
    }

    /// In a wrapped menu bar well the travel picks the column and the pointer's row picks
    /// the row, so a pill moves between rows in both directions and the commit reproduces it.
    @Test func aPillDraggedBetweenRowsOfTheMenuBarWellLandsThere() {
        let seven = (0..<7).map { ProviderID("p\($0)") }
        let six = Array(seven.prefix(6))
        let shelf = [seven[6]]
        func drop(_ id: ProviderID, dx: CGFloat, row: Int) -> PillShelfSlot? {
            PillShelfModel.drop(
                for: id, shown: six, notShown: shelf, canonicalOrder: seven,
                translation: dx, pointerInNotShown: false, pitch: pitch, columns: 4, menuBarRow: row)
        }
        // Down: p1 (row 0, column 1) straight down lands in row 1, column 1.
        #expect(drop(six[1], dx: 0, row: 1) == PillShelfSlot(shelf: .menuBar, index: 5))
        #expect(PillShelfModel.commit(for: six[1], shown: six, notShown: shelf,
                                      drop: PillShelfSlot(shelf: .menuBar, index: 5)) == .move(six[1], before: nil))
        // Up and left: p5 (row 1, column 1) lands in row 0, column 0.
        #expect(drop(six[5], dx: -pitch, row: 0) == PillShelfSlot(shelf: .menuBar, index: 0))
        #expect(PillShelfModel.commit(for: six[5], shown: six, notShown: shelf,
                                      drop: PillShelfSlot(shelf: .menuBar, index: 0)) == .move(six[5], before: six[0]))
        // Along row 0 the travel stops at the last column; it never wraps into the next row.
        #expect(drop(six[0], dx: pitch * 9, row: 0) == PillShelfSlot(shelf: .menuBar, index: 3))
        // Row 1 holds only the slots the other five pills leave.
        #expect(drop(six[0], dx: pitch * 9, row: 1) == PillShelfSlot(shelf: .menuBar, index: 5))
        // A row past the last is clamped to it.
        #expect(drop(six[2], dx: 0, row: 3) == PillShelfSlot(shelf: .menuBar, index: 5))

        // A shelf card under a full first row opens a second one.
        let four = Array(seven.prefix(4))
        let rest = Array(seven.suffix(3))
        let opened = PillShelfModel.drop(
            for: rest[0], shown: four, notShown: rest, canonicalOrder: seven,
            translation: 0, pointerInNotShown: false, pitch: pitch, columns: 4, menuBarRow: 1)
        #expect(opened == PillShelfSlot(shelf: .menuBar, index: 4))
        #expect(PillShelfModel.commit(for: rest[0], shown: four, notShown: rest, drop: opened!) == .add(rest[0], before: nil))
        // The well is sized to the pending arrangement, so that new row is inside it.
        let pending = PillShelfModel.slots(
            shown: four, notShown: rest, dragging: rest[0], drop: opened, holdsOrigin: false)
        #expect(PillShelfModel.rowCount(in: .menuBar, slots: pending, columns: 4) == 2)
    }

    /// The pointer's row in a wrapped menu bar well: the well's rows split its height evenly,
    /// and below it (still above the shelf) is the row after the last.
    @Test func theMenuBarRowFollowsThePointer() {
        #expect(PillShelfModel.menuBarRow(pointerY: -20, wellHeight: 200, rows: 2) == 0)
        #expect(PillShelfModel.menuBarRow(pointerY: 99, wellHeight: 200, rows: 2) == 0)
        #expect(PillShelfModel.menuBarRow(pointerY: 100, wellHeight: 200, rows: 2) == 1)
        #expect(PillShelfModel.menuBarRow(pointerY: 205, wellHeight: 200, rows: 2) == 2)
        #expect(PillShelfModel.menuBarRow(pointerY: 50, wellHeight: 100, rows: 1) == 0)
        #expect(PillShelfModel.menuBarRow(pointerY: 104, wellHeight: 100, rows: 1) == 1)
        #expect(PillShelfModel.menuBarRow(pointerY: 50, wellHeight: 0, rows: 1) == 0)
    }

    /// The rubber band in a wrapped well spans columns, not the whole row of pills; one row
    /// keeps the old span from the first pill to the last.
    @Test func theMenuBarTravelSpansTheWellsColumns() {
        let oneRow = PillShelfModel.menuBarTravel(
            origin: PillShelfSlot(shelf: .menuBar, index: 2), others: 5, columns: nil, pitch: pitch)
        #expect(oneRow == -2 * pitch ... 3 * pitch)
        let wrapped = PillShelfModel.menuBarTravel(
            origin: PillShelfSlot(shelf: .menuBar, index: 5), others: 5, columns: 4, pitch: pitch)
        #expect(wrapped == -1 * pitch ... 2 * pitch)
        // Two pills in a four-wide well: the card can only reach the slot after the other.
        let short = PillShelfModel.menuBarTravel(
            origin: PillShelfSlot(shelf: .menuBar, index: 0), others: 1, columns: 4, pitch: pitch)
        #expect(short == 0 ... pitch)
    }

    /// A seventh card dropped onto a full menu bar keeps its shelf slot and commits nothing,
    /// so it slides back. With room, the same drag lands in the row.
    @Test func aSeventhCardDroppedOnAFullMenuBarSlidesBack() {
        let seven = (0..<7).map { ProviderID("p\($0)") }
        let six = Array(seven.prefix(6))
        let shelf = [seven[6]]
        let full = PillShelfModel.drop(
            for: seven[6], shown: six, notShown: shelf, canonicalOrder: seven,
            translation: 0, pointerInNotShown: false, pitch: pitch)
        #expect(full == PillShelfSlot(shelf: .notShown, index: 0))
        #expect(PillShelfModel.commit(for: seven[6], shown: six, notShown: shelf, drop: full!) == .none)
        // A forged drop into the row still writes nothing.
        #expect(PillShelfModel.commit(
            for: seven[6], shown: six, notShown: shelf, drop: PillShelfSlot(shelf: .menuBar, index: 2)) == .none)
        // Cards already in the row still reorder.
        #expect(PillShelfModel.drop(
            for: six[0], shown: six, notShown: shelf, canonicalOrder: seven,
            translation: pitch, pointerInNotShown: false, pitch: pitch) == PillShelfSlot(shelf: .menuBar, index: 1))

        let five = Array(seven.prefix(5))
        let roomy = PillShelfModel.drop(
            for: seven[6], shown: five, notShown: [seven[5], seven[6]], canonicalOrder: seven,
            translation: 0, pointerInNotShown: false, pitch: pitch)
        #expect(roomy?.shelf == .menuBar)
    }

    // MARK: Card geometry (six cards at the window floor)

    /// The well widths at the 720pt floor and the default 800pt window.
    private static let floorWell: CGFloat = 436
    private static let defaultWell: CGFloat = 516

    /// Characterization: every card that already fit its pill keeps today's pill exactly —
    /// 13.5pt numeral, 7pt gap and plate, carets — at both window widths.
    @Test func cardsThatFitTheirPillKeepTheStandardGeometry() {
        let today = PillCardGeometry(pill: .standard, showsCarets: true)
        #expect(MenuBarPillMetrics.standard.numeralSize == 13.5)
        #expect(MenuBarPillMetrics.standard.vesselTextGap == 7)
        #expect(MenuBarPillMetrics.standard.plateHorizontalPadding == 7)
        for count in 1...4 {
            let width = PillShelfModel.cardWidth(forWidth: Self.floorWell, count: count)
            #expect(PillShelfModel.cardGeometry(cardWidth: width, showsPercentage: true) == today)
        }
        for count in 1...5 {
            let width = PillShelfModel.cardWidth(forWidth: Self.defaultWell, count: count)
            #expect(PillShelfModel.cardGeometry(cardWidth: width, showsPercentage: true) == today)
        }
        // Pills only: the bare vessel fits every card at full size, carets included.
        for count in 1...6 {
            for well in [Self.floorWell, Self.defaultWell] {
                let width = PillShelfModel.cardWidth(forWidth: well, count: count)
                let geometry = PillShelfModel.cardGeometry(cardWidth: width, showsPercentage: false)
                #expect(geometry.pill == .standard && geometry.showsCarets)
            }
        }
    }

    /// A card's widest pill ("100%") stays inside the card at every width from the 720pt
    /// floor up, for one to six cards, and the carets show only where they clear it. The
    /// row itself never overlaps: every card sits in its own slot.
    @Test func everyCardHoldsItsWidestPill() {
        for count in 1...6 {
            for well in stride(from: Self.floorWell, through: 1_200, by: 1) {
                let width = PillShelfModel.cardWidth(forWidth: well, count: count)
                #expect(2 * PillShelfModel.wellPadding + CGFloat(count) * width
                    + CGFloat(count - 1) * PillShelfModel.spacing <= well)
                for showsPercentage in [false, true] {
                    let geometry = PillShelfModel.cardGeometry(cardWidth: width, showsPercentage: showsPercentage)
                    let pill = geometry.pill.widestPillWidth(showsPercentage: showsPercentage)
                    #expect(pill <= width, "count \(count) well \(well): \(pill) in \(width)")
                    if geometry.showsCarets {
                        #expect(pill + 2 * PillShelfModel.caretReserve <= width,
                                "count \(count) well \(well): carets collide")
                    }
                }
            }
        }
    }

    /// Six cards: compact with carets at the default window (76pt), compact without them at
    /// the floor (63pt), standard again once the window gives each card 91pt.
    @Test func sixCardsStepDownAtNarrowWindows() {
        let floor = PillShelfModel.cardGeometry(
            cardWidth: PillShelfModel.cardWidth(forWidth: Self.floorWell, count: 6), showsPercentage: true)
        #expect(floor == PillCardGeometry(pill: .compact, showsCarets: false, showsName: false))
        let standard = PillShelfModel.cardGeometry(
            cardWidth: PillShelfModel.cardWidth(forWidth: Self.defaultWell, count: 6), showsPercentage: true)
        #expect(standard == PillCardGeometry(pill: .compact, showsCarets: true))
        #expect(PillShelfModel.cardGeometry(cardWidth: 90, showsPercentage: true).pill == .compact)
        #expect(PillShelfModel.cardGeometry(cardWidth: 91, showsPercentage: true)
            == PillCardGeometry(pill: .standard, showsCarets: true))
        #expect(MenuBarPillMetrics.compact.widestPillWidth(showsPercentage: true) <= PillShelfModel.minimumCardWidth)
    }

    /// The name leaves the header only where it would be a bare ellipsis; every card of up to
    /// five providers, and six at the default window, keeps it.
    @Test func theNameLeavesOnlyTheNarrowestCards() {
        for count in 1...6 {
            for well in [Self.floorWell, Self.defaultWell] {
                let width = PillShelfModel.cardWidth(forWidth: well, count: count)
                let expected = !(count == 6 && well == Self.floorWell)
                #expect(PillShelfModel.cardGeometry(cardWidth: width, showsPercentage: true).showsName == expected)
                #expect(PillShelfModel.cardGeometry(cardWidth: width, showsPercentage: false).showsName == expected)
            }
        }
    }
}

/// The widest-numeral constants are measured, not guessed: the real font's "100%" must round
/// up to them, and no two-digit value may be wider.
@MainActor
struct MenuBarPillMetricsTests {
    @Test func widestNumeralMatchesTheFont() {
        for metrics in [MenuBarPillMetrics.standard, .compact] {
            let font = NSFont.monospacedDigitSystemFont(ofSize: metrics.numeralSize, weight: .medium)
            func width(_ text: String) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
            #expect(width("100%") == metrics.widestNumeralWidth)
            for value in [0, 8, 38, 88, 99] {
                #expect(width("\(value)%") <= metrics.widestNumeralWidth)
            }
        }
    }
}
