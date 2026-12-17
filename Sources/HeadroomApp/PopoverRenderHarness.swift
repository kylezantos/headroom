#if SWIFT_PACKAGE
import HeadroomSharedUI
#endif
import SwiftUI
import AppKit
import HeadroomCore

/// Hidden diagnostic (`--render-popover <dir>`): renders the real `PopoverView` — demo
/// fixture data, the current OS surface, real appearance — to PNGs for every onboarding state ×
/// appearance, headlessly. Exists so popover design changes can be visually reviewed
/// and diffed against the HTML design mockups without posing the live menu bar
/// (`Scripts/capture-demo-screenshots.sh` still covers the marketing hero shots).
@MainActor
enum PopoverRenderHarness {
    static func run(outputDirectory: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let outDir = URL(fileURLWithPath: (outputDirectory as NSString).expandingTildeInPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        Task { @MainActor in
            var failedPaths: [String] = []
            if CommandLine.arguments.contains("--general-only") {
                for dark in [false, true] {
                    for availability in SoftwareUpdatePresentation.Availability.allCases {
                        for compact in [false, true] {
                            let name = "settings-general-\(availability.rawValue)-\(compact ? "compact" : "regular")-\(dark ? "dark" : "light").png"
                            let url = outDir.appendingPathComponent(name)
                            if await renderSettings(
                                pane: .general, percentageMode: .remaining, dark: dark,
                                height: compact ? SettingsView.minimumWindowHeight : nil,
                                width: compact ? SettingsView.minimumWindowWidth : nil,
                                softwareUpdates: RenderSoftwareUpdateController(availability: availability),
                                to: url
                            ) {
                                print("✓ \(url.path)")
                            } else { failedPaths.append(url.path) }
                        }
                    }
                    // B4: the launch-at-login help lines. Needs-approval comes through the
                    // open-time read; a failure only follows a toggle, so it is posed by
                    // applying one against a failing fake.
                    let translocated = URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/ABC/d/Headroom.app")
                    let installed = URL(fileURLWithPath: "/Applications/Headroom.app")
                    let failing = RenderLaunchAtLogin(status: .notRegistered, failsToRegister: true)
                    var failedMove = LaunchAtLoginSwitchState(status: .notRegistered)
                    failedMove.apply(requested: true, control: failing, bundleURL: translocated)
                    var failedRetry = LaunchAtLoginSwitchState(status: .notRegistered)
                    failedRetry.apply(requested: true, control: failing, bundleURL: installed)
                    let poses: [(String, any LaunchAtLoginControlling, LaunchAtLoginSwitchState?)] = [
                        ("needsApproval", RenderLaunchAtLogin(status: .requiresApproval), nil),
                        ("failedMove", failing, failedMove),
                        ("failedRetry", failing, failedRetry),
                    ]
                    for (poseName, control, pose) in poses {
                        let url = outDir.appendingPathComponent("settings-general-launch-\(poseName)-\(dark ? "dark" : "light").png")
                        if await renderSettings(
                            pane: .general, percentageMode: .remaining, dark: dark,
                            launchControl: control, launchAtLoginPose: pose, to: url
                        ) {
                            print("✓ \(url.path)")
                        } else { failedPaths.append(url.path) }
                    }
                }
                for path in failedPaths { print("✗ Failed to render \(path)") }
                exit(failedPaths.isEmpty ? 0 : 1)
            }
            // DV-U5: render-only fixtures; no new launch/demo scenario or live client access.
            if CommandLine.arguments.contains("--devin-only") {
                for dark in [false, true] {
                    for noQuota in [false, true] {
                        for layout in [AccountLayout.standard, .compact] {
                            let url = outDir.appendingPathComponent(
                                "devin-\(noQuota ? "no-quota" : "live")-\(layout.rawValue)-\(dark ? "dark" : "light").png")
                            if await renderDevin(noQuota: noQuota, layout: layout, dark: dark, to: url) {
                                print("✓ \(url.path)")
                            } else { failedPaths.append(url.path) }
                        }
                    }
                }
                for path in failedPaths { print("✗ Failed to render \(path)") }
                exit(failedPaths.isEmpty ? 0 : 1)
            }
            // Mirror R25: every mirrored state for the design pass, headless.
            if CommandLine.arguments.contains("--mirrored-only") {
                failedPaths = await renderMirrorReview(to: outDir)
                for path in failedPaths { print("✗ Failed to render \(path)") }
                exit(failedPaths.isEmpty ? 0 : 1)
            }
            if CommandLine.arguments.contains("--loading-only") {
                do {
                    try await PopoverLoadingRenderHarness.run(to: outDir)
                    exit(0)
                } catch {
                    print("✗ Loading capture checkpoint failed: \(error)")
                    exit(1)
                }
            }
            // Show the full Appearance pane so its lower account-layout choices can be
            // inspected without driving the user's Settings window or scrolling it.
            if CommandLine.arguments.contains("--appearance-only") {
                for dark in [false, true] {
                    for width in [SettingsView.minimumWindowWidth, SettingsView.windowWidth] {
                        let url = outDir.appendingPathComponent("settings-appearance-\(Int(width))-\(dark ? "dark" : "light").png")
                        if await renderSettings(
                            pane: .appearance, percentageMode: .remaining, dark: dark,
                            height: 1800, width: width, to: url
                        ) {
                            print("✓ \(url.path)")
                        } else { failedPaths.append(url.path) }
                    }
                }
                for path in failedPaths { print("✗ Failed to render \(path)") }
                exit(failedPaths.isEmpty ? 0 : 1)
            }
            // Focused, offscreen acceptance for the arranger at the normal and minimum
            // window sizes, including both width treatments and the automatic entry state.
            if CommandLine.arguments.contains("--menu-bar-only") {
                for dark in [false, true] {
                    for showsPercentage in [false, true] {
                        for compactWindow in [false, true] {
                            let name = "settings-menuBar-\(showsPercentage ? "percentages" : "pills")-\(compactWindow ? "compact" : "regular")-\(dark ? "dark" : "light").png"
                            let url = outDir.appendingPathComponent(name)
                            if await renderSettings(
                                pane: .menuBar, percentageMode: .remaining, dark: dark,
                                height: compactWindow ? 632 : nil,
                                width: compactWindow ? 720 : nil,
                                menuBarPercentages: showsPercentage, to: url
                            ) {
                                print("✓ \(url.path)")
                            } else { failedPaths.append(url.path) }
                        }
                    }
                    let url = outDir.appendingPathComponent("settings-menuBar-auto-\(dark ? "dark" : "light").png")
                    if await renderSettings(pane: .menuBar, percentageMode: .remaining, dark: dark, to: url) {
                        print("✓ \(url.path)")
                    } else { failedPaths.append(url.path) }
                    // PS1: the shelf with a switched-on provider and a switched-off one.
                    let shelfURL = outDir.appendingPathComponent("settings-menuBar-shelf-\(dark ? "dark" : "light").png")
                    if await renderSettings(
                        pane: .menuBar, percentageMode: .remaining, dark: dark,
                        menuBarPercentages: true, menuBarShelf: true, to: shelfURL
                    ) {
                        print("✓ \(shelfURL.path)")
                    } else { failedPaths.append(shelfURL.path) }
                    // Every pill at "100%", the widest value a card holds, at the window floor
                    // and the default width.
                    for compactWindow in [false, true] {
                        let fullURL = outDir.appendingPathComponent(
                            "settings-menuBar-full-\(compactWindow ? "compact" : "regular")-\(dark ? "dark" : "light").png"
                        )
                        if await renderSettings(
                            pane: .menuBar, percentageMode: .remaining, dark: dark,
                            height: compactWindow ? 632 : nil,
                            width: compactWindow ? 720 : nil,
                            menuBarPercentages: true, menuBarFullValues: true, to: fullURL
                        ) {
                            print("✓ \(fullURL.path)")
                        } else { failedPaths.append(fullURL.path) }
                    }
                }
                for path in failedPaths { print("✗ Failed to render \(path)") }
                exit(failedPaths.isEmpty ? 0 : 1)
            }
            // Focused, offscreen acceptance for the widget preview at the default and minimum
            // window widths, plus a wide window where the tiles reach true size.
            if CommandLine.arguments.contains("--widgets-only") {
                for dark in [false, true] {
                    for (suffix, width) in [("regular", nil), ("compact", 720), ("wide", 1100)] as [(String, CGFloat?)] {
                        let url = outDir.appendingPathComponent("settings-widgets-\(suffix)-\(dark ? "dark" : "light").png")
                        if await renderSettings(
                            pane: .widgets, percentageMode: .remaining, dark: dark,
                            height: 900, width: width, to: url
                        ) {
                            print("✓ \(url.path)")
                        } else { failedPaths.append(url.path) }
                    }
                }
                for path in failedPaths { print("✗ Failed to render \(path)") }
                exit(failedPaths.isEmpty ? 0 : 1)
            }
            // U8 (popover account layout plan): one popover scenario in both appearances, so a
            // multi-20 or multi-7 check doesn't wait on every other capture.
            if let name = renderScenarioArgument() {
                // U12 (provider order): `--render-scenario reordered` poses the six-providers
                // fixture in the order given by `--reorder a,b,c`, so the popover draws the seeded
                // provider order deterministically (PO1/PO2/PO8/PO9/PO10). It is a harness alias,
                // not a `MultiAccountScenario` case, so no exhaustive switch outside this file
                // changes; the `--reorder` seed below also applies to other multi-account scenarios.
                let isReordered = name == "reordered"
                let scenario: MultiAccountScenario? = isReordered ? .sixProviders : MultiAccountScenario(rawValue: name)
                let state = isReordered ? nil : State(rawValue: name)
                if scenario == nil, state == nil {
                    let valid = ["reordered"] + State.allCases.map(\.rawValue)
                        + MultiAccountScenario.allCases.map(\.rawValue)
                    FileHandle.standardError.write(Data("✗ Unknown --render-scenario '\(name)'. Valid: \(valid.joined(separator: ", "))\n".utf8))
                    exit(2)
                }
                for dark in [false, true] {
                    let url = outDir.appendingPathComponent("popover-\(name)-\(dark ? "dark" : "light").png")
                    let ok = if let scenario {
                        await renderMulti(scenario: scenario, dark: dark, to: url)
                    } else {
                        await render(state: state ?? .connected, percentageMode: .remaining, dark: dark, to: url)
                    }
                    if ok { print("✓ \(url.path)") } else { failedPaths.append(url.path) }
                    if isReordered {
                        let settingsURL = outDir.appendingPathComponent("settings-accounts-reordered-\(dark ? "dark" : "light").png")
                        if await renderSettings(pane: .accounts, percentageMode: .remaining, dark: dark,
                            multiAccount: true, providerScenario: .sixProviders, to: settingsURL) {
                            print("✓ \(settingsURL.path)")
                        } else { failedPaths.append(settingsURL.path) }
                    }
                }
                for path in failedPaths { print("✗ Failed to render \(path)") }
                exit(failedPaths.isEmpty ? 0 : 1)
            }
            for state in State.allCases {
                let modes: [UsagePercentageMode] = state == .connected ? UsagePercentageMode.allCases : [.remaining]
                for mode in modes {
                    for dark in [false, true] {
                        let modeSuffix = mode == .used ? "-used" : ""
                        let name = "popover-\(state.rawValue)\(modeSuffix)-\(dark ? "dark" : "light").png"
                        let url = outDir.appendingPathComponent(name)
                        if await render(state: state, percentageMode: mode, dark: dark, to: url) {
                            print("✓ \(url.path)")
                        } else {
                            failedPaths.append(url.path)
                        }
                    }
                }
            }
            for scenario in MultiAccountScenario.allCases {
                for dark in [false, true] {
                    let name = "popover-\(scenario.rawValue)-\(dark ? "dark" : "light").png"
                    let url = outDir.appendingPathComponent(name)
                    if await renderMulti(scenario: scenario, dark: dark, to: url) {
                        print("✓ \(url.path)")
                    } else {
                        failedPaths.append(url.path)
                    }
                }
            }
            // KTD10: one capture per sidebar pane and appearance at the fixed frame. The
            // Used variant only matters where Percentages lives now (Appearance).
            for pane in SettingsPane.allCases {
                let modes: [UsagePercentageMode] = pane == .appearance ? UsagePercentageMode.allCases : [.remaining]
                for mode in modes {
                    for dark in [false, true] {
                        let modeSuffix = mode == .used ? "-used" : ""
                        let name = "settings-\(pane.rawValue)\(modeSuffix)-\(dark ? "dark" : "light").png"
                        let url = outDir.appendingPathComponent(name)
                        if await renderSettings(pane: pane, percentageMode: mode, dark: dark, to: url) {
                            print("✓ \(url.path)")
                        } else {
                            failedPaths.append(url.path)
                        }
                    }
                }
            }
            // U6: the Notifications pane's other states beside the default capture above —
            // permission denied (R18), and switched on with custom rules (R4–R9), also at
            // the 720pt minimum width so a wrapping rule row shows up.
            let notificationStates: [(suffix: String, state: NotificationsRenderState, width: CGFloat?)] = [
                ("denied", .denied, nil),
                ("custom", .custom, nil),
                ("custom-compact", .custom, SettingsView.minimumWindowWidth),
            ]
            for (suffix, state, width) in notificationStates {
                for dark in [false, true] {
                    let url = outDir.appendingPathComponent("settings-notifications-\(suffix)-\(dark ? "dark" : "light").png")
                    if await renderSettings(
                        pane: .notifications, percentageMode: .remaining, dark: dark,
                        width: width, notifications: state, to: url
                    ) {
                        print("✓ \(url.path)")
                    } else {
                        failedPaths.append(url.path)
                    }
                }
            }
            for dark in [false, true] {
                let name = "settings-accounts-multi-\(dark ? "dark" : "light").png"
                let url = outDir.appendingPathComponent(name)
                if await renderSettings(
                    pane: .accounts,
                    percentageMode: .remaining,
                    dark: dark,
                    multiAccount: true,
                    // Taller than the shipping window so the whole multi-account list lands
                    // in the capture instead of being cropped at `windowHeight`.
                    height: 1500,
                    to: url
                ) {
                    print("✓ \(url.path)")
                } else {
                    failedPaths.append(url.path)
                }
            }
            let heroURL = outDir.appendingPathComponent("hero-popover-dark.png")
            if await renderHero(to: heroURL) {
                print("✓ \(heroURL.path)")
            } else {
                failedPaths.append(heroURL.path)
            }
            for path in failedPaths {
                FileHandle.standardError.write(Data("✗ Failed to render \(path)\n".utf8))
            }
            exit(failedPaths.isEmpty ? 0 : 1)
        }
        app.run()
    }

    /// U6: which Notifications pane state a Settings capture shows. Scripted, never the
    /// real client (KTD9): the default is undecided permission, the first-open state.
    enum NotificationsRenderState {
        case firstOpen
        case denied
        case custom

        var client: ScriptedNotificationClient {
            switch self {
            case .firstOpen: ScriptedNotificationClient(status: .notDetermined)
            case .denied: ScriptedNotificationClient(status: .denied)
            case .custom: ScriptedNotificationClient(status: .authorized)
            }
        }
    }

    /// `--render-scenario <name>`: a `MultiAccountScenario` or onboarding `State` raw value.
    private static func renderScenarioArgument(arguments: [String] = CommandLine.arguments) -> String? {
        guard let index = arguments.firstIndex(of: "--render-scenario"),
              arguments.indices.contains(index + 1)
        else { return nil }
        return arguments[index + 1]
    }

    enum State: String, CaseIterable {
        case connect, waiting, connected
        case codexConnect, codexReconnect, codexWaiting, codexConnected
        case dualWaiting
    }

    /// Scenario set + fixture builders now live on `DemoFixture` (demo mode, Jul 2026) so the
    /// live `--demo <scenario>` launch mode and this offscreen harness share one source of
    /// truth. These aliases keep the harness call sites (and its byte-identical output) intact.
    typealias MultiAccountScenario = DemoFixture.MultiAccountScenario

    private static func multiFixture(for scenario: MultiAccountScenario) -> DemoFixture.MultiAccountFixture {
        DemoFixture.multiFixture(for: scenario)
    }

    /// The fixture's accounts and providers for a popover capture. `multi-20`'s Claude and
    /// Grok rows simulate a 4s probe for the live duty-cycle gate (R15); a user refresh
    /// drains each lane one probe at a time, so 20 × 4s would keep cards as placeholders
    /// for over a minute. The capture shows the settled envelope instead, built the way
    /// `UIBenchHarness.makeStore` builds its `multi20`.
    private static func popoverPairs(for scenario: MultiAccountScenario) -> [(account: ProviderAccount, provider: any UsageProvider)] {
        guard scenario == .envelope else {
            let fixture = multiFixture(for: scenario)
            return Array(zip(fixture.accounts, fixture.providers))
        }
        return DemoFixture.settledEnvelopePairs()
    }

    /// U8: waits for the refresh `refreshNow()` started to finish and its "Refreshing…" hold
    /// to clear, bounded so a scenario that never settles still captures.
    private static func awaitSettledRefresh(_ store: UsageStore, timeout: Duration = .seconds(20)) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while store.lastFullRefreshCompletedAt == nil || store.isRefreshing {
            guard clock.now < deadline else {
                FileHandle.standardError.write(Data("! refresh did not settle within \(timeout); capturing anyway\n".utf8))
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func renderMulti(
        scenario: MultiAccountScenario, dark: Bool, layout: AccountLayout? = nil, to url: URL
    ) async -> Bool {
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        ClaudeSetupSession.openedSetupAt = nil
        CodexSetupSession.openedSetupAt = nil
        let store = multiStore(for: scenario)
        if let layout { store.setAccountLayout(layout) }
        applyReorderSeed(to: store)
        // A mirroring store reads nothing locally, so there is no refresh to settle.
        if !store.isMirroring {
            store.refreshNow()
            try? await Task.sleep(for: .milliseconds(700))
            await awaitSettledRefresh(store)
        }
        return await snapshotPopover(store: store, dark: dark, to: url)
    }

    /// The store a multi-account capture draws, set up the way `AppComposition.demoMultiAccountStore`
    /// does: every provider in the scenario gets its subscription surface (Grok and Cursor default
    /// OFF for upgrade safety, so they would otherwise never draw), and the scenario's spend
    /// providers are wired with their API surfaces enabled, so `spend-states`' xAI and Cursor rows
    /// reach the card.
    static func multiStore(for scenario: MultiAccountScenario) -> UsageStore {
        let pairs = popoverPairs(for: scenario)
        let preferences = renderPreferences(mode: .remaining)
        AppComposition.demoSeedColab(preferences, scenario: scenario)
        for providerID in Set(pairs.map(\.account.providerID)) {
            if let surface = UsageSurface.subscription(for: providerID) {
                preferences.setSurfaceEnabled(true, for: surface)
            }
        }
        let spendProviders = AppComposition.demoSpendProviders(for: scenario)
        for provider in spendProviders {
            if let surface = UsageSurface.api(for: provider.id) {
                preferences.setSurfaceEnabled(true, for: surface)
            }
        }
        let store = UsageStore(
            providers: pairs.map(\.provider),
            apiSpendProviders: spendProviders,
            preferences: preferences,
            // U12: a seeded `--reorder` lives only in memory for the render, never in the
            // isolated render suite or the user's defaults (demo persistence isolation).
            persistsProviderOrder: false,
            accounts: pairs.map(\.account),
            // Default-login U11: the fixture's in-memory records (`remembered` poses its
            // remembered rows from them); never the user's `defaultLoginRecords.v1`.
            defaultLoginRecords: multiFixture(for: scenario).makeDefaultLoginRecordStore()
        )
        // Mirror KTD13: the mirrored scenarios pose mirror mode through the seam.
        DemoFixture.mirrorPose(for: scenario)?.apply(to: store)
        return store
    }

    /// U12: the provider order posed by `--reorder claude,codex,…`, empty when the flag is
    /// absent (so every other scenario and the no-arg sweep are unaffected). Only CommandLine
    /// arguments are read — no defaults, network, providers or services.
    static func reorderSeed(arguments: [String] = CommandLine.arguments) -> [ProviderID] {
        guard let index = arguments.firstIndex(of: "--reorder"),
              arguments.indices.contains(index + 1) else { return [] }
        return arguments[index + 1]
            .split(separator: ",")
            .map { ProviderID(String($0).trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.raw.isEmpty }
    }

    /// Applies `reorderSeed` by moving each named provider to the end in turn, which makes the
    /// store's saved registered order equal the seed (PO8B append semantics). The store does not
    /// persist its order, so nothing is written anywhere.
    static func applyReorderSeed(to store: UsageStore) {
        for id in reorderSeed() { store.moveProvider(id, before: nil) }
    }

    private static func renderDevin(noQuota: Bool, layout: AccountLayout, dark: Bool, to url: URL) async -> Bool {
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let preferences = renderPreferences(mode: .remaining)
        preferences.accountLayout = layout
        preferences.setSurfaceEnabled(true, for: .devinSubscription)
        let anchor = Date()
        let capture: DevinCaptureResult
        if noQuota {
            capture = .noQuotaData(authPlanLabel: nil, email: nil)
        } else {
            // Sanitized 3000.17.16 Free panel from U1; no identity or balance.
            let panel = """
            Usage
            Daily 0% used · resets in 14h 39m
            Weekly 0% used · resets in 1d 14h
            No usage yet in this session.
            """
            guard case .usage(let parsed) = DevinUsageParser.parse(panel, now: anchor) else {
                preconditionFailure("Invalid Devin render fixture")
            }
            capture = .usage(parsed, authPlanLabel: "Free", email: nil)
        }
        let store = UsageStore(
            providers: [DevinProvider(source: CapturedDevinUsageSource(capture: capture), home: .builtIn, now: { anchor })],
            preferences: preferences, accountStorage: DemoAccountStorage(), now: { anchor })
        store.refreshNow()
        await awaitSettledRefresh(store)
        return await snapshotPopover(store: store, dark: dark, to: url)
    }

    private static func render(state: State, percentageMode: UsagePercentageMode, dark: Bool, to url: URL) async -> Bool {
        // App-wide appearance, not just window-level: SwiftUI's semantic styles
        // (.primary/.secondary/.quaternary) resolve against the app's effective
        // appearance in this offscreen path, so a window-only override leaves
        // light-mode ink in dark renders.
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // Provider-scoped flags drive each Connect → Waiting → Connected flow.
        ClaudeSetupSession.openedSetupAt = switch state {
        case .waiting, .connected, .dualWaiting: Date()
        default: nil
        }
        CodexSetupSession.openedSetupAt = switch state {
        case .codexWaiting, .codexConnected, .dualWaiting: Date()
        default: nil
        }

        let preferences = renderPreferences(mode: percentageMode)
        let store = UsageStore(
            providers: [
                DemoUsageProvider(id: .claude, displayName: "Claude", snapshot: claudeSnapshot(for: state)),
                DemoUsageProvider(id: .codex, displayName: "Codex", snapshot: codexSnapshot(for: state)),
            ],
            apiSpendProviders: spendProviders(for: state),
            preferences: preferences
        )
        store.refreshNow()
        // Demo providers resolve instantly; give the cycle + entrance animation a beat.
        try? await Task.sleep(for: .milliseconds(700))
        return await snapshotPopover(store: store, dark: dark, to: url)
    }

    /// Shared popover capture: hosts the real `PopoverView` over the desk backdrop,
    /// sizes to fit, and snapshots the compositor output.
    ///
    /// U8 (popover account layout plan): the canvas is the popover's own width plus the 24pt
    /// desk margin — 432 for one column, 798 for two — not a fixed 432. The column plan is
    /// made from measured heights and lands a main-queue turn after the first layout, so the
    /// window is refitted once it has.
    private static func snapshotPopover(store: UsageStore, dark: Bool, to url: URL) async -> Bool {
        let root = PopoverView(store: store, onOpenSettings: {})
            .padding(24)
            .background {
                // Desk backdrop so the system surface has something to sample (mirrors the mockup).
                LinearGradient(
                    colors: dark
                        ? [Color(red: 0.137, green: 0.137, blue: 0.169), Color(red: 0.078, green: 0.078, blue: 0.102)]
                        : [Color(red: 0.843, green: 0.827, blue: 0.800), Color(red: 0.725, green: 0.702, blue: 0.663)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            // Direct environment override (not the scene-level `preferredColorScheme`
            // preference) so semantic styles resolve for the right scheme in this
            // offscreen hosting context.
            .environment(\.colorScheme, dark ? .dark : .light)

        let hosting = NSHostingView(rootView: root)
        hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        hosting.frame = NSRect(x: 0, y: 0, width: 432, height: 10)
        hosting.frame = NSRect(origin: .zero, size: canvasSize(hosting.fittingSize))

        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.isOpaque = true
        // Kyle (2026-09-10): the harness must never show on screen. A borderless window at
        // the origin flashed in the bottom-left corner of the desktop on every render.
        // Parking it off-screen is not an option — `screencapture -l` returns a fully
        // transparent image for a window outside every display — so it stays on screen but
        // *below the wallpaper*: the window server composites and captures it, nobody sees
        // it, and Mission Control / Spaces leave it alone.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        keepOnOneDisplay(window)
        window.orderFrontRegardless()
        window.displayIfNeeded()
        await settle(hosting, in: window)
        if refit(hosting, in: window) { await settle(hosting, in: window) }
        // Let the staged meter arrival (M9A beat, then `arrivalSpring`) land before
        // snapshotting, or numerals are caught mid-roll. AR1 lengthened both; 650ms covers the
        // critically damped spring's visible settle.
        try? await Task.sleep(for: HeadroomMotion.arrivalDelay + .milliseconds(650))
        if refit(hosting, in: window) { await settle(hosting, in: window) }

        // Capture the compositor's actual output (correct dynamic-color resolution and
        // the real OS-selected surface) via `screencapture -l`. The offscreen `cacheDisplay` path
        // resolves semantic text colors against the wrong appearance, so it's only the
        // fallback when screen capture is unavailable (no Screen Recording permission).
        // A window grows from its top-left corner, so one opened at the screen's bottom edge
        // grows off it, and `screencapture -l` returns nothing for the part below the display:
        // every capture taller than the first 200pt canvas came out blank past it.
        if let screen = window.screen ?? NSScreen.main, window.frame.minY < screen.frame.minY {
            window.setFrameOrigin(NSPoint(x: window.frame.minX, y: screen.frame.minY))
            await settle(hosting, in: window)
        }
        let captured = capture(window: window, to: url)
        window.orderOut(nil)
        return captured
    }

    /// The capture canvas for a fitted popover: its own width, and at least 200pt tall as before.
    private static func canvasSize(_ fitting: NSSize) -> NSSize {
        NSSize(width: max(fitting.width, 1), height: max(fitting.height, 200))
    }

    /// A few main-queue turns, laid out and drawn each time, so height reports and the column
    /// replan they complete (`PopoverPlanModel`, next main turn) can land.
    private static func settle(_ hosting: NSView, in window: NSWindow, turns: Int = 12) async {
        for _ in 0..<turns {
            try? await Task.sleep(for: .milliseconds(10))
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
    }

    /// Resizes window and hosting view to the popover's current fitting size, as
    /// `MenuBarExtra` grows its window when the shell widens to two columns. False when the
    /// size already matched.
    private static func refit(_ hosting: NSView, in window: NSWindow) -> Bool {
        let size = canvasSize(hosting.fittingSize)
        guard size != hosting.frame.size else { return false }
        window.setContentSize(size)
        keepOnOneDisplay(window)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return true
    }

    /// `screencapture -l` leaves blank whatever part of a window lies outside every display.
    /// The global origin is not inside a display on every arrangement (a second display set
    /// higher than the main one put only the window's top 200pt on screen), so the window
    /// is pinned to the top-left of the tallest display.
    private static func keepOnOneDisplay(_ window: NSWindow) {
        guard let screen = NSScreen.screens.max(by: { $0.frame.height < $1.frame.height }) else { return }
        window.setFrameOrigin(NSPoint(x: screen.frame.minX, y: screen.frame.maxY - window.frame.height))
    }

    /// Marketing hero for headroom.zantos.co (U4): the connected, dark popover with the
    /// API Spend section, rendered via `ImageRenderer` at 3× with a transparent
    /// background (rounded corners live in the PNG alpha) — no Screen Recording
    /// permission needed, unlike the compositor `screencapture` path above. Forces the
    /// solid surface branch (reduce-transparency), because `ImageRenderer` can't
    /// rasterize the live Liquid Glass material; the resulting flat shell + tiles match
    /// the design artboard (OQ1 resolved to the solid shell — see the plan).
    @MainActor
    private static func renderHero(to url: URL) async -> Bool {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        // Steady connected state: clear any setup-session flags the diagnostic render loop
        // left set, so the transient "✓ Connected" payoff chip doesn't appear (the design
        // artboard shows plain provider headers).
        ClaudeSetupSession.openedSetupAt = nil
        CodexSetupSession.openedSetupAt = nil
        let preferences = renderPreferences(mode: .remaining)
        let store = UsageStore(
            providers: [
                DemoUsageProvider(id: .claude, displayName: "Claude", snapshot: DemoFixture.claudeSnapshot),
                DemoUsageProvider(id: .codex, displayName: "Codex", snapshot: DemoFixture.codexSnapshot),
            ],
            apiSpendProviders: [
                DemoSpendProvider(id: .claude, displayName: "Anthropic API", snapshot: DemoFixture.anthropicSpend),
                DemoSpendProvider(id: .codex, displayName: "OpenAI API", snapshot: DemoFixture.openAISpend),
            ],
            preferences: preferences
        )
        store.refreshNow()
        try? await Task.sleep(for: .milliseconds(400))

        let root = PopoverView(
            store: store,
            onOpenSettings: {},
            forceSolidSurface: true,
            // Must fit the whole locked scenario: Claude (3 windows) + Codex (2 windows)
            // + both API Spend rows. At 410 the second spend row clipped under the footer
            // once Codex's restored 5-hour window pushed the stack down.
            // Sized to the locked scenario: Claude (3 windows) + Codex (2 windows) + both
            // API Spend rows. 410 clipped the second spend row once Codex's 5-hour window
            // was restored, and 444 left it fading under the scroll mask. 482 reproduces
            // the approved v3 geometry exactly (384x609pt). Retune if the scenario changes.
            forcedCardsHeight: 482
        )
            .environment(\.colorScheme, .dark)
            .focusEffectDisabled()
            // The popover's `WindowAccessor` background NSView renders as the system accent
            // under ImageRenderer, filling the rounded-corner cutouts with an opaque fringe.
            // Clip the whole export to the surface shape so those cutouts stay transparent.
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

        // Host the view for one layout cycle. `ImageRenderer` does not mount ScrollView
        // content, so even a fixed height can produce a shell with no cards. A transparent
        // hosting view exercises the same mounted layout path as the 32 review captures
        // while retaining a permission-free bitmap export.
        let hosting = NSHostingView(rootView: root)
        hosting.appearance = NSAppearance(named: .darkAqua)
        hosting.frame = NSRect(x: 0, y: 0, width: 384, height: 760)
        let fitting = hosting.fittingSize
        hosting.frame.size.height = max(fitting.height, 200)
        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = hosting.appearance
        window.contentView = hosting
        // Kyle (2026-09-10): the harness must never show on screen. A borderless window at
        // the origin flashed in the bottom-left corner of the desktop on every render.
        // Parking it off-screen is not an option — `screencapture -l` returns a fully
        // transparent image for a window outside every display — so it stays on screen but
        // *below the wallpaper*: the window server composites and captures it, nobody sees
        // it, and Mission Control / Spaces leave it alone.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.orderFrontRegardless()
        window.displayIfNeeded()
        try? await Task.sleep(for: .milliseconds(500))

        guard let representation = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            window.orderOut(nil)
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: representation)
        let pngData = representation.representation(using: .png, properties: [:])
        window.orderOut(nil)
        guard let data = pngData, data.count > 10_000 else { return false }
        do {
            try data.write(to: url)
            return true
        } catch {
            return false
        }
    }

    private static func captureWindow(number: Int, to url: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-o", "-x", "-l", String(number), url.path]
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return false
        }
        guard process.terminationStatus == 0,
              let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int,
              size > 10_000 else {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        return true
    }

    /// One capture per sidebar pane, demo store, at the shipping
    /// `SettingsView.windowWidth` × `SettingsView.windowHeight` — verifies the
    /// shared type hierarchy (15pt tile heads / 13pt controls / 11pt fine print) and the
    /// all-tiles material system across both windows. `height` overrides the frame for the
    /// multi-account capture, which needs a taller canvas so the full account list is
    /// visible instead of cropped at the pane height.
    private static func renderSettings(
        pane: SettingsPane,
        percentageMode: UsagePercentageMode,
        dark: Bool,
        multiAccount: Bool = false,
        providerScenario: MultiAccountScenario? = nil,
        height heightOverride: CGFloat? = nil,
        width widthOverride: CGFloat? = nil,
        menuBarPercentages: Bool? = nil,
        menuBarShelf: Bool = false,
        menuBarFullValues: Bool = false,
        notifications: NotificationsRenderState = .firstOpen,
        mirrorScenario: MultiAccountScenario? = nil,
        softwareUpdates: SoftwareUpdateControlling = DisabledSoftwareUpdateController(),
        launchControl: any LaunchAtLoginControlling = RenderLaunchAtLogin(status: .notRegistered),
        launchAtLoginPose: LaunchAtLoginSwitchState? = nil,
        to url: URL
    ) async -> Bool {
        // L9A retired the per-pane window heights; the harness captures every pane at
        // the shipping default frame unless a caller asks for a taller canvas.
        let height = heightOverride ?? SettingsView.windowHeight
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let preferences = renderPreferences(mode: percentageMode)
        // The window opens on the persisted pane (R4), so selecting it here is how the
        // harness chooses which detail column to capture without a view-side hook.
        preferences.settingsPane = pane
        if pane == .menuBar {
            preferences.setSurfaceEnabled(true, for: .grokSubscription)
            preferences.setSurfaceEnabled(true, for: .cursorSubscription)
            preferences.setSurfaceEnabled(true, for: .copilotSubscription)
            preferences.setSurfaceEnabled(true, for: .opencodeSubscription)
            preferences.setSurfaceEnabled(true, for: .antigravitySubscription)
            preferences.setSurfaceEnabled(true, for: .devinSubscription)
            if let menuBarPercentages {
                preferences.showMenuBarPercentage = menuBarPercentages
                preferences.menuBarFillSource = .providers(Set(DemoFixture.registeredProviderOrder))
            }
            if menuBarShelf {
                preferences.menuBarFillSource = .providers([.claude, .codex])
                preferences.setSurfaceEnabled(false, for: .grokSubscription)
            }
        }
        if pane == .appearance {
            // Colab refill plan U3: In-App Display offers its Antigravity switches only while
            // Antigravity is tracked, so the Appearance capture tracks it with the Colab switch
            // on and a billing day, and the billing-day field and both row switches show.
            preferences.setSurfaceEnabled(true, for: .antigravitySubscription)
            preferences.showsAntigravityColabCredits = true
            preferences.setAntigravityColabBillingDay(DemoFixture.antigravityColabBillingDay, for: .primary)
        }
        if notifications == .custom {
            // The mockup's "Customised" state: both switches on, three rules, 5-hour ticked.
            preferences.useItUpRemindersEnabled = true
            preferences.bankedResetNotificationsEnabled = true
            preferences.reminderRules = [
                ReminderRule(amount: 2, unit: .days, threshold: 70),
                ReminderRule(amount: 1, unit: .days, threshold: 50),
                // 100, not the mockup's 15, so the widest threshold proves the field fits it.
                ReminderRule(amount: 3, unit: .hours, threshold: 100),
            ]
            preferences.reminderScope = [.weekly, .billingPeriod, .fiveHour]
        }
        let store: UsageStore
        if let mirrorScenario {
            let fixture = multiFixture(for: mirrorScenario)
            store = UsageStore(
                providers: fixture.providers, preferences: preferences, persistsProviderOrder: false,
                accounts: fixture.accounts, defaultLoginRecords: fixture.makeDefaultLoginRecordStore())
            DemoFixture.mirrorPose(for: mirrorScenario)?.apply(to: store)
        } else if multiAccount {
            let fixture = multiFixture(for: providerScenario ?? .multiMixed)
            // A live registry + factory so account management renders enabled (the real
            // app always has both); seeded with the fixture accounts. The registry MUST
            // live in its own suite — seeding .standard would clobber the user's real
            // account catalog (code-review finding) — so a nil suite skips seeding.
            let registry = UserDefaults(suiteName: "co.zantos.headroom.render.accounts.\(UUID().uuidString)")
                .map { AccountRegistry(defaults: $0) }
            registry?.seed(fixture.accounts)
            var factory: (@MainActor (ProviderAccount) -> any UsageProvider)?
            if registry != nil {
                factory = { account in
                    DemoUsageProvider(
                        id: account.providerID,
                        displayName: account.providerID.displayName,
                        snapshot: .pending(for: account.providerID),
                        accountID: account.id
                    )
                }
            }
            store = UsageStore(
                providers: fixture.providers,
                apiSpendProviders: [
                    DemoSpendProvider(id: .claude, displayName: "Anthropic API", snapshot: DemoFixture.anthropicSpend),
                    DemoSpendProvider(id: .codex, displayName: "OpenAI API", snapshot: DemoFixture.openAISpend),
                ],
                preferences: preferences, persistsProviderOrder: false,
                accounts: fixture.accounts,
                accountRegistry: registry,
                providerFactory: factory
            )
            store.refreshNow()
            try? await Task.sleep(for: .milliseconds(300))
        } else {
            // A fresh, untouched week reads "100%" left: the widest value a pill card holds.
            func snapshot(_ id: ProviderID, _ fixture: UsageSnapshot) -> UsageSnapshot {
                guard menuBarFullValues else { return fixture }
                return UsageSnapshot(
                    providerID: id,
                    windows: [UsageWindow(kind: .weekly, utilization: 0,
                                          resetsAt: Date().addingTimeInterval(6 * 86_400), resetLabel: "Resets in 6d")],
                    planLabel: nil,
                    capturedAt: Date().addingTimeInterval(-60),
                    freshness: .live
                )
            }
            store = UsageStore(
                providers: [
                    DemoUsageProvider(id: .claude, displayName: "Claude", snapshot: snapshot(.claude, DemoFixture.claudeSnapshot)),
                    DemoUsageProvider(id: .codex, displayName: "Codex", snapshot: snapshot(.codex, DemoFixture.codexSnapshot)),
                ] + (pane == .appearance ? [
                    DemoUsageProvider(id: .antigravity, displayName: "Antigravity",
                                      snapshot: DemoFixture.antigravityColabSnapshot()),
                ] : []) + (pane == .menuBar ? [
                    DemoUsageProvider(id: .grok, displayName: "Grok", snapshot: snapshot(.grok, DemoFixture.grokSnapshot)),
                    DemoUsageProvider(id: .cursor, displayName: "Cursor", snapshot: snapshot(.cursor, DemoFixture.cursorSnapshot)),
                    DemoUsageProvider(id: .antigravity, displayName: "Antigravity", snapshot: snapshot(.antigravity, DemoFixture.antigravitySnapshot)),
                    DemoUsageProvider(id: .copilot, displayName: "Copilot", snapshot: snapshot(.copilot, DemoFixture.copilotSnapshot)),
                    DemoUsageProvider(id: .opencode, displayName: "OpenCode", snapshot: snapshot(.opencode, DemoFixture.opencodeSnapshot)),
                    DemoUsageProvider(id: .devin, displayName: "Devin", snapshot: snapshot(.devin, DemoFixture.devinSnapshot)),
                ] : []),
                apiSpendProviders: [
                    DemoSpendProvider(id: .claude, displayName: "Anthropic API", snapshot: DemoFixture.anthropicSpend),
                    DemoSpendProvider(id: .codex, displayName: "OpenAI API", snapshot: DemoFixture.openAISpend),
                ],
                preferences: preferences, persistsProviderOrder: false
            )
        }
        if pane == .menuBar { await store.refreshAll() }
        applyReorderSeed(to: store)
        let width = widthOverride ?? SettingsView.windowWidth
        let root = SettingsView(
            store: store,
            appearancePreference: .constant(dark ? .dark : .light),
            softwareUpdates: softwareUpdates,
            preferences: preferences,
            // The unsigned debug binary's Keychain reads raise a SecurityAgent prompt that
            // blocks the whole run; the diagnostic never needs real keys.
            credentialStore: CredentialStore(apiKeyStore: DemoAPIKeyStore()),
            // B4: never the real login-item registry from a render.
            launchControl: launchControl,
            launchAtLoginPose: launchAtLoginPose,
            notificationClient: notifications.client,
            frameHeightOverride: height
        )
            .environment(\.colorScheme, dark ? .dark : .light)

        let hosting = NSHostingView(rootView: root)
        hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        // Kyle (2026-09-10): the harness must never show on screen. A borderless window at
        // the origin flashed in the bottom-left corner of the desktop on every render.
        // Parking it off-screen is not an option — `screencapture -l` returns a fully
        // transparent image for a window outside every display — so it stays on screen but
        // *below the wallpaper*: the window server composites and captures it, nobody sees
        // it, and Mission Control / Spaces leave it alone.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.orderFrontRegardless()
        window.displayIfNeeded()
        try? await Task.sleep(for: .milliseconds(500))
        // The focused acceptance run must fail if WindowServer capture is unavailable;
        // cacheDisplay can save a nonempty but cropped/incorrect Settings bitmap.
        let isFocusedAcceptance = CommandLine.arguments.contains("--menu-bar-only")
            || CommandLine.arguments.contains("--widgets-only")
        let captured = isFocusedAcceptance
            ? captureWindow(number: window.windowNumber, to: url)
            : capture(window: window, to: url)
        window.orderOut(nil)
        return captured
    }

    private static func capture(window: NSWindow, to url: URL) -> Bool {
        if captureWindow(number: window.windowNumber, to: url) { return true }
        guard let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return false }
        (window.appearance ?? NSAppearance(named: .aqua))?.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        guard let data = rep.representation(using: .png, properties: [:]), data.count > 10_000 else { return false }
        do {
            try data.write(to: url)
            return true
        } catch {
            return false
        }
    }

    private static func renderPreferences(mode: UsagePercentageMode) -> Preferences {
        let suite = "co.zantos.headroom.render.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            preconditionFailure("Unable to create isolated render preferences")
        }
        defaults.removePersistentDomain(forName: suite)
        let preferences = Preferences(defaults: defaults)
        preferences.usagePercentageMode = mode
        // Diagnostic seam: `--meter-style <format.shape.fill>` renders the Settings swatches and
        // the specimen in that style (the demo parser rejects malformed tokens → default).
        preferences.meterStyle = AppComposition.demoMeterStyle()
        // Same seam for `AccountTitleInk.brand`, which otherwise has no capture path.
        preferences.accountTitleInk = AppComposition.demoAccountTitleInk()
        // And for `--account-layout <standard|compact>` (popover account layout plan, U8).
        preferences.accountLayout = AppComposition.demoAccountLayout()
        // And for `--hide-antigravity-other-weekly` ("Show Claude & GPT weekly row" off, R6).
        preferences.showsAntigravityOtherWeeklyRow = AppComposition.demoShowsAntigravityOtherWeeklyRow()
        preferences.useEmailAsAccountName = ProcessInfo.processInfo.arguments.contains("--email-account-names")
        preferences.expandAccountsHorizontally = !ProcessInfo.processInfo.arguments.contains("--vertical-accounts")
        // API spend surfaces are off by default (`isSurfaceEnabled` → `isSubscription`),
        // so the store's `apiSpendProviderOrder` is empty and the section renders nothing.
        // Enable both so the connected hero shows the API Spend section — wiring the
        // providers alone is not sufficient (mirrors AppComposition.demoStore()).
        preferences.setSurfaceEnabled(true, for: .anthropicAPI)
        preferences.setSurfaceEnabled(true, for: .openAIAPI)
        return preferences
    }

    /// Demo API-spend providers for a popover render. Only the connected hero carries
    /// spend — the setup/waiting states have no configured keys, so showing dollar
    /// totals there would be misleading. The surfaces themselves are enabled in
    /// `renderPreferences`.
    private static func spendProviders(for state: State) -> [any APISpendProvider] {
        guard state == .connected else { return [] }
        return [
            DemoSpendProvider(id: .claude, displayName: "Anthropic API", snapshot: DemoFixture.anthropicSpend),
            DemoSpendProvider(id: .codex, displayName: "OpenAI API", snapshot: DemoFixture.openAISpend),
        ]
    }

    private static func claudeSnapshot(for state: State) -> UsageSnapshot {
        switch state {
        case .connect, .waiting, .dualWaiting:
            return UsageSnapshot(
                providerID: .claude,
                windows: [],
                planLabel: nil,
                capturedAt: Date(),
                freshness: .stale(.providerSetup(.claudeTrustRequired))
            )
        case .connected, .codexConnect, .codexReconnect, .codexWaiting, .codexConnected:
            return DemoFixture.claudeSnapshot
        }
    }

    private static func codexSnapshot(for state: State) -> UsageSnapshot {
        switch state {
        case .codexConnect:
            return .stale(
                for: .codex,
                reason: .providerSetup(.codexAuthAbsent)
            )
        case .codexReconnect, .codexWaiting, .dualWaiting:
            return UsageSnapshot(
                providerID: .codex,
                windows: DemoFixture.codexSnapshot.windows,
                planLabel: DemoFixture.codexSnapshot.planLabel,
                accountEmail: DemoFixture.codexSnapshot.accountEmail,
                bankedResets: DemoFixture.codexSnapshot.bankedResets,
                capturedAt: DemoFixture.codexSnapshot.capturedAt,
                freshness: .stale(.providerSetup(.codexRejectedAuth))
            )
        case .codexConnected, .connect, .waiting, .connected:
            return DemoFixture.codexSnapshot
        }
    }
}

/// Mirror R25: the review sweep behind `--mirrored-only`. Popover captures pose each
/// mirrored scenario through the store's KTD13 seam; the Mirror another Mac tile is drawn
/// from `MirrorSettingsTileBody` with each state handed in, because a real tile reads a
/// mirror manager and no harness constructs one. The pairing confirmation is a system
/// dialog, which no offscreen path draws, so only its copy is written out (JSON), for the
/// review page's labelled mock.
extension PopoverRenderHarness {
    static func renderMirrorReview(to outDir: URL) async -> [String] {
        var failed: [String] = []
        func record(_ ok: Bool, _ url: URL) {
            if ok { print("✓ \(url.path)") } else { failed.append(url.path) }
        }
        let scenarios = MultiAccountScenario.allCases.filter(\.isMirrored)
        for scenario in scenarios {
            for layout in AccountLayout.allCases {
                for dark in [false, true] {
                    let url = outDir.appendingPathComponent(
                        "popover-\(scenario.rawValue)-\(layout.rawValue)-\(dark ? "dark" : "light").png")
                    record(await renderMulti(scenario: scenario, dark: dark, layout: layout, to: url), url)
                }
            }
        }
        let panes: [(String, SettingsPane, MultiAccountScenario)] = [
            ("accounts", .accounts, .mirrored),
            ("apiSpend", .apiSpend, .mirrored),
            ("notifications", .notifications, .mirrored),
            ("widgets", .widgets, .mirrored),
            ("accounts-revoked", .accounts, .mirroredRevoked),
        ]
        for (name, pane, scenario) in panes {
            for dark in [false, true] {
                let url = outDir.appendingPathComponent("settings-mirrored-\(name)-\(dark ? "dark" : "light").png")
                record(await renderSettings(
                    pane: pane, percentageMode: .remaining, dark: dark,
                    height: pane == .widgets ? 1100 : nil, mirrorScenario: scenario, to: url), url)
            }
        }
        for pose in MirrorTilePose.all {
            for dark in [false, true] {
                let url = outDir.appendingPathComponent("tile-mirror-\(pose.name)-\(dark ? "dark" : "light").png")
                record(await renderMirrorTile(pose, dark: dark, to: url), url)
            }
        }
        let copyURL = outDir.appendingPathComponent("mirror-confirmation-copy.json")
        record(writeConfirmationCopy(to: copyURL), copyURL)
        return failed
    }

    /// One state of the Mirror another Mac tile, as the manager would hand it over.
    struct MirrorTilePose {
        let name: String
        let paired: MirrorSettingsTileBody.Paired?
        let message: MirrorTileMessage
        var link = ""
        var code = ""
        var isPairing = false

        static let host = DemoFixture.mirrorHostName

        static func paired(_ state: MacDirectSyncMirrorState, syncedAgo: TimeInterval) -> MirrorSettingsTileBody.Paired {
            MirrorSettingsTileBody.Paired(
                serverName: host, state: state, lastSyncedAt: Date().addingTimeInterval(-syncedAgo), isCheckingMac: false)
        }

        @MainActor static var all: [MirrorTilePose] {
            let unreachable = MirrorCopy.clientError(.unreachable(""))
            let wrongCode = MacMirrorPairingError.client(.invalidCode).userMessage
            return [
                MirrorTilePose(name: "unpaired", paired: nil, message: .none),
                MirrorTilePose(
                    name: "exchanging", paired: nil, message: .none,
                    link: "http://100.101.102.103:48712", code: "K7Q4-9XPM", isPairing: true),
                MirrorTilePose(name: "live", paired: paired(.live(.tailscaleHTTPS), syncedAgo: 60), message: .none),
                MirrorTilePose(name: "reconnecting", paired: paired(.reconnecting, syncedAgo: 4 * 60), message: .none),
                MirrorTilePose(name: "offline", paired: paired(.offline, syncedAgo: 40 * 60), message: .error(unreachable)),
                MirrorTilePose(
                    name: "different-mac", paired: paired(.differentMac, syncedAgo: 3 * 60),
                    message: .error(MirrorCopy.differentMac)),
                MirrorTilePose(
                    name: "revocation", paired: nil,
                    message: .revocation(MirrorCopy.revocationNotice(hostName: host))),
                MirrorTilePose(
                    name: "pairing-error", paired: nil, message: .error(wrongCode),
                    link: "http://100.101.102.103:48712", code: "K7Q4-9XPN"),
                // R17: a link that failed while mirroring leaves the pairing; its error shows.
                MirrorTilePose(
                    name: "pairing-error-while-mirroring", paired: paired(.live(.tailscaleHTTPS), syncedAgo: 60),
                    message: .error(MacMirrorPairingError.client(.pairingExpired).userMessage)),
            ]
        }
    }

    private static func renderMirrorTile(_ pose: MirrorTilePose, dark: Bool, to url: URL) async -> Bool {
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // The detail column's tile width at the default window: 800 − 216 sidebar − 2 × 20.
        let tileWidth: CGFloat = 544
        let root = SettingsTile("Mirror another Mac") {
            MirrorSettingsTileBody(
                paired: pose.paired, message: pose.message,
                hostOrLinkInput: .constant(pose.link), codeInput: .constant(pose.code),
                isPairing: pose.isPairing,
                canSubmitPairing: MirrorPairingInput.submission(linkOrHost: pose.link, typedCode: pose.code) != nil)
        }
            .frame(width: tileWidth)
            .padding(20)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
        let hosting = NSHostingView(rootView: root)
        hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        hosting.frame = NSRect(x: 0, y: 0, width: tileWidth + 40, height: 10)
        hosting.frame = NSRect(origin: .zero, size: NSSize(width: tileWidth + 40, height: max(hosting.fittingSize.height, 80)))
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = hosting.appearance
        window.contentView = hosting
        // Below the wallpaper, as every other capture here: composited, never seen.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        keepOnOneDisplay(window)
        window.orderFrontRegardless()
        window.displayIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        let captured = capture(window: window, to: url)
        window.orderOut(nil)
        return captured
    }

    /// R16: the three wordings, straight from `MirrorPairingConfirmationCopy`.
    private static func writeConfirmationCopy(to url: URL) -> Bool {
        let address = "http://100.101.102.103:48712"
        let current = MirrorPairingCurrentHost(name: DemoFixture.mirrorHostName, addresses: [address])
        let cases: [(String, MirrorPairingConfirmationCopy)] = [
            ("not-mirroring", .make(address: address, currentHost: nil)),
            ("same-host", .make(address: address, currentHost: current)),
            ("different-address", .make(address: "http://100.64.0.12:48712", currentHost: current)),
        ]
        let json = cases.map { name, copy in
            ["case": name, "title": copy.title, "message": copy.message, "confirm": copy.confirmLabel, "cancel": "Cancel"]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) else {
            return false
        }
        return (try? data.write(to: url)) != nil
    }
}

/// Inert update fixtures for offscreen Settings captures; never starts Sparkle.
@MainActor
private final class RenderSoftwareUpdateController: SoftwareUpdateControlling {
    let canCheckForUpdates = true
    let allowsAutomaticUpdates = true
    let presentation = SoftwareUpdatePresentation()
    var automaticallyChecksForUpdates = true
    var automaticallyDownloadsUpdates = true
    let lastUpdateCheckDate: Date? = Date(timeIntervalSince1970: 1_791_478_920)

    init(availability: SoftwareUpdatePresentation.Availability) {
        presentation.availability = availability
        presentation.canCheckForUpdates = true
    }

    func checkForUpdates() {}
}
