//
//  AgentCoreTests.swift
//  agentTests
//

import Darwin
import Foundation
import FoundationModels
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

    // MARK: - Editor

    @Test("LineIndex stays correct through random edits")
    func lineIndexEdits() {
        var generator = SystemRandomNumberGenerator()
        let pieces = ["a", "\n", "\n\n", "let x = 1\n", "é🙂\n", ""]
        let text = NSMutableString(string: "one\ntwo\nthree")
        var index = LineIndex(text as String)
        for _ in 0..<2_000 {
            let location = Int.random(in: 0...text.length, using: &generator)
            let range = NSRange(location: location, length: Int.random(in: 0...min(6, text.length - location), using: &generator))
            let piece = pieces.randomElement(using: &generator)!
            text.replaceCharacters(in: range, with: piece)
            index.replace(range, with: piece)
            #expect(index.starts == LineIndex(text as String).starts)
        }
        #expect(LineIndex("a\nb").line(at: 2) == 1)
    }

    @Test("TextChange finds the one changed span and never splits an emoji")
    func textChange() throws {
        #expect(TextChange(from: "same", to: "same") == nil)
        let change = try #require(TextChange(from: "a 🙂 b", to: "a 🙃 b"))
        #expect(change.oldRange == NSRange(location: 2, length: 2))
        #expect(change.newRange == NSRange(location: 2, length: 2))
        let insert = try #require(TextChange(from: "aa", to: "aaa"))
        #expect(insert.oldRange.length == 0 && insert.newRange.length == 1)
    }

    // MARK: - Agent memory

    @Test("Claude models get the thinking mode they accept")
    func claudeThinkingModes() {
        let expected: [(String, ProviderClient.ClaudeThinking)] = [
            ("claude-3-5-sonnet-20241022", .none), ("claude-3-7-sonnet-20250219", .budget),
            ("claude-sonnet-4-20250514", .budget), ("claude-haiku-4-5", .budget),
            ("claude-opus-4-6", .adaptive), ("claude-opus-4-8", .adaptive),
            ("claude-sonnet-5", .adaptive), ("claude-opus-5-6", .adaptive), ("anthropic/claude-fable-5.2", .adaptive),
        ]
        for (model, mode) in expected { #expect(ProviderClient.claudeThinking(modelID: model) == mode, "\(model)") }
    }

    @Test("One long turn is condensed between tool steps, and the cut holds still as it grows")
    func compactsInsideOneTurn() {
        var turns = [ChatTurn(role: "user", content: "old goal"), ChatTurn(role: "assistant", content: "Done."),
                     ChatTurn(role: "user", content: "Fix the login bug")]
        var cuts: [String] = []
        for i in 1...60 {
            turns.append(ChatTurn(role: "assistant", content: "", toolCalls: [
                ChatToolCall(id: "c\(i)", name: "read_file", argumentsJSON: "{\"path\":\"/tmp/F\(i).swift\"}")]))
            turns.append(ChatTurn(role: "tool", content: String(repeating: "x", count: 2_000), toolCallID: "c\(i)", toolName: "read_file"))
            let result = ExternalLanguageModelExecutor.compactTurnsUnderPressure(turns, softTokenCeiling: 8_000)
            #expect(result.estimatedTokens <= 8_000)
            if result.compactedCount > 0 {
                #expect(result.turns[2].content == "Fix the login bug")
                #expect(result.turns[3].role == "assistant")
                #expect(result.turns.last?.toolCallID == "c\(i)")
                cuts.append(result.turns[1].content)
            }
        }
        #expect(cuts.count > 30)
        #expect(Set(cuts).count <= 8)
    }

    @Test("Sealed reasoning is only sent back while the history before it is unchanged")
    func reasoningReplay() {
        func thought(_ turns: [ChatTurn], _ block: String) -> ReasoningReplay {
            ReasoningReplay(
                model: "m",
                fingerprint: ReasoningReplay.filter(turns, model: "m", boundToHistory: true, seed: .init()).fingerprint,
                blocks: [block]
            )
        }
        var turns = [ChatTurn(role: "user", content: "a")]
        for i in 0..<3 {
            var step = ChatTurn(role: "assistant", content: "step \(i)")
            step.replay = thought(turns, "\(i)")
            turns += [step, ChatTurn(role: "user", content: "next \(i)")]
        }
        func sent(_ turns: [ChatTurn], bound: Bool = true, model: String = "m") -> [String] {
            ReasoningReplay.filter(turns, model: model, boundToHistory: bound, seed: .init()).turns.flatMap { $0.replay?.blocks ?? [] }
        }
        #expect(sent(turns) == ["0", "1", "2"])
        #expect(sent(turns, model: "other") == [])
        var edited = turns
        edited[2] = ChatTurn(role: "user", content: "changed")
        #expect(sent(edited) == [])
        #expect(sent(edited, bound: false) == ["0", "1", "2"])
        var next = ChatTurn(role: "assistant", content: "after edit")
        next.replay = thought(edited, "new")
        #expect(sent(edited + [next]) == ["new"])
    }

    @Test("Cleaning a history twice changes nothing")
    func sanitizeIsStable() {
        let turns = [
            ChatTurn(role: "user", content: "a"),
            ChatTurn(role: "assistant", content: "", toolCalls: [ChatToolCall(id: "toolu_01", name: "read_file", argumentsJSON: "{}")]),
            ChatTurn(role: "tool", content: "ok", toolCallID: "toolu_01", toolName: "read_file"),
        ]
        let once = ExternalLanguageModelExecutor.sanitizeChatTurns(turns)
        let twice = ExternalLanguageModelExecutor.sanitizeChatTurns(once)
        #expect(once.map(\.toolCallID) == twice.map(\.toolCallID))
        #expect(once[2].toolCallID?.contains("toolu_01") == true)
        #expect(ExternalLanguageModelExecutor.canonicalJSON("{\"b\": 1, \"a\": \"x/y\"}") == "{\"a\":\"x/y\",\"b\":1}")
    }

    @Test("An interrupted transcript is repaired without losing finished work")
    func transcriptRepair() throws {
        func text(_ value: String) -> [Transcript.Segment] { [.text(.init(content: value))] }
        let call = Transcript.ToolCall(id: "c1", toolName: "run_shell", arguments: try GeneratedContent(json: "{\"command\":\"ls\"}"))
        let answered: [Transcript.Entry] = [
            .prompt(.init(segments: text("one"))), .response(.init(assetIDs: [], segments: text("done"))), .reasoning(.init(segments: text("late"))),
        ]
        #expect(TranscriptStore.repaired(answered).count == 3)
        // Unanswered question: dropped together with its reasoning
        let unanswered = answered + [.prompt(.init(segments: text("two"))), .reasoning(.init(segments: text("hm")))]
        #expect(TranscriptStore.repaired(unanswered) == answered)
        // Interrupted tool call: kept, with a result that says so
        let interrupted = answered + [.prompt(.init(segments: text("two"))), .toolCalls(.init([call]))]
        let repaired = TranscriptStore.repaired(interrupted)
        #expect(repaired.count == 6)
        guard case .toolOutput(let output) = repaired[5] else { Issue.record("no tool result"); return }
        #expect(output.id == "c1")
        #expect(TranscriptStore.repaired(repaired) == repaired)
    }

    private func screen(_ text: String, cols: Int = 20, rows: Int = 5) -> TerminalScreenGrid {
        let grid = TerminalScreenGrid(cols: cols, rows: rows)
        grid.feed(Data(text.utf8))
        return grid
    }

    @Test("Wide characters take two columns and wrap as a whole")
    func terminalWideCharacters() {
        #expect(screen("日本|").cursorCol == 5)
        #expect(screen("👍|").cursorCol == 3)
        #expect(screen("cafe\u{301}|").cursorCol == 5)
        #expect(screen("日本|").plainTextSnapshot() == "日本|")
        #expect(screen(String(repeating: "x", count: 19) + "日").plainTextSnapshot() == String(repeating: "x", count: 19) + "\n日")
        // Overwriting half of a wide character removes all of it
        #expect(screen("日\u{1B}[1;2Hx").plainTextSnapshot() == " x")
        // zsh redraws from the middle of a joined Hindi letter
        #expect(screen("नमस्त\u{1B}[1;4Hते|").plainTextSnapshot() == "नमस्ते|")
        // The accent arrives in a later read than its letter
        let split = screen("cafe")
        split.feed(Data("\u{301}|".utf8))
        #expect(split.plainTextSnapshot() == "cafe\u{301}|")
    }

    @Test("Resizing the terminal keeps the output")
    func terminalResize() {
        let short = screen("prompt %", rows: 20)
        short.resize(cols: 20, rows: 6)
        #expect(short.plainTextSnapshot() == "prompt %")
        #expect(short.cursorRow == 0)

        let full = screen((1...10).map { "line \($0)" }.joined(separator: "\r\n"), rows: 10)
        full.resize(cols: 20, rows: 4)
        #expect(full.scrollbackCount == 6)
        #expect(full.cursorRow == 3)
        full.resize(cols: 20, rows: 10)
        #expect(full.scrollbackCount == 0)
        #expect(full.cursorRow == 9)
        #expect(full.plainTextSnapshot().hasPrefix("line 1\nline 2"))
    }

    @Test("The terminal answers programs' questions and tracks their modes")
    func terminalQueriesAndModes() {
        let grid = screen("ab\u{1B}[6n\u{1B}[c")
        #expect(String(decoding: grid.takeReplies(), as: UTF8.self) == "\u{1B}[1;3R\u{1B}[?62;22c")
        #expect(grid.takeReplies().isEmpty)
        grid.feed(Data("\u{1B}[?1002;1006h\u{1B}[?1049h".utf8))
        #expect(grid.mouseMode == 1002 && grid.mouseUsesSGR && grid.isUsingAlternateScreen)
        grid.feed(Data("\u{1B}7\u{1B}[3;3H\u{1B}8\u{1B}[?1049l".utf8))
        #expect(grid.cursorCol == 2 && !grid.isUsingAlternateScreen)
        grid.resetInputModes()
        #expect(grid.mouseMode == 0)
        #expect(screen("\u{1B}(0lqk\u{1B}(B q").plainTextSnapshot() == "┌─┐ q")
        #expect(screen("\u{1B}[4:3mx\u{1B}[38:2::255:0:0my").line(at: 0)?[1].style.fg == .rgb(255, 0, 0))
    }

    @Test("The shell owns its terminal, so ssh and sudo can ask for a password")
    func terminalIsControlling() async throws {
        let session = NativeTerminalSession(initialDirectory: NSTemporaryDirectory())
        session.start(in: NSTemporaryDirectory())
        defer { session.stop() }
        session.write("echo tty-$((40+2)) > /dev/tty\r")
        for _ in 0..<100 where !session.withGrid({ $0.plainTextSnapshot().contains("tty-42") }) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(session.withGrid { $0.plainTextSnapshot().contains("tty-42") })
    }

    @Test("Source control reads staged, changed, renamed and conflicted files")
    func sourceControlStatus() {
        let snapshot = SourceControl.parse(
            "## main...origin/main [ahead 2, behind 1]\0M  a b.swift\0 M c.swift\0MM d.swift\0R  new.swift\0old.swift\0?? é.txt\0UU e.swift\0 D gone.swift\0"
        )
        #expect(snapshot.branch == "main" && snapshot.ahead == 2 && snapshot.behind == 1)
        #expect(snapshot.staged.map(\.path) == ["a b.swift", "d.swift", "new.swift"])
        #expect(snapshot.changes.map(\.path) == ["c.swift", "d.swift", "é.txt", "e.swift", "gone.swift"])
        #expect(SourceControl.parse("## No commits yet on dev\0").branch == "dev")
        #expect(SourceControl.parse("## HEAD (no branch)\0").branch == "Detached")
    }

    @Test("Search in files finds plain text with its line, in odd names too, and stages and commits work")
    func sidebarTools() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "silicon-side-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder.appending(path: "sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "one\n\tlet x = foo(\"a:b\")\n".write(to: folder.appending(path: "sub/a:1 b.swift"), atomically: true, encoding: .utf8)
        try "FOO(\n-foo\n".write(to: folder.appending(path: "z.txt"), atomically: true, encoding: .utf8)
        let any = WorkspaceSearch.search("foo(", matchCase: false, folders: [folder])
        #expect(any.files.map(\.url.lastPathComponent) == ["a:1 b.swift", "z.txt"] && any.count == 2)
        #expect(any.files.first?.folder == "sub" && any.files.first?.matches.first?.line == 2)
        #expect(any.files.first?.matches.first?.before == "let x = ")
        #expect(WorkspaceSearch.search("foo(", matchCase: true, folders: [folder]).count == 1)
        #expect(WorkspaceSearch.search("-foo", matchCase: true, folders: [folder]).count == 1)

        func git(_ arguments: [String]) { _ = CodingWorkspaceEngine.runBoundedProcess(executable: "/usr/bin/git", arguments: ["-C", folder.path] + arguments) }
        git(["init", "-q", "-b", "main"]); git(["config", "user.name", "t"]); git(["config", "user.email", "t@example.com"]); git(["config", "commit.gpgsign", "false"])
        let control = SourceControl()
        await control.refresh(folder: folder.appending(path: "sub"))
        #expect(control.snapshot.changes.count == 2 && control.snapshot.branch == "main")
        await control.stage(control.snapshot.changes.filter { $0.path.hasPrefix("sub") }, folder: folder)
        #expect(control.snapshot.staged.map(\.path) == ["sub/a:1 b.swift"])
        await control.unstage(control.snapshot.staged, folder: folder)
        #expect(control.snapshot.staged.isEmpty)
        await control.stage(control.snapshot.changes, folder: folder)
        control.message = "-first"
        await control.commit(folder: folder)
        #expect(control.errorText == nil && control.message.isEmpty)
        #expect(control.snapshot.staged.isEmpty && control.snapshot.changes.isEmpty)
    }

    @Test("A pasted full endpoint works as a provider address")
    func providerAddress() {
        for text in ["https://a.b/v1", " https://a.b/v1/ ", "https://a.b/v1/chat/completions", "https://a.b/v1/chat/completions/", "https://a.b/v1/models"] {
            #expect(ProviderClient.cleanBaseURL(text) == "https://a.b/v1")
        }
        #expect(ProviderClient.cleanBaseURL("http://localhost:11434") == "http://localhost:11434")
    }
}
