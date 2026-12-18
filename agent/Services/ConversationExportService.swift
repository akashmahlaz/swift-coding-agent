//
//  ConversationExportService.swift
//  agent
//

import AppKit
import Foundation
import UniformTypeIdentifiers

/// Exports any `AgentThread` to clean Markdown (`.md` file via `NSSavePanel` or clipboard).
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

    static func copyMarkdown(for thread: AgentThread) {
        let markdown = markdownString(for: thread)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
    }

    @discardableResult
    static func exportMarkdown(for thread: AgentThread) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export Conversation as Markdown"
        panel.prompt = "Export"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "md") ?? .plainText
        ]
        panel.nameFieldStringValue = "\(sanitizedFilename(from: thread.title)).md"

        guard panel.runModal() == .OK, let destinationURL = panel.url else {
            return nil
        }

        let markdown = markdownString(for: thread)
        do {
            try markdown.write(to: destinationURL, atomically: true, encoding: .utf8)
            return destinationURL
        } catch {
            return nil
        }
    }

    private static func sanitizedFilename(from title: String) -> String {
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
