//
//  RichMarkdownView.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI

/// High-craft Apple-native Markdown renderer tuned for optical measure, generous leading,
/// boxless SF Mono inline code, and Retina hollow-circle bullets.
struct RichMarkdownView: View {
    let text: String
    @AppStorage("responseTextScale") private var textScaleRaw: String = ResponseTextScale.standard.rawValue
    @AppStorage("appTypographyStyle") private var typographyRaw: String = AppTypographyStyle.studio.rawValue

    private var bodyFontSize: CGFloat {
        (ResponseTextScale(rawValue: textScaleRaw) ?? .standard).bodyFontSize
    }

    private var typographyStyle: AppTypographyStyle {
        AppTypographyStyle(rawValue: typographyRaw) ?? .studio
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
        case .studio, .rounded: return -0.14
        case .editorial: return 0.0
        }
    }

    private var bodyLineSpacing: CGFloat {
        switch typographyStyle {
        case .studio, .rounded: return 6.2
        case .editorial: return 6.8
        }
    }

    private var blocks: [MarkdownBlock] {
        MarkdownParser.parse(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                switch block.kind {
                case .heading(let level, let content):
                    styledInlineText(
                        content,
                        baseSize: headingSize(for: level),
                        baseWeight: level == 1 ? .semibold : .medium,
                        baseDesign: headingDesign,
                        baseColor: .primary
                    )
                    .tracking(level == 1 ? -0.45 : -0.3)
                    .lineSpacing(3.5)
                    .padding(.top, index == 0 ? 0 : (level == 1 ? 14 : 10))
                    .padding(.bottom, 1)

                case .paragraph(let content):
                    styledInlineText(
                        content,
                        baseSize: bodyFontSize,
                        baseWeight: .regular,
                        baseDesign: bodyDesign,
                        baseColor: .primary.opacity(0.90)
                    )
                    .tracking(bodyTracking)
                    .lineSpacing(bodyLineSpacing)

                case .bulletItem(let level, let content):
                    HStack(alignment: .top, spacing: 12) {
                        // Razor-sharp Retina hollow circle marker aligned to first line cap-height
                        Group {
                            if level == 0 {
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.72), lineWidth: 1.15)
                                    .frame(width: 5.5, height: 5.5)
                            } else {
                                Circle()
                                    .fill(Color.secondary.opacity(0.65))
                                    .frame(width: 4.5, height: 4.5)
                            }
                        }
                        .padding(.top, (bodyFontSize * 0.56))

                        styledInlineText(
                            content,
                            baseSize: bodyFontSize,
                            baseWeight: .regular,
                            baseDesign: bodyDesign,
                            baseColor: .primary.opacity(0.90)
                        )
                        .tracking(bodyTracking)
                        .lineSpacing(bodyLineSpacing)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(level) * 18 + 4)

                case .numberedItem(let number, let content):
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("\(number).")
                            .font(.system(size: bodyFontSize - 0.5, weight: .medium, design: bodyDesign).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 20, alignment: .trailing)

                        styledInlineText(
                            content,
                            baseSize: bodyFontSize,
                            baseWeight: .regular,
                            baseDesign: bodyDesign,
                            baseColor: .primary.opacity(0.90)
                        )
                        .tracking(bodyTracking)
                        .lineSpacing(bodyLineSpacing)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 2)

                case .blockquote(let content):
                    HStack(alignment: .top, spacing: 12) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.primary.opacity(0.22))
                            .frame(width: 2)

                        styledInlineText(
                            content,
                            baseSize: bodyFontSize,
                            baseWeight: .regular,
                            baseDesign: bodyDesign,
                            baseColor: .secondary
                        )
                        .tracking(bodyTracking)
                        .lineSpacing(bodyLineSpacing)
                        .italic()
                    }
                    .padding(.vertical, 2)
                    .padding(.leading, 4)

                case .codeBlock(let language, let code):
                    CodeBlockCard(language: language, code: code)
                        .padding(.vertical, 2)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingSize(for level: Int) -> CGFloat {
        switch level {
        case 1: return bodyFontSize + 5.5
        case 2: return bodyFontSize + 3.0
        default: return bodyFontSize + 1.0
        }
    }

    /// Renders inline Markdown with optical SF Mono code runs (boxless, muted contrast)
    /// and crisp semibold emphasis.
    private func styledInlineText(
        _ raw: String,
        baseSize: CGFloat,
        baseWeight: Font.Weight,
        baseDesign: Font.Design,
        baseColor: Color
    ) -> Text {
        guard var attributed = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return Text(raw)
                .font(.system(size: baseSize, weight: baseWeight, design: baseDesign))
                .foregroundStyle(baseColor)
        }

        // Base style across the whole string
        attributed.font = .system(size: baseSize, weight: baseWeight, design: baseDesign)
        attributed.foregroundColor = baseColor

        // Refine inline intents (code, bold, italic)
        for run in attributed.runs {
            guard let intent = run.inlinePresentationIntent else { continue }
            if intent.contains(.code) {
                attributed[run.range].font = .system(
                    size: max(11.5, baseSize - 0.75),
                    weight: baseWeight == .medium || baseWeight == .semibold ? .medium : .regular,
                    design: .monospaced
                )
                attributed[run.range].foregroundColor = baseWeight == .regular
                    ? Color.primary.opacity(0.64)
                    : Color.primary.opacity(0.88)
            } else if intent.contains(.stronglyEmphasized) && intent.contains(.emphasized) {
                attributed[run.range].font = .system(size: baseSize, weight: .semibold, design: baseDesign).italic()
                attributed[run.range].foregroundColor = .primary
            } else if intent.contains(.stronglyEmphasized) {
                attributed[run.range].font = .system(size: baseSize, weight: .semibold, design: baseDesign)
                attributed[run.range].foregroundColor = .primary
            } else if intent.contains(.emphasized) {
                attributed[run.range].font = .system(size: baseSize, weight: baseWeight, design: baseDesign).italic()
            }
        }

        return Text(attributed)
    }
}

private struct CodeBlockCard: View {
    let language: String
    let code: String
    @State private var copied: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language.lowercased())
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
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
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11))
                            .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                        Text(copied ? "Copied" : "Copy")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.032))

            Divider().opacity(0.4)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 12.75, weight: .regular, design: .monospaced))
                    .lineSpacing(4.5)
                    .foregroundStyle(.primary.opacity(0.90))
                    .padding(14)
                    .textSelection(.enabled)
            }
        }
        .background(Color.primary.opacity(0.024), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }
}

// MARK: - Lightweight Block Markdown Parser

private struct MarkdownBlock: Identifiable {
    let id: Int
    let kind: Kind

    enum Kind {
        case heading(level: Int, text: String)
        case paragraph(String)
        case bulletItem(level: Int, text: String)
        case numberedItem(number: String, text: String)
        case blockquote(String)
        case codeBlock(language: String, code: String)
    }
}

private enum MarkdownParser {
    static func parse(_ input: String) -> [MarkdownBlock] {
        let lines = input.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var result: [MarkdownBlock] = []
        var paragraphBuffer: [String] = []
        var inCodeBlock = false
        var codeLanguage = ""
        var codeLines: [String] = []
        var nextID = 0

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n")
            result.append(MarkdownBlock(id: nextID, kind: .paragraph(joined)))
            nextID += 1
            paragraphBuffer.removeAll()
        }

        for line in lines {
            let leadingSpaces = line.prefix { $0 == " " || $0 == "\t" }.count
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if inCodeBlock {
                    result.append(MarkdownBlock(id: nextID, kind: .codeBlock(language: codeLanguage, code: codeLines.joined(separator: "\n"))))
                    nextID += 1
                    inCodeBlock = false
                    codeLanguage = ""
                    codeLines.removeAll()
                } else {
                    flushParagraph()
                    inCodeBlock = true
                    codeLanguage = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                }
                continue
            }

            if inCodeBlock {
                codeLines.append(line)
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if trimmed.hasPrefix("### ") {
                flushParagraph()
                result.append(MarkdownBlock(id: nextID, kind: .heading(level: 3, text: String(trimmed.dropFirst(4)))))
                nextID += 1
            } else if trimmed.hasPrefix("## ") {
                flushParagraph()
                result.append(MarkdownBlock(id: nextID, kind: .heading(level: 2, text: String(trimmed.dropFirst(3)))))
                nextID += 1
            } else if trimmed.hasPrefix("# ") {
                flushParagraph()
                result.append(MarkdownBlock(id: nextID, kind: .heading(level: 1, text: String(trimmed.dropFirst(2)))))
                nextID += 1
            } else if trimmed.hasPrefix("> ") {
                flushParagraph()
                result.append(MarkdownBlock(id: nextID, kind: .blockquote(String(trimmed.dropFirst(2)))))
                nextID += 1
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                let indentLevel = leadingSpaces >= 2 ? 1 : 0
                result.append(MarkdownBlock(id: nextID, kind: .bulletItem(level: indentLevel, text: String(trimmed.dropFirst(2)))))
                nextID += 1
            } else if let match = parseNumberedPrefix(trimmed) {
                flushParagraph()
                result.append(MarkdownBlock(id: nextID, kind: .numberedItem(number: match.number, text: match.body)))
                nextID += 1
            } else {
                paragraphBuffer.append(line)
            }
        }

        if inCodeBlock {
            result.append(MarkdownBlock(id: nextID, kind: .codeBlock(language: codeLanguage, code: codeLines.joined(separator: "\n"))))
        } else {
            flushParagraph()
        }

        return result
    }

    private static func parseNumberedPrefix(_ line: String) -> (number: String, body: String)? {
        guard let dotIndex = line.firstIndex(of: ".") else { return nil }
        let prefix = line[..<dotIndex]
        guard !prefix.isEmpty, prefix.allSatisfy(\.isNumber) else { return nil }
        let afterDot = line.index(after: dotIndex)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }
        let bodyStart = line.index(after: afterDot)
        return (String(prefix), String(line[bodyStart...]))
    }
}
