//
//  AgentModels.swift
//  agent
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO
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

// MARK: - Multimodal Image Attachments

nonisolated struct StoredAttachment: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let filename: String
    let mimeType: String
    let imageData: Data

    init(id: UUID = UUID(), filename: String, mimeType: String = "image/jpeg", imageData: Data) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.imageData = imageData
    }

    var cgImage: CGImage? {
        ImageAttachmentCodec.decodeCGImage(from: imageData)
    }

    var nsImage: NSImage? {
        NSImage(data: imageData)
    }
}

nonisolated struct DraftAttachment: Identifiable, Equatable, Sendable {
    let id: UUID
    let filename: String
    let mimeType: String
    let imageData: Data

    init(id: UUID = UUID(), filename: String, mimeType: String = "image/jpeg", imageData: Data) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.imageData = imageData
    }

    var cgImage: CGImage? {
        ImageAttachmentCodec.decodeCGImage(from: imageData)
    }

    var nsImage: NSImage? {
        NSImage(data: imageData)
    }

    func toStored() -> StoredAttachment {
        StoredAttachment(id: id, filename: filename, mimeType: mimeType, imageData: imageData)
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

@Model
final class AgentThread {
    var id: UUID = UUID()
    var title: String = "New Conversation"
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var isPinned: Bool = false
    var profileRawValue: String = AgentProfileKind.onDevice.rawValue
    var selectedModelID: String = "apple.on_device"

    @Relationship(deleteRule: .cascade, inverse: \AgentMessage.thread)
    var messages: [AgentMessage] = []

    var profile: AgentProfileKind {
        get { AgentProfileKind(rawValue: profileRawValue) ?? .onDevice }
        set { profileRawValue = newValue.rawValue }
    }

    var sortedMessages: [AgentMessage] {
        messages.sorted { $0.createdAt < $1.createdAt }
    }

    init(
        title: String = "New Conversation",
        profile: AgentProfileKind = .onDevice,
        selectedModelID: String = "apple.on_device",
        isPinned: Bool = false
    ) {
        self.id = UUID()
        self.title = title
        self.createdAt = Date()
        self.updatedAt = Date()
        self.isPinned = isPinned
        self.profileRawValue = profile.rawValue
        self.selectedModelID = selectedModelID
        self.messages = []
    }
}

@Model
final class AgentMessage {
    var id: UUID
    var roleRawValue: String
    var content: String
    var createdAt: Date
    var isStreaming: Bool
    var latencyMs: Int?
    var profileName: String?

    @Attribute(.externalStorage)
    var attachmentsData: Data = Data()

    var thread: AgentThread?

    @Relationship(deleteRule: .cascade, inverse: \ToolExecutionEvent.message)
    var toolEvents: [ToolExecutionEvent]

    var role: MessageRole {
        get { MessageRole(rawValue: roleRawValue) ?? .assistant }
        set { roleRawValue = newValue.rawValue }
    }

    var attachments: [StoredAttachment] {
        get {
            guard !attachmentsData.isEmpty else { return [] }
            return (try? JSONDecoder().decode([StoredAttachment].self, from: attachmentsData)) ?? []
        }
        set {
            attachmentsData = (try? JSONEncoder().encode(newValue)) ?? Data()
        }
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
        self.attachmentsData = (try? JSONEncoder().encode(attachments)) ?? Data()
        self.thread = thread
        self.toolEvents = []
    }
}

@Model
final class ToolExecutionEvent {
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
