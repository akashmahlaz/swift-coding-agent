//
//  ConversationMemory.swift
//  agent
//

import Foundation
import FoundationModels
import os

// MARK: - Reasoning Replay

/// Reasoning a provider returned in sealed form (Claude `thinking` blocks, OpenAI `reasoning` items).
/// Sending it back lets the model carry its own plan from one tool call to the next.
nonisolated struct ReasoningReplay: Codable, Sendable, Equatable {
    /// Endpoint and model that produced the blocks; no other model can use them.
    var model: String
    /// Hash of everything sent before the blocks. Newer Claude models reject a block whose history changed.
    var fingerprint: UInt64
    /// Provider JSON objects, exactly as received.
    var blocks: [String]
}

/// FNV-1a. Unlike `Hasher` it is stable between launches, so saved transcripts stay comparable.
nonisolated struct HistoryFingerprint: Sendable {
    private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325

    mutating func add(_ text: String) {
        for byte in text.utf8 { value = (value ^ UInt64(byte)) &* 0x100_0000_01b3 }
        value = (value ^ 0xff) &* 0x100_0000_01b3
    }

    mutating func add(_ turn: ChatTurn) {
        add(turn.role)
        add(turn.content)
        for image in turn.images { add(image.base64) }
        for call in turn.toolCalls { add(call.id); add(call.name); add(call.argumentsJSON) }
        add(turn.toolCallID ?? "")
    }
}

extension ReasoningReplay {
    /// Drops sealed reasoning the provider would refuse, and returns the fingerprint of the whole history.
    /// When reasoning is bound to its history, only an unbroken run up to the newest block may be sent.
    nonisolated static func filter(
        _ turns: [ChatTurn],
        model: String,
        boundToHistory: Bool,
        seed: HistoryFingerprint
    ) -> (turns: [ChatTurn], fingerprint: UInt64) {
        var hash = seed
        var before: [UInt64] = []
        before.reserveCapacity(turns.count)
        for turn in turns {
            before.append(hash.value)
            hash.add(turn)
        }
        var result = turns
        var runIsUnbroken = true
        for i in turns.indices.reversed() {
            guard let replay = turns[i].replay else { continue }
            let matches = replay.model == model && (!boundToHistory || (runIsUnbroken && replay.fingerprint == before[i]))
            if !matches {
                result[i].replay = nil
                runIsUnbroken = false
            }
        }
        return (result, hash.value)
    }
}

// MARK: - Saved Transcripts

/// Keeps each conversation's full transcript (tool calls, tool results, reasoning) in Application Support,
/// so Stop, an error or an app restart never reduces the agent's memory to a one-line summary.
nonisolated enum TranscriptStore {
    struct Saved: Codable, Sendable {
        /// Newest chat message the transcript covers.
        var lastMessageID: UUID
        /// Workspace folder already described to the model.
        var workspacePath: String?
        var transcript: Transcript
    }

    private static let queue = DispatchQueue(label: "akash.silicon.transcripts", qos: .utility)
    private static let maxBytes = 32 * 1024 * 1024

    private static func fileURL(for threadID: UUID) -> URL {
        URL.applicationSupportDirectory
            .appending(path: "akash.silicon/transcripts", directoryHint: .isDirectory)
            .appending(path: "\(threadID.uuidString).json")
    }

    static func save(_ saved: Saved, for threadID: UUID) {
        queue.async {
            let url = fileURL(for: threadID)
            guard let data = try? JSONEncoder().encode(saved), data.count <= maxBytes else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    static func load(for threadID: UUID) -> Saved? {
        queue.sync {
            guard let data = try? Data(contentsOf: fileURL(for: threadID)) else { return nil }
            return try? JSONDecoder().decode(Saved.self, from: data)
        }
    }

    static func remove(for threadID: UUID) {
        queue.async { try? FileManager.default.removeItem(at: fileURL(for: threadID)) }
    }

    /// Makes an interrupted transcript valid again: every tool call gets a result, and leftovers after
    /// the last useful entry are dropped.
    static func repaired(_ entries: [Transcript.Entry]) -> [Transcript.Entry] {
        var answered = Set<String>()
        for case .toolOutput(let output) in entries { answered.insert(output.id) }

        var result: [Transcript.Entry] = []
        var unanswered: [Transcript.ToolCall] = []
        func closeOpenCalls() {
            for call in unanswered {
                result.append(.toolOutput(.init(
                    id: call.id,
                    toolName: call.toolName,
                    segments: [.text(.init(content: "[Interrupted before this finished. It may have partly run; check before repeating it.]"))]
                )))
            }
            unanswered = []
        }
        for entry in entries {
            if case .instructions = entry { continue }
            if case .toolOutput = entry {} else { closeOpenCalls() }
            if case .toolCalls(let calls) = entry {
                unanswered = calls.filter { !answered.contains($0.id) }
            }
            result.append(entry)
        }
        closeOpenCalls()
        // A question that never got any answer is dropped, so sending it again does not repeat it.
        // Reasoning after a finished answer belongs to that answer and stays.
        while let end = result.lastIndex(where: { if case .reasoning = $0 { false } else { true } }) {
            if case .response = result[end] { break }
            result.removeSubrange((end + 1)...)
            guard case .prompt = result[end] else { break }
            result.removeLast()
        }
        return result
    }

    /// Whether the model has already been told about this workspace folder.
    static func describes(workspace path: String?, in entries: [Transcript.Entry]) -> Bool {
        guard let path = path.map({ URL(fileURLWithPath: $0).standardizedFileURL.path }) else { return false }
        return entries.contains { entry in
            guard case .prompt(let prompt) = entry else { return false }
            return prompt.segments.contains { segment in
                if case .text(let text) = segment { return text.content.contains("<workspace_context>\ncwd: \(path)\n") }
                return false
            }
        }
    }
}
