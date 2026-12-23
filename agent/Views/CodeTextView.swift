//
//  CodeTextView.swift
//  agent
//

import AppKit
import SwiftUI

// MARK: - Editor Commands

/// One list drives both the Edit menu and the keys the editor handles itself, so they can't disagree.
struct EditorCommand: Identifiable {
    let title: String
    let key: Character
    let modifiers: NSEvent.ModifierFlags
    let action: Selector

    var id: String { title }

    static let find: [EditorCommand] = [
        .init(title: "Find…", key: "f", modifiers: .command, action: #selector(CodeTextView.showFind(_:))),
        .init(title: "Find and Replace…", key: "f", modifiers: [.command, .option], action: #selector(CodeTextView.showReplace(_:))),
        .init(title: "Find Next", key: "g", modifiers: .command, action: #selector(CodeTextView.findNext(_:))),
        .init(title: "Find Previous", key: "g", modifiers: [.command, .shift], action: #selector(CodeTextView.findPrevious(_:))),
        .init(title: "Go to Line…", key: "g", modifiers: .control, action: #selector(CodeTextView.goToLine(_:))),
    ]

    static let lines: [EditorCommand] = [
        .init(title: "Toggle Comment", key: "/", modifiers: .command, action: #selector(CodeTextView.toggleComment(_:))),
        .init(title: "Indent", key: "]", modifiers: .command, action: #selector(CodeTextView.indentLines(_:))),
        .init(title: "Outdent", key: "[", modifiers: .command, action: #selector(CodeTextView.outdentLines(_:))),
        .init(title: "Delete Line", key: "k", modifiers: [.command, .shift], action: #selector(CodeTextView.deleteLines(_:))),
    ]

    /// Goes to whichever view has focus; only the code editor answers.
    func perform() {
        NSApp.sendAction(action, to: nil, from: nil)
    }

    var shortcut: KeyboardShortcut {
        var flags: EventModifiers = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return KeyboardShortcut(KeyEquivalent(key), modifiers: flags)
    }
}

extension CodeLanguage {
    /// What goes around a line to comment it out.
    var commentMarkers: (open: String, close: String) {
        switch self {
        case .python, .yaml, .shell, .plainText: return ("#", "")
        case .html, .markdown: return ("<!--", "-->")
        case .css: return ("/*", "*/")
        case .swift, .typescript, .javascript, .rust, .go, .cFamily, .json: return ("//", "")
        }
    }
}

// MARK: - Code Text View

/// NSTextView with the line editing keys programmers expect. Every edit is one undo step.
final class CodeTextView: NSTextView {
    var language: CodeLanguage = .plainText
    private(set) var indentUnit = "    "

    /// Uses the file's own indentation, so a Makefile keeps its tabs and a two-space project its two spaces.
    func detectIndentation() {
        indentUnit = "    "
        var narrowest = Int.max
        var found = 0
        let text = string as NSString
        var location = 0
        while location < min(text.length, 40_000), found < 60 {
            let line = text.lineRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(line)
            let first = text.character(at: line.location)
            if first == 9 {
                indentUnit = "\t"
                return
            }
            guard first == 32 else { continue }
            var width = 0
            while width < line.length, text.character(at: line.location + width) == 32 { width += 1 }
            // One space is the alignment of a block comment, not an indentation step
            guard width > 1, width < line.length, text.character(at: line.location + width) != 10 else { continue }
            narrowest = min(narrowest, width)
            found += 1
        }
        if [2, 3, 4, 8].contains(narrowest) { indentUnit = String(repeating: " ", count: narrowest) }
    }

    // MARK: Keys

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self {
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let key = event.charactersIgnoringModifiers?.lowercased()
            // Shift+[ arrives as "{"; the plain brackets are matched by their own characters
            if let command = (EditorCommand.find + EditorCommand.lines).first(where: { $0.modifiers == flags && String($0.key) == key }) {
                perform(command.action, with: nil)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.keyCode == 126 || event.keyCode == 125, flags.contains(.option), flags.isSubset(of: [.option, .shift]) {
            let up = event.keyCode == 126
            if flags.contains(.shift) { copyLines(above: up) } else { moveLines(up: up) }
            return
        }
        super.keyDown(with: event)
    }

    override func insertTab(_ sender: Any?) {
        if selectionSpansLines { indentLines(sender) } else { insertText(indentUnit, replacementRange: selectedRange()) }
    }

    override func insertBacktab(_ sender: Any?) {
        outdentLines(sender)
    }

    override func insertNewline(_ sender: Any?) {
        let text = string as NSString
        let selection = selectedRange()
        let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
        let before = text.substring(with: NSRange(location: line.location, length: selection.location - line.location))
        var indent = String(before.prefix { $0 == " " || $0 == "\t" })
        if let last = before.last(where: { !$0.isWhitespace }), "{([:".contains(last) { indent += indentUnit }
        insertText("\n" + indent, replacementRange: selection)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if let typed = string as? String, typed == "}" || typed == ")" || typed == "]", replacementRange.location == NSNotFound {
            let cursor = selectedRange()
            let text = self.string as NSString
            let line = text.lineRange(for: NSRange(location: cursor.location, length: 0))
            let before = NSRange(location: line.location, length: cursor.location - line.location)
            let leading = text.substring(with: before)
            // A closing bracket typed on an empty line lines up with its block
            if cursor.length == 0, leading.hasSuffix(indentUnit), leading.allSatisfy({ $0 == " " || $0 == "\t" }) {
                super.insertText(String(leading.dropLast(indentUnit.count)) + typed, replacementRange: before)
                return
            }
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    // MARK: Clipboard

    // With nothing selected, copy and cut take the whole line, as in VS Code and Xcode.

    override func copy(_ sender: Any?) {
        guard selectedRange().length == 0 else { return super.copy(sender) }
        copyToPasteboard(selectedLines)
    }

    override func cut(_ sender: Any?) {
        guard selectedRange().length == 0 else { return super.cut(sender) }
        copyToPasteboard(selectedLines)
        deleteLines(sender)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) || item.action == #selector(cut(_:)) { return true }
        return super.validateUserInterfaceItem(item)
    }

    private func copyToPasteboard(_ range: NSRange) {
        var line = (string as NSString).substring(with: range)
        if !line.hasSuffix("\n") { line += "\n" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(line, forType: .string)
    }

    // MARK: Line Editing

    /// The full lines the selection touches. A selection that ends at the start of a line doesn't include that line.
    private var selectedLines: NSRange {
        var range = selectedRange()
        let text = string as NSString
        if range.length > 0, text.character(at: NSMaxRange(range) - 1) == 10 { range.length -= 1 }
        return text.lineRange(for: range)
    }

    private var selectionSpansLines: Bool {
        (string as NSString).substring(with: selectedRange()).contains("\n")
    }

    private func replace(_ range: NSRange, with text: String, select selection: NSRange) {
        breakUndoCoalescing()
        super.insertText(text, replacementRange: range)
        breakUndoCoalescing()
        setSelectedRange(selection)
        scrollRangeToVisible(selection)
    }

    /// Rewrites the selected lines and keeps the selection on the same text.
    private func mapSelectedLines(_ transform: ([Substring]) -> [String]) {
        let range = selectedLines
        let selection = selectedRange()
        let old = (string as NSString).substring(with: range)
        var lines = old.split(separator: "\n", omittingEmptySubsequences: false)
        let endsWithNewline = old.hasSuffix("\n")
        if endsWithNewline { lines.removeLast() }
        let changed = transform(lines)
        let new = changed.joined(separator: "\n") + (endsWithNewline ? "\n" : "")
        guard new != old else { return }

        let firstDelta = changed[0].utf16.count - lines[0].utf16.count
        let totalDelta = new.utf16.count - old.utf16.count
        let start = max(range.location, selection.location + (selection.location == range.location && selection.length > 0 ? 0 : firstDelta))
        let end = max(start, NSMaxRange(selection) + totalDelta)
        replace(range, with: new, select: NSRange(location: start, length: selection.length == 0 ? 0 : end - start))
    }

    @objc func indentLines(_ sender: Any?) {
        mapSelectedLines { $0.map { $0.allSatisfy(\.isWhitespace) ? String($0) : indentUnit + $0 } }
    }

    @objc func outdentLines(_ sender: Any?) {
        mapSelectedLines { lines in
            lines.map { line in
                if line.hasPrefix("\t") { return String(line.dropFirst()) }
                let spaces = line.prefix { $0 == " " }.count
                return String(line.dropFirst(min(spaces, indentUnit == "\t" ? 4 : indentUnit.count)))
            }
        }
    }

    @objc func toggleComment(_ sender: Any?) {
        let (open, close) = language.commentMarkers
        mapSelectedLines { lines in
            let code = lines.filter { !$0.allSatisfy(\.isWhitespace) }
            func indent(_ line: Substring) -> Int { line.prefix { $0 == " " || $0 == "\t" }.count }
            let isCommented = !code.isEmpty && code.allSatisfy { $0.dropFirst(indent($0)).hasPrefix(open) }
            let column = code.map(indent).min() ?? 0
            return lines.map { line in
                if line.allSatisfy(\.isWhitespace), !code.isEmpty { return String(line) }
                if isCommented {
                    var body = line.dropFirst(indent(line)).dropFirst(open.count)
                    if body.hasPrefix(" ") { body = body.dropFirst() }
                    if !close.isEmpty, body.hasSuffix(close) {
                        body = body.dropLast(close.count)
                        if body.hasSuffix(" ") { body = body.dropLast() }
                    }
                    return String(line.prefix(indent(line)) + body)
                }
                return "\(line.prefix(column))\(open) \(line.dropFirst(column))\(close.isEmpty ? "" : " " + close)"
            }
        }
    }

    @objc func deleteLines(_ sender: Any?) {
        let text = string as NSString
        var range = selectedLines
        // The last line has no newline of its own, so the one before it goes instead
        if NSMaxRange(range) == text.length, range.location > 0, !text.substring(with: range).hasSuffix("\n") {
            range = NSRange(location: range.location - 1, length: range.length + 1)
        }
        replace(range, with: "", select: NSRange(location: min(range.location, text.length - range.length), length: 0))
    }

    private func moveLines(up: Bool) {
        let text = string as NSString
        let block = selectedLines
        guard up ? block.location > 0 : NSMaxRange(block) < text.length else { return }
        let other = text.lineRange(for: NSRange(location: up ? block.location - 1 : NSMaxRange(block), length: 0))
        let whole = NSUnionRange(block, other)
        let selection = selectedRange()
        var first = text.substring(with: up ? block : other)
        var second = text.substring(with: up ? other : block)
        // Swapping with a last line that has no newline
        if !first.hasSuffix("\n") {
            first += "\n"
            second.removeLast()
        }
        let start = up ? whole.location : whole.location + first.utf16.count
        let length = min(selection.length, block.length)
        replace(whole, with: first + second, select: NSRange(location: start + selection.location - block.location, length: length))
    }

    private func copyLines(above: Bool) {
        let block = selectedLines
        let selection = selectedRange()
        var text = (string as NSString).substring(with: block)
        let insertion: String
        if text.hasSuffix("\n") { insertion = text } else { text += "\n"; insertion = text }
        let selected = above ? selection : NSRange(location: selection.location + insertion.utf16.count, length: selection.length)
        replace(NSRange(location: block.location, length: 0), with: insertion, select: selected)
    }

    // MARK: Find and Go to Line

    private func find(_ action: NSTextFinder.Action) {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        performTextFinderAction(sender)
    }

    @objc func showFind(_ sender: Any?) {
        // Looking for the selected word is the common case
        if selectedRange().length > 0, !selectionSpansLines { find(.setSearchString) }
        find(.showFindInterface)
    }

    @objc func showReplace(_ sender: Any?) { find(.showReplaceInterface) }
    @objc func findNext(_ sender: Any?) { find(.nextMatch) }
    @objc func findPrevious(_ sender: Any?) { find(.previousMatch) }

    @objc func goToLine(_ sender: Any?) {
        guard let window else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.placeholderString = "Line, or line:column"
        let alert = NSAlert()
        alert.messageText = "Go to Line"
        alert.accessoryView = field
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let parts = field.stringValue.split(separator: ":").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if let line = parts.first { reveal(line: line, column: parts.count > 1 ? parts[1] : 1) }
        }
    }

    /// Moves the cursor to a one-based line and column and centers it.
    func reveal(line: Int, column: Int = 1) {
        let index = LineIndex(string)
        let row = max(0, min(line - 1, index.starts.count - 1))
        let start = index.start(ofLine: row)
        let length = (string as NSString).length
        let end = row + 1 < index.starts.count ? index.start(ofLine: row + 1) - 1 : length
        let target = NSRange(location: min(max(start, start + column - 1), end), length: 0)
        setSelectedRange(target)
        scrollRangeToVisible(target)
        window?.makeFirstResponder(self)
    }
}
