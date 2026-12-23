//
//  RichMarkdownView.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI

/// High-craft Apple-native Markdown renderer built directly on macOS 27's Foundation
/// `AttributedString(markdown:options: .full)` + `PresentationIntent` AST (cmark-gfm).
/// Supports GFM tables (with column alignments, inline formatting, empty/streaming cells,
/// and horizontal overflow), headings H1–H6, nested ordered/unordered & task lists,
/// multi-line blockquotes, strikethrough, clickable links, dividers, and fenced code blocks.
struct RichMarkdownView: View {
    let text: String
    var isStreaming: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("responseTextScale") private var textScaleRaw: String = ResponseTextScale.standard.rawValue
    @AppStorage("appTypographyStyle") private var typographyRaw: String = AppTypographyStyle.studio.rawValue

    private var bodyFontSize: CGFloat {
        (ResponseTextScale(rawValue: textScaleRaw) ?? .standard).bodyFontSize
    }

    private var typographyStyle: AppTypographyStyle {
        AppTypographyStyle(rawValue: typographyRaw) ?? .studio
    }

    /// While streaming, auto-close any unclosed fenced code block so partial code renders cleanly
    /// without flickering into broken paragraphs (matching MUVX Copilot's StreamingText).
    private var normalizedStreamingText: String {
        guard isStreaming else { return text }
        var fenceCount = 0
        text.enumerateLines { line, _ in
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                fenceCount += 1
            }
        }
        return fenceCount.isMultiple(of: 2) ? text : text + "\n```"
    }

    private var blocks: [MarkdownBlock] {
        isStreaming
            ? AppleMarkdownParser.parseStreaming(normalizedStreamingText)
            : AppleMarkdownParser.parse(normalizedStreamingText, cacheResult: true)
    }

    /// Answers longer than this are several screens tall; only the sections near the viewport stay drawn.
    private static let sectionSize = 20

    var body: some View {
        let blocks = self.blocks
        VStack(alignment: .leading, spacing: 15) {
            if blocks.count > Self.sectionSize * 2 {
                ForEach(Array(stride(from: 0, to: blocks.count, by: Self.sectionSize)), id: \.self) { start in
                    ParkedOffscreen {
                        VStack(alignment: .leading, spacing: 15) {
                            blockRows(blocks, in: start..<min(start + Self.sectionSize, blocks.count))
                        }
                    }
                }
            } else {
                blockRows(blocks, in: 0..<blocks.count)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockRows(_ blocks: [MarkdownBlock], in range: Range<Int>) -> some View {
        ForEach(Array(zip(range, blocks[range])), id: \.1.id) { index, block in
            MarkdownBlockView(
                block: block,
                isFirst: index == 0,
                bodyFontSize: bodyFontSize,
                typographyStyle: typographyStyle,
                colorScheme: colorScheme
            )
            .equatable()
        }

        if isStreaming {
            StreamingCaretView()
                .padding(.top, -8)
        }
    }
}

/// One rendered Markdown block. `Equatable` so a streaming update restyles and re-lays out only
/// the block that changed instead of the whole answer.
private struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock
    let isFirst: Bool
    let bodyFontSize: CGFloat
    let typographyStyle: AppTypographyStyle
    let colorScheme: ColorScheme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isFirst == rhs.isFirst
            && lhs.bodyFontSize == rhs.bodyFontSize
            && lhs.typographyStyle == rhs.typographyStyle
            && lhs.colorScheme == rhs.colorScheme
            && lhs.block == rhs.block
    }

    private var bodyDesign: Font.Design {
        switch typographyStyle {
        case .studio, .rounded: return .default
        case .editorial: return .serif
        }
    }

    private var headingDesign: Font.Design {
        switch typographyStyle {
        case .studio: return .default
        case .editorial: return .serif
        case .rounded: return .rounded
        }
    }

    private var bodyTracking: CGFloat {
        switch typographyStyle {
        case .studio, .rounded: return -0.12
        case .editorial: return 0.0
        }
    }

    private var bodyLineSpacing: CGFloat {
        switch typographyStyle {
        case .studio, .rounded: return 6.8
        case .editorial: return 7.4
        }
    }

    private var bodyInk: Color {
        Theme.ink
    }

    var body: some View {
        switch block.kind {
        case .heading(let level, let content):
            styledText(
                content,
                baseSize: headingSize(for: level),
                baseWeight: level <= 2 ? .semibold : .medium,
                baseDesign: headingDesign,
                baseColor: Theme.inkStrong
            )
            .tracking(level == 1 ? -0.45 : -0.25)
            .lineSpacing(4.0)
            .padding(.top, isFirst ? 0 : (level == 1 ? 18 : 13))
            .padding(.bottom, 2)

        case .paragraph(let content):
            styledText(
                content,
                baseSize: bodyFontSize,
                baseWeight: .regular,
                baseDesign: bodyDesign,
                baseColor: bodyInk
            )
            .tracking(bodyTracking)
            .lineSpacing(bodyLineSpacing)

        case .listItem(let depth, let isOrdered, let ordinal, let taskState, let content):
            HStack(alignment: .top, spacing: 12) {
                listMarker(depth: depth, isOrdered: isOrdered, ordinal: ordinal, taskState: taskState)

                styledText(
                    content,
                    baseSize: bodyFontSize,
                    baseWeight: .regular,
                    baseDesign: bodyDesign,
                    baseColor: taskState == true ? .secondary : bodyInk
                )
                .strikethrough(taskState == true, color: .secondary)
                .tracking(bodyTracking)
                .lineSpacing(bodyLineSpacing)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, CGFloat(min(depth, 4)) * 18 + (isOrdered ? 2 : 4))

        case .blockquote(let content):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.primary.opacity(0.22))
                    .frame(width: 2)

                styledText(
                    content,
                    baseSize: bodyFontSize,
                    baseWeight: .regular,
                    baseDesign: bodyDesign,
                    baseColor: .secondary
                )
                .tracking(bodyTracking)
                .lineSpacing(bodyLineSpacing)
                .italic()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 2)
            .padding(.leading, 4)

        case .thematicBreak:
            Divider()
                .opacity(0.35)
                .padding(.vertical, 4)

        case .codeBlock(let language, let code):
            CodeBlockCard(language: language, code: code)
                .padding(.vertical, 2)

        case .table(let alignments, let headers, let rows):
            MarkdownTableView(
                alignments: alignments,
                headers: headers,
                rows: rows,
                bodyFontSize: bodyFontSize,
                bodyDesign: bodyDesign,
                styleBuilder: { attributed, isHeader in
                    styledText(
                        attributed,
                        baseSize: max(12, bodyFontSize - 1.0),
                        baseWeight: isHeader ? .semibold : .regular,
                        baseDesign: bodyDesign,
                        baseColor: isHeader ? Theme.inkSoft : Theme.ink
                    )
                }
            )
            .padding(.vertical, 3)
        }
    }

    @ViewBuilder
    private func listMarker(depth: Int, isOrdered: Bool, ordinal: Int, taskState: Bool?) -> some View {
        if let checked = taskState {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: bodyFontSize - 1, weight: .medium))
                .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                .padding(.top, 2.5)
        } else if isOrdered {
            Text("\(ordinal).")
                .font(.system(size: bodyFontSize - 0.5, weight: .medium, design: bodyDesign).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 20, alignment: .trailing)
                .padding(.top, 0.5)
        } else {
            Group {
                if depth == 0 {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.72), lineWidth: 1.15)
                        .frame(width: 5.5, height: 5.5)
                } else {
                    Circle()
                        .fill(Color.secondary.opacity(0.65))
                        .frame(width: 4.5, height: 4.5)
                }
            }
            .padding(.top, bodyFontSize * 0.56)
        }
    }

    private func headingSize(for level: Int) -> CGFloat {
        switch level {
        case 1: return bodyFontSize + 5.5
        case 2: return bodyFontSize + 3.0
        case 3: return bodyFontSize + 1.5
        default: return bodyFontSize + 0.5
        }
    }

    /// Applies optical SF Mono inline code, semibold emphasis, strikethrough, and accent links
    /// directly onto a Foundation-parsed `AttributedString`.
    private func styledText(
        _ rawAttributed: AttributedString,
        baseSize: CGFloat,
        baseWeight: Font.Weight,
        baseDesign: Font.Design,
        baseColor: Color
    ) -> Text {
        var attributed = rawAttributed
        attributed.font = .system(size: baseSize, weight: baseWeight, design: baseDesign)
        attributed.foregroundColor = baseColor

        for run in attributed.runs {
            if run.link != nil {
                attributed[run.range].foregroundColor = .accentColor
                attributed[run.range].underlineStyle = .single
            }

            guard let intent = run.inlinePresentationIntent else { continue }
            if intent.contains(.code) {
                attributed[run.range].font = .system(
                    size: max(12.0, baseSize - 1.0),
                    weight: baseWeight == .medium || baseWeight == .semibold ? .medium : .regular,
                    design: .monospaced
                )
                attributed[run.range].foregroundColor = Theme.inlineCode
                attributed[run.range].backgroundColor = colorScheme == .dark
                    ? Color.white.opacity(0.085)
                    : Color.primary.opacity(0.065)
            } else if intent.contains(.stronglyEmphasized) && intent.contains(.emphasized) {
                attributed[run.range].font = .system(size: baseSize, weight: .semibold, design: baseDesign).italic()
                if run.link == nil { attributed[run.range].foregroundColor = Theme.inkStrong }
            } else if intent.contains(.stronglyEmphasized) {
                attributed[run.range].font = .system(size: baseSize, weight: .semibold, design: baseDesign)
                if run.link == nil { attributed[run.range].foregroundColor = Theme.inkStrong }
            } else if intent.contains(.emphasized) {
                attributed[run.range].font = .system(size: baseSize, weight: baseWeight, design: baseDesign).italic()
            }

            if intent.contains(.strikethrough) {
                attributed[run.range].strikethroughStyle = .single
                attributed[run.range].foregroundColor = .secondary
            }
        }

        return Text(attributed)
    }
}

// MARK: - Apple-Native GFM Table Renderer (SwiftUI Grid + Horizontal Overflow + Copy)

private struct MarkdownTableView: View {
    let alignments: [PresentationIntent.TableColumn.Alignment]
    let headers: [AttributedString]
    let rows: [[AttributedString]]
    let bodyFontSize: CGFloat
    let bodyDesign: Font.Design
    let styleBuilder: (AttributedString, Bool) -> Text

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered: Bool = false
    @State private var copied: Bool = false

    private var columnCount: Int {
        max(alignments.count, headers.count, rows.map(\.count).max() ?? 0)
    }

    private func swiftUIAlignment(for col: Int) -> Alignment {
        guard col < alignments.count else { return .leading }
        switch alignments[col] {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        @unknown default: return .leading
        }
    }

    private func textAlignment(for col: Int) -> TextAlignment {
        guard col < alignments.count else { return .leading }
        switch alignments[col] {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        @unknown default: return .leading
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: columnCount > 4) {
                Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                    if !headers.isEmpty {
                        GridRow {
                            ForEach(0..<columnCount, id: \.self) { col in
                                let cell = col < headers.count ? headers[col] : AttributedString()
                                styleBuilder(cell, true)
                                    .multilineTextAlignment(textAlignment(for: col))
                                    .lineSpacing(3.5)
                                    .frame(
                                        minWidth: col == 0 ? 96 : 120,
                                        maxWidth: columnCount <= 3 ? .infinity : 280,
                                        alignment: swiftUIAlignment(for: col)
                                    )
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .gridColumnAlignment(horizontalAlignment(for: col))
                            }
                        }
                        .background { Rectangle().fill(Color.primary.opacity(0.035)) }

                        Rectangle()
                            .fill(Theme.hairline)
                            .frame(height: 1)
                            .gridCellUnsizedAxes(.horizontal)
                    }

                    ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                        GridRow {
                            ForEach(0..<columnCount, id: \.self) { col in
                                let cell = col < row.count ? row[col] : AttributedString()
                                styleBuilder(cell, false)
                                    .multilineTextAlignment(textAlignment(for: col))
                                    .lineSpacing(4.0)
                                    .frame(
                                        minWidth: col == 0 ? 96 : 120,
                                        maxWidth: columnCount <= 3 ? .infinity : 280,
                                        alignment: swiftUIAlignment(for: col)
                                    )
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8.5)
                            }
                        }
                        if rowIndex < rows.count - 1 {
                            Rectangle()
                                .fill(Theme.hairline.opacity(0.6))
                                .frame(height: 1)
                                .gridCellUnsizedAxes(.horizontal)
                        }
                    }
                }
                .containerRelativeFrame(.horizontal, alignment: .leading) { width, _ in
                    // Narrow panels scroll sideways instead of clipping: cell minimums plus padding.
                    max(width, CGFloat(columnCount) * 144)
                }
            }
            .litCard(cornerRadius: 12)

            // Quiet hover copy-table action
            Button {
                copyTableAsTSV()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                        .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                    if copied {
                        Text("Copied")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .padding(6)
            .opacity(isHovered || copied ? 1 : 0)
            .animation(.easeInOut(duration: 0.15), value: isHovered)
            .help("Copy table (TSV)")
        }
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private func horizontalAlignment(for col: Int) -> HorizontalAlignment {
        guard col < alignments.count else { return .leading }
        switch alignments[col] {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        @unknown default: return .leading
        }
    }

    private func copyTableAsTSV() {
        var lines: [String] = []
        if !headers.isEmpty {
            lines.append(headers.map { String($0.characters) }.joined(separator: "\t"))
        }
        for row in rows {
            lines.append(row.map { String($0.characters) }.joined(separator: "\t"))
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        withAnimation(.snappy) { copied = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation(.snappy) { copied = false }
        }
    }
}

// MARK: - Code Block Card

private struct CodeBlockCard: View {
    let language: String
    let code: String
    @Environment(\.colorScheme) private var colorScheme
    @State private var copied: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language.lowercased())
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    withAnimation(.snappy) { copied = true }
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation(.snappy) { copied = false }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11.5, weight: .medium))
                            .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                        Text(copied ? "Copied" : "Copy")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(copied ? Color.green : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.05))
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 1)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 13.5, weight: .regular, design: .monospaced))
                    .lineSpacing(5.2)
                    .foregroundStyle(Theme.ink)
                    .padding(16)
                    .textSelection(.enabled)
            }
        }
        .litCard(cornerRadius: 14)
    }
}

// MARK: - Official Apple Foundation PresentationIntent AST Block Builder

private nonisolated struct MarkdownBlock: Identifiable, Equatable {
    let id: String
    let kind: Kind

    enum Kind: Equatable {
        case heading(level: Int, content: AttributedString)
        case paragraph(AttributedString)
        case listItem(depth: Int, isOrdered: Bool, ordinal: Int, taskState: Bool?, content: AttributedString)
        case blockquote(AttributedString)
        case thematicBreak
        case codeBlock(language: String, code: String)
        case table(
            alignments: [PresentationIntent.TableColumn.Alignment],
            headers: [AttributedString],
            rows: [[AttributedString]]
        )
    }
}

private final class ParsedMarkdownBox: NSObject {
    let blocks: [MarkdownBlock]
    init(_ blocks: [MarkdownBlock]) { self.blocks = blocks }
}

private enum AppleMarkdownParser {
    private static let cache: NSCache<NSString, ParsedMarkdownBox> = {
        let c = NSCache<NSString, ParsedMarkdownBox>()
        c.countLimit = 256
        return c
    }()

    /// Incremental O(1)-amortized streaming parser: splits the document into top-level
    /// blank-line-delimited chunks (respecting fenced code blocks), serves completed
    /// prefix chunks from `NSCache`, and only re-parses the final incomplete tail.
    static func parseStreaming(_ input: String) -> [MarkdownBlock] {
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }

        let chunks = splitTopLevelChunks(normalized)
        if chunks.count <= 1 {
            return parse(normalized, cacheResult: false)
        }

        var combined: [MarkdownBlock] = []
        combined.reserveCapacity(chunks.count * 2)
        let lastIdx = chunks.count - 1
        for (chunkIdx, chunk) in chunks.enumerated() {
            let parsed = parse(chunk, cacheResult: chunkIdx < lastIdx)
            for block in parsed {
                combined.append(MarkdownBlock(id: "c\(chunkIdx)-\(block.id)", kind: block.kind))
            }
        }
        return combined
    }

    private static func splitTopLevelChunks(_ text: String) -> [String] {
        var chunks: [String] = []
        var current: [String] = []
        var inFence = false
        var fenceChar: Character = "`"
        var fenceLen = 0

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if !inFence {
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    let ch = trimmed.first!
                    let run = trimmed.prefix(while: { $0 == ch }).count
                    if run >= 3 {
                        inFence = true
                        fenceChar = ch
                        fenceLen = run
                    }
                }
            } else {
                let run = trimmed.prefix(while: { $0 == fenceChar }).count
                if run >= fenceLen && trimmed.dropFirst(run).trimmingCharacters(in: .whitespaces).isEmpty {
                    inFence = false
                }
            }

            if !inFence && trimmed.isEmpty {
                if !current.isEmpty {
                    chunks.append(current.joined(separator: "\n"))
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(line)
            }
        }

        if !current.isEmpty {
            chunks.append(current.joined(separator: "\n"))
        }
        return chunks
    }

    static func parse(_ input: String, cacheResult: Bool = true) -> [MarkdownBlock] {
        let cacheKey = input as NSString
        if cacheResult, let hit = cache.object(forKey: cacheKey) {
            return hit.blocks
        }

        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }

        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )

        guard let attributed = try? AttributedString(markdown: normalized, options: options) else {
            return [MarkdownBlock(id: "fallback-0", kind: .paragraph(AttributedString(normalized)))]
        }

        // Accumulators preserving exact top-level document order
        enum BuilderNode {
            case heading(id: Int, level: Int, content: AttributedString)
            case paragraph(id: Int, content: AttributedString)
            case listItem(id: Int, depth: Int, isOrdered: Bool, ordinal: Int, content: AttributedString)
            case blockquote(id: Int, content: AttributedString)
            case thematicBreak(id: Int)
            case codeBlock(id: Int, language: String, code: String)
            case table(TableAccumulator)
        }

        struct TableAccumulator {
            let id: Int
            let alignments: [PresentationIntent.TableColumn.Alignment]
            var headers: [Int: AttributedString] = [:]
            var rowOrder: [Int] = []
            var rows: [Int: [Int: AttributedString]] = [:]

            mutating func appendHeader(column: Int, fragment: AttributedString) {
                if var existing = headers[column] {
                    existing.append(fragment)
                    headers[column] = existing
                } else {
                    headers[column] = fragment
                }
            }

            mutating func appendCell(rowIdentity: Int, column: Int, fragment: AttributedString) {
                if rows[rowIdentity] == nil {
                    rowOrder.append(rowIdentity)
                    rows[rowIdentity] = [:]
                }
                if var existing = rows[rowIdentity]?[column] {
                    existing.append(fragment)
                    rows[rowIdentity]?[column] = existing
                } else {
                    rows[rowIdentity]?[column] = fragment
                }
            }

            func finalize() -> MarkdownBlock {
                let maxHeaderCol = (headers.keys.max() ?? -1) + 1
                let maxBodyCol = (rows.values.flatMap(\.keys).max() ?? -1) + 1
                let colCount = max(alignments.count, maxHeaderCol, maxBodyCol)

                var headerCells = Array(repeating: AttributedString(), count: colCount)
                for (col, val) in headers where col >= 0 && col < colCount {
                    headerCells[col] = val
                }

                let bodyRows: [[AttributedString]] = rowOrder.map { rowID in
                    var cells = Array(repeating: AttributedString(), count: colCount)
                    if let map = rows[rowID] {
                        for (col, val) in map where col >= 0 && col < colCount {
                            cells[col] = val
                        }
                    }
                    return cells
                }

                return MarkdownBlock(
                    id: "tbl-\(id)",
                    kind: .table(alignments: alignments, headers: headerCells, rows: bodyRows)
                )
            }
        }

        var nodes: [BuilderNode] = []

        for run in attributed.runs {
            let slice = AttributedString(attributed[run.range])
            let components = run.presentationIntent?.components ?? []

            // 1. GFM Table (innermost-first: tableCell -> tableHeaderRow/tableRow -> table)
            if let tableComponent = components.first(where: {
                if case .table = $0.kind { return true }
                return false
            }), case .table(let columns) = tableComponent.kind {
                let colIndex: Int = components.compactMap { comp -> Int? in
                    if case .tableCell(let idx) = comp.kind { return idx }
                    return nil
                }.first ?? 0

                let isHeaderRow = components.contains {
                    if case .tableHeaderRow = $0.kind { return true }
                    return false
                }

                let rowIdentity: Int = components.first(where: {
                    if case .tableRow = $0.kind { return true }
                    return false
                })?.identity ?? 0

                if case .table(var acc) = nodes.last, acc.id == tableComponent.identity {
                    if isHeaderRow {
                        acc.appendHeader(column: colIndex, fragment: slice)
                    } else {
                        acc.appendCell(rowIdentity: rowIdentity, column: colIndex, fragment: slice)
                    }
                    nodes[nodes.count - 1] = .table(acc)
                } else {
                    var acc = TableAccumulator(
                        id: tableComponent.identity,
                        alignments: columns.map(\.alignment)
                    )
                    if isHeaderRow {
                        acc.appendHeader(column: colIndex, fragment: slice)
                    } else {
                        acc.appendCell(rowIdentity: rowIdentity, column: colIndex, fragment: slice)
                    }
                    nodes.append(.table(acc))
                }
                continue
            }

            // 2. Thematic Break (--- / ***)
            if let breakComp = components.first(where: {
                if case .thematicBreak = $0.kind { return true }
                return false
            }) {
                if case .thematicBreak(let existingID) = nodes.last, existingID == breakComp.identity {
                    continue
                }
                nodes.append(.thematicBreak(id: breakComp.identity))
                continue
            }

            // 3. Code Block (preserve raw verbatim code without trailing extra newline)
            if let codeComp = components.first(where: {
                if case .codeBlock = $0.kind { return true }
                return false
            }), case .codeBlock(let languageHint) = codeComp.kind {
                let rawChunk = String(slice.characters)
                if case .codeBlock(let existingID, let lang, let existingCode) = nodes.last,
                   existingID == codeComp.identity {
                    nodes[nodes.count - 1] = .codeBlock(id: existingID, language: lang, code: existingCode + rawChunk)
                } else {
                    nodes.append(.codeBlock(id: codeComp.identity, language: languageHint ?? "", code: rawChunk))
                }
                continue
            }

            // 4. Heading (H1–H6)
            if let headerComp = components.first(where: {
                if case .header = $0.kind { return true }
                return false
            }), case .header(let level) = headerComp.kind {
                if case .heading(let existingID, let existingLevel, var existingText) = nodes.last,
                   existingID == headerComp.identity {
                    existingText.append(slice)
                    nodes[nodes.count - 1] = .heading(id: existingID, level: existingLevel, content: existingText)
                } else {
                    nodes.append(.heading(id: headerComp.identity, level: level, content: slice))
                }
                continue
            }

            // 5. Blockquote (outermost quote identity groups all multi-line runs)
            if let quoteComp = components.last(where: {
                if case .blockQuote = $0.kind { return true }
                return false
            }) {
                if case .blockquote(let existingID, var existingText) = nodes.last,
                   existingID == quoteComp.identity {
                    existingText.append(slice)
                    nodes[nodes.count - 1] = .blockquote(id: existingID, content: existingText)
                } else {
                    nodes.append(.blockquote(id: quoteComp.identity, content: slice))
                }
                continue
            }

            // 6. Ordered / Unordered / Nested List Item
            if let listItemIdx = components.firstIndex(where: {
                if case .listItem = $0.kind { return true }
                return false
            }), case .listItem(let ordinal) = components[listItemIdx].kind {
                let itemIdentity = components[listItemIdx].identity
                // Enclosing list container is immediately after the listItem in components
                let enclosingListKind = (listItemIdx + 1 < components.count) ? components[listItemIdx + 1].kind : nil
                let isOrdered: Bool = {
                    if case .orderedList = enclosingListKind { return true }
                    return false
                }()
                let listDepth = max(
                    0,
                    components.filter {
                        if case .orderedList = $0.kind { return true }
                        if case .unorderedList = $0.kind { return true }
                        return false
                    }.count - 1
                )

                if case .listItem(let existingID, let d, let ord, let num, var existingText) = nodes.last,
                   existingID == itemIdentity {
                    existingText.append(slice)
                    nodes[nodes.count - 1] = .listItem(id: existingID, depth: d, isOrdered: ord, ordinal: num, content: existingText)
                } else {
                    nodes.append(.listItem(id: itemIdentity, depth: listDepth, isOrdered: isOrdered, ordinal: ordinal, content: slice))
                }
                continue
            }

            // 7. Standard Paragraph (or unattributed text)
            let paraIdentity = components.first?.identity ?? -1
            if case .paragraph(let existingID, var existingText) = nodes.last,
               existingID == paraIdentity {
                existingText.append(slice)
                nodes[nodes.count - 1] = .paragraph(id: existingID, content: existingText)
            } else {
                nodes.append(.paragraph(id: paraIdentity, content: slice))
            }
        }

        // Convert accumulated nodes into final MarkdownBlocks
        let result: [MarkdownBlock] = nodes.enumerated().map { idx, node in
            switch node {
            case .heading(let id, let level, let content):
                return MarkdownBlock(id: "h-\(id)-\(idx)", kind: .heading(level: level, content: content))
            case .paragraph(let id, let content):
                return MarkdownBlock(id: "p-\(id)-\(idx)", kind: .paragraph(content))
            case .listItem(let id, let depth, let isOrdered, let ordinal, let content):
                let (taskState, cleaned) = extractTaskListPrefix(from: content)
                return MarkdownBlock(
                    id: "li-\(id)-\(idx)",
                    kind: .listItem(depth: depth, isOrdered: isOrdered, ordinal: ordinal, taskState: taskState, content: cleaned)
                )
            case .blockquote(let id, let content):
                return MarkdownBlock(id: "bq-\(id)-\(idx)", kind: .blockquote(content))
            case .thematicBreak(let id):
                return MarkdownBlock(id: "hr-\(id)-\(idx)", kind: .thematicBreak)
            case .codeBlock(let id, let language, let code):
                let trimmedCode = code.hasSuffix("\n") ? String(code.dropLast()) : code
                return MarkdownBlock(id: "cb-\(id)-\(idx)", kind: .codeBlock(language: language, code: trimmedCode))
            case .table(let acc):
                return acc.finalize()
            }
        }
        if cacheResult {
            cache.setObject(ParsedMarkdownBox(result), forKey: cacheKey)
        }
        return result
    }

    private static func extractTaskListPrefix(from content: AttributedString) -> (Bool?, AttributedString) {
        let plain = String(content.characters)
        if plain.hasPrefix("[x] ") || plain.hasPrefix("[X] ") {
            let cut = content.index(content.startIndex, offsetByCharacters: 4)
            return (true, AttributedString(content[cut...]))
        }
        if plain.hasPrefix("[ ] ") {
            let cut = content.index(content.startIndex, offsetByCharacters: 4)
            return (false, AttributedString(content[cut...]))
        }
        return (nil, content)
    }
}

// MARK: - Subtle Streaming Caret (MUVX Copilot-style, Respects Reduce Motion)

private struct StreamingCaretView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                RoundedRectangle(cornerRadius: 1).fill(Color.primary.opacity(0.33))
            } else {
                BlinkingBar()
            }
        }
        .frame(width: 2, height: 14)
        .accessibilityHidden(true)
    }

    private struct BlinkingBar: NSViewRepresentable {
        func makeNSView(context: Context) -> BarView { BarView() }
        func updateNSView(_ view: BarView, context: Context) {}
    }

    private final class BarView: LoopingLayerView {
        private let bar = CALayer()

        override func configure() {
            guard let layer else { return }
            if bar.superlayer == nil { layer.addSublayer(bar) }
            bar.frame = bounds
            bar.cornerRadius = 1
            bar.backgroundColor = NSColor.labelColor.withAlphaComponent(0.55).cgColor
            bar.add(Self.loop("opacity", from: 0.85, to: 0.15, duration: 0.55, reverses: true), forKey: "blink")
        }
    }
}

// MARK: - Off-Screen Parking

/// Swaps content far from the viewport for an empty box of exactly its measured height.
/// Used instead of lazy stacks: those guess the height of unbuilt rows, and correcting a guess while
/// pinned to the bottom can leave the viewport on empty space.
struct ParkedOffscreen<Content: View>: View {
    var keepsAlive = false
    @ViewBuilder let content: Content

    /// Points beyond the viewport that stay drawn, so normal scrolling never meets an empty box.
    private static var margin: CGFloat { 500 }

    @Environment(\.holdScroll) private var holdScroll
    @State private var height: CGFloat?
    @State private var place = Place(isNear: true, isAbove: false)
    @State private var wasParked = false

    private nonisolated struct Place: Equatable, Sendable {
        var isNear: Bool
        var isAbove: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !place.isNear, !keepsAlive, let height {
                Color.clear.frame(height: height).onAppear { wasParked = true }
            } else {
                content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                    // The column may have changed width while this was parked. Above the viewport, the
                    // difference would push the text being read, so the scroll position absorbs it.
                    if wasParked, place.isAbove, let height, abs(newHeight - height) > 0.5 {
                        holdScroll(newHeight - height)
                    }
                    wasParked = false
                    height = newHeight
                }
            }
        }
        .onGeometryChange(for: Place.self) { proxy in
            guard let viewport = proxy.bounds(of: .scrollView) else { return Place(isNear: true, isAbove: false) }
            return Place(
                isNear: viewport.maxY + Self.margin > 0 && viewport.minY - Self.margin < proxy.size.height,
                isAbove: viewport.minY >= proxy.size.height
            )
        } action: { place = $0 }
    }
}

extension EnvironmentValues {
    /// Moves the scroll position by a change in height above it.
    @Entry var holdScroll: (CGFloat) -> Void = { _ in }
}
