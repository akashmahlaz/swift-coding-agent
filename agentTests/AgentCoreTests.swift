//
//  AgentCoreTests.swift
//  agentTests
//

import Darwin
import Foundation
import Testing
@testable import agent

@Suite("Agent Core Runtime, Compaction, Diff & Lifecycle Tests")
struct AgentCoreTests {

    @Test("AgentHTTPClient.shortSession uses bounded ephemeral timeouts and zero disk cache")
    func shortSessionConfiguration() {
        let cfg = AgentHTTPClient.shortSession.configuration
        #expect(cfg.timeoutIntervalForRequest == 20)
        #expect(cfg.timeoutIntervalForResource == 45)
        #expect(cfg.waitsForConnectivity == false)
        #expect(cfg.urlCache == nil)
        #expect(cfg.httpCookieStorage == nil)
    }

    @Test("Adaptive softTokenCeiling scales cleanly across local and cloud providers")
    func adaptiveCompactionCeilings() {
        #expect(ExternalLanguageModelExecutor.softTokenCeiling(for: .custom, baseURL: "localhost:11434/v1", modelID: "qwen2.5-coder:32b") == 24_000)
        #expect(ExternalLanguageModelExecutor.softTokenCeiling(for: .custom, baseURL: "127.0.0.1:1234/v1", modelID: "llama-3.3-70b-128k") == 64_000)
        #expect(ExternalLanguageModelExecutor.softTokenCeiling(for: .anthropic, modelID: "claude-sonnet-4-6") == 140_000)
        #expect(ExternalLanguageModelExecutor.softTokenCeiling(for: .googleGemini, modelID: "gemini-2.5-pro") == 180_000)
        #expect(ExternalLanguageModelExecutor.softTokenCeiling(for: .openAI, modelID: "gpt-4o") == 110_000)
    }

    @Test("Rolling context compaction preserves Turn 1, middle decisions, touched files, and recent tail")
    func rollingContextCompaction() {
        var turns: [ChatTurn] = [
            ChatTurn(role: "user", content: "Build the native macOS 27 agent app with zero third-party deps.")
        ]
        for i in 1...12 {
            turns.append(ChatTurn(role: "user", content: "Step \(i): Keep performance at 120fps and avoid MainActor stalls. " + String(repeating: "x", count: 800)))
            turns.append(ChatTurn(role: "assistant", content: "", toolCalls: [
                ChatToolCall(id: "call_\(i)", name: "edit_file", argumentsJSON: #"{"path":"/tmp/File\#(i).swift"}"#)
            ]))
            turns.append(ChatTurn(role: "tool", content: "Edit applied successfully to /tmp/File\(i).swift", toolCallID: "call_\(i)", toolName: "edit_file"))
            turns.append(ChatTurn(role: "assistant", content: "Updated File\(i).swift cleanly. All checks passed."))
        }

        let (compacted, compactedCount, newTokens) = ExternalLanguageModelExecutor.compactTurnsUnderPressure(
            turns,
            softTokenCeiling: 1_500,
            keepRecentTail: 8
        )

        #expect(compactedCount > 0)
        #expect(compacted.count < turns.count)
        #expect(compacted.first?.content.contains("zero third-party deps") == true)
        #expect(compacted.count >= 2)
        let digest = compacted[1].content
        #expect(digest.contains("[Rolling Context Compaction:"))
        #expect(digest.contains("Earlier user instructions:"))
        #expect(digest.contains("Earlier findings/decisions:"))
        #expect(digest.contains("/tmp/File1.swift"))
        #expect(newTokens < 5_000)
    }

    @Test("EditCheckpointStore parses unified hunks and atomically reverts a single hunk")
    func perHunkDiffAndRevert() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent_hunk_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("Sample.swift")
        let original = (1...24).map { "let line\($0) = \($0)" }.joined(separator: "\n")
        var updatedLines = (1...24).map { "let line\($0) = \($0)" }
        updatedLines[2] = "let line3 = 300 // hunk 1"
        updatedLines[20] = "let line21 = 2100 // hunk 2"
        let updated = updatedLines.joined(separator: "\n")

        try Data(updated.utf8).write(to: fileURL, options: .atomic)
        let diff = HistogramDiffEngine.unifiedDiff(original: original, updated: updated, contextLines: 2, maxLines: 200)
        let hunks = EditCheckpointStore.parseHunks(from: diff)

        #expect(hunks.count == 2)
        let revertMsg = EditCheckpointStore.revertHunk(at: fileURL.path, hunk: hunks[0])
        #expect(revertMsg.contains("Reverted hunk"))

        let afterText = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(afterText.contains("let line3 = 3\n"))
        #expect(afterText.contains("let line21 = 2100 // hunk 2"))
    }

    @Test("NativeTerminalSession.stopAllActiveSessions kills SIGHUP/SIGTERM-trapping child via SIGKILL")
    func terminalQuitSigkillEscalation() throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "trap '' HUP TERM; sleep 30"]
        try proc.run()
        let pid = proc.processIdentifier
        usleep(100_000)
        #expect(kill(pid, 0) == 0)

        NativeTerminalSession.registerActiveChildPID(pid)
        NativeTerminalSession.stopAllActiveSessions()
        proc.waitUntilExit()

        #expect(!proc.isRunning)
        #expect(kill(pid, 0) != 0)
    }

    @Test("AgentRuntime.priorTurnActionSummary deduplicates edited files and caps length at 240 chars")
    func priorTurnSummaryFormatting() {
        let emptyTrace = ExecutionTrace(modelLabel: "test-model")
        #expect(AgentRuntime.priorTurnActionSummary(from: emptyTrace) == nil)

        var trace = ExecutionTrace(modelLabel: "test-model")
        trace.editedFiles = [
            "/Users/apple/work/agent/agent/Views/GlassTerminalDrawerView.swift",
            "/Users/apple/work/agent/agent/Views/GlassTerminalDrawerView.swift",
            "/Users/apple/work/agent/agent/Runtime/AgentRuntime.swift"
        ]
        trace.steps = [
            TraceStep(kind: .tool, toolName: "read_file", title: "Read GlassTerminalDrawerView.swift", durationMs: 12, status: .completed),
            TraceStep(kind: .tool, toolName: "edit_file", title: "Updated AgentRuntime.swift", durationMs: 18, status: .completed)
        ]

        let summary = AgentRuntime.priorTurnActionSummary(from: trace) ?? ""
        #expect(summary.contains("Edited: GlassTerminalDrawerView.swift, AgentRuntime.swift |"))
        #expect(!summary.contains("(+1)"))
        #expect(summary.count <= 240)
    }

    @Test("TerminalPanelStore starts, replaces active tab on kill, and stops cleanly")
    @MainActor
    func terminalPanelStoreLifecycle() {
        let store = TerminalPanelStore()
        store.ensureStarted(in: "/tmp")
        #expect(store.tabs.count == 1)
        var allClosedCalled = false
        store.killActiveTab(workspaceDirectory: "/tmp") { allClosedCalled = true }
        #expect(store.tabs.count == 1)
        #expect(allClosedCalled)
        store.stopAllTabs()
    }

    @Test("Live reasoning streams immediately before response text and reconciles in-place without duplication")
    func liveReasoningStreamingAndReconciliation() {
        let callID = UUID()
        let provisionalID = "\(ExecutionTrace.provisionalReasoningPrefix)\(callID.uuidString)"
        var trace = ExecutionTrace(modelLabel: "claude-sonnet-4-6", phaseLabel: "Connecting to api.anthropic.com…")

        // 1. Live reasoning chunks arrive before any response text
        trace.upsertReasoning(id: provisionalID, text: "Inspecting AgentRuntime", durationMs: 120)
        trace.upsertReasoning(id: provisionalID, text: "Inspecting AgentRuntime and ExternalLanguageModel.", durationMs: 480)

        let liveGroups = trace.buildRenderGroups(fallbackContent: "")
        #expect(liveGroups.count == 1)
        if case .thinkingRun(_, let segments) = liveGroups[0] {
            #expect(segments.count == 1)
            if case .reasoning(_, let text, let ms) = segments[0] {
                #expect(text == "Inspecting AgentRuntime and ExternalLanguageModel.")
                #expect(ms == 480)
            } else {
                Issue.record("Expected reasoning segment")
            }
        } else {
            Issue.record("Expected thinkingRun group before first text token")
        }

        // 2. Tool step executes, then SDK flushes authoritative reasoning + response text
        let toolStep = TraceStep(id: "call_1", kind: .tool, toolName: "read_file", title: "Read AgentRuntime.swift", durationMs: 15, status: .completed)
        trace.upsertTool(toolStep)
        trace.reconcileReasoning(id: "sdk-reasoning-1", text: "Inspecting AgentRuntime and ExternalLanguageModel.", durationMs: 5)
        trace.upsertText(id: "sdk-resp-1", text: "Found the root cause.")

        #expect(trace.orderedParts.count == 3)
        if case .reasoning(let adoptedID, _, let keptMs) = trace.orderedParts[0] {
            #expect(adoptedID == "sdk-reasoning-1")
            #expect(keptMs == 480)
        } else {
            Issue.record("Expected adopted reasoning to stay at index 0")
        }

        let finalGroups = trace.buildRenderGroups(fallbackContent: "Found the root cause.")
        #expect(finalGroups.count == 2)
    }
}
