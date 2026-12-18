//
//  ConversationExportService.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Native SwiftUI `FileDocument` for async `.fileExporter` Markdown export (zero `NSSavePanel.runModal()`).
struct MarkdownExportDocument: FileDocument {
    static let markdownType: UTType = UTType(filenameExtension: "md") ?? .plainText
    static var readableContentTypes: [UTType] { [markdownType, .plainText] }

    var text: String

    init(text: String = "") {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        if let data = configuration.file.regularFileContents,
           let content = String(data: data, encoding: .utf8) {
            self.text = content
        } else {
            self.text = ""
        }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// Formats any `AgentThread` as clean Markdown for SwiftUI `.fileExporter` or clipboard copy.
enum ConversationExportService {

    static func markdownString(for thread: AgentThread) -> String {
        let title = thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = title.isEmpty ? "Conversation" : title
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short

        var lines: [String] = []
        lines.append("# \(displayTitle)")
        lines.append("")
        lines.append("_Exported \(dateFormatter.string(from: Date())) · Model: `\(thread.selectedModelID)`_")
        lines.append("")

        for message in thread.sortedMessages {
            let heading: String
            switch message.role {
            case .user: heading = "## User"
            case .assistant: heading = "## Assistant"
            case .system: heading = "## System"
            }

            lines.append(heading)
            lines.append("")

            let attachments = message.attachments
            if !attachments.isEmpty {
                let names = attachments.map { "`\($0.filename)`" }.joined(separator: ", ")
                lines.append("_Attachments: \(names)_")
                lines.append("")
            }

            let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                lines.append(trimmed)
                lines.append("")
            }
        }

        return lines.joined(separator: "\n")
    }

    static func makeExportDocument(for thread: AgentThread) -> (document: MarkdownExportDocument, defaultFilename: String) {
        (
            document: MarkdownExportDocument(text: markdownString(for: thread)),
            defaultFilename: "\(sanitizedFilename(from: thread.title)).md"
        )
    }

    static func copyMarkdown(for thread: AgentThread) {
        let markdown = markdownString(for: thread)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
    }

    static func sanitizedFilename(from title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "Conversation" : trimmed
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = base
            .components(separatedBy: invalid)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let truncated = String(cleaned.prefix(64))
        return truncated.isEmpty ? "Conversation" : truncated
    }
}
