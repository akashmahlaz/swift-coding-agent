//
//  CodeEditorView.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI

// MARK: - Plain TextKit 2 Code Editor
//
// The agent writes the code here, so the editor stays deliberately plain: no syntax coloring and no
// per-keystroke or per-scroll text processing. When the agent changes an open file, only the changed
// span is replaced, tinted, and scrolled into view.

struct CodeEditorView: NSViewRepresentable {
    @Bindable var tab: EditorTab
    let colorScheme: ColorScheme
    let onSave: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab, onSave: onSave)
    }

    func makeNSView(context: Context) -> NSScrollView {
        // Apple's official factory creates a properly-wired TextKit 2 NSTextView + NSScrollView
        let scrollView = CodeTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.borderType = .noBorder
        scrollView.clipsToBounds = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.scrollerInsets = NSEdgeInsetsZero

        let textView = scrollView.documentView as! CodeTextView
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 14, height: 14)

        let editorFont = NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
        textView.font = editorFont
        textView.delegate = context.coordinator

        // Native TextKit 2 Line Number Gutter (never touches .layoutManager, zero TextKit 1 downgrade)
        let gutter = LineNumberRulerView(scrollView: scrollView, textView: textView)
        scrollView.verticalRulerView = gutter
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true

        context.coordinator.scrollView = scrollView
        context.coordinator.textView = textView
        context.coordinator.gutter = gutter
        context.coordinator.applyTheme(colorScheme: colorScheme)
        context.coordinator.loadTabContent(tab)

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.viewportDidScroll(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSave = onSave

        if coordinator.lastColorScheme != colorScheme {
            coordinator.applyTheme(colorScheme: colorScheme)
        }

        let switchedTab = coordinator.loadedTabID != tab.id
        let reloadedFromDisk = coordinator.loadedRevision != tab.contentRevision
        if switchedTab || reloadedFromDisk {
            if switchedTab { coordinator.tab.flush() }
            coordinator.tab = tab
            if switchedTab {
                coordinator.loadTabContent(tab)
            } else {
                coordinator.showDiskChange(tab)
            }
        }
        if tab.pendingLine != nil { coordinator.revealPendingLine() }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        coordinator.tab.flush()
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
        var tab: EditorTab
        var onSave: () -> Void
        weak var scrollView: NSScrollView?
        weak var textView: CodeTextView?
        fileprivate weak var gutter: LineNumberRulerView?
        var loadedTabID: UUID?
        var loadedRevision: Int = -1
        var lastColorScheme: ColorScheme = .dark
        private var isProgrammaticUpdate = false
        private var lines = LineIndex()
        private var tintedRange: NSRange?
        private var palette: EditorPalette = .dark

        init(tab: EditorTab, onSave: @escaping () -> Void) {
            self.tab = tab
            self.onSave = onSave
            super.init()
        }

        func applyTheme(colorScheme: ColorScheme) {
            lastColorScheme = colorScheme
            palette = colorScheme == .dark ? .dark : .light
            guard let textView, let scrollView else { return }

            let appearanceName: NSAppearance.Name = (colorScheme == .dark) ? .darkAqua : .aqua
            scrollView.appearance = NSAppearance(named: appearanceName)
            scrollView.backgroundColor = palette.background
            textView.backgroundColor = palette.background
            textView.textColor = palette.text
            textView.insertionPointColor = palette.caret
            textView.selectedTextAttributes = [
                .backgroundColor: palette.selection,
            ]
            gutter?.palette = palette
            gutter?.needsDisplay = true
        }

        func loadTabContent(_ tab: EditorTab) {
            guard let textView else { return }
            isProgrammaticUpdate = true
            defer { isProgrammaticUpdate = false }

            loadedTabID = tab.id
            loadedRevision = tab.contentRevision
            tintedRange = nil
            textView.textStorage?.delegate = self
            textView.string = tab.content
            if let storage = textView.textStorage, storage.length > 0 {
                storage.setAttributes(textAttributes, range: NSRange(location: 0, length: storage.length))
            }
            textView.typingAttributes = textAttributes
            textView.undoManager?.removeAllActions()
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            textView.language = tab.language
            textView.detectIndentation()
            textDidLoad(in: textView)
            revealPendingLine()
        }

        /// Applies an edit made on disk (usually by the agent) without losing the reader's place.
        func showDiskChange(_ tab: EditorTab) {
            guard let textView, let storage = textView.textStorage else { return }
            loadedRevision = tab.contentRevision
            guard let change = TextChange(from: storage.string, to: tab.content) else { return }
            isProgrammaticUpdate = true
            defer { isProgrammaticUpdate = false }

            let new = tab.content as NSString
            storage.beginEditing()
            clearTint(in: storage)
            storage.replaceCharacters(
                in: change.oldRange,
                with: NSAttributedString(string: new.substring(with: change.newRange), attributes: textAttributes)
            )
            let changedLines = new.lineRange(for: change.newRange)
            storage.addAttribute(.backgroundColor, value: palette.agentEdit, range: changedLines)
            storage.endEditing()
            tintedRange = changedLines
            textView.undoManager?.removeAllActions()
            textDidLoad(in: textView)
            textView.scrollRangeToVisible(NSRange(location: change.newRange.location, length: 0))
        }

        private var textAttributes: [NSAttributedString.Key: Any] {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineHeightMultiple = 1.38
            return [
                .font: NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular),
                .foregroundColor: palette.text,
                .paragraphStyle: paragraph,
            ]
        }

        private func clearTint(in storage: NSTextStorage) {
            guard let range = tintedRange else { return }
            tintedRange = nil
            let valid = NSIntersectionRange(range, NSRange(location: 0, length: storage.length))
            if valid.length > 0 { storage.removeAttribute(.backgroundColor, range: valid) }
        }

        private func textDidLoad(in textView: NSTextView) {
            gutter?.needsDisplay = true
            updateCursorPosition(in: textView)
        }

        nonisolated func textStorage(
            _ textStorage: NSTextStorage,
            didProcessEditing editedMask: NSTextStorageEditActions,
            range editedRange: NSRange,
            changeInLength delta: Int
        ) {
            guard editedMask.contains(.editedCharacters) else { return }
            MainActor.assumeIsolated {
                lines.replace(
                    NSRange(location: editedRange.location, length: editedRange.length - delta),
                    with: textStorage.mutableString.substring(with: editedRange)
                )
                gutter?.lines = lines
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate, let textView, let storage = textView.textStorage else { return }
            clearTint(in: storage)
            tab.edited { [storage] in String(storage.string) }
            if textView.undoManager?.isUndoing == true { tab.recheckAfterUndo(length: storage.length) }
            textDidLoad(in: textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            gutter?.needsDisplay = true
            updateCursorPosition(in: textView)
        }

        /// Goes to the line a search result asked for.
        func revealPendingLine() {
            guard let line = tab.pendingLine, let textView else { return }
            tab.pendingLine = nil
            // The view has no size yet when a file has just been opened
            DispatchQueue.main.async { [weak textView] in textView?.reveal(line: line) }
        }

        @objc func viewportDidScroll(_ notification: Notification) {
            gutter?.needsDisplay = true
        }

        private func updateCursorPosition(in textView: NSTextView) {
            let location = textView.selectedRange().location
            let index = lines.line(at: location)
            let line = index + 1
            let col = location - lines.start(ofLine: index) + 1
            if tab.cursorLine != line { tab.cursorLine = line }
            if tab.cursorColumn != col { tab.cursorColumn = col }
        }
    }
}

// MARK: - Native TextKit 2 Line Number Gutter (NSRulerView)

fileprivate final class LineNumberRulerView: NSRulerView {
    weak var textView: NSTextView?
    var palette: EditorPalette = .dark
    var lines = LineIndex()

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        self.clientView = textView
        self.ruleThickness = 48
        self.clipsToBounds = true
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        palette.background.setFill()
        rect.fill()

        palette.gutterSeparator.setFill()
        NSRect(x: bounds.width - 0.75, y: rect.origin.y, width: 0.75, height: rect.height).fill()

        guard let textView,
              let tlm = textView.textLayoutManager,
              let tcs = textView.textContentStorage else { return }

        let visibleRect = scrollView?.contentView.bounds ?? textView.visibleRect
        let relativeOriginY = textView.textContainerOrigin.y - visibleRect.origin.y

        let activeLine = lines.line(at: textView.selectedRange().location)

        let para = NSMutableParagraphStyle()
        para.alignment = .right
        let regularAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: palette.gutterText,
            .paragraphStyle: para,
        ]
        let activeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: palette.gutterActiveText,
            .paragraphStyle: para,
        ]

        let startLoc = tlm.textViewportLayoutController.viewportRange?.location ?? tcs.documentRange.location
        var line = lines.line(at: tcs.offset(from: tcs.documentRange.location, to: startLoc))

        tlm.enumerateTextLayoutFragments(from: startLoc, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame
            let y = frame.origin.y + relativeOriginY
            if y > bounds.height + 40 {
                return false
            }

            if let firstLine = fragment.textLineFragments.first {
                let attributes = line == activeLine ? activeAttrs : regularAttrs
                let ascender = (attributes[.font] as? NSFont)?.ascender ?? 11
                // The number shares its line's baseline
                let top = y + firstLine.typographicBounds.origin.y + firstLine.glyphOrigin.y - ascender
                ("\(line + 1)" as NSString).draw(
                    in: NSRect(x: 4, y: top, width: ruleThickness - 14, height: 16),
                    withAttributes: attributes
                )
            }

            line += 1
            return true
        }
    }
}

// MARK: - Editor Colors

fileprivate struct EditorPalette {
    let background: NSColor
    let gutterSeparator: NSColor
    let gutterText: NSColor
    let gutterActiveText: NSColor
    let selection: NSColor
    let caret: NSColor
    let text: NSColor
    let agentEdit: NSColor

    static let dark = EditorPalette(
        background: Theme.nsCanvas,
        gutterSeparator: NSColor.white.withAlphaComponent(0.06),
        gutterText: NSColor(red: 0.42, green: 0.45, blue: 0.52, alpha: 1.0),
        gutterActiveText: NSColor(red: 0.84, green: 0.86, blue: 0.90, alpha: 1.0),
        selection: NSColor(red: 0.22, green: 0.36, blue: 0.62, alpha: 0.42),
        caret: NSColor(red: 0.44, green: 0.72, blue: 1.0, alpha: 1.0),
        text: NSColor(red: 0.89, green: 0.91, blue: 0.94, alpha: 1.0),
        agentEdit: NSColor(red: 0.30, green: 0.75, blue: 0.48, alpha: 0.16)
    )

    static let light = EditorPalette(
        background: NSColor.textBackgroundColor,
        gutterSeparator: NSColor.separatorColor,
        gutterText: NSColor.tertiaryLabelColor,
        gutterActiveText: NSColor.labelColor,
        selection: NSColor.selectedTextBackgroundColor,
        caret: NSColor.controlAccentColor,
        text: NSColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1.0),
        agentEdit: NSColor(red: 0.20, green: 0.68, blue: 0.38, alpha: 0.16)
    )
}

/// UTF-16 offsets where each line starts, so line lookups never rescan the file.
struct LineIndex {
    private(set) var starts: [Int32] = [0]
    private var length: Int32 = 0

    init(_ text: String = "") {
        var offset: Int32 = 0
        for unit in text.utf16 {
            offset += 1
            if unit == 10 { starts.append(offset) }
        }
        length = offset
    }

    /// Updates the index for one edit instead of rescanning the file.
    mutating func replace(_ range: NSRange, with text: String) {
        let first = line(at: range.location) + 1
        let last = line(at: NSMaxRange(range)) + 1
        let added = LineIndex(text)
        let delta = added.length - Int32(range.length)
        if delta != 0 {
            for i in last..<starts.count { starts[i] += delta }
        }
        let base = Int32(range.location)
        starts.replaceSubrange(first..<last, with: added.starts.dropFirst().map { $0 + base })
        length += delta
    }

    /// Zero-based line containing `offset`.
    func line(at offset: Int) -> Int {
        var low = 0, high = starts.count
        while high - low > 1 {
            let mid = (low + high) / 2
            if Int(starts[mid]) <= offset { low = mid } else { high = mid }
        }
        return low
    }

    func start(ofLine line: Int) -> Int { Int(starts[line]) }
}

/// The one span that differs between two versions of a text, in UTF-16 offsets.
struct TextChange: Equatable {
    let oldRange: NSRange
    let newRange: NSRange

    init?(from old: String, to new: String) {
        let a = Array(old.utf16), b = Array(new.utf16)
        let shorter = min(a.count, b.count)
        var prefix = 0
        while prefix < shorter, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shorter - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        // Never cut through a surrogate pair
        if prefix > 0, UTF16.isLeadSurrogate(a[prefix - 1]) { prefix -= 1 }
        if suffix > 0, UTF16.isTrailSurrogate(a[a.count - suffix]) { suffix -= 1 }
        oldRange = NSRange(location: prefix, length: a.count - prefix - suffix)
        newRange = NSRange(location: prefix, length: b.count - prefix - suffix)
        if oldRange.length == 0, newRange.length == 0 { return nil }
    }
}
