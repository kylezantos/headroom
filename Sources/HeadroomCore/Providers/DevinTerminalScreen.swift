import Darwin
import Foundation
import wchar_h
import xlocale

/// The input gates inspect the current 40×120 terminal, including incremental redraws.
/// Keeping cells avoids authorizing a command from a row that was erased or overwritten.
struct DevinTerminalScreen {
    private struct Cell {
        var text = " "
        /// Painted on an explicit background, in any colour.
        var highlighted = false
    }

    static let height = 40
    static let width = 120
    private var cells = Array(repeating: Array(repeating: Cell(), count: width), count: height)
    private var row = 0
    private var column = 0
    private var savedPosition = (0, 0)
    private var highlighted = false
    private var synchronizedUpdate = false
    private var understood = true

    init(_ output: String) {
        // Use an explicit locale: the host's C locale can classify │ as unprintable.
        // No global or thread locale is changed while other providers are running.
        guard let locale = newlocale(LC_CTYPE_MASK, "en_US.UTF-8", nil) else {
            understood = false
            return
        }
        defer { freelocale(locale) }
        let scalars = Array(output.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            switch scalar.value {
            case 0x1B:
                guard index < scalars.count else { understood = false; break }
                let next = scalars[index].value
                index += 1
                if next == 0x5B { // CSI: parameters followed by one final byte.
                    let start = index
                    while index < scalars.count, !(0x40...0x7E).contains(scalars[index].value) { index += 1 }
                    guard index < scalars.count else { understood = false; break }
                    let parameters = String(String.UnicodeScalarView(scalars[start..<index]))
                    apply(parameters, final: scalars[index].value)
                    index += 1
                } else if next == 0x5D { // OSC metadata ends with BEL or ST; it paints no cells.
                    var ended = false
                    while index < scalars.count {
                        if scalars[index].value == 7 { index += 1; ended = true; break }
                        if scalars[index].value == 0x1B, index + 1 < scalars.count,
                           scalars[index + 1].value == 0x5C {
                            index += 2; ended = true; break
                        }
                        index += 1
                    }
                    if !ended { understood = false }
                } else if next == 0x28 || next == 0x29 { // Character-set selection.
                    if index < scalars.count {
                        if scalars[index].value != 0x42 { understood = false }
                        index += 1
                    } else { understood = false }
                } else if next != 0x3D && next != 0x3E { understood = false }
            case 13: column = 0
            case 10: advanceRow()
            case 8: column = max(0, column - 1)
            case 9: column = min(Self.width - 1, (column / 8 + 1) * 8)
            case 0..<32, 127: break
            default:
                let width = Int(wcwidth_l(wchar_t(scalar.value), locale))
                guard width >= 0 else { understood = false; continue }
                if width == 0 {
                    if column > 0 { cells[row][min(column - 1, Self.width - 1)].text += String(scalar) }
                    continue
                }
                if column + width > Self.width { column = 0; advanceRow() }
                cells[row][column] = Cell(text: String(scalar), highlighted: highlighted)
                if width > 1, column + 1 < Self.width {
                    cells[row][column + 1] = Cell(text: "", highlighted: highlighted)
                }
                column += width
            }
        }
    }

    struct Row {
        let text: String
        /// Every cell of the row's slash command sits on an explicit background.
        let highlightedCommand: Bool
    }

    var rows: [Row] {
        guard understood, !synchronizedUpdate else { return [] }
        return cells.map { line in
            let text = line.map(\.text).joined()
            guard let slash = line.firstIndex(where: { $0.text == "/" }) else {
                return Row(text: text, highlightedCommand: false)
            }
            let command = line[slash...].prefix { !$0.text.allSatisfy(\.isWhitespace) }
            return Row(text: text, highlightedCommand: command.allSatisfy(\.highlighted))
        }
    }

    var text: String { rows.map(\.text).joined(separator: "\n") }

    private mutating func advanceRow() {
        if row < Self.height - 1 { row += 1 }
        else {
            cells.removeFirst()
            cells.append(Array(repeating: Cell(), count: Self.width))
        }
    }

    /// Kitty keyboard protocol mode changes: push `CSI > flags u`, pop `CSI < count u`, set
    /// `CSI = flags ; mode u`. They change how keys are encoded and paint nothing. CLI
    /// 3000.17.20 (and 3000.17.16) sends `CSI > 1 u` once the probe answers `CSI ? u`; refusing
    /// it made every live read fail. Only this exact shape passes: anything else with these
    /// prefixes stays unsupported and keeps the screen unread.
    private static func isKittyKeyboardModeChange(_ parameters: String) -> Bool {
        guard let marker = parameters.first else { return false }
        let fields = parameters.dropFirst().split(separator: ";", omittingEmptySubsequences: false)
        func value(_ field: Substring, in range: ClosedRange<Int>, empty: Bool) -> Bool {
            if field.isEmpty { return empty }
            guard field.allSatisfy({ $0.isASCII && $0.isNumber }), field.count <= 4,
                  let number = Int(field) else { return false }
            return range.contains(number)
        }
        switch marker {
        case ">": return fields.count == 1 && value(fields[0], in: 0...31, empty: true)
        case "<": return fields.count == 1 && value(fields[0], in: 0...9_999, empty: true)
        case "=":
            return (fields.count == 1 || fields.count == 2)
                && value(fields[0], in: 0...31, empty: false)
                && (fields.count == 1 || value(fields[1], in: 1...3, empty: false))
        default: return false
        }
    }

    private mutating func apply(_ parameters: String, final: UInt32) {
        if final == 0x75, let marker = parameters.first, ">=<".contains(marker) {
            if !Self.isKittyKeyboardModeChange(parameters) { understood = false }
            return
        }
        if parameters.hasPrefix("?"),![0x63, 0x68, 0x6C, 0x6E, 0x75].contains(final) {
            understood = false
            return
        }
        let numeric = parameters.hasPrefix("?") ? String(parameters.dropFirst()) : parameters
        var values: [Int] = []
        for part in numeric.split(separator: ";", omittingEmptySubsequences: false) {
            guard let value = part.isEmpty ? 0 : Int(part), value >= 0 else {
                understood = false
                return
            }
            values.append(value)
        }
        let first = values.first ?? 0
        let distance = max(1, first)
        switch final {
        case 0x41: row = max(0, row - distance) // A: up
        case 0x42: row = row + min(Self.height - 1 - row, distance)
        case 0x43: column = column + min(max(0, Self.width - 1 - column), distance)
        case 0x44: column = max(0, column - distance)
        case 0x45: row = row + min(Self.height - 1 - row, distance); column = 0
        case 0x46: row = max(0, row - distance); column = 0
        case 0x47: column = min(Self.width - 1, distance - 1)
        case 0x48, 0x66: // H/f: absolute position, one-based.
            row = min(Self.height - 1, distance - 1)
            column = min(Self.width - 1, max(1, values.count > 1 ? values[1] : 1) - 1)
        case 0x64: row = min(Self.height - 1, distance - 1)
        case 0x4A: // J: erase display; mode zero keeps all cells before the cursor.
            for r in 0..<Self.height {
                for c in 0..<Self.width where first == 2 || first == 3
                    || (first == 0 && (r > row || (r == row && c >= column)))
                    || (first == 1 && (r < row || (r == row && c <= column))) {
                    cells[r][c] = Cell()
                }
            }
        case 0x4B:
            for c in 0..<Self.width where first == 2 || (first == 0 && c >= column) || (first == 1 && c <= column) {
                cells[row][c] = Cell()
            }
        case 0x6D:
            var i = 0
            while i < values.count {
                let value = values[i]
                // Which colour highlights a row is the user's Devin theme (234 dark, 255 light,
                // 40 and 107 in the 16-colour ones), so any explicit background counts and only
                // a reset ends it. The gate then requires one row to stand out from the rest.
                if value == 0 || value == 49 { highlighted = false }
                if (40...47).contains(value) || (100...107).contains(value) { highlighted = true }
                if value == 7 || value == 8 { understood = false } // Inverse/conceal change visible evidence.
                if value == 38 || value == 48, i + 1 < values.count {
                    let count = values[i + 1] == 5 ? 3 : (values[i + 1] == 2 ? 5 : 1)
                    if value == 48 { highlighted = count > 1 && i + count <= values.count }
                    i += count
                } else { i += 1 }
            }
        case 0x73: savedPosition = (row, column)
        case 0x75 where !parameters.hasPrefix("?"): (row, column) = savedPosition
        case 0x68, 0x6C:
            if parameters == "?2026" { synchronizedUpdate = final == 0x68 }
            else if !["?25", "?1004", "?2004"].contains(parameters) { understood = false }
        case 0x74:
            if parameters != "22;0" { understood = false } // Observed window-title save request.
        case 0x63, 0x6E, 0x75: break // Capability queries paint nothing.
        default: understood = false // An unsupported display operation cannot authorize input.
        }
    }
}
