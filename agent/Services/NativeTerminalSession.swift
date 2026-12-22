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

    var fg: TerminalColor = .defaultFG
    var bg: TerminalColor = .defaultBG
    var flags: UInt8 = 0

    static let `default` = TerminalCellStyle()

    var isBold: Bool { (flags & Self.boldBit) != 0 }
    var isDim: Bool { (flags & Self.dimBit) != 0 }
    var isItalic: Bool { (flags & Self.italicBit) != 0 }
    var isUnderline: Bool { (flags & Self.underlineBit) != 0 }
    var isInverse: Bool { (flags & Self.inverseBit) != 0 }
}

nonisolated struct TerminalCell: Equatable, Sendable {
    var char: Character
    var style: TerminalCellStyle

    static let blank = TerminalCell(char: " ", style: .default)

    static func blank(style: TerminalCellStyle) -> TerminalCell {
        var s = TerminalCellStyle.default
        s.bg = style.bg
        return TerminalCell(char: " ", style: s)
    }
}

// MARK: - Full VT100 / xterm-256color 2D Screen Grid & Stateful Escape Parser

/// Real 2D VT100/xterm-256color terminal emulator grid with:
/// - Primary screen + 4,000-line scrollback ring buffer
/// - Alternate screen buffer (`\e[?1049h` / `\e[?1049l` for `vim`, `htop`, `lazygit`, `less`, `fzf`)
/// - Full CSI cursor movement, erase, insert/delete lines/chars, scroll margins (`DECSTBM`), reverse index
/// - SGR 16-color, 256-color, 24-bit TrueColor, bold/dim/italic/underline/inverse
/// - DEC Private Modes (`?1` application cursor keys, `?25` cursor visibility, `?2004` bracketed paste)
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
    private var savedAltCursor = SavedCursor()

    // Active SGR style & terminal modes
    private var currentStyle = TerminalCellStyle.default
    private(set) var cursorVisible: Bool = true
    private(set) var applicationCursorKeys: Bool = false
    private(set) var bracketedPasteMode: Bool = false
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
                let raw = String(row[cStart...cEnd].map(\.char))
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
            lines.append(Self.trimTrailingSpaces(String(row.map(\.char))))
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

        primaryLines = Self.resizeGrid(primaryLines, newRows: r, newCols: c)
        altLines = Self.resizeGrid(altLines, newRows: r, newCols: c)

        cols = c
        rows = r
        scrollTop = 0
        scrollBottom = r - 1
        cursorRow = max(0, min(r - 1, cursorRow))
        cursorCol = max(0, min(c - 1, cursorCol))
        pendingWrap = false
    }

    private static func resizeGrid(_ grid: [[TerminalCell]], newRows: Int, newCols: Int) -> [[TerminalCell]] {
        var resized = grid.map { row -> [TerminalCell] in
            if row.count == newCols { return row }
            if row.count > newCols { return Array(row.prefix(newCols)) }
            return row + Array(repeating: TerminalCell.blank, count: newCols - row.count)
        }
        if resized.count > newRows {
            resized = Array(resized.suffix(newRows))
        } else if resized.count < newRows {
            let needed = newRows - resized.count
            for _ in 0..<needed {
                resized.append(makeBlankRow(cols: newCols))
            }
        }
        return resized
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

        let decoded = String(decoding: bytes[0..<validLength], as: UTF8.self)
        for ch in decoded {
            // Fast path for single-scalar characters (covers all ASCII & control codes)
            if ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first {
                processScalar(scalar, character: ch)
            } else if ch == "\r\n" || (ch.unicodeScalars.first.map({ $0.value < 0x20 || $0.value == 0x1B }) == true) {
                // Swift combines "\r\n" into a single grapheme cluster; always dispatch control scalars individually
                for scalar in ch.unicodeScalars {
                    processScalar(scalar, character: Character(scalar))
                }
            } else {
                // Extended grapheme cluster (emoji, combining marks) in ground state
                if parserState == .ground {
                    putCharacter(ch)
                }
            }
        }
    }

    private func processScalar(_ scalar: UnicodeScalar, character: Character) {
        let val = scalar.value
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
                let nextTab = ((cursorCol / 8) + 1) * 8
                cursorCol = min(cols - 1, nextTab)
            case 0x07, 0x00, 0x0E, 0x0F: // BEL, NUL, SO, SI
                break
            default:
                if val >= 0x20 {
                    putCharacter(character)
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
            case "P", "^", "_": // DCS / PM / APC
                parserState = .dcs
            case "(", ")", "*", "+", "#", "%":
                parserState = .escapeIntermediate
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
            // Consume single charset/intermediate byte and return to ground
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

    private func putCharacter(_ ch: Character) {
        if pendingWrap {
            cursorCol = 0
            lineFeed()
            pendingWrap = false
        }
        let r = cursorRow
        let c = cursorCol
        let cell = TerminalCell(char: ch, style: currentStyle)
        withActiveGrid { grid in
            if r >= 0 && r < grid.count && c >= 0 && c < grid[r].count {
                grid[r][c] = cell
            }
        }
        if cursorCol >= cols - 1 {
            pendingWrap = true
        } else {
            cursorCol += 1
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

    private func scrollUp(lines count: Int, top: Int, bottom: Int) {
        let clampedTop = max(0, min(rows - 1, top))
        let clampedBottom = max(clampedTop, min(rows - 1, bottom))
        let n = min(count, clampedBottom - clampedTop + 1)
        guard n > 0 else { return }

        let blankStyle = currentStyle
        if !isUsingAlternateScreen && clampedTop == 0 && clampedBottom == rows - 1 {
            for i in 0..<n {
                // Blank cells to the right of the text are implied; storing them dominated memory.
                let row = primaryLines[i]
                let used = (row.lastIndex { $0 != .blank } ?? -1) + 1
                scrollback.append(used == row.count ? row : Array(row[..<used]))
            }
            if scrollback.count > Self.maxScrollbackLines {
                scrollback.removeFirst(scrollback.count - Self.maxScrollbackLines)
            }
        }

        withActiveGrid { grid in
            for r in clampedTop...(clampedBottom - n) {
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
        if saveCursorFirst {
            savedPrimaryCursor = SavedCursor(row: cursorRow, col: cursorCol, style: currentStyle, pendingWrap: pendingWrap)
        }
        guard !isUsingAlternateScreen else { return }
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
            cursorRow = max(0, min(rows - 1, savedPrimaryCursor.row))
            cursorCol = max(0, min(cols - 1, savedPrimaryCursor.col))
            currentStyle = savedPrimaryCursor.style
            pendingWrap = savedPrimaryCursor.pendingWrap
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
            // OSC 7: `file://hostname/Users/...`
            if let url = URL(string: payload), url.isFileURL, !url.path.isEmpty {
                reportedWorkingDirectory = url.path
            }
        }
    }

    private func handleCSI(final: UnicodeScalar, params: String) {
        let isPrivate = params.hasPrefix("?")
        let isSecondary = params.hasPrefix(">") || params.hasPrefix("=")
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
                    case 25: cursorVisible = true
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
                    case 25: cursorVisible = false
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

        if isSecondary { return }

        switch final {
        case "m": // SGR
            applySGR(nums.isEmpty ? [0] : nums)

        case "H", "f": // CUP / HVP (1-based row;col)
            pendingWrap = false
            cursorRow = max(0, min(rows - 1, param(0, default: 1) - 1))
            cursorCol = max(0, min(cols - 1, param(1, default: 1) - 1))

        case "A": // CUU Cursor Up
            pendingWrap = false
            cursorRow = max(scrollTop, cursorRow - param(0, default: 1))

        case "B": // CUD Cursor Down
            pendingWrap = false
            cursorRow = min(scrollBottom, cursorRow + param(0, default: 1))

        case "C": // CUF Cursor Forward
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
                case 2, 3: // Entire screen (+ scrollback for 3)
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
            case 22:
                currentStyle.flags &= ~(TerminalCellStyle.boldBit | TerminalCellStyle.dimBit)
            case 23:
                currentStyle.flags &= ~TerminalCellStyle.italicBit
            case 24:
                currentStyle.flags &= ~TerminalCellStyle.underlineBit
            case 27:
                currentStyle.flags &= ~TerminalCellStyle.inverseBit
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
    var statusTitle: String = "zsh"

    /// Lock-protected 2D VT100/xterm-256color cell-grid parsed off-MainActor on `ioQueue` and
    /// snapshotted briefly during CoreText rendering (zero MainActor stalls under 1 MB PTY bursts).
    private nonisolated let gridBox = OSAllocatedUnfairLock<TerminalScreenGrid>(
        uncheckedState: TerminalScreenGrid(cols: 100, rows: 24)
    )
    private nonisolated let cwdBox = OSAllocatedUnfairLock<String>(initialState: "")
    private nonisolated let flushScheduledLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    private let ioQueue = DispatchQueue(label: "akash.silicon.pty.io", qos: .userInteractive)

    private var masterFD: Int32 = -1
    private var childPID: pid_t = 0
    private var readSource: (any DispatchSourceRead)?
    private var processSource: (any DispatchSourceProcess)?
    private var lastCols: UInt16 = 100
    private var lastRows: UInt16 = 24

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
        clearScreen()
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

        // Build real macOS login environment with full ANSI 256-color / truecolor support
        var env = CodingWorkspaceEngine.shared.resolvedLoginEnvironment()
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["CLICOLOR"] = "1"
        env["CLICOLOR_FORCE"] = "1"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["LC_ALL"] = env["LC_ALL"] ?? "en_US.UTF-8"
        env["PWD"] = directory
        env.removeValue(forKey: "PAGER")
        env.removeValue(forKey: "GIT_PAGER")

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

        let spawnFlags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF)
        posix_spawnattr_setflags(&attr, spawnFlags)

        var defaultSigSet = sigset_t()
        sigemptyset(&defaultSigSet)
        sigaddset(&defaultSigSet, SIGINT)
        sigaddset(&defaultSigSet, SIGQUIT)
        sigaddset(&defaultSigSet, SIGTERM)
        sigaddset(&defaultSigSet, SIGPIPE)
        posix_spawnattr_setsigdefault(&attr, &defaultSigSet)

        let shellPath = "/bin/zsh"
        let argvStrings = [shellPath, "-i", "-l"]
        let envStrings = env.map { "\($0.key)=\($0.value)" }

        let cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        let cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv { free(ptr) }
            for ptr in cEnvp { free(ptr) }
        }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, shellPath, &actions, &attr, cArgv, cEnvp)

        // Close slave FD in parent immediately so EOF is delivered cleanly when child exits
        Darwin.close(sFD)

        guard spawnStatus == 0, pid > 0 else {
            Darwin.close(mFD)
            appendSystemNotice("Failed to spawn /bin/zsh (posix_spawn error \(spawnStatus)).\n")
            return
        }

        self.masterFD = mFD
        self.childPID = pid
        Self.registerActiveChildPID(pid)
        self.isRunning = true
        self.statusTitle = "zsh"

        // Monitor master FD via non-blocking kqueue DispatchSourceRead
        let source = DispatchSource.makeReadSource(fileDescriptor: mFD, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainMasterFD(mFD)
        }
        source.setCancelHandler {
            Darwin.close(mFD)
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
                self.appendSystemNotice("\n[Process exited — click Trash or + to start a fresh shell]\n")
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

        if let source = readSource {
            readSource = nil
            masterFD = -1
            source.cancel() // Closes masterFD inside cancelHandler
        } else if masterFD >= 0 {
            let fd = masterFD
            masterFD = -1
            Darwin.close(fd)
        }
    }

    // MARK: - PTY I/O, Signals, Resize & Directory Sync

    func write(_ text: String) {
        guard !text.isEmpty else { return }
        writeBytes(Array(text.utf8))
    }

    func writeBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        let fd = masterFD
        guard fd >= 0 else { return }
        ioQueue.async {
            bytes.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < rawBuf.count {
                    let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                    if n > 0 {
                        written += n
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }

    func sendInterrupt() {
        writeBytes([0x03]) // ETX (Ctrl+C)
        let pid = childPID
        if pid > 0 {
            let fgPgid = tcgetpgrp(masterFD)
            if fgPgid > 0 {
                _ = kill(-fgPgid, SIGINT)
            } else {
                _ = kill(-pid, SIGINT)
            }
        }
    }

    func resize(cols: Int, rows: Int) {
        let safeCols = UInt16(max(20, min(cols, 500)))
        let safeRows = UInt16(max(4, min(rows, 200)))
        guard safeCols != lastCols || safeRows != lastRows else { return }
        lastCols = safeCols
        lastRows = safeRows
        gridBox.withLockUnchecked { $0.resize(cols: Int(safeCols), rows: Int(safeRows)) }
        outputVersion &+= 1

        let fd = masterFD
        let pid = childPID
        guard fd >= 0 else { return }
        ioQueue.async {
            var ws = winsize(ws_row: safeRows, ws_col: safeCols, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(fd, TIOCSWINSZ, &ws)
            if pid > 0 {
                _ = kill(-pid, SIGWINCH)
            }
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
        gridBox.withLockUnchecked { $0.clearAll() }
        TerminalBufferBridge.shared.update(cwd: currentDirectory, plainText: "")
        outputVersion &+= 1
    }

    // MARK: - Non-Blocking Master FD Drain & Off-MainActor 2D Grid Application (60fps Coalesced)

    /// Feeds raw PTY bytes directly into the lock-protected `TerminalScreenGrid` off the MainActor,
    /// then coalesces UI redraw notifications at 60fps (16ms). Exposed internally for stress testing.
    nonisolated func ingestPTYBytesOffMainActor(_ payload: Data) {
        guard !payload.isEmpty else { return }
        let meta: (title: String?, cwd: String?) = gridBox.withLockUnchecked { grid in
            grid.feed(payload)
            return (grid.windowTitle, grid.reportedWorkingDirectory)
        }
        if let cwd = meta.cwd, !cwd.isEmpty {
            cwdBox.withLock { $0 = cwd }
        }
        scheduleCoalescedFlush(title: meta.title, cwd: meta.cwd)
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

    private nonisolated func drainMasterFD(_ fd: Int32) {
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
            ingestPTYBytesOffMainActor(collected)
        }
        if reachedEOF {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.readSource?.cancel()
                self.readSource = nil
                self.masterFD = -1
                self.isRunning = false
            }
        }
    }

    private func appendSystemNotice(_ message: String) {
        gridBox.withLockUnchecked { $0.appendSystemNotice(message) }
        outputVersion &+= 1
    }
}
