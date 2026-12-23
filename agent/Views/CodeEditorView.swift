//
//  CodeEditorView.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI

// MARK: - Native Apple macOS 27 TextKit 2 Code Editor (NSTextView.scrollableTextView + Line Number Gutter)

struct CodeEditorView: NSViewRepresentable {
    @Bindable var tab: EditorTab
    let colorScheme: ColorScheme
    let onSave: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab, onSave: onSave)
    }

    func makeNSView(context: Context) -> NSScrollView {
        // Apple's official factory creates a properly-wired TextKit 2 NSTextView + NSScrollView
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.borderType = .noBorder
        scrollView.clipsToBounds = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.scrollerInsets = NSEdgeInsetsZero

        let textView = scrollView.documentView as! NSTextView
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
            coordinator.highlightAllOrVisible()
        }

        let switchedTab = coordinator.loadedTabID != tab.id
        let reloadedFromDisk = coordinator.loadedRevision != tab.contentRevision
        if switchedTab || reloadedFromDisk {
            coordinator.tab = tab
            coordinator.loadTabContent(tab)
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var tab: EditorTab
        var onSave: () -> Void
        weak var scrollView: NSScrollView?
        weak var textView: NSTextView?
        fileprivate weak var gutter: LineNumberRulerView?
        var loadedTabID: UUID?
        var loadedRevision: Int = -1
        var lastColorScheme: ColorScheme = .dark
        private var isProgrammaticUpdate = false
        private var palette: CodeSyntaxPalette = .obsidianDark

        init(tab: EditorTab, onSave: @escaping () -> Void) {
            self.tab = tab
            self.onSave = onSave
            super.init()
        }

        func applyTheme(colorScheme: ColorScheme) {
            lastColorScheme = colorScheme
            palette = colorScheme == .dark ? .obsidianDark : .porcelainLight
            guard let textView, let scrollView else { return }

            let appearanceName: NSAppearance.Name = (colorScheme == .dark) ? .darkAqua : .aqua
            scrollView.appearance = NSAppearance(named: appearanceName)
            scrollView.backgroundColor = palette.background
            textView.backgroundColor = palette.background
            textView.textColor = palette.plain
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

            let font = NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
            let para = NSMutableParagraphStyle()
            para.lineHeightMultiple = 1.38

            let baseAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: palette.plain,
                .paragraphStyle: para,
            ]

            textView.string = tab.content
            if let storage = textView.textStorage, storage.length > 0 {
                storage.setAttributes(baseAttrs, range: NSRange(location: 0, length: storage.length))
            }
            textView.typingAttributes = baseAttrs
            textView.undoManager?.removeAllActions()
            textView.setSelectedRange(NSRange(location: 0, length: 0))

            highlightAllOrVisible()
            gutter?.needsDisplay = true
            updateCursorPosition(in: textView)
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate, let textView else { return }
            tab.content = textView.string
            highlightAllOrVisible()
            gutter?.needsDisplay = true
            updateCursorPosition(in: textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            gutter?.needsDisplay = true
            updateCursorPosition(in: textView)
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertTab(_:)) {
                textView.insertText("    ", replacementRange: textView.selectedRange())
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let ns = textView.string as NSString
                let sel = textView.selectedRange()
                let safeLoc = min(sel.location, ns.length)
                let lineRange = ns.lineRange(for: NSRange(location: safeLoc, length: 0))
                let currentLine = ns.substring(with: lineRange)
                var indent = ""
                for ch in currentLine {
                    if ch == " " || ch == "\t" {
                        indent.append(ch)
                    } else {
                        break
                    }
                }
                let prefixLen = max(0, min(safeLoc - lineRange.location, currentLine.utf16.count))
                let beforeCursor = (currentLine as NSString).substring(to: prefixLen)
                    .trimmingCharacters(in: .whitespaces)
                if beforeCursor.hasSuffix("{") || beforeCursor.hasSuffix(":") || beforeCursor.hasSuffix("(") {
                    indent += "    "
                }
                textView.insertText("\n" + indent, replacementRange: sel)
                return true
            }
            return false
        }

        @objc func viewportDidScroll(_ notification: Notification) {
            highlightAllOrVisible()
            gutter?.needsDisplay = true
        }

        private func updateCursorPosition(in textView: NSTextView) {
            let ns = textView.string as NSString
            let loc = min(textView.selectedRange().location, ns.length)
            var line = 1
            var lastNewline = -1
            var searchStart = 0
            while searchStart < loc {
                let r = ns.range(of: "\n", options: [], range: NSRange(location: searchStart, length: loc - searchStart))
                if r.location == NSNotFound { break }
                line += 1
                lastNewline = r.location
                searchStart = r.location + 1
            }
            let col = loc - lastNewline
            if tab.cursorLine != line { tab.cursorLine = line }
            if tab.cursorColumn != col { tab.cursorColumn = col }
        }

        /// Highlights using TextKit 2 viewport range when available (never touching `.layoutManager`).
        func highlightAllOrVisible() {
            guard let textView,
                  let textStorage = textView.textStorage else { return }
            let totalLen = textStorage.length
            guard totalLen > 0 else { return }

            let ns = textStorage.string as NSString
            let targetRange: NSRange

            if totalLen <= 40_000 {
                targetRange = NSRange(location: 0, length: totalLen)
            } else if let tlm = textView.textLayoutManager,
                      let tcs = textView.textContentStorage,
                      let viewportRange = tlm.textViewportLayoutController.viewportRange {
                let startOffset = tcs.offset(from: tcs.documentRange.location, to: viewportRange.location)
                let endOffset = tcs.offset(from: tcs.documentRange.location, to: viewportRange.endLocation)
                let clampedStart = max(0, min(startOffset - 2000, totalLen))
                let clampedEnd = max(clampedStart, min(endOffset + 2000, totalLen))
                targetRange = ns.lineRange(for: NSRange(location: clampedStart, length: clampedEnd - clampedStart))
            } else {
                targetRange = NSRange(location: 0, length: min(totalLen, 40_000))
            }

            guard targetRange.length > 0 else { return }
            NativeCodeHighlighter.highlight(
                textStorage: textStorage,
                in: targetRange,
                language: tab.language,
                palette: palette
            )
        }
    }
}

// MARK: - Native TextKit 2 Line Number Gutter (NSRulerView)

fileprivate final class LineNumberRulerView: NSRulerView {
    weak var textView: NSTextView?
    var palette: CodeSyntaxPalette = .obsidianDark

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
        palette.gutterBackground.setFill()
        rect.fill()

        palette.gutterSeparator.setFill()
        NSRect(x: bounds.width - 0.75, y: rect.origin.y, width: 0.75, height: rect.height).fill()

        guard let textView,
              let tlm = textView.textLayoutManager,
              let tcs = textView.textContentStorage else { return }

        let ns = textView.string as NSString
        let visibleRect = scrollView?.contentView.bounds ?? textView.visibleRect
        let relativeOriginY = textView.textContainerOrigin.y - visibleRect.origin.y

        let cursorLoc = min(textView.selectedRange().location, ns.length)
        let activeLineRange = ns.lineRange(for: NSRange(location: cursorLoc, length: 0))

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
        let startOffset = max(0, min(tcs.offset(from: tcs.documentRange.location, to: startLoc), ns.length))

        var lineNumber = 1
        var scanIdx = 0
        while scanIdx < startOffset {
            let r = ns.range(of: "\n", options: [], range: NSRange(location: scanIdx, length: startOffset - scanIdx))
            if r.location == NSNotFound { break }
            lineNumber += 1
            scanIdx = r.location + 1
        }

        tlm.enumerateTextLayoutFragments(from: startLoc, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame
            let y = frame.origin.y + relativeOriginY
            if y > bounds.height + 40 {
                return false
            }

            if let firstLine = fragment.textLineFragments.first {
                let lineY = y + firstLine.typographicBounds.origin.y + (firstLine.typographicBounds.height - 15) / 2
                let fragOffset = tcs.offset(from: tcs.documentRange.location, to: fragment.rangeInElement.location)
                let isCurrent = fragOffset == activeLineRange.location
                let drawRect = NSRect(x: 4, y: lineY, width: ruleThickness - 14, height: 15)
                ("\(lineNumber)" as NSString).draw(in: drawRect, withAttributes: isCurrent ? activeAttrs : regularAttrs)
            }

            lineNumber += 1
            return true
        }
    }
}

// MARK: - Obsidian & Porcelain Code Syntax Palettes

fileprivate struct CodeSyntaxPalette {
    let background: NSColor
    let gutterBackground: NSColor
    let gutterSeparator: NSColor
    let gutterText: NSColor
    let gutterActiveText: NSColor
    let selection: NSColor
    let caret: NSColor

    let plain: NSColor
    let keyword: NSColor
    let type: NSColor
    let string: NSColor
    let comment: NSColor
    let number: NSColor
    let attribute: NSColor

    static let obsidianDark = CodeSyntaxPalette(
        background: Theme.nsCanvas,
        gutterBackground: Theme.nsCanvas,
        gutterSeparator: NSColor.white.withAlphaComponent(0.06),
        gutterText: NSColor(red: 0.42, green: 0.45, blue: 0.52, alpha: 1.0),
        gutterActiveText: NSColor(red: 0.84, green: 0.86, blue: 0.90, alpha: 1.0),
        selection: NSColor(red: 0.22, green: 0.36, blue: 0.62, alpha: 0.42),
        caret: NSColor(red: 0.44, green: 0.72, blue: 1.0, alpha: 1.0),
        plain: NSColor(red: 0.89, green: 0.91, blue: 0.94, alpha: 1.0),
        keyword: NSColor(red: 0.96, green: 0.47, blue: 0.72, alpha: 1.0),
        type: NSColor(red: 0.45, green: 0.82, blue: 0.96, alpha: 1.0),
        string: NSColor(red: 0.98, green: 0.56, blue: 0.46, alpha: 1.0),
        comment: NSColor(red: 0.46, green: 0.52, blue: 0.60, alpha: 1.0),
        number: NSColor(red: 0.84, green: 0.74, blue: 0.98, alpha: 1.0),
        attribute: NSColor(red: 0.95, green: 0.78, blue: 0.42, alpha: 1.0)
    )

    static let porcelainLight = CodeSyntaxPalette(
        background: NSColor.textBackgroundColor,
        gutterBackground: NSColor.textBackgroundColor,
        gutterSeparator: NSColor.separatorColor.withAlphaComponent(0.35),
        gutterText: NSColor.tertiaryLabelColor,
        gutterActiveText: NSColor.labelColor,
        selection: NSColor.selectedTextBackgroundColor,
        caret: NSColor.controlAccentColor,
        plain: NSColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1.0),
        keyword: NSColor(red: 0.66, green: 0.11, blue: 0.52, alpha: 1.0),
        type: NSColor(red: 0.08, green: 0.42, blue: 0.58, alpha: 1.0),
        string: NSColor(red: 0.76, green: 0.16, blue: 0.12, alpha: 1.0),
        comment: NSColor(red: 0.42, green: 0.48, blue: 0.54, alpha: 1.0),
        number: NSColor(red: 0.16, green: 0.24, blue: 0.78, alpha: 1.0),
        attribute: NSColor(red: 0.56, green: 0.36, blue: 0.05, alpha: 1.0)
    )
}

// MARK: - Fast Regex Syntax Highlighter

enum NativeCodeHighlighter {
    private static let numberRegex = try! NSRegularExpression(pattern: #"\b(0x[0-9a-fA-F_]+|\d[\d_]*(\.\d[\d_]*)?)\b"#)
    private static let stringRegex = try! NSRegularExpression(pattern: #""([^"\\]|\\.)*"|'([^'\\]|\\.)*'"#)
    private static let slashCommentRegex = try! NSRegularExpression(pattern: #"//[^\n]*|/\*[\s\S]*?\*/"#)
    private static let hashCommentRegex = try! NSRegularExpression(pattern: #"#[^\n]*"#)
    private static let typeRegex = try! NSRegularExpression(pattern: #"\b[A-Z][A-Za-z0-9_]*\b"#)
    private static let attributeRegex = try! NSRegularExpression(pattern: #"@[A-Za-z_][A-Za-z0-9_]*"#)
    private static let jsonKeyRegex = try! NSRegularExpression(pattern: #""([^"\\]|\\.)*"(?=\s*:)"#)

    private static let swiftKeywords = try! NSRegularExpression(
        pattern: #"\b(import|struct|class|enum|protocol|extension|actor|func|let|var|if|else|guard|switch|case|default|for|in|while|repeat|return|throw|throws|try|catch|async|await|public|private|fileprivate|internal|open|static|final|override|init|deinit|self|Self|super|nil|true|false|some|any|where|typealias|defer|weak|unowned|mutating|nonisolated|sending)\b"#
    )
    private static let jsKeywords = try! NSRegularExpression(
        pattern: #"\b(import|export|from|default|const|let|var|function|class|interface|type|enum|extends|implements|return|if|else|switch|case|for|while|of|in|try|catch|finally|throw|async|await|new|this|super|true|false|null|undefined|typeof|readonly|private|public|protected)\b"#
    )
    private static let pythonKeywords = try! NSRegularExpression(
        pattern: #"\b(import|from|as|def|class|return|if|elif|else|for|in|while|try|except|finally|with|raise|pass|break|continue|lambda|yield|async|await|and|or|not|is|None|True|False|self)\b"#
    )
    private static let rustKeywords = try! NSRegularExpression(
        pattern: #"\b(use|mod|pub|fn|let|mut|const|static|struct|enum|trait|impl|for|in|while|loop|if|else|match|return|async|await|move|ref|where|type|unsafe|extern|crate|self|Self|super|true|false)\b"#
    )
    private static let cKeywords = try! NSRegularExpression(
        pattern: #"\b(include|define|ifdef|ifndef|endif|struct|enum|union|typedef|class|namespace|template|typename|const|static|extern|inline|virtual|override|return|if|else|switch|case|default|for|while|do|break|continue|void|int|long|short|char|float|double|bool|auto|nullptr|true|false|public|private|protected)\b"#
    )
    private static let goKeywords = try! NSRegularExpression(
        pattern: #"\b(package|import|func|type|struct|interface|var|const|if|else|switch|case|default|for|range|return|go|defer|chan|select|map|nil|true|false)\b"#
    )

    fileprivate static func highlight(
        textStorage: NSTextStorage,
        in range: NSRange,
        language: CodeLanguage,
        palette: CodeSyntaxPalette
    ) {
        let text = textStorage.string
        textStorage.beginEditing()
        textStorage.addAttribute(.foregroundColor, value: palette.plain, range: range)

        guard language != .plainText else {
            textStorage.endEditing()
            return
        }

        if language == .json {
            apply(numberRegex, color: palette.number, in: text, range: range, storage: textStorage)
            apply(stringRegex, color: palette.string, in: text, range: range, storage: textStorage)
            apply(jsonKeyRegex, color: palette.type, in: text, range: range, storage: textStorage)
            textStorage.endEditing()
            return
        }

        apply(typeRegex, color: palette.type, in: text, range: range, storage: textStorage)
        apply(attributeRegex, color: palette.attribute, in: text, range: range, storage: textStorage)
        apply(numberRegex, color: palette.number, in: text, range: range, storage: textStorage)

        if let kwRegex = keywordRegex(for: language) {
            apply(kwRegex, color: palette.keyword, in: text, range: range, storage: textStorage)
        }

        apply(stringRegex, color: palette.string, in: text, range: range, storage: textStorage)

        switch language {
        case .python, .shell, .yaml:
            apply(hashCommentRegex, color: palette.comment, in: text, range: range, storage: textStorage)
        default:
            apply(slashCommentRegex, color: palette.comment, in: text, range: range, storage: textStorage)
        }

        textStorage.endEditing()
    }

    /// Colored code for chat messages. Blocks over `maxBytes` stay plain.
    static func attributed(_ code: String, language: CodeLanguage, isDark: Bool, maxBytes: Int) -> AttributedString {
        guard language != .plainText, code.utf8.count <= maxBytes else { return AttributedString(code) }
        let storage = NSTextStorage(string: code)
        let palette: CodeSyntaxPalette = isDark ? .obsidianDark : .porcelainLight
        let range = NSRange(location: 0, length: storage.length)
        highlight(textStorage: storage, in: range, language: language, palette: palette)

        var result = AttributedString()
        storage.enumerateAttribute(.foregroundColor, in: range) { value, run, _ in
            var piece = AttributedString(storage.mutableString.substring(with: run))
            if let color = value as? NSColor, color != palette.plain { piece.foregroundColor = Color(nsColor: color) }
            result.append(piece)
        }
        return result
    }

    private static func keywordRegex(for language: CodeLanguage) -> NSRegularExpression? {
        switch language {
        case .swift: return swiftKeywords
        case .typescript, .javascript: return jsKeywords
        case .python: return pythonKeywords
        case .rust: return rustKeywords
        case .cFamily: return cKeywords
        case .go: return goKeywords
        default: return nil
        }
    }

    private static func apply(
        _ regex: NSRegularExpression,
        color: NSColor,
        in text: String,
        range: NSRange,
        storage: NSTextStorage
    ) {
        regex.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
            guard let r = match?.range, r.length > 0 else { return }
            storage.addAttribute(.foregroundColor, value: color, range: r)
        }
    }
}
