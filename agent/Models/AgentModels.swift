//
//  AgentModels.swift
//  agent
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import SwiftData
import UniformTypeIdentifiers

enum AgentProfileKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case onDevice = "on_device"
    case privateCloud = "private_cloud"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .onDevice: return "On-Device"
        case .privateCloud: return "Private Cloud"
        }
    }

    var subtitle: String {
        switch self {
        case .onDevice: return "Apple Foundation Model · On-Device"
        case .privateCloud: return "Apple Private Cloud Compute"
        }
    }

    var systemImage: String {
        switch self {
        case .onDevice: return "apple.logo"
        case .privateCloud: return "lock.icloud"
        }
    }
}

enum MessageRole: String, Codable, Sendable {
    case user
    case assistant
    case system
}

enum ToolExecutionStatus: String, Codable, Sendable {
    case running
    case awaitingApproval
    case completed
    case denied

    var label: String {
        switch self {
        case .running: return "Running"
        case .awaitingApproval: return "Needs Approval"
        case .completed: return "Completed"
        case .denied: return "Denied"
        }
    }

    var systemImage: String {
        switch self {
        case .running: return "progress.indicator"
        case .awaitingApproval: return "hand.raised"
        case .completed: return "checkmark.circle.fill"
        case .denied: return "xmark.circle.fill"
        }
    }
}

// MARK: - Multimodal Image, PDF & Document Attachments

nonisolated enum AttachmentKind: String, Codable, Hashable, Sendable {
    case image
    case pdf
    case document
}

nonisolated struct StoredAttachment: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let kind: AttachmentKind
    let filename: String
    let mimeType: String
    let imageData: Data
    let extractedText: String?
    let pageCount: Int?
    let byteCount: Int?

    private enum CodingKeys: String, CodingKey {
        case id, kind, filename, mimeType, imageData, extractedText, pageCount, byteCount
    }

    init(
        id: UUID = UUID(),
        kind: AttachmentKind = .image,
        filename: String,
        mimeType: String = "image/jpeg",
        imageData: Data = Data(),
        extractedText: String? = nil,
        pageCount: Int? = nil,
        byteCount: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.filename = filename
        self.mimeType = mimeType
        self.imageData = imageData
        self.extractedText = extractedText
        self.pageCount = pageCount
        self.byteCount = byteCount
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.kind = try container.decodeIfPresent(AttachmentKind.self, forKey: .kind) ?? .image
        self.filename = try container.decode(String.self, forKey: .filename)
        self.mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType) ?? "image/jpeg"
        self.imageData = try container.decodeIfPresent(Data.self, forKey: .imageData) ?? Data()
        self.extractedText = try container.decodeIfPresent(String.self, forKey: .extractedText)
        self.pageCount = try container.decodeIfPresent(Int.self, forKey: .pageCount)
        self.byteCount = try container.decodeIfPresent(Int.self, forKey: .byteCount)
    }

    var isImage: Bool { kind == .image }

    var cgImage: CGImage? {
        guard kind == .image, !imageData.isEmpty else { return nil }
        return ImageAttachmentCodec.decodeCGImage(from: imageData)
    }

    var nsImage: NSImage? {
        guard !imageData.isEmpty else { return nil }
        return AttachmentImageCache.image(for: id, data: imageData)
    }

    var symbolName: String {
        switch kind {
        case .image: return "photo"
        case .pdf: return "doc.richtext"
        case .document:
            let ext = (filename as NSString).pathExtension.lowercased()
            switch ext {
            case "swift", "py", "js", "ts", "tsx", "jsx", "rs", "go", "c", "cpp", "h", "m", "java", "kt", "rb", "sh", "zsh":
                return "chevron.left.forwardslash.chevron.right"
            case "json", "yaml", "yml", "toml", "xml", "plist":
                return "curlybraces"
            case "csv", "tsv":
                return "tablecells"
            default:
                return "doc.text"
            }
        }
    }

    var compactMetaLabel: String {
        if kind == .pdf, let pageCount {
            return pageCount == 1 ? "PDF · 1 page" : "PDF · \(pageCount) pages"
        }
        if let byteCount, byteCount > 0 {
            return ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
        }
        let ext = (filename as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "File" : ext
    }

    var promptContextBlock: String? {
        guard kind != .image, let text = extractedText, !text.isEmpty else { return nil }
        let meta = kind == .pdf && pageCount != nil ? " pages=\"\(pageCount!)\"" : ""
        return "<file name=\"\(filename)\"\(meta)>\n\(text)\n</file>"
    }
}

nonisolated struct DraftAttachment: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: AttachmentKind
    let filename: String
    let mimeType: String
    let imageData: Data
    let extractedText: String?
    let pageCount: Int?
    let byteCount: Int?

    init(
        id: UUID = UUID(),
        kind: AttachmentKind = .image,
        filename: String,
        mimeType: String = "image/jpeg",
        imageData: Data = Data(),
        extractedText: String? = nil,
        pageCount: Int? = nil,
        byteCount: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.filename = filename
        self.mimeType = mimeType
        self.imageData = imageData
        self.extractedText = extractedText
        self.pageCount = pageCount
        self.byteCount = byteCount
    }

    var isImage: Bool { kind == .image }

    var cgImage: CGImage? {
        guard kind == .image, !imageData.isEmpty else { return nil }
        return ImageAttachmentCodec.decodeCGImage(from: imageData)
    }

    var nsImage: NSImage? {
        guard !imageData.isEmpty else { return nil }
        return AttachmentImageCache.image(for: id, data: imageData)
    }

    var symbolName: String { toStored().symbolName }
    var compactMetaLabel: String { toStored().compactMetaLabel }

    func toStored() -> StoredAttachment {
        StoredAttachment(
            id: id,
            kind: kind,
            filename: filename,
            mimeType: mimeType,
            imageData: imageData,
            extractedText: extractedText,
            pageCount: pageCount,
            byteCount: byteCount
        )
    }
}

/// Auto-evicting `NSCache` for decoded attachment `NSImage` instances so SwiftUI `body` passes
/// never re-decode JPEG/PNG data on the main thread.
private nonisolated enum AttachmentImageCache {
    private nonisolated(unsafe) static let cache: NSCache<NSUUID, NSImage> = {
        let c = NSCache<NSUUID, NSImage>()
        c.countLimit = 96
        c.totalCostLimit = 64 * 1024 * 1024 // decoded bitmaps are up to ~9 MB each
        return c
    }()

    static func image(for id: UUID, data: Data) -> NSImage? {
        let key = id as NSUUID
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let decoded = NSImage(data: data) else { return nil }
        let pixels = decoded.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0
        cache.setObject(decoded, forKey: key, cost: max(data.count, pixels * 4))
        return decoded
    }
}

/// CoreGraphics + ImageIO image normalizer for FoundationModels `Attachment` & vision APIs.
nonisolated enum ImageAttachmentCodec {
    static let maxDimension: CGFloat = 1568

    static func decodeCGImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    static func encodeJPEG(_ cgImage: CGImage, quality: CGFloat = 0.86) -> Data? {
        encodeJPEG(cgImage, maxDimension: maxDimension, quality: quality)
    }

    static func encodeThumbnailJPEG(_ cgImage: CGImage, maxDimension: CGFloat = 200, quality: CGFloat = 0.72) -> Data? {
        encodeJPEG(cgImage, maxDimension: maxDimension, quality: quality)
    }

    private static func encodeJPEG(_ cgImage: CGImage, maxDimension: CGFloat, quality: CGFloat) -> Data? {
        let resized = downscaleIfNeeded(cgImage, maxDimension: maxDimension)
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, resized, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    static func makeDraftAttachment(from url: URL) -> DraftAttachment? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        guard let rawData = try? Data(contentsOf: url),
              let cgImage = decodeCGImage(from: rawData),
              let normalized = encodeJPEG(cgImage) else {
            return nil
        }
        let name = url.lastPathComponent.isEmpty ? "Image.jpg" : url.lastPathComponent
        return DraftAttachment(filename: name, mimeType: "image/jpeg", imageData: normalized)
    }

    static func makeDraftAttachment(from nsImage: NSImage, filename: String = "Pasted Image.jpg") -> DraftAttachment? {
        guard let tiff = nsImage.tiffRepresentation,
              let cgImage = decodeCGImage(from: tiff),
              let normalized = encodeJPEG(cgImage) else {
            return nil
        }
        return DraftAttachment(filename: filename, mimeType: "image/jpeg", imageData: normalized)
    }

    static func makeDraftAttachment(from data: Data, filename: String = "Image.jpg") -> DraftAttachment? {
        guard let cgImage = decodeCGImage(from: data),
              let normalized = encodeJPEG(cgImage) else {
            return nil
        }
        return DraftAttachment(filename: filename, mimeType: "image/jpeg", imageData: normalized)
    }

    private static func downscaleIfNeeded(_ image: CGImage, maxDimension: CGFloat) -> CGImage {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let longest = max(width, height)
        guard longest > maxDimension, longest > 0 else { return image }

        let scale = maxDimension / longest
        let newWidth = max(1, Int((width * scale).rounded()))
        let newHeight = max(1, Int((height * scale).rounded()))

        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: newWidth,
                  height: newHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        return ctx.makeImage() ?? image
    }
}

/// Unified file attachment loader supporting images, PDFs (`PDFKit`), Word (`.docx`), RTF, and code/text/CSV/JSON files.
nonisolated enum DocumentAttachmentCodec {
    static let maxExtractedCharacters = 120_000

    static let docxContentType: UTType = UTType(filenameExtension: "docx") ?? .data

    static let documentContentTypes: [UTType] = [
        .pdf,
        docxContentType,
        .rtf,
        .rtfd,
        .plainText,
        .utf8PlainText,
        UTType(filenameExtension: "md") ?? .plainText,
        UTType(filenameExtension: "markdown") ?? .plainText,
        .html,
    ]

    static let codeContentTypes: [UTType] = [
        .sourceCode,
        .plainText,
        .utf8PlainText,
        .json,
        .commaSeparatedText,
        .tabSeparatedText,
        .yaml,
        .xml,
        .shellScript,
        .propertyList,
        UTType(filenameExtension: "swift") ?? .sourceCode,
        UTType(filenameExtension: "ts") ?? .sourceCode,
        UTType(filenameExtension: "tsx") ?? .sourceCode,
        UTType(filenameExtension: "jsx") ?? .sourceCode,
        UTType(filenameExtension: "py") ?? .sourceCode,
        UTType(filenameExtension: "rs") ?? .sourceCode,
        UTType(filenameExtension: "go") ?? .sourceCode,
        UTType(filenameExtension: "toml") ?? .plainText,
        UTType(filenameExtension: "sql") ?? .plainText,
    ]

    static let supportedContentTypes: [UTType] = documentContentTypes + codeContentTypes + [.image]

    static func makeDraftAttachment(from url: URL) -> DraftAttachment? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let ext = url.pathExtension.lowercased()
        let utType = UTType(filenameExtension: ext)

        if ext == "pdf" || utType?.conforms(to: .pdf) == true {
            return makePDFAttachment(from: url)
        }

        if ext == "docx" || ext == "rtf" || ext == "rtfd" {
            if let rich = makeRichDocumentAttachment(from: url, ext: ext) {
                return rich
            }
        }

        if utType?.conforms(to: .image) == true {
            return ImageAttachmentCodec.makeDraftAttachment(from: url)
        }

        if let doc = makeTextDocumentAttachment(from: url, utType: utType) {
            return doc
        }

        return ImageAttachmentCodec.makeDraftAttachment(from: url)
    }

    private static func makeRichDocumentAttachment(from url: URL, ext: String) -> DraftAttachment? {
        let docType: NSAttributedString.DocumentType
        let mime: String
        switch ext {
        case "docx":
            docType = .officeOpenXML
            mime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "rtfd":
            docType = .rtfd
            mime = "application/rtfd"
        default:
            docType = .rtf
            mime = "application/rtf"
        }

        guard let attributed = try? NSAttributedString(
            url: url,
            options: [.documentType: docType],
            documentAttributes: nil
        ) else {
            return nil
        }

        var text = attributed.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.count > maxExtractedCharacters {
            text = String(text.prefix(maxExtractedCharacters)) + "\n\n[Truncated after \(maxExtractedCharacters) characters.]"
        }

        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
        let name = url.lastPathComponent.isEmpty ? "Document.\(ext)" : url.lastPathComponent
        return DraftAttachment(
            kind: .document,
            filename: name,
            mimeType: mime,
            imageData: Data(),
            extractedText: text,
            pageCount: nil,
            byteCount: fileSize
        )
    }

    private static func makePDFAttachment(from url: URL) -> DraftAttachment? {
        guard let pdf = PDFDocument(url: url) else { return nil }
        let pageCount = pdf.pageCount
        var parts: [String] = []
        var totalChars = 0
        var truncated = false

        for idx in 0..<pageCount {
            guard let page = pdf.page(at: idx) else { continue }
            let pageText = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pageText.isEmpty else { continue }
            let header = pageCount > 1 ? "--- Page \(idx + 1) ---\n" : ""
            let block = header + pageText
            if totalChars + block.count > maxExtractedCharacters {
                let remaining = max(0, maxExtractedCharacters - totalChars)
                if remaining > 0 {
                    parts.append(String(block.prefix(remaining)))
                }
                truncated = true
                break
            }
            parts.append(block)
            totalChars += block.count
        }

        var extracted = parts.joined(separator: "\n\n")
        if extracted.isEmpty {
            extracted = "[No selectable text found in PDF; \(pageCount) page(s).]"
        } else if truncated {
            extracted += "\n\n[Truncated after \(maxExtractedCharacters) characters.]"
        }

        var thumbData = Data()
        if let firstPage = pdf.page(at: 0) {
            let nsThumb = firstPage.thumbnail(of: NSSize(width: 160, height: 200), for: .mediaBox)
            if let tiff = nsThumb.tiffRepresentation,
               let cg = ImageAttachmentCodec.decodeCGImage(from: tiff),
               let jpg = ImageAttachmentCodec.encodeThumbnailJPEG(cg) {
                thumbData = jpg
            }
        }

        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
        let name = url.lastPathComponent.isEmpty ? "Document.pdf" : url.lastPathComponent
        return DraftAttachment(
            kind: .pdf,
            filename: name,
            mimeType: "application/pdf",
            imageData: thumbData,
            extractedText: extracted,
            pageCount: pageCount,
            byteCount: fileSize
        )
    }

    private static func makeTextDocumentAttachment(from url: URL, utType: UTType?) -> DraftAttachment? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        if data.prefix(4096).contains(0) { return nil }

        let rawText = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1)
        guard var text = rawText else { return nil }

        if text.count > maxExtractedCharacters {
            text = String(text.prefix(maxExtractedCharacters)) + "\n\n[Truncated after \(maxExtractedCharacters) characters.]"
        }

        let name = url.lastPathComponent.isEmpty ? "Document.txt" : url.lastPathComponent
        let mime = utType?.preferredMIMEType ?? "text/plain"
        return DraftAttachment(
            kind: .document,
            filename: name,
            mimeType: mime,
            imageData: Data(),
            extractedText: text,
            pageCount: nil,
            byteCount: data.count
        )
    }
}

@Model
final class AgentThread {
    #Index<AgentThread>([\.id], [\.updatedAt], [\.isPinned, \.updatedAt])

    var id: UUID = UUID()
    var title: String = "New Conversation"
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var isPinned: Bool = false
    var profileRawValue: String = AgentProfileKind.onDevice.rawValue
    var selectedModelID: String = "apple.on_device"
    var workspacePath: String? = nil

    @Attribute(.externalStorage)
    var workspaceBookmarkData: Data? = nil

    @Relationship(deleteRule: .cascade, inverse: \AgentMessage.thread)
    var messages: [AgentMessage] = []

    var profile: AgentProfileKind {
        get { AgentProfileKind(rawValue: profileRawValue) ?? .onDevice }
        set { profileRawValue = newValue.rawValue }
    }

    /// Resolves the thread's default working directory using Apple's non-sandboxed bookmark
    /// (tracks APFS folder renames/moves automatically with zero popups), falling back to `workspacePath`.
    var resolvedWorkspaceURL: URL? {
        if let data = workspaceBookmarkData {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: data,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale, let fresh = try? resolved.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                    workspaceBookmarkData = fresh
                }
                if workspacePath != resolved.path {
                    workspacePath = resolved.path
                }
                return resolved
            }
        }
        guard let workspacePath, !workspacePath.isEmpty else { return nil }
        return URL(fileURLWithPath: workspacePath, isDirectory: true)
    }

    var workspaceDisplayName: String? {
        guard let url = resolvedWorkspaceURL else { return nil }
        let name = url.lastPathComponent
        return name.isEmpty ? url.path : name
    }

    func setWorkspace(url: URL?) {
        guard let url else {
            workspacePath = nil
            workspaceBookmarkData = nil
            return
        }
        let standardized = url.standardizedFileURL
        workspacePath = standardized.path
        workspaceBookmarkData = try? standardized.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    var sortedMessages: [AgentMessage] {
        messages.sorted { $0.createdAt < $1.createdAt }
    }

    init(
        title: String = "New Conversation",
        profile: AgentProfileKind = .onDevice,
        selectedModelID: String = "apple.on_device",
        isPinned: Bool = false,
        workspacePath: String? = nil
    ) {
        self.id = UUID()
        self.title = title
        self.createdAt = Date()
        self.updatedAt = Date()
        self.isPinned = isPinned
        self.profileRawValue = profile.rawValue
        self.selectedModelID = selectedModelID
        self.workspacePath = workspacePath
        self.workspaceBookmarkData = nil
        self.messages = []
    }
}

@Model
final class AgentMessage {
    #Index<AgentMessage>([\.id], [\.createdAt])

    var id: UUID
    var roleRawValue: String
    var content: String
    var createdAt: Date
    var isStreaming: Bool
    var latencyMs: Int?
    var profileName: String?

    @Attribute(.externalStorage)
    var attachments: [StoredAttachment] = []

    @Attribute(.externalStorage)
    var executionTrace: ExecutionTrace? = nil

    var thread: AgentThread?

    @Relationship(deleteRule: .cascade, inverse: \ToolExecutionEvent.message)
    var toolEvents: [ToolExecutionEvent]

    var role: MessageRole {
        get { MessageRole(rawValue: roleRawValue) ?? .assistant }
        set { roleRawValue = newValue.rawValue }
    }

    var sortedToolEvents: [ToolExecutionEvent] {
        toolEvents.sorted { $0.createdAt < $1.createdAt }
    }

    init(
        role: MessageRole,
        content: String,
        attachments: [StoredAttachment] = [],
        isStreaming: Bool = false,
        profileName: String? = nil,
        thread: AgentThread? = nil
    ) {
        self.id = UUID()
        self.roleRawValue = role.rawValue
        self.content = content
        self.createdAt = Date()
        self.isStreaming = isStreaming
        self.latencyMs = nil
        self.profileName = profileName
        self.attachments = attachments
        self.executionTrace = nil
        self.thread = thread
        self.toolEvents = []
    }
}

@Model
final class ToolExecutionEvent {
    #Index<ToolExecutionEvent>([\.createdAt])

    var id: UUID
    var toolName: String
    var summary: String
    var statusRawValue: String
    var createdAt: Date

    var message: AgentMessage?

    var status: ToolExecutionStatus {
        get { ToolExecutionStatus(rawValue: statusRawValue) ?? .running }
        set { statusRawValue = newValue.rawValue }
    }

    init(
        toolName: String,
        summary: String,
        status: ToolExecutionStatus = .running,
        message: AgentMessage? = nil
    ) {
        self.id = UUID()
        self.toolName = toolName
        self.summary = summary
        self.statusRawValue = status.rawValue
        self.createdAt = Date()
        self.message = message
    }
}
