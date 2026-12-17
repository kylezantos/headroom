import Foundation

/// Classified output of the non-interactive `devin auth status` command.
public enum DevinAuthStatus: Sendable, Equatable {
    case loggedIn(planLabel: String?, email: String?)
    case loggedOut
    case transient
}

/// Parses the plain-text output of `devin auth status`.
///
/// Never reads credential files: only checks whether the official CLI reports an active
/// login and extracts the user-facing plan name and normalized email when present.
public enum DevinAuthStatusParser {
    public static func parse(_ text: String) -> DevinAuthStatus {
        let stripped = ANSI.strip(text)
        let lines = stripped
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return .transient }

        if lines.contains(where: { $0.localizedCaseInsensitiveContains("Not logged in") }) {
            return .loggedOut
        }

        guard lines.contains(where: { $0.localizedCaseInsensitiveContains("Logged in") }) else {
            return .transient
        }

        var plan: String?
        var tier: String?
        var email: String?

        for line in lines {
            if let value = fieldValue(in: line, prefix: "Plan:") {
                plan = value
            } else if let value = fieldValue(in: line, prefix: "Tier:") {
                tier = value
            } else if let value = fieldValue(in: line, prefix: "Email:") {
                email = AccountEmail.normalized(value)
            }
        }

        let resolvedPlan = normalizedPlan(plan: plan, tier: tier)
        return .loggedIn(planLabel: resolvedPlan, email: email)
    }

    private static func fieldValue(in line: String, prefix: String) -> String? {
        guard line.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        let value = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    private static func normalizedPlan(plan: String?, tier: String?) -> String? {
        if let plan, !plan.isEmpty { return plan }
        guard let tier, !tier.isEmpty else { return nil }
        if tier.lowercased().hasPrefix("devin ") {
            let trimmed = String(tier.dropFirst("devin ".count)).trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? tier : trimmed
        }
        return tier
    }
}

public struct ParsedDevinWindow: Sendable, Equatable {
    public let kind: WindowKind
    public let percentUsed: Double
    public let resetsAt: Date?
    public let resetLabel: String?
    /// DV-KTD2: `resetsAt` came from a relative countdown (`resets in 5d 10h`), so it is an
    /// estimate `now + countdown` that drifts by up to one hour between polls, not a fixed
    /// instant. An absolute UTC timestamp sets this false and must never be held. Set at parse
    /// time from which branch produced the date — never re-derived from display strings.
    public let resetIsCountdownDerived: Bool

    public init(
        kind: WindowKind,
        percentUsed: Double,
        resetsAt: Date?,
        resetLabel: String?,
        resetIsCountdownDerived: Bool = false
    ) {
        self.kind = kind
        self.percentUsed = percentUsed
        self.resetsAt = resetsAt
        self.resetLabel = resetLabel
        self.resetIsCountdownDerived = resetIsCountdownDerived
    }
}

public struct ParsedDevinUsage: Sendable, Equatable {
    public let windows: [ParsedDevinWindow]
    public let planLabel: String?
    /// Parsed for completeness only; kept separate from subscription allowance windows.
    public let extraUsageBalanceDollars: Double?

    public init(
        windows: [ParsedDevinWindow],
        planLabel: String? = nil,
        extraUsageBalanceDollars: Double? = nil
    ) {
        self.windows = windows
        self.planLabel = planLabel
        self.extraUsageBalanceDollars = extraUsageBalanceDollars
    }
}

public enum DevinUsageParseResult: Sendable, Equatable {
    case usage(ParsedDevinUsage)
    /// The CLI explicitly reported "No quota data available." (for example, an enterprise or
    /// credit-only team account without percentage quota windows).
    case noQuotaData
    case unparseable
}

/// Parses the official `devin` CLI's `/usage` panel output.
///
/// Verified against `devin 3000.14.30821`:
/// ```
/// Usage
/// Weekly ■■■■■■■■■■■■■■■■■■■■ 11% used · resets in 5d 10h
/// Extra usage balance $...
///
/// No usage yet in this session.
/// ```
/// Free and Pro plans also print a `Daily` row above `Weekly` when the daily quota is active.
/// Missing values fail safe rather than becoming zero.
public enum DevinUsageParser {
    public static let dailyWindowKind = WindowKind.billingPeriod(label: "Daily", duration: 24 * 60 * 60)

    public static func parse(_ text: String, now: Date = Date()) -> DevinUsageParseResult {
        let stripped = ANSI.strip(text)
        let lines = stripped
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return .unparseable }

        if lines.contains(where: { $0.localizedCaseInsensitiveContains("No quota data available") }) {
            return .noQuotaData
        }

        // Prefer the latest `Usage` panel section so we never mix rows across repaints.
        let panelStart = lines.lastIndex(where: isUsageHeading)
        let sectionLines = panelStart.map { Array(lines[($0 + 1)...]) } ?? lines

        var daily: ParsedDevinWindow?
        var weekly: ParsedDevinWindow?
        var extraBalance: Double?

        for line in sectionLines {
            if isSessionBoundary(line) { break }
            if let row = parseQuotaRow(line, now: now) {
                switch row.kind {
                case Self.dailyWindowKind: daily = row
                case .weekly: weekly = row
                default: break
                }
            } else if let balance = parseExtraUsageBalance(line) {
                extraBalance = balance
            }
        }

        let windows = [daily, weekly].compactMap { $0 }
        guard !windows.isEmpty else { return .unparseable }

        let bannerPlan = lines.reversed().compactMap(parseBannerPlan).first
        return .usage(ParsedDevinUsage(
            windows: windows,
            planLabel: bannerPlan,
            extraUsageBalanceDollars: extraBalance
        ))
    }

    private static func isUsageHeading(_ line: String) -> Bool {
        line.caseInsensitiveCompare("Usage") == .orderedSame
    }

    private static func isSessionBoundary(_ line: String) -> Bool {
        line.localizedCaseInsensitiveContains("No usage yet in this session")
            || line.caseInsensitiveCompare("This session") == .orderedSame
            || line.hasPrefix("───")
    }

    /// Matches rows such as:
    /// - `Weekly ■■ ■■■■■■■■■■■■■■■■■■ 11% used · resets in 5d 10h`
    /// - `Daily ████████████████████ 42% used · resets in 14h 30m`
    /// - `Weekly 100% used`
    private static func parseQuotaRow(_ line: String, now: Date) -> ParsedDevinWindow? {
        guard let match = line.firstMatch(
            of: /^(Daily|Weekly)\b.*?(\d+(?:\.\d+)?)%\s+used(?:\s*[·•-]\s*resets\s+(.+))?$/
                .ignoresCase()
        ) else { return nil }

        let kindToken = String(match.1).lowercased()
        let kind: WindowKind
        switch kindToken {
        case "daily": kind = Self.dailyWindowKind
        case "weekly": kind = .weekly
        default: return nil
        }

        guard let rawPercent = Double(match.2), rawPercent.isFinite else { return nil }
        let percent = min(100, max(0, rawPercent))

        let resetFragment = match.3.map { String($0).trimmingCharacters(in: .whitespaces) }
        let reset = parseReset(resetFragment, now: now)

        return ParsedDevinWindow(
            kind: kind,
            percentUsed: percent,
            resetsAt: reset.deadline,
            resetLabel: reset.label,
            resetIsCountdownDerived: reset.isCountdownDerived
        )
    }

    /// Parses relative countdowns (`in 5d 10h`, `in 14h 30m`, `in 45m`, `in 30s`) and absolute
    /// UTC timestamps (`Nov 8, 8:00 AM UTC`) when present. `isCountdownDerived` is true only for
    /// a date produced by the relative-countdown branch (DV-KTD2); an absolute timestamp or a
    /// missing date is false, so the continuity hold never touches a real fixed reset.
    static func parseReset(
        _ fragment: String?,
        now: Date
    ) -> (deadline: Date?, label: String?, isCountdownDerived: Bool) {
        guard let fragment, !fragment.isEmpty else { return (nil, nil, false) }

        let cleaned = fragment.trimmingCharacters(in: CharacterSet.whitespaces.union(.init(charactersIn: ".)")))
        guard !cleaned.isEmpty else { return (nil, nil, false) }

        if cleaned.lowercased().hasPrefix("in ") {
            let durationText = String(cleaned.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            if let interval = parseCountdownSeconds(durationText), interval > 0 {
                return (now.addingTimeInterval(interval), "Resets in \(durationText)", true)
            }
            return (nil, "Resets \(cleaned)", false)
        }

        if let absolute = parseAbsoluteResetDate(cleaned, now: now) {
            return (absolute, "Resets \(cleaned)", false)
        }

        return (nil, "Resets \(cleaned)", false)
    }

    /// Parses compound durations like `5d 10h`, `14h 30m`, `2d 3h 15m`, `45m`, `30s`, or `< 1m`.
    static func parseCountdownSeconds(_ text: String) -> TimeInterval? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed == "< 1m" || trimmed == "<1m" {
            return 60
        }
        let matches = trimmed.matches(of: /(\d+)\s*([dhms])\b/.ignoresCase())
        guard !matches.isEmpty else { return nil }

        var total: TimeInterval = 0
        for match in matches {
            guard let amount = Double(match.1), amount.isFinite else { return nil }
            switch String(match.2).lowercased() {
            case "d": total += amount * 86_400
            case "h": total += amount * 3_600
            case "m": total += amount * 60
            case "s": total += amount
            default: return nil
            }
        }
        return total > 0 ? total : nil
    }

    private static func parseAbsoluteResetDate(_ text: String, now: Date) -> Date? {
        let formats = [
            "MMM d, h:mm a zzz",
            "MMM d, h a zzz",
            "MMM d h:mm a zzz",
            "MMM d, HH:mm zzz",
            "yyyy-MM-dd HH:mm zzz",
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let currentYear = utcCalendar.component(.year, from: now)

        for format in formats {
            formatter.dateFormat = format
            formatter.defaultDate = utcCalendar.date(from: DateComponents(year: currentYear, month: 1, day: 1))
            if let parsed = formatter.date(from: text) {
                if !format.contains("yyyy"), parsed < now.addingTimeInterval(-30 * 86_400) {
                    return utcCalendar.date(byAdding: .year, value: 1, to: parsed) ?? parsed
                }
                return parsed
            }
        }
        return nil
    }

    private static func parseExtraUsageBalance(_ line: String) -> Double? {
        guard let match = line.firstMatch(
            of: /^Extra usage balance\s+\$([\d,]+(?:\.\d+)?)\b/.ignoresCase()
        ) else { return nil }
        let normalized = String(match.1).replacingOccurrences(of: ",", with: "")
        guard let value = Double(normalized), value.isFinite else { return nil }
        return value
    }

    /// Parses the startup banner's plan label when present:
    /// `Max · 89% remaining (resets in 5d 10h)`
    private static func parseBannerPlan(_ line: String) -> String? {
        guard let match = line.firstMatch(
            of: /^([A-Za-z][A-Za-z0-9 +_-]{0,24})\s*[·•]\s*\d+(?:\.\d+)?%\s+remaining\b/.ignoresCase()
        ) else { return nil }
        let label = String(match.1).trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : label
    }
}
