//
//  AgentModels.swift
//  agent
//

import Foundation
import SwiftData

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
