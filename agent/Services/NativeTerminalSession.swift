//
//  NativeTerminalSession.swift
//  agent
//

import AppKit
import CoreGraphics
import Darwin
import Foundation
import Observation
import os

// MARK: - Thread-Safe Terminal Output Bridge (Lets the Coding Agent Read Live ⌘J Terminal Output)

nonisolated final class TerminalBufferBridge: Sendable {
    static let shared = TerminalBufferBridge()

    private struct State: @unchecked Sendable {
        var cwd: String = ""
        var fallbackText: String = ""
        var provider: (@Sendable (Int) -> (cwd: String, text: String))? = nil
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private init() {}

    /// Registers a pull-based snapshot closure for the active terminal tab so PTY bursts
    /// pay zero snapshot/string-allocation overhead until `read_terminal_buffer` is actually called.
    func registerProvider(_ provider: (@Sendable (Int) -> (cwd: String, text: String))?) {
        lock.withLock { state in
            state.provider = provider
        }
    }

    func update(cwd: String, plainText: String) {
        let lines = plainText.components(separatedBy: .newlines)
        let tail = lines.count > 120 ? lines.suffix(120).joined(separator: "\n") : plainText
        let capped = tail.count > 14_000 ? String(tail.suffix(14_000)) : tail
        lock.withLock { state in
            state.cwd = cwd
            state.fallbackText = capped
        }
    }

    func readTail(maxLines: Int = 80) -> String {
        let clamped = max(10, min(maxLines, 120))
        let (provider, fallbackCwd, fallbackText) = lock.withLock { state in
            (state.provider, state.cwd, state.fallbackText)
        }
        let snapshot: (cwd: String, text: String) = provider?(clamped) ?? (cwd: fallbackCwd, text: fallbackText)
        let trimmed = snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Interactive terminal buffer is empty (open with ⌘J and run a command first)."
        }
        let lines = trimmed.components(separatedBy: .newlines)
        let slice = lines.suffix(clamped).joined(separator: "\n")
        let capped = slice.count > 14_000 ? String(slice.suffix(14_000)) : slice
        return "Interactive Terminal (cwd: \(snapshot.cwd), last \(min(lines.count, clamped)) lines):\n\(capped)"
    }
}

// MARK: - VT100 / xterm-256color 2D Cell-Grid Data Model

nonisolated enum TerminalColor: Equatable, Hashable, Sendable {
    case defaultFG
    case defaultBG
    case ansi16(UInt8)
    case ansi256(UInt8)
    case rgb(UInt8, UInt8, UInt8)

    private static let ansi16Palette: [(CGFloat, CGFloat, CGFloat)] = [
        (0.18, 0.19, 0.22), // 0 black
        (0.95, 0.36, 0.36), // 1 red
        (0.32, 0.84, 0.48), // 2 green
        (0.96, 0.78, 0.32), // 3 yellow
        (0.38, 0.68, 1.00), // 4 blue
        (0.84, 0.50, 0.98), // 5 magenta
        (0.32, 0.85, 0.92), // 6 cyan
        (0.88, 0.89, 0.92), // 7 white
        (0.46, 0.49, 0.54), // 8 bright black
        (1.00, 0.48, 0.48), // 9 bright red
        (0.45, 0.94, 0.58), // 10 bright green
        (1.00, 0.86, 0.44), // 11 bright yellow
        (0.52, 0.78, 1.00), // 12 bright blue
        (0.92, 0.62, 1.00), // 13 bright magenta
        (0.48, 0.94, 0.98), // 14 bright cyan
        (1.00, 1.00, 1.00), // 15 bright white
    ]

    func resolveNSColor(defaultFG: NSColor, defaultBG: NSColor) -> NSColor {
        switch self {
        case .defaultFG:
            return defaultFG
        case .defaultBG:
            return defaultBG
        case .ansi16(let idx):
            let clamped = Int(min(15, idx))
            let c = Self.ansi16Palette[clamped]
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1.0)
        case .ansi256(let n):
            let val = Int(n)
            if val < 16 {
                let c = Self.ansi16Palette[val]
                return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1.0)
            }
            if val < 232 {
                let idx = val - 16
                let r = idx / 36
                let g = (idx % 36) / 6
                let b = idx % 6
                let levels: [CGFloat] = [0, 95, 135, 175, 215, 255]
                return NSColor(srgbRed: levels[r] / 255, green: levels[g] / 255, blue: levels[b] / 255, alpha: 1.0)
            }
            let gray = CGFloat(8 + (val - 232) * 10) / 255.0
            return NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1.0)
        case .rgb(let r, let g, let b):
            return NSColor(
                srgbRed: CGFloat(r) / 255.0,
                green: CGFloat(g) / 255.0,
                blue: CGFloat(b) / 255.0,
                alpha: 1.0
            )
        }
    }
}

nonisolated struct TerminalCellStyle: Equatable, Hashable, Sendable {
    static let boldBit: UInt8 = 1 << 0
    static let dimBit: UInt8 = 1 << 1
    static let italicBit: UInt8 = 1 << 2
    static let underlineBit: UInt8 = 1 << 3
    static let inverseBit: UInt8 = 1 << 4
    static let hiddenBit: UInt8 = 1 << 5
    static let strikeBit: UInt8 = 1 << 6

    var fg: TerminalColor = .defaultFG
    var bg: TerminalColor = .defaultBG
    var flags: UInt8 = 0

    static let `default` = TerminalCellStyle()

    var isBold: Bool { (flags & Self.boldBit) != 0 }
    var isDim: Bool { (flags & Self.dimBit) != 0 }
    var isItalic: Bool { (flags & Self.italicBit) != 0 }
    var isUnderline: Bool { (flags & Self.underlineBit) != 0 }
    var isInverse: Bool { (flags & Self.inverseBit) != 0 }
    var isHidden: Bool { (flags & Self.hiddenBit) != 0 }
    var isStruck: Bool { (flags & Self.strikeBit) != 0 }
}

nonisolated struct TerminalCell: Equatable, Sendable {
    var char: Character
    var style: TerminalCellStyle

    static let blank = TerminalCell(char: " ", style: .default)

    /// Fills the columns after the first one of a wide character.
    static let spacerCharacter: Character = "\0"
    var isSpacer: Bool { char == Self.spacerCharacter }

    static func blank(style: TerminalCellStyle) -> TerminalCell {
        var s = TerminalCellStyle.default
        s.bg = style.bg
        return TerminalCell(char: " ", style: s)
    }
}

// MARK: - Character Width

/// Columns a character takes in a terminal. Programs on the other end count the same way, so a wrong
/// answer here shifts everything after the character.
nonisolated enum TerminalWidth {
    /// 0 for marks that attach to the previous character, 2 for East Asian wide characters, else 1.
    static func columns(_ scalar: UnicodeScalar) -> Int {
        let v = scalar.value
        if v < 0x300 { return v == 0xAD ? 0 : 1 }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: return 0
        default: break
        }
        switch v {
        case 0x1160...0x11FF: return 0
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0xA4CF,
             0xA960...0xA97F, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE6F, 0xFF00...0xFF60,
             0xFFE0...0xFFE6, 0x20000...0x3FFFD:
            return 2
        default:
            return scalar.properties.isEmojiPresentation ? 2 : 1
        }
    }
}

// MARK: - Full VT100 / xterm-256color 2D Screen Grid & Stateful Escape Parser

/// Real 2D VT100/xterm-256color terminal emulator grid with:
/// - Primary screen + 4,000-line scrollback ring buffer
/// - Alternate screen buffer (`\e[?1049h` / `\e[?1049l` for `vim`, `htop`, `lazygit`, `less`, `fzf`)
/// - Full CSI cursor movement, erase, insert/delete lines/chars, scroll margins (`DECSTBM`), reverse index
/// - SGR 16-color, 256-color, 24-bit TrueColor, bold/dim/italic/underline/inverse
/// - DEC Private Modes (cursor keys, autowrap, cursor visibility, mouse and focus reporting, bracketed paste)
/// - Wide characters, DEC line drawing, tab stops, and replies to the queries programs send at startup
/// - OSC 0/1/2 window title and OSC 7 current working directory tracking
nonisolated final class TerminalScreenGrid {
    private static let maxScrollbackLines = 4_000

    private(set) var cols: Int
    private(set) var rows: Int

    // Primary buffer + scrollback
    private var primaryLines: [[TerminalCell]]
    private var scrollback: [[TerminalCell]] = []

    // Alternate screen buffer (`\e[?1049h` / `\e[?1049l`)
    private var altLines: [[TerminalCell]]
    private(set) var isUsingAlternateScreen: Bool = false

    // Cursor & scroll region state
    private(set) var cursorRow: Int = 0
    private(set) var cursorCol: Int = 0
    private var pendingWrap: Bool = false
    private var scrollTop: Int = 0
    private var scrollBottom: Int

    // Saved cursor state (ESC 7 / ESC 8 / CSI s / CSI u / alt-screen switch)
    private struct SavedCursor {
        var row: Int = 0
        var col: Int = 0
        var style: TerminalCellStyle = .default
        var pendingWrap: Bool = false
    }
    private var savedPrimaryCursor = SavedCursor()
    /// Where the shell was when a full-screen program took over. Kept apart from ESC 7, which that program also uses.
    private var cursorBeforeAlternate = SavedCursor()
    private var savedAltCursor = SavedCursor()

    // Active SGR style & terminal modes
    private var currentStyle = TerminalCellStyle.default
    private(set) var cursorVisible: Bool = true
    private(set) var applicationCursorKeys: Bool = false
    private(set) var bracketedPasteMode: Bool = false
    /// 0 when off, otherwise the xterm mode number: 1000 clicks, 1002 drags, 1003 all motion.
    private(set) var mouseMode: Int = 0
    private(set) var mouseUsesSGR: Bool = false
    private(set) var reportsFocus: Bool = false
    private var autowrap = true
    private var insertMode = false
    private var lineDrawing = [false, false]
    private var activeCharset = 0
    private var designatingCharset: Int?
    private var tabStops: Set<Int> = []
    private var lastPrinted: Character = " "
    /// Answers to queries (cursor position, device attributes), waiting to be sent to the program.
    private var replies: [UInt8] = []
    private(set) var windowTitle: String? = nil
    private(set) var reportedWorkingDirectory: String? = nil

    // Stateful UTF-8 + VT100 parser state
    private enum ParserState {
        case ground
        case escape
        case escapeIntermediate
        case csi
        case osc
        case oscEscape
        case dcs
        case dcsEscape
    }
    private var parserState: ParserState = .ground
    private var csiParams: String = ""
    private var oscBuffer: String = ""
    private var pendingUTF8: [UInt8] = []

    init(cols: Int = 100, rows: Int = 24) {
        let c = max(20, min(cols, 500))
        let r = max(4, min(rows, 200))
        self.cols = c
        self.rows = r
        self.scrollBottom = r - 1
        self.primaryLines = Self.makeBlankGrid(rows: r, cols: c)
        self.altLines = Self.makeBlankGrid(rows: r, cols: c)
        self.tabStops = Self.defaultTabStops
    }

    private static let defaultTabStops = Set(stride(from: 8, to: 500, by: 8))

    func takeReplies() -> [UInt8] {
        defer { replies.removeAll() }
        return replies
    }

    private static func makeBlankRow(cols: Int, style: TerminalCellStyle = .default) -> [TerminalCell] {
        Array(repeating: TerminalCell.blank(style: style), count: cols)
    }

    private static func makeBlankGrid(rows: Int, cols: Int) -> [[TerminalCell]] {
        (0..<rows).map { _ in makeBlankRow(cols: cols) }
    }

    // MARK: - Public Rendering & Inspection Accessors

    /// Total displayable lines (`scrollback + rows` on primary screen; `rows` on alternate screen).
    var totalLineCount: Int {
        isUsingAlternateScreen ? rows : (scrollback.count + rows)
    }

    /// Number of scrollback lines currently preceding the active viewport.
    var scrollbackCount: Int {
        isUsingAlternateScreen ? 0 : scrollback.count
    }

    /// Cursor row in total-line coordinates (for rendering cursor inside scrolled canvas).
    var absoluteCursorRow: Int {
        scrollbackCount + cursorRow
    }

    /// Returns the cell row at `absoluteRow` in `0..<totalLineCount`.
    func line(at absoluteRow: Int) -> [TerminalCell]? {
        if isUsingAlternateScreen {
            guard absoluteRow >= 0 && absoluteRow < altLines.count else { return nil }
            return altLines[absoluteRow]
        }
        let sbCount = scrollback.count
        if absoluteRow < sbCount {
            guard absoluteRow >= 0 else { return nil }
            return scrollback[absoluteRow]
        }
        let screenRow = absoluteRow - sbCount
        guard screenRow >= 0 && screenRow < primaryLines.count else { return nil }
        return primaryLines[screenRow]
    }

    /// Extracts plain text across a 2D selection range `(startRow, startCol) ... (endRow, endCol)`.
    func extractText(startRow: Int, startCol: Int, endRow: Int, endCol: Int) -> String {
        let total = totalLineCount
        guard total > 0 else { return "" }
        let r0 = max(0, min(total - 1, startRow))
        let r1 = max(0, min(total - 1, endRow))
        let (topRow, topCol, botRow, botCol): (Int, Int, Int, Int) = {
            if r0 < r1 || (r0 == r1 && startCol <= endCol) {
                return (r0, max(0, startCol), r1, max(0, endCol))
            }
            return (r1, max(0, endCol), r0, max(0, startCol))
        }()

        var out: [String] = []
        for r in topRow...botRow {
            guard let row = line(at: r), !row.isEmpty else {
                out.append("")
                continue
            }
            let cStart = (r == topRow) ? min(topCol, row.count) : 0
            let cEnd = (r == botRow) ? min(botCol, row.count - 1) : (row.count - 1)
            if cStart <= cEnd && cStart < row.count {
                let raw = String(row[cStart...cEnd].lazy.map(\.char).filter { $0 != TerminalCell.spacerCharacter })
                out.append(Self.trimTrailingSpaces(raw))
            } else {
                out.append("")
            }
        }
        return out.joined(separator: "\n")
    }

    /// Plain-text snapshot of the trailing lines for `TerminalBufferBridge` (`read_terminal_buffer`).
    func plainTextSnapshot(maxLines: Int = 120) -> String {
        let total = totalLineCount
        guard total > 0 else { return "" }
        let start = max(0, total - maxLines)
        var lines: [String] = []
        lines.reserveCapacity(total - start)
        for r in start..<total {
            guard let row = line(at: r) else { continue }
            lines.append(Self.trimTrailingSpaces(String(row.lazy.map(\.char).filter { $0 != TerminalCell.spacerCharacter })))
        }
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    private static func trimTrailingSpaces(_ s: String) -> String {
        var end = s.endIndex
        while end > s.startIndex {
            let prev = s.index(before: end)
            if s[prev] == " " {
                end = prev
            } else {
                break
            }
        }
        return String(s[..<end])
    }

    // MARK: - Resize & Clear

    func resize(cols newCols: Int, rows newRows: Int) {
        let c = max(20, min(newCols, 500))
        let r = max(4, min(newRows, 200))
        guard c != cols || r != rows else { return }

        // Rows leave through the scrollback and come back from it, so resizing never loses output.
        if r < rows {
            let blankBelow = isUsingAlternateScreen ? 0 : max(0, rows - 1 - max(cursorRow, lastUsedPrimaryRow))
            let pushed = rows - r - min(blankBelow, rows - r)
            for row in primaryLines.prefix(pushed) { appendToScrollback(row) }
            primaryLines = Array(primaryLines.dropFirst(pushed).prefix(r))
            shiftPrimaryCursor(by: -pushed, rows: r)
            if isUsingAlternateScreen { cursorRow = min(cursorRow, r - 1) }
        } else if r > rows {
            let pulled = min(r - rows, scrollback.count)
            primaryLines = scrollback.suffix(pulled) + primaryLines
            scrollback.removeLast(pulled)
            shiftPrimaryCursor(by: pulled, rows: r)
        }
        primaryLines = Self.fit(primaryLines, rows: r, cols: c)
        altLines = Self.fit(altLines, rows: r, cols: c)

        cols = c
        rows = r
        scrollTop = 0
        scrollBottom = r - 1
        cursorRow = max(0, min(r - 1, cursorRow))
        cursorCol = max(0, min(c - 1, cursorCol))
        pendingWrap = false
    }

    private var lastUsedPrimaryRow: Int {
        primaryLines.lastIndex { $0.contains { $0 != .blank } } ?? 0
    }

    private func shiftPrimaryCursor(by delta: Int, rows: Int) {
        func moved(_ row: Int) -> Int { max(0, min(rows - 1, row + delta)) }
        savedPrimaryCursor.row = moved(savedPrimaryCursor.row)
        cursorBeforeAlternate.row = moved(cursorBeforeAlternate.row)
        if !isUsingAlternateScreen { cursorRow = moved(cursorRow) }
    }

    private static func fit(_ grid: [[TerminalCell]], rows: Int, cols: Int) -> [[TerminalCell]] {
        var fitted = grid.prefix(rows).map { row -> [TerminalCell] in
            if row.count == cols { return row }
            if row.count > cols { return Array(row.prefix(cols)) }
            return row + Array(repeating: TerminalCell.blank, count: cols - row.count)
        }
        while fitted.count < rows { fitted.append(makeBlankRow(cols: cols)) }
        return fitted
    }

    /// Clears everything but the line being typed on, like ⌘K in Terminal.
    func clearKeepingCurrentLine() {
        scrollback.removeAll(keepingCapacity: true)
        guard !isUsingAlternateScreen else { return }
        let current = primaryLines[cursorRow]
        primaryLines = Self.makeBlankGrid(rows: rows, cols: cols)
        primaryLines[0] = current
        cursorRow = 0
    }

    func clearAll() {
        scrollback.removeAll(keepingCapacity: true)
        primaryLines = Self.makeBlankGrid(rows: rows, cols: cols)
        altLines = Self.makeBlankGrid(rows: rows, cols: cols)
        cursorRow = 0
        cursorCol = 0
        pendingWrap = false
        scrollTop = 0
        scrollBottom = rows - 1
    }

    func appendSystemNotice(_ text: String) {
        let saved = currentStyle
        currentStyle = TerminalCellStyle(fg: .ansi16(8), bg: .defaultBG, flags: 0)
        feed(Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8))
        currentStyle = saved
    }

    // MARK: - Feed Raw PTY Bytes

    func feed(_ data: Data) {
        var bytes = pendingUTF8
        bytes.append(contentsOf: data)
        pendingUTF8.removeAll(keepingCapacity: true)

        // Hold back any incomplete trailing UTF-8 sequence for next read()
        var validLength = bytes.count
        if validLength > 0 {
            var tailStart = validLength - 1
            while tailStart > max(0, validLength - 4) && (bytes[tailStart] & 0xC0) == 0x80 {
                tailStart -= 1
            }
            let lead = bytes[tailStart]
            let expected: Int
            if lead < 0x80 { expected = 1 }
            else if (lead & 0xE0) == 0xC0 { expected = 2 }
            else if (lead & 0xF0) == 0xE0 { expected = 3 }
            else if (lead & 0xF8) == 0xF0 { expected = 4 }
            else { expected = 1 }
            if tailStart + expected > validLength {
                pendingUTF8 = Array(bytes[tailStart..<validLength])
                validLength = tailStart
            }
        }

        var index = 0
        while index < validLength {
            let byte = bytes[index]
            if byte < 0x80 {
                processScalar(UnicodeScalar(byte), character: Self.asciiCharacters[Int(byte)])
                index += 1
                continue
            }
            var end = index + 1
            while end < validLength, bytes[end] >= 0x80 { end += 1 }
            let run = String(decoding: bytes[index..<end], as: UTF8.self)
            index = end
            guard parserState == .ground else {
                for scalar in run.unicodeScalars { processScalar(scalar, character: Character(scalar)) }
                continue
            }
            // By scalar, not by Character: shells count columns this way, also inside joined Hindi letters and emoji
            for scalar in run.unicodeScalars { putNonASCII(scalar) }
        }
    }

    private static let asciiCharacters: [Character] = (0..<128).map { Character(UnicodeScalar(UInt8($0))) }

    private func putNonASCII(_ scalar: UnicodeScalar) {
        guard !(0x80..<0xA0).contains(scalar.value) else { return }
        let columns = TerminalWidth.columns(scalar)
        if columns == 0 {
            attachToPreviousCell(scalar)
        } else {
            putCharacter(Character(scalar), columns: columns)
        }
    }

    private func attachToPreviousCell(_ mark: UnicodeScalar) {
        let r = cursorRow
        var c = pendingWrap ? cursorCol : cursorCol - 1
        withActiveGrid { grid in
            while c > 0, grid[r][c].isSpacer { c -= 1 }
            guard c >= 0 else { return }
            var joined = String(grid[r][c].char)
            joined.unicodeScalars.append(mark)
            if joined.count == 1, joined.unicodeScalars.count <= 8 { grid[r][c].char = Character(joined) }
        }
    }

    /// DEC special graphics, which full-screen programs use for borders.
    private static let lineDrawingCharacters: [Character: Character] = [
        "`": "◆", "a": "▒", "f": "°", "g": "±", "h": "░", "j": "┘", "k": "┐", "l": "┌", "m": "└", "n": "┼",
        "o": "⎺", "p": "⎻", "q": "─", "r": "⎼", "s": "⎽", "t": "├", "u": "┤", "v": "┴", "w": "┬", "x": "│",
        "y": "≤", "z": "≥", "{": "π", "|": "≠", "}": "£", "~": "·",
    ]

    private func tabStop(after col: Int) -> Int {
        var next = col + 1
        while next < cols - 1, !tabStops.contains(next) { next += 1 }
        return min(next, cols - 1)
    }

    private func tabStop(before col: Int) -> Int {
        var previous = col - 1
        while previous > 0, !tabStops.contains(previous) { previous -= 1 }
        return max(previous, 0)
    }

    private func processScalar(_ scalar: UnicodeScalar, character: Character) {
        let val = scalar.value
        if val == 0x18 || val == 0x1A { // CAN, SUB abort a sequence
            parserState = .ground
            return
        }
        switch parserState {
        case .ground:
            switch val {
            case 0x1B: // ESC
                parserState = .escape
            case 0x0A, 0x0B, 0x0C: // LF, VT, FF
                lineFeed()
            case 0x0D: // CR
                cursorCol = 0
                pendingWrap = false
            case 0x08: // BS
                pendingWrap = false
                if cursorCol > 0 { cursorCol -= 1 }
            case 0x09: // HT (8-column tab stops)
                pendingWrap = false
                let nextTab = tabStop(after: cursorCol)
                cursorCol = nextTab
            case 0x0E, 0x0F: // SO, SI select a character set
                activeCharset = val == 0x0E ? 1 : 0
            default:
                if val >= 0x20, val != 0x7F {
                    putCharacter(lineDrawing[activeCharset] ? Self.lineDrawingCharacters[character] ?? character : character)
                }
            }

        case .escape:
            switch scalar {
            case "[":
                csiParams.removeAll(keepingCapacity: true)
                parserState = .csi
            case "]":
                oscBuffer.removeAll(keepingCapacity: true)
                parserState = .osc
            case "P", "^", "_", "X", "k": // DCS / PM / APC / SOS / screen title
                parserState = .dcs
            case "(", ")":
                designatingCharset = scalar == "(" ? 0 : 1
                parserState = .escapeIntermediate
            case "*", "+", "#", "%", " ":
                parserState = .escapeIntermediate
            case "H": // HTS set a tab stop here
                tabStops.insert(cursorCol)
                parserState = .ground
            case "7": // DECSC save cursor
                saveCursor()
                parserState = .ground
            case "8": // DECRC restore cursor
                restoreCursor()
                parserState = .ground
            case "D": // IND index (move down, scroll if at bottom)
                lineFeed()
                parserState = .ground
            case "E": // NEL next line
                cursorCol = 0
                lineFeed()
                parserState = .ground
            case "M": // RI reverse index (move up, scroll down if at top)
                reverseIndex()
                parserState = .ground
            case "c": // RIS full reset
                resetTerminal()
                parserState = .ground
            default:
                parserState = .ground
            }

        case .escapeIntermediate:
            if let designatingCharset { lineDrawing[designatingCharset] = scalar == "0" }
            designatingCharset = nil
            parserState = .ground

        case .csi:
            if val >= 0x40 && val <= 0x7E {
                handleCSI(final: scalar, params: csiParams)
                parserState = .ground
            } else if val == 0x1B {
                parserState = .escape
            } else if val >= 0x20 && val <= 0x3F {
                csiParams.unicodeScalars.append(scalar)
            }

        case .osc:
            if val == 0x07 { // BEL terminates OSC
                handleOSC(oscBuffer)
                parserState = .ground
            } else if val == 0x1B {
                parserState = .oscEscape
            } else {
                if oscBuffer.count < 1024 {
                    oscBuffer.unicodeScalars.append(scalar)
                }
            }

        case .oscEscape:
            if scalar == "\\" {
                handleOSC(oscBuffer)
            }
            parserState = .ground

        case .dcs:
            if val == 0x1B {
                parserState = .dcsEscape
            }

        case .dcsEscape:
            if scalar == "\\" {
                parserState = .ground
            } else {
                parserState = .dcs
            }
        }
    }

    // MARK: - Active Grid Mutation Helpers

    private func withActiveGrid(_ body: (inout [[TerminalCell]]) -> Void) {
        if isUsingAlternateScreen {
            body(&altLines)
        } else {
            body(&primaryLines)
        }
    }

    private func putCharacter(_ ch: Character, columns: Int = 1) {
        if pendingWrap || (columns > 1 && cursorCol + columns > cols && autowrap) {
            cursorCol = 0
            lineFeed()
            pendingWrap = false
        }
        lastPrinted = ch
        let r = cursorRow
        let c = max(0, min(cursorCol, cols - columns))
        let end = min(cols, c + columns)
        let style = currentStyle
        let shifts = insertMode
        withActiveGrid { grid in
            if shifts {
                grid[r].insert(contentsOf: repeatElement(.blank, count: end - c), at: c)
                grid[r].removeLast(end - c)
            }
            // Overwriting half of a wide character erases the other half
            if c > 0, grid[r][c].isSpacer {
                var lead = c
                while lead > 0, grid[r][lead].isSpacer { grid[r][lead].char = " "; lead -= 1 }
                grid[r][lead].char = " "
            }
            var after = end
            while after < grid[r].count, grid[r][after].isSpacer { grid[r][after].char = " "; after += 1 }
            grid[r][c] = TerminalCell(char: ch, style: style)
            for spacer in (c + 1)..<max(c + 1, end) {
                grid[r][spacer] = TerminalCell(char: TerminalCell.spacerCharacter, style: style)
            }
        }
        if end >= cols {
            cursorCol = cols - 1
            pendingWrap = autowrap
        } else {
            cursorCol = end
        }
    }

    private func lineFeed() {
        pendingWrap = false
        if cursorRow == scrollBottom {
            scrollUp(lines: 1, top: scrollTop, bottom: scrollBottom)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    private func reverseIndex() {
        pendingWrap = false
        if cursorRow == scrollTop {
            scrollDown(lines: 1, top: scrollTop, bottom: scrollBottom)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    private func appendToScrollback(_ row: [TerminalCell]) {
        // Blank cells to the right of the text are implied; storing them dominated memory.
        let used = (row.lastIndex { $0 != .blank } ?? -1) + 1
        scrollback.append(used == row.count ? row : Array(row[..<used]))
        // Trimming in batches keeps a long build log from shifting 4,000 rows on every line
        if scrollback.count > Self.maxScrollbackLines + 256 {
            scrollback.removeFirst(scrollback.count - Self.maxScrollbackLines)
        }
    }

    private func scrollUp(lines count: Int, top: Int, bottom: Int) {
        let clampedTop = max(0, min(rows - 1, top))
        let clampedBottom = max(clampedTop, min(rows - 1, bottom))
        let n = min(count, clampedBottom - clampedTop + 1)
        guard n > 0 else { return }

        let blankStyle = currentStyle
        if !isUsingAlternateScreen && clampedTop == 0 && clampedBottom == rows - 1 {
            for i in 0..<n {
                appendToScrollback(primaryLines[i])
            }
        }

        withActiveGrid { grid in
            for r in clampedTop..<(clampedBottom - n + 1) {
                grid[r] = grid[r + n]
            }
            for r in (clampedBottom - n + 1)...clampedBottom {
                grid[r] = Self.makeBlankRow(cols: cols, style: blankStyle)
            }
        }
    }

    private func scrollDown(lines count: Int, top: Int, bottom: Int) {
        let clampedTop = max(0, min(rows - 1, top))
        let clampedBottom = max(clampedTop, min(rows - 1, bottom))
        let n = min(count, clampedBottom - clampedTop + 1)
        guard n > 0 else { return }

        let blankStyle = currentStyle
        withActiveGrid { grid in
            for r in stride(from: clampedBottom, through: clampedTop + n, by: -1) {
                grid[r] = grid[r - n]
            }
            for r in clampedTop..<(clampedTop + n) {
                grid[r] = Self.makeBlankRow(cols: cols, style: blankStyle)
            }
        }
    }

    private func saveCursor() {
        let snapshot = SavedCursor(row: cursorRow, col: cursorCol, style: currentStyle, pendingWrap: pendingWrap)
        if isUsingAlternateScreen {
            savedAltCursor = snapshot
        } else {
            savedPrimaryCursor = snapshot
        }
    }

    private func restoreCursor() {
        let snapshot = isUsingAlternateScreen ? savedAltCursor : savedPrimaryCursor
        cursorRow = max(0, min(rows - 1, snapshot.row))
        cursorCol = max(0, min(cols - 1, snapshot.col))
        currentStyle = snapshot.style
        pendingWrap = snapshot.pendingWrap
    }

    private func enterAlternateScreen(saveCursorFirst: Bool) {
        guard !isUsingAlternateScreen else { return }
        if saveCursorFirst {
            cursorBeforeAlternate = SavedCursor(row: cursorRow, col: cursorCol, style: currentStyle, pendingWrap: pendingWrap)
        }
        isUsingAlternateScreen = true
        altLines = Self.makeBlankGrid(rows: rows, cols: cols)
        cursorRow = 0
        cursorCol = 0
        pendingWrap = false
        scrollTop = 0
        scrollBottom = rows - 1
    }

    private func exitAlternateScreen(restoreCursorAfter: Bool) {
        guard isUsingAlternateScreen else { return }
        isUsingAlternateScreen = false
        scrollTop = 0
        scrollBottom = rows - 1
        if restoreCursorAfter {
            cursorRow = max(0, min(rows - 1, cursorBeforeAlternate.row))
            cursorCol = max(0, min(cols - 1, cursorBeforeAlternate.col))
            currentStyle = cursorBeforeAlternate.style
            pendingWrap = cursorBeforeAlternate.pendingWrap
        }
    }

    private func resetTerminal() {
        isUsingAlternateScreen = false
        primaryLines = Self.makeBlankGrid(rows: rows, cols: cols)
        altLines = Self.makeBlankGrid(rows: rows, cols: cols)
        cursorRow = 0
        cursorCol = 0
        pendingWrap = false
        scrollTop = 0
        scrollBottom = rows - 1
        currentStyle = .default
        cursorVisible = true
        applicationCursorKeys = false
        bracketedPasteMode = false
        resetInputModes()
        tabStops = Self.defaultTabStops
    }

    /// Turns off modes a program left on when it was killed, so the next shell isn't sent mouse codes.
    func resetInputModes() {
        applicationCursorKeys = false
        bracketedPasteMode = false
        mouseMode = 0
        mouseUsesSGR = false
        reportsFocus = false
        cursorVisible = true
        autowrap = true
        insertMode = false
        lineDrawing = [false, false]
        activeCharset = 0
    }

    func leaveAlternateScreen() {
        exitAlternateScreen(restoreCursorAfter: true)
    }

    // MARK: - OSC & CSI Dispatch

    private func handleOSC(_ raw: String) {
        guard let semi = raw.firstIndex(of: ";") else { return }
        let code = raw[..<semi]
        let payload = String(raw[raw.index(after: semi)...])
        if code == "0" || code == "1" || code == "2" {
            let clean = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { windowTitle = clean }
        } else if code == "7" {
            // OSC 7: `file://hostname/Users/...`. A remote shell reports folders that don't exist here.
            if let url = URL(string: payload), url.isFileURL, FileManager.default.fileExists(atPath: url.path) {
                reportedWorkingDirectory = url.path
            }
        } else if payload == "?", code == "10" || code == "11" {
            // Editors ask for the colors to choose a light or dark theme
            let color = code == "10" ? "eded/eded/eded" : "0e0e/0f0f/1212"
            reply("\u{1B}]\(code);rgb:\(color)\u{1B}\\")
        }
    }

    private func reply(_ text: String) {
        // A program can't make the queue grow without reading it
        if replies.count < 4096 { replies.append(contentsOf: text.utf8) }
    }

    private func handleCSI(final: UnicodeScalar, params: String) {
        let isPrivate = params.hasPrefix("?")
        let isSecondary = params.hasPrefix(">") || params.hasPrefix("=") || params.hasPrefix("<")
        if params.unicodeScalars.contains(where: { (0x20...0x2F).contains($0.value) }) {
            if params == "!", final == "p" { // DECSTR soft reset
                resetInputModes()
                currentStyle = .default
                scrollTop = 0
                scrollBottom = rows - 1
            }
            return
        }
        let stripped = (isPrivate || isSecondary) ? String(params.dropFirst()) : params
        let nums: [Int] = stripped.isEmpty
            ? []
            : stripped.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }

        func param(_ index: Int, default def: Int) -> Int {
            guard index < nums.count else { return def }
            let v = nums[index]
            return v == 0 ? def : v
        }

        if isPrivate {
            switch final {
            case "h": // DECSET
                for mode in nums {
                    switch mode {
                    case 1: applicationCursorKeys = true
                    case 7: autowrap = true
                    case 25: cursorVisible = true
                    case 1000, 1002, 1003: mouseMode = mode
                    case 1004: reportsFocus = true
                    case 1006: mouseUsesSGR = true
                    case 47, 1047: enterAlternateScreen(saveCursorFirst: false)
                    case 1049: enterAlternateScreen(saveCursorFirst: true)
                    case 2004: bracketedPasteMode = true
                    default: break
                    }
                }
            case "l": // DECRST
                for mode in nums {
                    switch mode {
                    case 1: applicationCursorKeys = false
                    case 7: autowrap = false
                    case 25: cursorVisible = false
                    case 1000, 1002, 1003: mouseMode = 0
                    case 1004: reportsFocus = false
                    case 1006: mouseUsesSGR = false
                    case 47, 1047: exitAlternateScreen(restoreCursorAfter: false)
                    case 1049: exitAlternateScreen(restoreCursorAfter: true)
                    case 2004: bracketedPasteMode = false
                    default: break
                    }
                }
            default:
                break
            }
            return
        }

        if isSecondary {
            if final == "c", params.hasPrefix(">") { reply("\u{1B}[>0;276;0c") }
            return
        }

        switch final {
        case "m": // SGR
            applySGR(params)

        case "c": // DA: a VT220 with color
            reply("\u{1B}[?62;22c")

        case "n": // DSR
            if nums.first == 5 { reply("\u{1B}[0n") }
            if nums.first == 6 { reply("\u{1B}[\(cursorRow + 1);\(cursorCol + 1)R") }

        case "h", "l": // SM / RM
            if nums.contains(4) { insertMode = final == "h" }

        case "b": // REP repeat the last character
            let columns = max(1, lastPrinted.unicodeScalars.first.map(TerminalWidth.columns) ?? 1)
            for _ in 0..<min(param(0, default: 1), cols * rows) { putCharacter(lastPrinted, columns: columns) }

        case "I": // CHT forward tabs
            pendingWrap = false
            for _ in 0..<min(param(0, default: 1), cols) { cursorCol = tabStop(after: cursorCol) }

        case "Z": // CBT backward tabs
            pendingWrap = false
            for _ in 0..<min(param(0, default: 1), cols) { cursorCol = tabStop(before: cursorCol) }

        case "g": // TBC clear tab stops
            if nums.first == 3 { tabStops.removeAll() } else { tabStops.remove(cursorCol) }

        case "H", "f": // CUP / HVP (1-based row;col)
            pendingWrap = false
            cursorRow = max(0, min(rows - 1, param(0, default: 1) - 1))
            cursorCol = max(0, min(cols - 1, param(1, default: 1) - 1))

        case "A": // CUU Cursor Up
            pendingWrap = false
            cursorRow = max(cursorRow >= scrollTop ? scrollTop : 0, cursorRow - param(0, default: 1))

        case "B", "e": // CUD Cursor Down
            pendingWrap = false
            cursorRow = min(cursorRow <= scrollBottom ? scrollBottom : rows - 1, cursorRow + param(0, default: 1))

        case "C", "a": // CUF Cursor Forward
            pendingWrap = false
            cursorCol = min(cols - 1, cursorCol + param(0, default: 1))

        case "D": // CUB Cursor Back
            pendingWrap = false
            cursorCol = max(0, cursorCol - param(0, default: 1))

        case "E": // CNL Cursor Next Line
            pendingWrap = false
            cursorRow = min(scrollBottom, cursorRow + param(0, default: 1))
            cursorCol = 0

        case "F": // CPL Cursor Previous Line
            pendingWrap = false
            cursorRow = max(scrollTop, cursorRow - param(0, default: 1))
            cursorCol = 0

        case "G", "`": // CHA Cursor Horizontal Absolute (1-based col)
            pendingWrap = false
            cursorCol = max(0, min(cols - 1, param(0, default: 1) - 1))

        case "d": // VPA Line Position Absolute (1-based row)
            pendingWrap = false
            cursorRow = max(0, min(rows - 1, param(0, default: 1) - 1))

        case "J": // ED Erase in Display
            pendingWrap = false
            let mode = nums.first ?? 0
            let blank = TerminalCell.blank(style: currentStyle)
            withActiveGrid { grid in
                switch mode {
                case 0: // Cursor to end of screen
                    for c in cursorCol..<cols { grid[cursorRow][c] = blank }
                    if cursorRow + 1 < rows {
                        for r in (cursorRow + 1)..<rows {
                            grid[r] = Self.makeBlankRow(cols: cols, style: currentStyle)
                        }
                    }
                case 1: // Start of screen to cursor
                    if cursorRow > 0 {
                        for r in 0..<cursorRow {
                            grid[r] = Self.makeBlankRow(cols: cols, style: currentStyle)
                        }
                    }
                    for c in 0...cursorCol { grid[cursorRow][c] = blank }
                case 2: // Entire screen
                    for r in 0..<rows {
                        grid[r] = Self.makeBlankRow(cols: cols, style: currentStyle)
                    }
                default:
                    break
                }
            }
            if mode == 3 && !isUsingAlternateScreen {
                scrollback.removeAll(keepingCapacity: true)
            }

        case "K": // EL Erase in Line
            pendingWrap = false
            let mode = nums.first ?? 0
            let blank = TerminalCell.blank(style: currentStyle)
            withActiveGrid { grid in
                switch mode {
                case 0:
                    for c in cursorCol..<cols { grid[cursorRow][c] = blank }
                case 1:
                    for c in 0...cursorCol { grid[cursorRow][c] = blank }
                case 2:
                    grid[cursorRow] = Self.makeBlankRow(cols: cols, style: currentStyle)
                default:
                    break
                }
            }

        case "X": // ECH Erase Characters
            let n = param(0, default: 1)
            let blank = TerminalCell.blank(style: currentStyle)
            withActiveGrid { grid in
                let end = min(cols, cursorCol + n)
                for c in cursorCol..<end { grid[cursorRow][c] = blank }
            }

        case "P": // DCH Delete Characters
            let n = min(param(0, default: 1), cols - cursorCol)
            let blank = TerminalCell.blank(style: currentStyle)
            withActiveGrid { grid in
                guard n > 0 else { return }
                for c in cursorCol..<(cols - n) {
                    grid[cursorRow][c] = grid[cursorRow][c + n]
                }
                for c in (cols - n)..<cols {
                    grid[cursorRow][c] = blank
                }
            }

        case "@": // ICH Insert Blank Characters
            let n = min(param(0, default: 1), cols - cursorCol)
            let blank = TerminalCell.blank(style: currentStyle)
            withActiveGrid { grid in
                guard n > 0 else { return }
                for c in stride(from: cols - 1, through: cursorCol + n, by: -1) {
                    grid[cursorRow][c] = grid[cursorRow][c - n]
                }
                for c in cursorCol..<(cursorCol + n) {
                    grid[cursorRow][c] = blank
                }
            }

        case "L": // IL Insert Lines
            if cursorRow >= scrollTop && cursorRow <= scrollBottom {
                scrollDown(lines: param(0, default: 1), top: cursorRow, bottom: scrollBottom)
            }

        case "M": // DL Delete Lines
            if cursorRow >= scrollTop && cursorRow <= scrollBottom {
                scrollUp(lines: param(0, default: 1), top: cursorRow, bottom: scrollBottom)
            }

        case "S": // SU Scroll Up
            scrollUp(lines: param(0, default: 1), top: scrollTop, bottom: scrollBottom)

        case "T": // SD Scroll Down
            scrollDown(lines: param(0, default: 1), top: scrollTop, bottom: scrollBottom)

        case "r": // DECSTBM Set Top and Bottom Margins
            let top = max(0, min(rows - 1, param(0, default: 1) - 1))
            let bottom = max(0, min(rows - 1, param(1, default: rows) - 1))
            if top < bottom {
                scrollTop = top
                scrollBottom = bottom
            } else {
                scrollTop = 0
                scrollBottom = rows - 1
            }
            cursorRow = 0
            cursorCol = 0
            pendingWrap = false

        case "s": // SCP Save Cursor Position
            saveCursor()

        case "u": // RCP Restore Cursor Position
            restoreCursor()

        default:
            break
        }
    }

    private func applySGR(_ params: String) {
        if !params.contains(":") {
            applySGR(params.isEmpty ? [0] : params.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 })
            return
        }
        // `4:3` (curly underline) and `38:2::r:g:b` (true color) group their arguments with colons
        for group in params.split(separator: ";", omittingEmptySubsequences: false) {
            var codes = group.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
            if codes.count > 5, codes[1] == 2 { codes.remove(at: 2) }
            if codes.count > 1, codes[0] == 4 { codes = [codes[1] == 0 ? 24 : 4] }
            applySGR(codes.isEmpty ? [0] : codes)
        }
    }

    private func applySGR(_ codes: [Int]) {
        var i = 0
        while i < codes.count {
            let c = codes[i]
            switch c {
            case 0:
                currentStyle = .default
            case 1:
                currentStyle.flags |= TerminalCellStyle.boldBit
            case 2:
                currentStyle.flags |= TerminalCellStyle.dimBit
            case 3:
                currentStyle.flags |= TerminalCellStyle.italicBit
            case 4:
                currentStyle.flags |= TerminalCellStyle.underlineBit
            case 7:
                currentStyle.flags |= TerminalCellStyle.inverseBit
            case 8:
                currentStyle.flags |= TerminalCellStyle.hiddenBit
            case 9:
                currentStyle.flags |= TerminalCellStyle.strikeBit
            case 22:
                currentStyle.flags &= ~(TerminalCellStyle.boldBit | TerminalCellStyle.dimBit)
            case 23:
                currentStyle.flags &= ~TerminalCellStyle.italicBit
            case 24:
                currentStyle.flags &= ~TerminalCellStyle.underlineBit
            case 27:
                currentStyle.flags &= ~TerminalCellStyle.inverseBit
            case 28:
                currentStyle.flags &= ~TerminalCellStyle.hiddenBit
            case 29:
                currentStyle.flags &= ~TerminalCellStyle.strikeBit
            case 30...37:
                currentStyle.fg = .ansi16(UInt8(c - 30))
            case 39:
                currentStyle.fg = .defaultFG
            case 40...47:
                currentStyle.bg = .ansi16(UInt8(c - 40))
            case 49:
                currentStyle.bg = .defaultBG
            case 90...97:
                currentStyle.fg = .ansi16(UInt8(c - 90 + 8))
            case 100...107:
                currentStyle.bg = .ansi16(UInt8(c - 100 + 8))
            case 38, 48:
                let isFG = (c == 38)
                if i + 2 < codes.count && codes[i + 1] == 5 {
                    let color = TerminalColor.ansi256(UInt8(max(0, min(255, codes[i + 2]))))
                    if isFG { currentStyle.fg = color } else { currentStyle.bg = color }
                    i += 2
                } else if i + 4 < codes.count && codes[i + 1] == 2 {
                    let r = UInt8(max(0, min(255, codes[i + 2])))
                    let g = UInt8(max(0, min(255, codes[i + 3])))
                    let b = UInt8(max(0, min(255, codes[i + 4])))
                    let color = TerminalColor.rgb(r, g, b)
                    if isFG { currentStyle.fg = color } else { currentStyle.bg = color }
                    i += 4
                }
            default:
                break
            }
            i += 1
        }
    }
}

// MARK: - Writing to the Shell

/// Sends input to the shell. A terminal takes only about 1 KB at a time, so whatever doesn't fit waits here
/// instead of being dropped. Used only on the session's I/O queue.
private nonisolated final class PTYWriter: @unchecked Sendable {
    let fd: Int32
    private let queue: DispatchQueue
    private var pending: [UInt8] = []
    private var sent = 0
    private var retryDelay = 2
    private var retryScheduled = false
    private var isClosed = false

    init(fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        self.queue = queue
    }

    func send(_ bytes: [UInt8]) {
        guard !isClosed else { return }
        pending.append(contentsOf: bytes)
        flush()
    }

    /// Ctrl+C must not wait behind a paste the program isn't reading.
    func interrupt() {
        guard !isClosed else { return }
        if pending.isEmpty {
            send([0x03])
        } else {
            pending.removeAll()
            sent = 0
            let group = tcgetpgrp(fd)
            if group > 0 { _ = kill(-group, SIGINT) }
        }
    }

    func flush() {
        while !isClosed, sent < pending.count {
            let n = pending.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, $0.count - sent) }
            if n > 0 {
                sent += n
                retryDelay = 2
            } else if n < 0, errno == EINTR {
                continue
            } else if n < 0, errno == EAGAIN {
                retryLater()
                return
            } else {
                break
            }
        }
        pending.removeAll()
        sent = 0
    }

    private func retryLater() {
        guard !retryScheduled else { return }
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(retryDelay)) { [self] in
            retryScheduled = false
            flush()
        }
        retryDelay = min(retryDelay * 2, 100)
    }

    func close() {
        isClosed = true
        pending.removeAll()
        Darwin.close(fd)
    }
}

// MARK: - Native Darwin POSIX PTY Interactive Terminal Session (Zero Dependencies)

/// Interactive macOS terminal session backed by a real Darwin POSIX PTY (`openpty` + `posix_spawn`
/// with `POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT`, zero unsafe `fork()` in multithreaded
/// SwiftUI/AppKit GUI processes), non-blocking `DispatchSourceRead`, `DispatchSourceProcess` reaping,
/// and a true 2D VT100/xterm-256color `TerminalScreenGrid` with alternate screen buffer & 4,000-line scrollback.
@Observable
final class NativeTerminalSession {
    private nonisolated static let activeChildPIDsLock = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])

    nonisolated static func registerActiveChildPID(_ pid: pid_t) {
        guard pid > 0 else { return }
        _ = activeChildPIDsLock.withLock { $0.insert(pid) }
    }

    nonisolated static func unregisterActiveChildPID(_ pid: pid_t) {
        guard pid > 0 else { return }
        _ = activeChildPIDsLock.withLock { $0.remove(pid) }
    }

    /// Synchronous process-group teardown for `applicationWillTerminate` so no orphan login shells
    /// or child dev servers survive app quit.
    nonisolated static func stopAllActiveSessions() {
        let pids = activeChildPIDsLock.withLock { set -> [pid_t] in
            let list = Array(set)
            set.removeAll(keepingCapacity: false)
            return list
        }
        guard !pids.isEmpty else { return }
        for pid in pids where pid > 0 {
            _ = kill(-pid, SIGHUP)
            _ = kill(pid, SIGHUP)
            _ = kill(-pid, SIGTERM)
            _ = kill(pid, SIGTERM)
        }
        usleep(120_000)
        for pid in pids where pid > 0 {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == 0 {
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
                _ = waitpid(pid, &status, WNOHANG)
            }
        }
    }

    var isRunning: Bool = false
    var currentDirectory: String
    var outputVersion: Int = 0
    var statusTitle: String = NativeTerminalSession.userShellName
    var shellName: String { Self.userShellName }

    /// Lock-protected 2D VT100/xterm-256color cell-grid parsed off-MainActor on `ioQueue` and
    /// snapshotted briefly during CoreText rendering (zero MainActor stalls under 1 MB PTY bursts).
    private nonisolated let gridBox = OSAllocatedUnfairLock<TerminalScreenGrid>(
        uncheckedState: TerminalScreenGrid(cols: 100, rows: 24)
    )
    private nonisolated let cwdBox = OSAllocatedUnfairLock<String>(initialState: "")
    private nonisolated let flushScheduledLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    private let ioQueue = DispatchQueue(label: "akash.silicon.pty.io", qos: .userInteractive)

    private var writer: PTYWriter?
    private var childPID: pid_t = 0
    private var readSource: (any DispatchSourceRead)?
    private var processSource: (any DispatchSourceProcess)?
    private var lastCols: UInt16 = 100
    private var lastRows: UInt16 = 24

    /// The user's own login shell, as set in their account.
    nonisolated static let userShell: String = {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if Darwin.access(path, X_OK) == 0 { return path }
        }
        return "/bin/zsh"
    }()

    nonisolated static let userShellName = (userShell as NSString).lastPathComponent

    /// The app's environment without what Xcode's debugger adds to it. The login shell adds the rest itself.
    private nonisolated static func shellEnvironment(directory: String) -> [String: String] {
        let debuggerPrefixes = ["DYLD_", "__XCODE", "__XPC_DYLD", "OS_ACTIVITY_", "Malloc", "NSUnbuffered", "MTL_", "SWIFTUI_"]
        var env = ProcessInfo.processInfo.environment.filter { key, _ in
            !debuggerPrefixes.contains { key.hasPrefix($0) }
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Silicon"
        env["CLICOLOR"] = "1"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["SHELL"] = userShell
        env["PWD"] = directory
        return env
    }

    init(initialDirectory: String? = nil) {
        let dir = initialDirectory ?? WorkspaceContextBridge.shared.activeWorkspacePath ?? NSHomeDirectory()
        self.currentDirectory = dir
        self.cwdBox.withLock { $0 = dir }
        activateBufferBridge()
    }

    deinit {
        stop()
    }

    nonisolated func withGrid<R>(_ body: (TerminalScreenGrid) -> R) -> R {
        gridBox.withLockUnchecked { grid in
            body(grid)
        }
    }

    /// Registers this session as the active lazy provider for `TerminalBufferBridge`.
    func activateBufferBridge() {
        let gridBox = self.gridBox
        let cwdBox = self.cwdBox
        TerminalBufferBridge.shared.registerProvider { maxLines in
            let cwd = cwdBox.withLock { $0 }
            let text = gridBox.withLockUnchecked { $0.plainTextSnapshot(maxLines: maxLines) }
            return (cwd, text)
        }
    }

    var plainTextForBridge: String {
        withGrid { $0.plainTextSnapshot(maxLines: 120) }
    }

    // MARK: - Start / Restart / Stop

    func startIfNeeded(in directory: String? = nil) {
        if let directory, !directory.isEmpty {
            currentDirectory = directory
            cwdBox.withLock { $0 = directory }
        }
        activateBufferBridge()
        guard !isRunning else { return }
        start(in: currentDirectory)
    }

    func restart(in directory: String? = nil) {
        stop()
        gridBox.withLockUnchecked { $0.clearAll() }
        let target = directory ?? WorkspaceContextBridge.shared.activeWorkspacePath ?? currentDirectory
        currentDirectory = target
        cwdBox.withLock { $0 = target }
        activateBufferBridge()
        start(in: target)
    }

    func start(in directory: String) {
        stop()
        currentDirectory = directory
        cwdBox.withLock { $0 = directory }
        activateBufferBridge()

        var mFD: Int32 = -1
        var sFD: Int32 = -1
        var winSize = winsize(
            ws_row: lastRows,
            ws_col: lastCols,
            ws_xpixel: 0,
            ws_ypixel: 0
        )

        guard openpty(&mFD, &sFD, nil, nil, &winSize) == 0 else {
            appendSystemNotice("Failed to allocate POSIX PTY (errno \(errno)).\n")
            return
        }

        // Prevent FD leaks across concurrent spawns (openpty does not set O_CLOEXEC)
        _ = fcntl(mFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(sFD, F_SETFD, FD_CLOEXEC)

        // Set non-blocking reads on master FD
        let currentFlags = fcntl(mFD, F_GETFL)
        if currentFlags >= 0 {
            _ = fcntl(mFD, F_SETFL, currentFlags | O_NONBLOCK)
        }

        // Lets the terminal erase a whole accented or emoji character when a password prompt handles Backspace
        var modes = termios()
        if tcgetattr(sFD, &modes) == 0 {
            modes.c_iflag |= tcflag_t(IUTF8)
            _ = tcsetattr(sFD, TCSANOW, &modes)
        }
        let slavePath = String(cString: ptsname(mFD))
        let env = Self.shellEnvironment(directory: directory)

        // Configure Darwin posix_spawn (100% fork-safe in multithreaded Swift/AppKit GUI)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        posix_spawn_file_actions_adddup2(&actions, sFD, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, sFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, sFD, STDERR_FILENO)
        posix_spawn_file_actions_addchdir(&actions, directory)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }

        let spawnFlags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        posix_spawnattr_setflags(&attr, spawnFlags)

        var defaultSigSet = sigset_t()
        sigemptyset(&defaultSigSet)
        for signal in [SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGALRM, SIGTERM, SIGTSTP, SIGCONT, SIGCHLD, SIGTTIN, SIGTTOU, SIGWINCH] {
            sigaddset(&defaultSigSet, signal)
        }
        posix_spawnattr_setsigdefault(&attr, &defaultSigSet)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)

        let shellPath = Self.userShell
        let shellName = Self.userShellName
        // A session gets its controlling terminal when its leader opens one, and zsh avoids doing that. Without
        // it /dev/tty fails: ssh and sudo can't ask for a password, and Ctrl+C and Ctrl+Z don't reach the
        // running program. So bash opens the terminal, then turns into the user's shell (same process).
        // `-l` marks it as a login shell; `-p` keeps bash from reading startup files of its own.
        let launcher = "/bin/bash"
        let argvStrings = [launcher, "-p", "-c", #"exec <>"$0" >&0 2>&0; exec -l -a "$2" "$1""#, slavePath, shellPath, shellName]
        let envStrings = env.map { "\($0.key)=\($0.value)" }

        let cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        let cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv { free(ptr) }
            for ptr in cEnvp { free(ptr) }
        }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, launcher, &actions, &attr, cArgv, cEnvp)

        // Close slave FD in parent immediately so EOF is delivered cleanly when child exits
        Darwin.close(sFD)

        guard spawnStatus == 0, pid > 0 else {
            Darwin.close(mFD)
            appendSystemNotice("Failed to start \(shellPath) (posix_spawn error \(spawnStatus)).\n")
            return
        }

        let writer = PTYWriter(fd: mFD, queue: ioQueue)
        self.writer = writer
        self.childPID = pid
        Self.registerActiveChildPID(pid)
        self.isRunning = true
        self.statusTitle = shellName

        // Monitor master FD via non-blocking kqueue DispatchSourceRead
        let source = DispatchSource.makeReadSource(fileDescriptor: mFD, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainMasterFD(writer)
        }
        source.setCancelHandler {
            writer.close()
        }
        self.readSource = source
        source.resume()

        // Monitor child exit cleanly via DispatchSourceProcess (zero zombie processes)
        let procSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ioQueue)
        procSource.setEventHandler { [weak self] in
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
            Self.unregisterActiveChildPID(pid)
            Task { @MainActor [weak self] in
                guard let self, self.childPID == pid else { return }
                self.isRunning = false
                self.gridBox.withLockUnchecked { grid in
                    grid.leaveAlternateScreen()
                    grid.resetInputModes()
                }
                self.appendSystemNotice("\n[Shell ended. Press Return to start a new one.]\n")
            }
        }
        self.processSource = procSource
        procSource.resume()
    }

    func stop() {
        let pid = childPID
        childPID = 0
        isRunning = false

        if let procSource = processSource {
            procSource.cancel()
            processSource = nil
        }

        if pid > 0 {
            Self.unregisterActiveChildPID(pid)
            _ = kill(-pid, SIGHUP)
            _ = kill(pid, SIGHUP)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.4) {
                var status: Int32 = 0
                if waitpid(pid, &status, WNOHANG) == 0 {
                    _ = kill(-pid, SIGTERM)
                    _ = kill(pid, SIGTERM)
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) {
                        var finalStatus: Int32 = 0
                        if waitpid(pid, &finalStatus, WNOHANG) == 0 {
                            _ = kill(-pid, SIGKILL)
                            _ = kill(pid, SIGKILL)
                            _ = waitpid(pid, &finalStatus, WNOHANG)
                        }
                    }
                }
            }
        }

        writer = nil
        readSource?.cancel() // Closes the terminal in its cancel handler
        readSource = nil
    }

    // MARK: - PTY I/O, Signals, Resize & Directory Sync

    func write(_ text: String) {
        guard !text.isEmpty else { return }
        writeBytes(Array(text.utf8))
    }

    func writeBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty, let writer else { return }
        ioQueue.async { writer.send(bytes) }
    }

    /// Pasted text arrives as typed text: line ends become Return, and it can't close the paste early.
    func paste(_ text: String) {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        if withGrid({ $0.bracketedPasteMode }) {
            write("\u{1B}[200~" + lines.replacingOccurrences(of: "\u{1B}", with: "") + "\u{1B}[201~")
        } else {
            write(lines)
        }
    }

    /// Ctrl+C. The terminal itself signals the program that is running in front.
    func sendInterrupt() {
        guard let writer else { return }
        ioQueue.async { writer.interrupt() }
    }

    func resize(cols: Int, rows: Int) {
        let safeCols = UInt16(max(20, min(cols, 500)))
        let safeRows = UInt16(max(4, min(rows, 200)))
        guard safeCols != lastCols || safeRows != lastRows else { return }
        lastCols = safeCols
        lastRows = safeRows
        gridBox.withLockUnchecked { $0.resize(cols: Int(safeCols), rows: Int(safeRows)) }
        outputVersion &+= 1

        guard let fd = writer?.fd, let source = readSource else { return }
        ioQueue.async {
            guard !source.isCancelled else { return }
            // The kernel tells the running program about the new size
            var ws = winsize(ws_row: safeRows, ws_col: safeCols, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(fd, TIOCSWINSZ, &ws)
        }
    }

    func changeDirectory(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        currentDirectory = trimmed
        cwdBox.withLock { $0 = trimmed }
        guard isRunning else { return }
        let escaped = trimmed.replacingOccurrences(of: "'", with: "'\\''")
        write("cd '\(escaped)'\r")
    }

    func clearScreen() {
        gridBox.withLockUnchecked { $0.clearKeepingCurrentLine() }
        TerminalBufferBridge.shared.update(cwd: currentDirectory, plainText: "")
        outputVersion &+= 1
    }

    // MARK: - Non-Blocking Master FD Drain & Off-MainActor 2D Grid Application (60fps Coalesced)

    /// Feeds raw PTY bytes directly into the lock-protected `TerminalScreenGrid` off the MainActor,
    /// then coalesces UI redraw notifications at 60fps (16ms). Exposed internally for stress testing.
    @discardableResult
    nonisolated func ingestPTYBytesOffMainActor(_ payload: Data) -> [UInt8] {
        guard !payload.isEmpty else { return [] }
        let (meta, replies): ((title: String?, cwd: String?), [UInt8]) = gridBox.withLockUnchecked { grid in
            grid.feed(payload)
            return ((grid.windowTitle, grid.reportedWorkingDirectory), grid.takeReplies())
        }
        if let cwd = meta.cwd, !cwd.isEmpty {
            cwdBox.withLock { $0 = cwd }
        }
        scheduleCoalescedFlush(title: meta.title, cwd: meta.cwd)
        return replies
    }

    private nonisolated func scheduleCoalescedFlush(title: String?, cwd: String?) {
        let shouldSchedule: Bool = flushScheduledLock.withLock { scheduled in
            if scheduled { return false }
            scheduled = true
            return true
        }
        guard shouldSchedule else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
            guard let self else { return }
            self.flushScheduledLock.withLock { $0 = false }
            let latestMeta: (title: String?, cwd: String?) = self.gridBox.withLockUnchecked { grid in
                (grid.windowTitle ?? title, grid.reportedWorkingDirectory ?? cwd)
            }
            if let t = latestMeta.title, !t.isEmpty, t != self.statusTitle {
                self.statusTitle = t
            }
            if let c = latestMeta.cwd, !c.isEmpty, c != self.currentDirectory {
                self.currentDirectory = c
                self.cwdBox.withLock { $0 = c }
            }
            self.outputVersion &+= 1
        }
    }

    private nonisolated func drainMasterFD(_ writer: PTYWriter) {
        let fd = writer.fd
        var collected = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var reachedEOF = false

        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                collected.append(contentsOf: chunk[0..<n])
                if collected.count >= 65_536 { break }
            } else if n == 0 {
                reachedEOF = true
                break
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    reachedEOF = true
                    break
                }
            }
        }

        if !collected.isEmpty {
            writer.send(ingestPTYBytesOffMainActor(collected))
        }
        if reachedEOF {
            Task { @MainActor [weak self] in
                guard let self, self.writer === writer else { return }
                self.readSource?.cancel()
                self.readSource = nil
                self.writer = nil
                self.isRunning = false
            }
        }
    }

    private func appendSystemNotice(_ message: String) {
        gridBox.withLockUnchecked { $0.appendSystemNotice(message) }
        outputVersion &+= 1
    }
}
