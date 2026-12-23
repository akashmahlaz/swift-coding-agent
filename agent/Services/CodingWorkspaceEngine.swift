//
//  CodingWorkspaceEngine.swift
//  agent
//

import CryptoKit
import Darwin
import Foundation
import os

// MARK: - Lock-Protected Active Workspace Context Bridge

/// Thread-safe bridge storing the active thread's default working directory (`cwd`).
/// This is NEVER a sandbox/cage: relative paths resolve against `activeWorkspacePath`
/// (falling back to `$HOME`), while absolute paths anywhere on the Mac work directly.
nonisolated final class WorkspaceContextBridge: Sendable {
    static let shared = WorkspaceContextBridge()

    private struct State: Sendable {
        var primaryPath: String? = nil
        var additionalPaths: [String] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private init() {}

    var activeWorkspacePath: String? {
        lock.withLock { $0.primaryPath }
    }

    var additionalWorkspacePaths: [String] {
        lock.withLock { $0.additionalPaths }
    }

    var activeWorkspacePaths: [String] {
        lock.withLock { state in
            var list: [String] = []
            if let primary = state.primaryPath { list.append(primary) }
            for extra in state.additionalPaths where !list.contains(extra) {
                list.append(extra)
            }
            return list
        }
    }

    func setActiveWorkspacePath(_ path: String?) {
        let cleaned = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (cleaned?.isEmpty == true) ? nil : cleaned
        lock.withLock { $0.primaryPath = normalized }
        WorkspaceFSEventsWatcher.shared.watch(workspacePath: normalized)
        if let normalized {
            APFSShadowWorkspace.cleanupStaleShadows(for: URL(fileURLWithPath: normalized))
        }
    }

    func setAdditionalWorkspacePaths(_ paths: [String]) {
        let cleaned = paths
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        lock.withLock { $0.additionalPaths = cleaned }
    }

    /// Resolves a user/model path into a standardized file URL without restricting access.
    /// Supports multi-root prefixes (`<folderName>/relative/path`) across all attached workspace folders.
    func resolveURL(for rawPath: String?) -> URL {
        let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let snapshot = lock.withLock { $0 }
        let defaultRoot = snapshot.primaryPath ?? NSHomeDirectory()

        if trimmed.isEmpty || trimmed == "." {
            return URL(fileURLWithPath: defaultRoot).standardizedFileURL
        }
        if trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        // Check if path targets an attached secondary workspace folder by folder name prefix
        let cleanRel = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
        for extraPath in snapshot.additionalPaths {
            let folderName = URL(fileURLWithPath: extraPath).lastPathComponent
            if cleanRel == folderName {
                return URL(fileURLWithPath: extraPath).standardizedFileURL
            }
            if cleanRel.hasPrefix(folderName + "/") {
                let remainder = String(cleanRel.dropFirst(folderName.count + 1))
                return URL(fileURLWithPath: extraPath)
                    .appendingPathComponent(remainder)
                    .standardizedFileURL
            }
        }
        return URL(fileURLWithPath: defaultRoot)
            .appendingPathComponent(cleanRel)
            .standardizedFileURL
    }
}

// MARK: - One-Time Native Login Shell Environment Capture (Homebrew, JAVA_HOME, ANDROID_HOME, nvm, cargo)

private nonisolated enum LoginShellEnvironment {
    private static let cacheLock = OSAllocatedUnfairLock<[String: String]?>(initialState: nil)

    /// Captures the user's real macOS login shell environment once per app launch (5s timeout, `< /dev/null`)
    /// so GUI-launched builds inherit Homebrew, `JAVA_HOME`, `ANDROID_HOME`, `nvm`, `pyenv`, `cargo`, etc.
    static func resolvedEnvironment() -> [String: String] {
        if let cached = cacheLock.withLock({ $0 }) {
            return cached
        }

        var merged = ProcessInfo.processInfo.environment
        if let probed = probeLoginShellEnv() {
            let skipKeys: Set<String> = ["_", "PWD", "OLDPWD", "SHLVL", "PS1", "PROMPT", "RPROMPT"]
            for (k, v) in probed where !skipKeys.contains(k) {
                merged[k] = v
            }
        }

        // Ensure Homebrew always stays ahead of /usr/bin (avoids system Python/tool shadowing)
        let brewPrefix = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin"
        let currentPath = merged["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        if !currentPath.hasPrefix("/opt/homebrew/bin") {
            let parts = currentPath.split(separator: ":").map(String.init)
            let filtered = parts.filter { $0 != "/opt/homebrew/bin" && $0 != "/opt/homebrew/sbin" }
            merged["PATH"] = "\(brewPrefix):\(filtered.joined(separator: ":"))"
        }

        merged["TERM"] = "dumb"
        merged["PAGER"] = "cat"
        merged["GIT_PAGER"] = "cat"
        merged["CLICOLOR"] = "0"

        let finalEnv = merged
        cacheLock.withLock { $0 = finalEnv }
        return finalEnv
    }

    private static func probeLoginShellEnv() -> [String: String]? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-l", "-c", "printf '__AGENT_ENV_START__'; /usr/bin/env -0; printf '__AGENT_ENV_END__'"]
        proc.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }
        // Close parent's write end immediately so EOF fires cleanly on child exit.
        try? outPipe.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(5.0)
        var data = Data()
        let fd = outPipe.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 8192)

        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 100)
            if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let n = read(fd, &chunk, chunk.count)
                if n > 0 {
                    data.append(contentsOf: chunk[0..<n])
                } else {
                    break
                }
            } else if ready > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                break
            } else if !proc.isRunning {
                break
            }
        }

        if proc.isRunning {
            proc.terminate()
        } else {
            proc.waitUntilExit()
        }

        let startMarker = Data("__AGENT_ENV_START__".utf8)
        let endMarker = Data("__AGENT_ENV_END__".utf8)
        guard let startRange = data.range(of: startMarker),
              let endRange = data.range(of: endMarker, in: startRange.upperBound..<data.endIndex) else {
            return nil
        }

        let payload = data[startRange.upperBound..<endRange.lowerBound]
        var result: [String: String] = [:]
        for entry in payload.split(separator: 0) {
            guard let line = String(data: Data(entry), encoding: .utf8),
                  let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            let val = String(line[line.index(after: eq)...])
            if !key.isEmpty {
                result[key] = val
            }
        }
        return result.isEmpty ? nil : result
    }
}

// MARK: - Workspace Context Loader (Live Git Snapshot Only — Zero Repo Pollution)

// PERMANENT ARCHITECTURE RULE (NEVER VIOLATE):
// NEVER inject, auto-create, scan for, or require CLAUDE.md, AGENTS.md, .agent/rules.md,
// or any hidden config/memory/index files inside user repositories.
// This agent's mental model is 100% zero-pollution, zero-indexing, live-intelligence on demand.
nonisolated enum WorkspaceContextLoader {
    /// Builds a compact `<workspace_context>` block containing ONLY live `cwd`, OS capabilities,
    /// and current git branch/status snapshot — never injects external markdown rule files.
    static func buildContext(for workspacePath: String) -> String {
        let rootURL = URL(fileURLWithPath: workspacePath).standardizedFileURL
        var lines: [String] = [
            "<workspace_context>",
            "cwd: \(rootURL.path)",
            "os: macOS (Apple Silicon, native direct filesystem, APFS CoW shadow & zsh access)",
        ]

        let extraRoots = WorkspaceContextBridge.shared.additionalWorkspacePaths.filter { $0 != rootURL.path }
        if !extraRoots.isEmpty {
            lines.append("additional_workspace_folders:")
            for extra in extraRoots {
                let name = URL(fileURLWithPath: extra).lastPathComponent
                lines.append("  - \(name): \(extra)")
            }
        }

        if let gitInfo = captureGitSnapshot(at: rootURL) {
            if !gitInfo.branch.isEmpty {
                lines.append("git_branch: \(gitInfo.branch)")
            }
            if !gitInfo.statusLines.isEmpty {
                lines.append("git_status_snapshot:")
                lines.append(contentsOf: gitInfo.statusLines.map { "  \($0)" })
            }
        }

        lines.append("</workspace_context>")
        return lines.joined(separator: "\n")
    }

    private struct GitSnapshot {
        let gitRoot: URL?
        let branch: String
        let statusLines: [String]
    }

    private static func captureGitSnapshot(at dirURL: URL) -> GitSnapshot? {
        guard let topLevel = runQuickGit(["rev-parse", "--show-toplevel"], in: dirURL),
              !topLevel.isEmpty else {
            return nil
        }
        let branch = runQuickGit(["branch", "--show-current"], in: dirURL) ?? ""
        let rawStatus = runQuickGit(["status", "--short"], in: dirURL) ?? ""
        let statusLines = rawStatus
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        let cappedStatus = statusLines.count > 30
            ? Array(statusLines.prefix(30)) + ["… (\(statusLines.count - 30) more modified files)"]
            : statusLines
        return GitSnapshot(
            gitRoot: URL(fileURLWithPath: topLevel).standardizedFileURL,
            branch: branch,
            statusLines: cappedStatus
        )
    }

    private static func runQuickGit(_ args: [String], in dirURL: URL) -> String? {
        let result = CodingWorkspaceEngine.runBoundedProcess(
            executable: "/usr/bin/git",
            arguments: args,
            cwd: dirURL,
            timeoutSeconds: 4.0,
            maxBytes: 262_144
        )
        guard result.exitCode == 0 && !result.timedOut else { return nil }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Lightweight Per-Edit Checkpoint Store (Zero Repo Pollution, Instant Rollback Trail)

nonisolated enum EditCheckpointStore {
    private static let maxCheckpointsPerWorkspace = 100
    private static let maxCompletedTurns = 25
    private static let maxBatchCheckpoints = 16

    /// Pre-edit state of one file. "Did not exist" is its own case, so a snapshot that cannot be
    /// read back can never be mistaken for a created file and deleted on undo.
    private enum Snapshot: Sendable {
        case absent
        case memory(Data)
        case disk(SpilledSnapshot)

        /// Larger originals live in a temp file so undo history costs almost no RAM.
        private static let maxInMemoryBytes = 16 * 1024

        init(_ data: Data?) {
            guard let data else { self = .absent; return }
            if data.count > Self.maxInMemoryBytes, let spilled = SpilledSnapshot(data) {
                self = .disk(spilled)
            } else {
                self = .memory(data)
            }
        }

        /// `nil` when the file did not exist, or when its temp file is gone (check `existed`).
        var data: Data? {
            switch self {
            case .absent: nil
            case .memory(let data): data
            case .disk(let spilled): try? Data(contentsOf: spilled.url)
            }
        }

        var existed: Bool {
            if case .absent = self { return false }
            return true
        }
    }

    /// Owns one temp file and deletes it when the last checkpoint referring to it goes away.
    private final class SpilledSnapshot: Sendable {
        static let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("akash.silicon/snapshots-\(getpid())", isDirectory: true)

        let url: URL

        init?(_ data: Data) {
            let dir = Self.directory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            url = dir.appendingPathComponent(UUID().uuidString)
            guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private struct TurnCheckpointState: Sendable {
        var activeTurnID: UUID? = nil
        var activeTurnFiles: [String: Snapshot] = [:]
        var activeTurnOrder: [String] = []
        var completedTurns: [UUID: [(path: String, original: Snapshot)]] = [:]
        var completedTurnOrder: [UUID] = []
    }

    /// Removes this process's spilled snapshots; undo history does not outlive the app.
    static func removeSpilledSnapshots() {
        try? FileManager.default.removeItem(at: SpilledSnapshot.directory)
    }

    private static let latestBackupLock = OSAllocatedUnfairLock<[String: URL]>(initialState: [:])
    private static let batchBackupLock = OSAllocatedUnfairLock<[[(url: URL, original: Snapshot)]]>(initialState: [])
    private static let turnStateLock = OSAllocatedUnfairLock<TurnCheckpointState>(initialState: TurnCheckpointState())

    // MARK: - Per-Turn Checkpoint Lifecycle (1-Click Turn Rewind & Inline Diff)

    static func beginTurn(id: UUID) {
        turnStateLock.withLock { state in
            state.activeTurnID = id
            state.activeTurnFiles = [:]
            state.activeTurnOrder = []
        }
    }

    /// Records the pre-turn state of a file the FIRST time it is touched in the active turn.
    /// Subsequent edits to the same file within the same turn preserve the original pre-turn snapshot.
    static func recordTurnFileTouch(url: URL, originalData: Data?) {
        let canonical = url.standardizedFileURL.path
        let needsSnapshot = turnStateLock.withLock { $0.activeTurnID != nil && $0.activeTurnFiles[canonical] == nil }
        guard needsSnapshot else { return }
        let snapshot = Snapshot(originalData)
        turnStateLock.withLock { state in
            guard state.activeTurnID != nil else { return }
            if state.activeTurnFiles.index(forKey: canonical) == nil {
                state.activeTurnFiles[canonical] = snapshot
                state.activeTurnOrder.append(canonical)
            }
        }
    }

    /// Finalizes the active turn checkpoint and returns the ordered list of canonical file paths edited in this turn.
    @discardableResult
    static func endTurn(id: UUID) -> [String] {
        turnStateLock.withLock { state in
            guard state.activeTurnID == id else { return [] }
            let orderedPaths = state.activeTurnOrder
            let entries = orderedPaths.compactMap { path in
                state.activeTurnFiles[path].map { (path: path, original: $0) }
            }
            if !entries.isEmpty {
                state.completedTurns[id] = entries
                state.completedTurnOrder.removeAll { $0 == id }
                state.completedTurnOrder.append(id)
                if state.completedTurnOrder.count > maxCompletedTurns {
                    let overflow = state.completedTurnOrder.count - maxCompletedTurns
                    for staleID in state.completedTurnOrder.prefix(overflow) {
                        state.completedTurns.removeValue(forKey: staleID)
                    }
                    state.completedTurnOrder.removeFirst(overflow)
                }
            }
            state.activeTurnID = nil
            state.activeTurnFiles = [:]
            state.activeTurnOrder = []
            return orderedPaths
        }
    }

    static func hasTurnCheckpoint(turnID: UUID) -> Bool {
        turnStateLock.withLock { state in
            guard let entries = state.completedTurns[turnID] else { return false }
            return !entries.isEmpty
        }
    }

    /// Computes a Histogram diff between the file's pre-turn snapshot and its current contents on disk.
    static func diffTurnFile(turnID: UUID?, path: String) -> CheckpointDiffSnapshot? {
        let url = WorkspaceContextBridge.shared.resolveURL(for: path)
        if let turnID {
            let original = turnStateLock.withLock { state in
                state.completedTurns[turnID]?.first { $0.path == url.path || $0.path == path }?.original
            }
            if let original {
                let origData = original.data
                if origData == nil && original.existed { return diffAgainstCheckpoint(for: path) }
                let origText = origData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let currentText = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let diff = HistogramDiffEngine.unifiedDiff(original: origText, updated: currentText, contextLines: 3, maxLines: 400)
                var added = 0
                var removed = 0
                for line in diff.components(separatedBy: .newlines) {
                    if line.hasPrefix("+") && !line.hasPrefix("+++") { added += 1 }
                    else if line.hasPrefix("-") && !line.hasPrefix("---") { removed += 1 }
                }
                return CheckpointDiffSnapshot(
                    fileName: url.lastPathComponent,
                    canonicalPath: url.path,
                    diff: diff,
                    addedLines: added,
                    removedLines: removed
                )
            }
        }
        return diffAgainstCheckpoint(for: path)
    }

    /// Atomically reverts every file modified or created during the specified turn back to its pre-turn state.
    static func revertTurn(turnID: UUID) -> String {
        let entries: [(path: String, original: Snapshot)]? = turnStateLock.withLock { state in
            state.completedTurnOrder.removeAll { $0 == turnID }
            return state.completedTurns.removeValue(forKey: turnID)
        }
        guard let entries, !entries.isEmpty else {
            return "No checkpoint available for this turn."
        }
        let fm = FileManager.default
        var restored = 0
        var removed = 0
        var failed: [String] = []
        for entry in entries.reversed() {
            let url = URL(fileURLWithPath: entry.path)
            if let orig = entry.original.data {
                let parent = url.deletingLastPathComponent()
                if !fm.fileExists(atPath: parent.path) {
                    try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                if (try? orig.write(to: url, options: .atomic)) != nil {
                    HybridPPRContextOracle.invalidate(path: url.path)
                    restored += 1
                } else {
                    failed.append(url.lastPathComponent)
                }
            } else if entry.original.existed {
                failed.append(url.lastPathComponent)
            } else {
                if fm.fileExists(atPath: url.path), (try? fm.removeItem(at: url)) != nil {
                    HybridPPRContextOracle.invalidate(path: url.path)
                    removed += 1
                }
            }
        }
        let total = restored + removed
        if !failed.isEmpty {
            return "Rewound \(total) file(s). Could not restore, left unchanged: \(failed.joined(separator: ", "))."
        }
        if removed > 0 && restored > 0 {
            return "Rewound \(total) file(s) (\(restored) restored, \(removed) removed)."
        } else if removed > 0 {
            return "Rewound \(removed) created file(s)."
        }
        return "Rewound \(restored) file(s) to pre-turn state."
    }

    static func savePreEditBackup(of fileURL: URL, originalData: Data) {
        recordTurnFileTouch(url: fileURL, originalData: originalData)
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)

        let workspaceRoot = WorkspaceContextBridge.shared.activeWorkspacePath ?? fileURL.deletingLastPathComponent().path
        let digest = SHA256.hash(data: Data(workspaceRoot.utf8))
        let wsHash = digest.prefix(8).map { String(format: "%02x", $0) }.joined()

        let primaryDir = appSupport
            .appendingPathComponent("akash.silicon/checkpoints", isDirectory: true)
            .appendingPathComponent(wsHash, isDirectory: true)
        let fallbackDir = fm.temporaryDirectory
            .appendingPathComponent("akash.silicon/checkpoints", isDirectory: true)
            .appendingPathComponent(wsHash, isDirectory: true)

        let dir: URL = {
            if (try? fm.createDirectory(at: primaryDir, withIntermediateDirectories: true)) != nil,
               fm.isWritableFile(atPath: primaryDir.path) {
                return primaryDir
            }
            try? fm.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
            return fallbackDir
        }()

        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let safeName = fileURL.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let dest = dir.appendingPathComponent("\(stamp)_\(safeName).bak")
        if (try? originalData.write(to: dest, options: .atomic)) != nil {
            let canonical = fileURL.standardizedFileURL.path
            latestBackupLock.withLock { $0[canonical] = dest }
        }

        // Prune oldest backups beyond 100 per workspace
        if let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), items.count > maxCheckpointsPerWorkspace {
            let sorted = items.sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }
            for old in sorted.prefix(items.count - maxCheckpointsPerWorkspace) {
                try? fm.removeItem(at: old)
            }
        }
    }

    static func hasCheckpoint(for rawPath: String) -> Bool {
        let url = WorkspaceContextBridge.shared.resolveURL(for: rawPath)
        guard let backup = latestBackupLock.withLock({ $0[url.path] }) else { return false }
        return FileManager.default.fileExists(atPath: backup.path)
    }

    static func revertFile(at rawPath: String) -> String {
        let url = WorkspaceContextBridge.shared.resolveURL(for: rawPath)
        guard let backup = latestBackupLock.withLock({ $0[url.path] }),
              let data = try? Data(contentsOf: backup) else {
            return "No pre-edit checkpoint found for \(url.lastPathComponent)."
        }
        do {
            try data.write(to: url, options: .atomic)
            HybridPPRContextOracle.invalidate(path: url.path)
            return "Reverted \(url.lastPathComponent) to pre-edit checkpoint."
        } catch {
            return "Revert failed: \(error.localizedDescription)"
        }
    }

    static func recordBatchCheckpoint(entries: [(url: URL, originalData: Data?)]) {
        guard !entries.isEmpty else { return }
        let snapshots = entries.map { (url: $0.url, original: Snapshot($0.originalData)) }
        batchBackupLock.withLock { stack in
            stack.append(snapshots)
            if stack.count > maxBatchCheckpoints {
                stack.removeFirst(stack.count - maxBatchCheckpoints)
            }
        }
    }

    enum DiffLineKind: Sendable, Equatable {
        case context
        case added
        case removed
    }

    struct DiffHunkLine: Sendable, Identifiable, Equatable {
        let id: Int
        let kind: DiffLineKind
        let oldLineNumber: Int?
        let newLineNumber: Int?
        let text: String
    }

    struct DiffHunk: Sendable, Identifiable, Equatable {
        let id: Int
        let header: String
        let oldStart: Int
        let oldCount: Int
        let newStart: Int
        let newCount: Int
        let lines: [DiffHunkLine]

        var addedCount: Int { lines.filter { $0.kind == .added }.count }
        var removedCount: Int { lines.filter { $0.kind == .removed }.count }
    }

    struct CheckpointDiffSnapshot: Sendable, Identifiable {
        let id = UUID()
        let fileName: String
        let canonicalPath: String
        let diff: String
        let addedLines: Int
        let removedLines: Int
        let hunks: [DiffHunk]

        init(
            fileName: String,
            canonicalPath: String,
            diff: String,
            addedLines: Int,
            removedLines: Int,
            hunks: [DiffHunk]? = nil
        ) {
            self.fileName = fileName
            self.canonicalPath = canonicalPath
            self.diff = diff
            self.addedLines = addedLines
            self.removedLines = removedLines
            self.hunks = hunks ?? EditCheckpointStore.parseHunks(from: diff)
        }
    }

    /// Parses a unified diff string (`@@ -oldStart,oldCount +newStart,newCount @@`) into structured
    /// hunks with exact old/new line numbers for both unified and split review UI and per-hunk revert.
    static func parseHunks(from unifiedDiff: String) -> [DiffHunk] {
        let rawLines = unifiedDiff.components(separatedBy: .newlines)
        var hunks: [DiffHunk] = []
        var currentHeader: String? = nil
        var oldStart = 1
        var oldCount = 0
        var newStart = 1
        var newCount = 0
        var oldCursor = 1
        var newCursor = 1
        var currentLines: [DiffHunkLine] = []
        var lineSeq = 0

        func flushHunk() {
            guard let header = currentHeader, !currentLines.isEmpty else { return }
            hunks.append(DiffHunk(
                id: hunks.count,
                header: header,
                oldStart: oldStart,
                oldCount: oldCount,
                newStart: newStart,
                newCount: newCount,
                lines: currentLines
            ))
            currentHeader = nil
            currentLines = []
        }

        for raw in rawLines {
            if raw.hasPrefix("@@ ") {
                flushHunk()
                currentHeader = raw
                let parsed = parseHunkHeader(raw)
                oldStart = parsed.oldStart
                oldCount = parsed.oldCount
                newStart = parsed.newStart
                newCount = parsed.newCount
                oldCursor = oldStart
                newCursor = newStart
                continue
            }
            guard currentHeader != nil else { continue }
            if raw.hasPrefix("+++") || raw.hasPrefix("---") { continue }
            if raw.hasPrefix("…") { break }

            if raw.hasPrefix("+") {
                lineSeq += 1
                currentLines.append(DiffHunkLine(
                    id: lineSeq,
                    kind: .added,
                    oldLineNumber: nil,
                    newLineNumber: newCursor,
                    text: String(raw.dropFirst())
                ))
                newCursor += 1
            } else if raw.hasPrefix("-") {
                lineSeq += 1
                currentLines.append(DiffHunkLine(
                    id: lineSeq,
                    kind: .removed,
                    oldLineNumber: oldCursor,
                    newLineNumber: nil,
                    text: String(raw.dropFirst())
                ))
                oldCursor += 1
            } else if raw.hasPrefix(" ") {
                lineSeq += 1
                currentLines.append(DiffHunkLine(
                    id: lineSeq,
                    kind: .context,
                    oldLineNumber: oldCursor,
                    newLineNumber: newCursor,
                    text: String(raw.dropFirst())
                ))
                oldCursor += 1
                newCursor += 1
            }
        }
        flushHunk()
        return hunks
    }

    private static func parseHunkHeader(_ header: String) -> (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int) {
        // Format: @@ -12,5 +12,7 @@ optional context
        var oStart = 1, oCount = 1, nStart = 1, nCount = 1
        let tokens = header.split(separator: " ")
        for tok in tokens {
            if tok.hasPrefix("-") && tok.count > 1 {
                let parts = tok.dropFirst().split(separator: ",")
                oStart = Int(parts[0]) ?? 1
                oCount = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
            } else if tok.hasPrefix("+") && tok.count > 1 {
                let parts = tok.dropFirst().split(separator: ",")
                nStart = Int(parts[0]) ?? 1
                nCount = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
            }
        }
        return (oStart, oCount, nStart, nCount)
    }

    /// Atomically reverts a single diff hunk in the file on disk back to its pre-edit lines
    /// while leaving all other hunks in the file untouched.
    static func revertHunk(at rawPath: String, hunk: DiffHunk) -> String {
        let url = WorkspaceContextBridge.shared.resolveURL(for: rawPath)
        guard let currentData = try? Data(contentsOf: url),
              let currentText = String(data: currentData, encoding: .utf8) else {
            return "Could not read \(url.lastPathComponent) to revert hunk."
        }
        let usesCRLF = currentText.contains("\r\n")
        let nl = usesCRLF ? "\r\n" : "\n"
        var fileLines = currentText.components(separatedBy: nl)

        let expectedCurrent: [String] = hunk.lines.compactMap { line in
            switch line.kind {
            case .context, .added: return line.text
            case .removed: return nil
            }
        }
        let restoredOriginal: [String] = hunk.lines.compactMap { line in
            switch line.kind {
            case .context, .removed: return line.text
            case .added: return nil
            }
        }

        if expectedCurrent.isEmpty {
            let insertAt = max(0, min(fileLines.count, hunk.newStart))
            fileLines.insert(contentsOf: restoredOriginal, at: insertAt)
        } else {
            let approxStart = max(0, min(fileLines.count - expectedCurrent.count, hunk.newStart - 1))
            guard let matchIdx = locateHunkSlice(in: fileLines, needle: expectedCurrent, near: approxStart) else {
                return "Hunk no longer matches current file contents (already modified or reverted)."
            }
            fileLines.replaceSubrange(matchIdx..<(matchIdx + expectedCurrent.count), with: restoredOriginal)
        }

        let updated = fileLines.joined(separator: nl)
        do {
            try Data(updated.utf8).write(to: url, options: .atomic)
            HybridPPRContextOracle.invalidate(path: url.path)
            return "Reverted hunk (@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@)."
        } catch {
            return "Hunk revert failed: \(error.localizedDescription)"
        }
    }

    private static func locateHunkSlice(in haystack: [String], needle: [String], near approx: Int) -> Int? {
        let maxStart = haystack.count - needle.count
        guard maxStart >= 0, !needle.isEmpty else { return nil }
        let clampedApprox = max(0, min(approx, maxStart))

        func matches(at idx: Int, trimTrailing: Bool) -> Bool {
            for j in 0..<needle.count {
                if trimTrailing {
                    if haystack[idx + j].trimmingTrailingWhitespace() != needle[j].trimmingTrailingWhitespace() {
                        return false
                    }
                } else {
                    if haystack[idx + j] != needle[j] { return false }
                }
            }
            return true
        }

        for trimTrailing in [false, true] {
            if matches(at: clampedApprox, trimTrailing: trimTrailing) { return clampedApprox }
            let maxDelta = max(clampedApprox, maxStart - clampedApprox)
            for delta in 1...max(1, maxDelta) {
                let down = clampedApprox - delta
                if down >= 0 && matches(at: down, trimTrailing: trimTrailing) { return down }
                let up = clampedApprox + delta
                if up <= maxStart && matches(at: up, trimTrailing: trimTrailing) { return up }
            }
        }
        return nil
    }

    /// Computes a live full Histogram diff between the saved pre-edit checkpoint and the current file on disk.
    static func diffAgainstCheckpoint(for rawPath: String) -> CheckpointDiffSnapshot? {
        let url = WorkspaceContextBridge.shared.resolveURL(for: rawPath)
        guard let backup = latestBackupLock.withLock({ $0[url.path] }),
              let origData = try? Data(contentsOf: backup),
              let origText = String(data: origData, encoding: .utf8) else {
            return nil
        }
        let currentText = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let diff = HistogramDiffEngine.unifiedDiff(original: origText, updated: currentText, contextLines: 3, maxLines: 400)
        var added = 0
        var removed = 0
        for line in diff.components(separatedBy: .newlines) {
            if line.hasPrefix("+") && !line.hasPrefix("+++") { added += 1 }
            else if line.hasPrefix("-") && !line.hasPrefix("---") { removed += 1 }
        }
        return CheckpointDiffSnapshot(
            fileName: url.lastPathComponent,
            canonicalPath: url.path,
            diff: diff,
            addedLines: added,
            removedLines: removed
        )
    }

    static func hasBatchCheckpoint() -> Bool {
        batchBackupLock.withLock { !$0.isEmpty }
    }

    static func revertLastBatch() -> String {
        guard let batch = batchBackupLock.withLock({ $0.popLast() }), !batch.isEmpty else {
            return "No multi-file patch checkpoint available."
        }
        let fm = FileManager.default
        var restored = 0
        var failed: [String] = []
        for entry in batch.reversed() {
            if let orig = entry.original.data {
                if (try? orig.write(to: entry.url, options: .atomic)) != nil {
                    HybridPPRContextOracle.invalidate(path: entry.url.path)
                    restored += 1
                } else {
                    failed.append(entry.url.lastPathComponent)
                }
            } else if entry.original.existed {
                failed.append(entry.url.lastPathComponent)
            } else {
                if (try? fm.removeItem(at: entry.url)) != nil {
                    HybridPPRContextOracle.invalidate(path: entry.url.path)
                    restored += 1
                }
            }
        }
        if !failed.isEmpty {
            return "Reverted \(restored) file(s). Could not restore, left unchanged: \(failed.joined(separator: ", "))."
        }
        return "Reverted \(restored) file(s) from multi-file checkpoint."
    }
}

// MARK: - Fast Native Post-Edit Syntax Diagnostics (OpenCode / Aider Loop)

private nonisolated enum PostEditDiagnostics {
    /// Runs a lightweight (<2.5s) native syntax check right after an edit across Swift, JS/MJS/CJS,
    /// Python, JSON, Shell, and C/C++ so the model catches syntax typos immediately.
    static func check(url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "json":
            guard let data = try? Data(contentsOf: url) else { return nil }
            do {
                _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                return "Post-edit syntax check (JSON): OK"
            } catch {
                return "Post-edit diagnostics (JSON syntax error): \(error.localizedDescription)"
            }
        case "swift":
            return runQuickCheck(
                executable: "/usr/bin/swiftc",
                args: ["-frontend", "-parse", "-swift-version", "5", url.path],
                label: "Swift"
            )
        case "py":
            return runQuickCheck(
                executable: "/usr/bin/python3",
                args: ["-m", "py_compile", url.path],
                label: "Python"
            )
        case "js", "mjs", "cjs":
            for node in ["/opt/homebrew/bin/node", "/usr/local/bin/node"] where FileManager.default.isExecutableFile(atPath: node) {
                return runQuickCheck(executable: node, args: ["--check", url.path], label: "JavaScript")
            }
            return nil
        case "sh", "zsh":
            return runQuickCheck(
                executable: "/bin/zsh",
                args: ["-n", url.path],
                label: "zsh"
            )
        case "c", "cc", "cpp":
            return runQuickCheck(
                executable: "/usr/bin/clang",
                args: ["-fsyntax-only", url.path],
                label: ext == "c" ? "C" : "C++"
            )
        default:
            return nil
        }
    }

    private static func runQuickCheck(executable: String, args: [String], label: String) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return nil
        }
        // Close parent's write end immediately so EOF fires cleanly on child exit.
        try? errPipe.fileHandleForWriting.close()

        // Drain stderr via non-blocking poll() with 2.5s deadline (zero Thread.sleep, zero >64KB pipe deadlock)
        let readFD = errPipe.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(2.5)
        var errData = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var timedOut = false

        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                timedOut = true
                break
            }
            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let pollMs = Int32(min(100, max(10, remaining * 1000)))
            let ready = poll(&pfd, 1, pollMs)
            if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let n = read(readFD, &chunk, chunk.count)
                if n > 0 {
                    if errData.count < 65_536 {
                        errData.append(contentsOf: chunk[0..<n])
                    }
                } else {
                    break
                }
            } else if ready > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                break
            } else if !proc.isRunning {
                break
            }
        }

        if timedOut && proc.isRunning {
            proc.terminate()
            return nil
        }
        proc.waitUntilExit()
        if proc.terminationStatus == 0 {
            return "Post-edit syntax check (\(label)): OK"
        }
        let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !errText.isEmpty else { return nil }
        let capped = errText.components(separatedBy: .newlines).prefix(10).joined(separator: "\n")
        return "Post-edit diagnostics (\(label) syntax errors):\n\(capped)"
    }
}

// MARK: - Native Lock-Free Parallel Coding Engine (Zero Bloat, Zero Permission Popups)

/// Native macOS coding engine architected for true concurrent read & shell parallelism:
/// - Dedicated off-cooperative-pool GCD I/O queue (`runOffCooperativePool`) guarantees blocking
///   filesystem scans, ripgrep, git, and PPR graph builds NEVER starve Swift's cooperative pool.
/// - Read-only tools (`repoMap`, `findFiles`, `readFile`, `searchCode`) are lock-free `nonisolated`
///   methods that execute concurrently across cores.
/// - `editFile` uses a lightweight per-path lock so edits to different files run in parallel while
///   same-file edits stay atomic, with a 3-pass whitespace/indentation-safe matching cascade,
///   automatic pre-edit checkpoint backups, and compact unified diff output.
/// - `runShell` spawns an isolated per-invocation `/bin/zsh -f -c` subprocess with its own pipe,
///   own `setpgid` process group, and real login `PATH` — eliminating actor reentrancy sentinel
///   stealing and enabling true parallel shell execution with instant process-group cancellation.
nonisolated final class CodingWorkspaceEngine: Sendable {
    static let shared = CodingWorkspaceEngine()

    /// Dedicated concurrent GCD queue for all blocking filesystem, subprocess, and indexing work
    /// so Swift Concurrency's limited cooperative thread pool stays 100% responsive for UI & streams.
    static let ioQueue = DispatchQueue(
        label: "akash.silicon.tools.io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func runOffCooperativePool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    static func runOffCooperativePool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    struct BoundedProcessResult: Sendable {
        let output: String
        let exitCode: Int
        let timedOut: Bool
    }

    /// Executes a short-lived subprocess with strict pipe-EOF closure, non-blocking `poll()`,
    /// byte-cap OOM protection, and `SIGTERM` -> `SIGKILL` process-group teardown on timeout.
    static func runBoundedProcess(
        executable: String,
        arguments: [String],
        cwd: URL? = nil,
        env: [String: String]? = nil,
        mergeStderr: Bool = false,
        timeoutSeconds: TimeInterval = 15.0,
        maxBytes: Int = 2_097_152
    ) -> BoundedProcessResult {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return BoundedProcessResult(output: "", exitCode: 127, timedOut: false)
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let cwd, FileManager.default.fileExists(atPath: cwd.path) {
            proc.currentDirectoryURL = cwd
        }
        if let env {
            proc.environment = env
        }
        proc.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = mergeStderr ? outPipe : FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return BoundedProcessResult(output: "", exitCode: 1, timedOut: false)
        }
        // Close parent's write end immediately so EOF triggers cleanly when child exits.
        try? outPipe.fileHandleForWriting.close()

        let pid = proc.processIdentifier
        if pid > 0 { _ = setpgid(pid, pid) }

        let readFD = outPipe.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(max(0.5, timeoutSeconds))
        let cap = max(4096, maxBytes)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var timedOut = false

        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                timedOut = true
                break
            }
            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let pollMs = Int32(min(100, max(10, remaining * 1000)))
            let ready = poll(&pfd, 1, pollMs)
            if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let n = read(readFD, &chunk, chunk.count)
                if n > 0 {
                    if buffer.count < cap {
                        let room = cap - buffer.count
                        buffer.append(contentsOf: chunk[0..<min(n, room)])
                    }
                } else {
                    break
                }
            } else if ready > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                while true {
                    let n = read(readFD, &chunk, chunk.count)
                    if n <= 0 { break }
                    if buffer.count < cap {
                        let room = cap - buffer.count
                        buffer.append(contentsOf: chunk[0..<min(n, room)])
                    }
                }
                break
            } else if ready == 0 && !proc.isRunning {
                break
            }
        }

        if timedOut {
            if pid > 0 { _ = kill(-pid, SIGTERM) }
            if proc.isRunning { proc.terminate() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                if proc.isRunning {
                    if pid > 0 { _ = kill(-pid, SIGKILL) }
                }
            }
        } else {
            proc.waitUntilExit()
        }
        try? outPipe.fileHandleForReading.close()

        let text = String(data: buffer, encoding: .utf8) ?? String(decoding: buffer, as: UTF8.self)
        let code = timedOut ? 124 : Int(proc.terminationStatus)
        return BoundedProcessResult(output: text, exitCode: code, timedOut: timedOut)
    }

    private static let ignoredDirectoryNames: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", "DerivedData", "Pods",
        "build", "dist", ".next", ".nuxt", "target", ".venv", "venv",
        "__pycache__", ".swiftpm", "xcuserdata", ".gradle", ".idea", "vendor",
        ".dart_tool", ".expo", ".turbo", ".cache", "coverage", ".mypy_cache", ".pytest_cache"
    ]

    private static let sourceExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go",
        "c", "h", "cc", "cpp", "hpp", "m", "mm", "java", "kt", "kts", "rb", "sh", "zsh"
    ]

    private static let symbolRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^\s*(?:(?:public|private|fileprivate|internal|open|final|nonisolated|static|class|override|mutating|async|export|default|pub|suspend|data|sealed|abstract)\s+)*(?:struct|class|actor|enum|protocol|extension|func|def|interface|type|function|fn|trait|impl|fun|object)\s+[A-Za-z_][A-Za-z0-9_<>:\s,\(\)\-\>\.\?]*"#,
        options: []
    )

    private let editLocksMap = OSAllocatedUnfairLock<[String: NSLock]>(initialState: [:])
    private static let maxEditLocks = 512
    private static let maxReadFileBytes = 8 * 1024 * 1024
    private static let maxEditFileBytes = 10 * 1024 * 1024

    private init() {}

    private func lockForPath(_ canonicalPath: String) -> NSLock {
        editLocksMap.withLock { map in
            if let existing = map[canonicalPath] { return existing }
            if map.count >= Self.maxEditLocks {
                // Evict unlocked entries to prevent unbounded per-path lock accumulation.
                map = map.filter { _, lock in
                    if lock.try() {
                        lock.unlock()
                        return false
                    }
                    return true
                }
            }
            let created = NSLock()
            map[canonicalPath] = created
            return created
        }
    }

    // MARK: - 1. Compact Symbol Repo Map (~1k tokens, Lock-Free Parallel)

    func repoMap(path: String?, maxFiles: Int = 80) -> String {
        let rootURL = WorkspaceContextBridge.shared.resolveURL(for: path)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir) else {
            return "Error: path does not exist: \(rootURL.path)"
        }
        guard isDir.boolValue else {
            return formatSingleFileOutline(url: rootURL, displayPath: rootURL.lastPathComponent)
        }

        let resolvedRoot = rootURL.resolvingSymlinksInPath()
        let cappedMaxFiles = max(1, min(maxFiles, 200))
        let rootPath = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"

        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else {
            return "Error: unable to enumerate \(rootURL.path)"
        }

        var collectedFiles: [(relativePath: String, url: URL, size: Int)] = []

        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            guard let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]) else {
                continue
            }
            if values.isDirectory == true {
                if Self.ignoredDirectoryNames.contains(name) || (name.hasPrefix(".") && name != ".github") {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true else { continue }
            let rel = fileURL.path.hasPrefix(rootPath) ? String(fileURL.path.dropFirst(rootPath.count)) : fileURL.lastPathComponent
            collectedFiles.append((rel, fileURL, values.fileSize ?? 0))
            if collectedFiles.count >= cappedMaxFiles * 3 {
                break
            }
        }

        collectedFiles.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        let totalFound = collectedFiles.count
        let slice = collectedFiles.prefix(cappedMaxFiles)

        var lines: [String] = ["Workspace: \(rootURL.path) (\(totalFound) files shown: \(slice.count))"]
        var totalChars = lines[0].count
        let charBudget = 14_000

        for entry in slice {
            let ext = entry.url.pathExtension.lowercased()
            var block = entry.relativePath
            if Self.sourceExtensions.contains(ext), entry.size > 0, entry.size <= 262_144 {
                let symbols = extractSymbols(from: entry.url, maxSymbols: 10)
                if !symbols.isEmpty {
                    block += "\n" + symbols.map { "  \($0)" }.joined(separator: "\n")
                }
            }
            if totalChars + block.count + 1 > charBudget {
                lines.append("… [Repo map reached \(charBudget) char budget; use find_files or pass a narrower subdirectory]")
                break
            }
            lines.append(block)
            totalChars += block.count + 1
        }

        if totalFound > cappedMaxFiles {
            lines.append("[Showing \(cappedMaxFiles) of \(totalFound)+ files. Use find_files(pattern) or pass a subdirectory to drill in.]")
        }
        return lines.joined(separator: "\n")
    }

    private func formatSingleFileOutline(url: URL, displayPath: String) -> String {
        let symbols = extractSymbols(from: url, maxSymbols: 60)
        if symbols.isEmpty {
            return "\(displayPath) (no top-level symbols detected)"
        }
        return "\(displayPath)\n" + symbols.map { "  \($0)" }.joined(separator: "\n")
    }

    private func extractSymbols(from url: URL, maxSymbols: Int) -> [String] {
        guard let regex = Self.symbolRegex,
              let data = try? Data(contentsOf: url),
              !data.prefix(1024).contains(0),
              let content = String(data: data, encoding: .utf8) else {
            return []
        }
        var results: [String] = []
        var lineNumber = 0
        content.enumerateLines { line, stop in
            lineNumber += 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("//"),
                  !trimmed.hasPrefix("#"),
                  !trimmed.hasPrefix("/*"),
                  !trimmed.hasPrefix("*") else { return }

            let nsLine = line as NSString
            let range = NSRange(location: 0, length: nsLine.length)
            if regex.firstMatch(in: line, range: range) != nil {
                var clean = trimmed
                if let braceIdx = clean.firstIndex(of: "{") {
                    clean = String(clean[..<braceIdx]).trimmingCharacters(in: .whitespaces)
                }
                if clean.count > 100 {
                    clean = String(clean.prefix(100)) + "…"
                }
                results.append("L\(lineNumber): \(clean)")
                if results.count >= maxSymbols {
                    stop = true
                }
            }
        }
        return results
    }

    // MARK: - 2. High-Speed File Finder / Glob (`rg --files` + Pure-Swift Fallback, Lock-Free Parallel)

    func findFiles(pattern: String, path: String? = nil, maxResults: Int = 120) -> String {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePattern = trimmed.isEmpty ? "*" : trimmed
        let rootURL = WorkspaceContextBridge.shared.resolveURL(for: path).resolvingSymlinksInPath()
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootURL.path) else {
            return "Error: path does not exist: \(rootURL.path)"
        }

        let limit = max(1, min(maxResults, 200))

        // Fast path: native ripgrep `--files` (respects .gitignore automatically, <10ms)
        let rgCandidates = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg"]
        if let rgPath = rgCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            let rgGlob = effectivePattern.contains("/") || effectivePattern.contains("*")
                ? effectivePattern
                : "*\(effectivePattern)*"
            if let output = runRipgrepFiles(rgPath: rgPath, glob: rgGlob, rootURL: rootURL, limit: limit) {
                return output
            }
        }

        // Pure-Swift zero-dependency fallback (sorted by mtime newest-first)
        return runPureSwiftFindFiles(pattern: effectivePattern, rootURL: rootURL, limit: limit)
    }

    private func runRipgrepFiles(rgPath: String, glob: String, rootURL: URL, limit: Int) -> String? {
        let result = Self.runBoundedProcess(
            executable: rgPath,
            arguments: ["--files", "--iglob", glob, rootURL.path],
            timeoutSeconds: 15.0,
            maxBytes: 2_097_152
        )
        if result.timedOut { return nil }
        let text = result.output
        let rawLines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        if rawLines.isEmpty {
            return "No files matched \"\(glob)\" in \(rootURL.path)."
        }

        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let rels = rawLines.map { $0.hasPrefix(rootPrefix) ? String($0.dropFirst(rootPrefix.count)) : $0 }
        let shown = Array(rels.prefix(limit))
        var out = shown.joined(separator: "\n")
        if rels.count > limit {
            out += "\n[Showing \(limit) of \(rels.count) matching files. Narrow pattern or path.]"
        }
        return out
    }

    private func runPureSwiftFindFiles(pattern: String, rootURL: URL, limit: Int) -> String {
        let fm = FileManager.default
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let regex = globToRegex(pattern)
        let matchAgainstRel = pattern.contains("/")

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else {
            return "Error: unable to enumerate \(rootURL.path)"
        }

        var hits: [(rel: String, url: URL)] = []
        var scanned = 0
        let maxScanned = 40_000
        let maxCollected = max(limit * 4, 400)

        for case let url as URL in enumerator {
            scanned += 1
            if scanned > maxScanned { break }
            let name = url.lastPathComponent
            guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey]) else { continue }
            if vals.isDirectory == true {
                if Self.ignoredDirectoryNames.contains(name) || (name.hasPrefix(".") && name != ".github") {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard vals.isRegularFile == true else { continue }
            let rel = url.path.hasPrefix(rootPrefix) ? String(url.path.dropFirst(rootPrefix.count)) : name
            let matched: Bool
            if let regex {
                let target = matchAgainstRel ? rel : name
                let ns = target as NSString
                matched = regex.firstMatch(in: target, range: NSRange(location: 0, length: ns.length)) != nil
            } else {
                matched = rel.localizedCaseInsensitiveContains(pattern)
            }
            if matched {
                hits.append((rel, url))
                if hits.count >= maxCollected { break }
            }
        }

        if hits.isEmpty {
            return "No files matched \"\(pattern)\" in \(rootURL.path)."
        }

        // Fetch modification date ONLY for matched files (avoids tens of thousands of stat() calls)
        let sortedHits = hits.map { item -> (rel: String, mtime: Date) in
            let mtime = (try? item.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (item.rel, mtime)
        }.sorted { $0.mtime > $1.mtime }

        let shown = sortedHits.prefix(limit).map(\.rel)
        var out = shown.joined(separator: "\n")
        if sortedHits.count > limit || scanned > maxScanned {
            out += "\n[Showing \(shown.count) of \(sortedHits.count)+ matching files. Narrow pattern or path.]"
        }
        return out
    }

    private func globToRegex(_ glob: String) -> NSRegularExpression? {
        let target = (glob.contains("*") || glob.contains("?")) ? glob : "*\(glob)*"
        var pattern = "^"
        var idx = target.startIndex
        while idx < target.endIndex {
            let ch = target[idx]
            if ch == "*" {
                let next = target.index(after: idx)
                if next < target.endIndex && target[next] == "*" {
                    pattern += ".*"
                    idx = target.index(after: next)
                    continue
                } else {
                    pattern += "[^/]*"
                }
            } else if ch == "?" {
                pattern += "."
            } else {
                pattern += NSRegularExpression.escapedPattern(for: String(ch))
            }
            idx = target.index(after: idx)
        }
        pattern += "$"
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    // MARK: - 3. Token-Safe Line-Range File Reader (Lock-Free Parallel)

    func readFile(path: String, startLine: Int? = nil, endLine: Int? = nil) -> String {
        let url = WorkspaceContextBridge.shared.resolveURL(for: path)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return "Error: file not found at \(url.path)"
        }
        if isDir.boolValue {
            return "Error: \(url.path) is a directory. Use find_files or repo_map to inspect directories."
        }
        if let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
           fileSize > Self.maxReadFileBytes {
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
            return "Error: \(url.path) is too large to load into memory (\(formatted), limit 8 MB). Use search_code or run_shell (head/tail/sed) to inspect a slice."
        }
        guard let data = try? Data(contentsOf: url) else {
            return "Error: could not read \(url.path)"
        }
        if data.isEmpty {
            return "\(url.path) (empty file, 0 lines)"
        }
        if data.prefix(4096).contains(0) {
            let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
            return "Binary file: \(url.path) (\(size)). Text reading skipped."
        }
        guard let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1) else {
            return "Error: unsupported text encoding in \(url.path)"
        }

        let allLines = text.components(separatedBy: .newlines)
        let totalLines = allLines.count
        let requestedStart = max(1, startLine ?? 1)
        guard requestedStart <= totalLines else {
            return "Error: start_line \(requestedStart) exceeds file length (\(totalLines) lines) in \(url.path)."
        }

        let defaultWindow = 250
        let maxWindow = 400
        let rawEnd = endLine ?? (requestedStart + defaultWindow - 1)
        let clampedEnd = min(totalLines, max(requestedStart, min(rawEnd, requestedStart + maxWindow - 1)))

        let fileTag = HashlineSnapshotStore.fileTag(for: data)
        let charBudget = 24_000
        var out: [String] = ["File: \(url.path) [#\(fileTag)] (lines \(requestedStart)-\(clampedEnd) of \(totalLines))"]
        var charCount = out[0].count
        var actualEnd = requestedStart - 1

        for lineIdx in (requestedStart - 1)..<clampedEnd {
            let hash = HashlineSnapshotStore.lineHash(allLines[lineIdx])
            let formatted = "\(lineIdx + 1):\(hash) | \(allLines[lineIdx])"
            if charCount + formatted.count + 1 > charBudget && actualEnd >= requestedStart {
                out.append("… [Truncated at \(charBudget) chars; call read_file with start_line=\(lineIdx + 1) to continue]")
                break
            }
            out.append(formatted)
            charCount += formatted.count + 1
            actualEnd = lineIdx + 1
        }

        if actualEnd < totalLines {
            let jitTip = totalLines > 350 ? " Tip: use read_skeleton for full outline or dataflow_slice for causal lines." : ""
            out.append("[Showing lines \(requestedStart)-\(actualEnd) of \(totalLines). Pass start_line/end_line for more.\(jitTip)]")
        }
        return out.joined(separator: "\n")
    }

    // MARK: - 4. High-Speed Native Code Search (ripgrep + Pure-Swift Fallback, Lock-Free Parallel)

    func searchCode(query: String, path: String? = nil, fileGlob: String? = nil, maxMatches: Int = 40) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Error: query cannot be empty." }

        let rootURL = WorkspaceContextBridge.shared.resolveURL(for: path).resolvingSymlinksInPath()
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootURL.path) else {
            return "Error: search path does not exist: \(rootURL.path)"
        }

        let limit = max(1, min(maxMatches, 80))

        let rgCandidates = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg"]
        if let rgPath = rgCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            if let rgOutput = runRipgrep(rgPath: rgPath, query: trimmed, rootURL: rootURL, fileGlob: fileGlob, limit: limit) {
                return rgOutput
            }
        }

        return runPureSwiftSearch(query: trimmed, rootURL: rootURL, fileGlob: fileGlob, limit: limit)
    }

    private func runRipgrep(
        rgPath: String,
        query: String,
        rootURL: URL,
        fileGlob: String?,
        limit: Int
    ) -> String? {
        var args = [
            "--line-number",
            "--no-heading",
            "--color=never",
            "--smart-case",
            "--max-count=10",
            "--max-filesize=1M",
        ]
        if let glob = fileGlob?.trimmingCharacters(in: .whitespacesAndNewlines), !glob.isEmpty {
            args.append(contentsOf: ["--glob", glob])
        }
        args.append(contentsOf: ["--", query, rootURL.path])
        let result = Self.runBoundedProcess(
            executable: rgPath,
            arguments: args,
            timeoutSeconds: 15.0,
            maxBytes: 2_097_152
        )
        if result.timedOut { return nil }
        let text = result.output
        let rawLines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        if rawLines.isEmpty {
            return "No matches for \"\(query)\" in \(rootURL.path)."
        }

        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let relativeLines = rawLines.map { line -> String in
            let rel = line.hasPrefix(rootPrefix) ? String(line.dropFirst(rootPrefix.count)) : line
            return rel.count > 220 ? String(rel.prefix(220)) + "…" : rel
        }
        var formatted = QLogBM25Ranker.rankSearchHits(relativeLines, query: query, limit: limit)
        if rawLines.count > limit {
            formatted.append("[Showing top \(limit) q-log BM25 ranked of \(rawLines.count) matches. Narrow query/path or use rank_context for graph-ranked files.]")
        }
        return formatted.joined(separator: "\n")
    }

    private func runPureSwiftSearch(
        query: String,
        rootURL: URL,
        fileGlob: String?,
        limit: Int
    ) -> String {
        let fm = FileManager.default
        let regex = try? NSRegularExpression(pattern: query, options: [.caseInsensitive])
        let requiredSuffix: String? = {
            guard let glob = fileGlob?.trimmingCharacters(in: .whitespacesAndNewlines), !glob.isEmpty else { return nil }
            if glob.hasPrefix("*.") { return String(glob.dropFirst(1)).lowercased() }
            return nil
        }()

        var isDir: ObjCBool = false
        fm.fileExists(atPath: rootURL.path, isDirectory: &isDir)

        var filesToScan: [URL] = []
        if !isDir.boolValue {
            filesToScan = [rootURL]
        } else if let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) {
            for case let url as URL in enumerator {
                let name = url.lastPathComponent
                guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]) else { continue }
                if vals.isDirectory == true {
                    if Self.ignoredDirectoryNames.contains(name) || (name.hasPrefix(".") && name != ".github") {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard vals.isRegularFile == true, (vals.fileSize ?? 0) <= 1_048_576 else { continue }
                if let suffix = requiredSuffix, !name.lowercased().hasSuffix(suffix) { continue }
                filesToScan.append(url)
            }
        }

        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        var hits: [String] = []

        for fileURL in filesToScan {
            guard hits.count < limit else { break }
            guard let data = try? Data(contentsOf: fileURL),
                  !data.isEmpty,
                  !data.prefix(2048).contains(0),
                  let content = String(data: data, encoding: .utf8) else { continue }

            let relPath = fileURL.path.hasPrefix(rootPrefix) ? String(fileURL.path.dropFirst(rootPrefix.count)) : fileURL.lastPathComponent
            var lineNo = 0
            content.enumerateLines { line, stop in
                lineNo += 1
                let matched: Bool
                if let regex {
                    let ns = line as NSString
                    matched = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) != nil
                } else {
                    matched = line.localizedCaseInsensitiveContains(query)
                }
                if matched {
                    let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                    let clipped = trimmedLine.count > 180 ? String(trimmedLine.prefix(180)) + "…" : trimmedLine
                    hits.append("\(relPath):\(lineNo): \(clipped)")
                    if hits.count >= limit {
                        stop = true
                    }
                }
            }
        }

        if hits.isEmpty {
            return "No matches for \"\(query)\" in \(rootURL.path)."
        }
        return hits.joined(separator: "\n")
    }

    // MARK: - 5. Atomic 3-Pass Indentation-Safe Editor + Pre-Edit Checkpoint + Unified Diff

    func editFile(
        path: String,
        oldText: String?,
        newText: String,
        replaceAll: Bool = false
    ) -> String {
        let url = WorkspaceContextBridge.shared.resolveURL(for: path)
        let fileLock = lockForPath(url.path)
        fileLock.lock()
        defer { fileLock.unlock() }

        let fm = FileManager.default
        let targetOld = HashlineSnapshotStore.stripEchoedHashlinePrefixes(in: oldText ?? "")
        let newText = HashlineSnapshotStore.stripEchoedHashlinePrefixes(in: newText)

        // Creating a new file or full overwrite when old_text is omitted/empty
        if targetOld.isEmpty {
            do {
                let parent = url.deletingLastPathComponent()
                if !fm.fileExists(atPath: parent.path) {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                let existed = fm.fileExists(atPath: url.path)
                if existed, let existingData = try? Data(contentsOf: url) {
                    EditCheckpointStore.savePreEditBackup(of: url, originalData: existingData)
                } else {
                    EditCheckpointStore.recordTurnFileTouch(url: url, originalData: nil)
                }
                guard let data = newText.data(using: .utf8) else {
                    return "Error: failed to UTF-8 encode content."
                }
                try data.write(to: url, options: .atomic)
                HybridPPRContextOracle.invalidate(path: url.path)
                let lineCount = newText.isEmpty ? 0 : newText.components(separatedBy: .newlines).count
                return existed
                    ? "Wrote \(url.path) (\(lineCount) lines, atomic)."
                    : "Created \(url.path) (\(lineCount) lines, atomic)."
            } catch {
                return "Error writing \(url.path): \(error.localizedDescription)"
            }
        }

        guard fm.fileExists(atPath: url.path) else {
            return "Error: file does not exist at \(url.path). Omit old_text to create a new file."
        }
        if let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
           fileSize > Self.maxEditFileBytes {
            let formatted = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
            return "Error: \(url.path) is too large for in-memory editing (\(formatted), limit 10 MB)."
        }
        guard let existingData = try? Data(contentsOf: url),
              let content = String(data: existingData, encoding: .utf8) else {
            return "Error: could not read UTF-8 text from \(url.path)."
        }

        // Pass 1: Exact substring match (strictest, safest)
        let exactRanges = findAllRanges(of: targetOld, in: content)
        if !exactRanges.isEmpty {
            if exactRanges.count > 1 && !replaceAll {
                let lineNumbers = exactRanges.prefix(6).map { "L\(lineNumber(at: $0.lowerBound, in: content))" }.joined(separator: ", ")
                return "Error: old_text matched \(exactRanges.count) locations (\(lineNumbers)) in \(url.path). Include 1-2 more surrounding lines to make it unique, or set replace_all=true."
            }

            let updated: String
            if replaceAll {
                updated = content.replacingOccurrences(of: targetOld, with: newText)
            } else {
                var mutable = content
                mutable.replaceSubrange(exactRanges[0], with: newText)
                updated = mutable
            }

            return persistEditedFile(
                url: url,
                originalData: existingData,
                originalText: content,
                updatedText: updated,
                matchNote: replaceAll && exactRanges.count > 1 ? " across \(exactRanges.count) occurrences" : ""
            )
        }

        // Pass 2 & Pass 3: Line-level fallback matching (rstrip -> trimmed + indentation-preserving re-indent)
        let usesCRLF = content.contains("\r\n")
        let newline = usesCRLF ? "\r\n" : "\n"
        let fileLines = content.components(separatedBy: newline)
        let oldLines = targetOld.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let newLines = newText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")

        guard !oldLines.isEmpty, oldLines.count <= fileLines.count else {
            return "Error: old_text not found in \(url.path). Re-read the target lines with read_file to match exact lines."
        }

        // Pass 2: Trailing-whitespace-insensitive match
        let rstripMatches = findLineBlockMatches(
            in: fileLines,
            needle: oldLines,
            compare: { $0.trimmingTrailingWhitespace() == $1.trimmingTrailingWhitespace() }
        )
        if !rstripMatches.isEmpty {
            if rstripMatches.count > 1 && !replaceAll {
                let locs = rstripMatches.prefix(6).map { "L\($0 + 1)" }.joined(separator: ", ")
                return "Error: old_text matched \(rstripMatches.count) locations (\(locs)) in \(url.path). Include 1-2 more surrounding lines."
            }
            var resultLines = fileLines
            for startIdx in rstripMatches.reversed() {
                resultLines.replaceSubrange(startIdx..<(startIdx + oldLines.count), with: newLines)
                if !replaceAll { break }
            }
            return persistEditedFile(
                url: url,
                originalData: existingData,
                originalText: content,
                updatedText: resultLines.joined(separator: newline),
                matchNote: " (matched ignoring trailing whitespace)"
            )
        }

        // Pass 3: Trimmed-line match with automatic indentation-delta preservation (prevents Python/Kotlin indent bugs)
        let trimmedMatches = findLineBlockMatches(
            in: fileLines,
            needle: oldLines,
            compare: { $0.trimmingCharacters(in: .whitespaces) == $1.trimmingCharacters(in: .whitespaces) }
        )
        if trimmedMatches.count == 1, let startIdx = trimmedMatches.first {
            let matchedSlice = Array(fileLines[startIdx..<(startIdx + oldLines.count)])
            let reindentedNew = applyIndentationDelta(
                fileMatchedLines: matchedSlice,
                oldLines: oldLines,
                newLines: newLines
            )
            var resultLines = fileLines
            resultLines.replaceSubrange(startIdx..<(startIdx + oldLines.count), with: reindentedNew)
            return persistEditedFile(
                url: url,
                originalData: existingData,
                originalText: content,
                updatedText: resultLines.joined(separator: newline),
                matchNote: " (indent-aligned match at L\(startIdx + 1))"
            )
        } else if trimmedMatches.count > 1 {
            let locs = trimmedMatches.prefix(6).map { "L\($0 + 1)" }.joined(separator: ", ")
            return "Error: old_text matched \(trimmedMatches.count) locations (\(locs)) in \(url.path) when ignoring indentation. Include more surrounding lines."
        }

        var errMsg = "Error: old_text not found in \(url.path). Re-read the target lines with read_file to match exact text."
        if let guardHint = ThrashingCycleDetector.shared.recordFailure(tool: "edit_file", target: url.path, errorText: errMsg) {
            errMsg += "\n\n\(guardHint)"
        }
        return errMsg
    }

    private func persistEditedFile(
        url: URL,
        originalData: Data,
        originalText: String,
        updatedText: String,
        matchNote: String
    ) -> String {
        do {
            EditCheckpointStore.savePreEditBackup(of: url, originalData: originalData)
            guard let outData = updatedText.data(using: .utf8) else {
                return "Error: failed to encode updated file."
            }
            try outData.write(to: url, options: .atomic)
            HybridPPRContextOracle.invalidate(path: url.path)
            let diff = buildCompactUnifiedDiff(original: originalText, updated: updatedText, maxLines: 45)
            var response = "Edit applied successfully to \(url.path)\(matchNote) (atomic).\n\(diff)"
            if let diag = PostEditDiagnostics.check(url: url) {
                response += "\n\(diag)"
                if diag.contains("syntax error") {
                    if let guardHint = ThrashingCycleDetector.shared.recordFailure(tool: "edit_file", target: url.path, errorText: diag) {
                        response += "\n\n\(guardHint)"
                    }
                } else {
                    ThrashingCycleDetector.shared.recordSuccess(tool: "edit_file", target: url.path)
                }
            } else {
                ThrashingCycleDetector.shared.recordSuccess(tool: "edit_file", target: url.path)
            }
            return response
        } catch {
            return "Error saving \(url.path): \(error.localizedDescription)"
        }
    }

    private func findLineBlockMatches(
        in haystack: [String],
        needle: [String],
        compare: (String, String) -> Bool
    ) -> [Int] {
        var matches: [Int] = []
        let limit = haystack.count - needle.count
        guard limit >= 0 else { return [] }
        for i in 0...limit {
            var allEqual = true
            for j in 0..<needle.count {
                if !compare(haystack[i + j], needle[j]) {
                    allEqual = false
                    break
                }
            }
            if allEqual {
                matches.append(i)
            }
        }
        return matches
    }

    private func applyIndentationDelta(
        fileMatchedLines: [String],
        oldLines: [String],
        newLines: [String]
    ) -> [String] {
        guard let firstNonEmptyIdx = oldLines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              firstNonEmptyIdx < fileMatchedLines.count else {
            return newLines
        }
        let fileIndent = leadingWhitespace(of: fileMatchedLines[firstNonEmptyIdx])
        let oldIndent = leadingWhitespace(of: oldLines[firstNonEmptyIdx])
        if fileIndent == oldIndent { return newLines }

        return newLines.map { line in
            if line.trimmingCharacters(in: .whitespaces).isEmpty { return line }
            if !oldIndent.isEmpty && line.hasPrefix(oldIndent) {
                return fileIndent + String(line.dropFirst(oldIndent.count))
            }
            if oldIndent.isEmpty {
                return fileIndent + line
            }
            return line
        }
    }

    private func leadingWhitespace(of line: String) -> String {
        String(line.prefix(while: { $0 == " " || $0 == "\t" }))
    }

    private func buildCompactUnifiedDiff(original: String, updated: String, maxLines: Int) -> String {
        HistogramDiffEngine.unifiedDiff(original: original, updated: updated, contextLines: 2, maxLines: maxLines)
    }

    private func lineNumber(at index: String.Index, in text: String) -> Int {
        text[..<index].reduce(into: 1) { if $1 == "\n" { $0 += 1 } }
    }

    private func findAllRanges(of needle: String, in haystack: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            ranges.append(range)
            searchStart = range.upperBound
        }
        return ranges
    }

    // MARK: - 6. Codex-Grade Multi-File Atomic Patch Applier (Verify-Then-Execute + 4-Pass Seek)

    /// Parses and atomically applies a multi-file Codex `apply_patch` envelope:
    /// `*** Begin Patch` / `*** Add File:` / `*** Update File:` / `*** Delete File:` / `*** Move to:` / `@@` / `*** End Patch`.
    /// Validates every file and hunk in memory first, saves pre-edit checkpoints, writes atomically
    /// with full rollback on any I/O failure, and runs fast post-edit syntax diagnostics.
    func applyPatch(_ patchText: String, saveCheckpoints: Bool = true) -> String {
        let normalized = patchText.replacingOccurrences(of: "\r\n", with: "\n")
        let rawLines = normalized.components(separatedBy: "\n")

        guard let beginIdx = rawLines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "*** Begin Patch" }),
              let endIdx = rawLines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "*** End Patch" }),
              beginIdx < endIdx else {
            return "Error: patch must start with '*** Begin Patch' and end with '*** End Patch'."
        }

        enum PatchOp {
            case add(url: URL, content: String)
            case delete(url: URL)
            case update(url: URL, moveTo: URL?, originalData: Data, originalText: String, updatedText: String)
        }

        var ops: [PatchOp] = []
        let fm = FileManager.default
        var idx = beginIdx + 1

        while idx < endIdx {
            let line = rawLines[idx]
            if line.hasPrefix("*** Add File: ") {
                let path = String(line.dropFirst("*** Add File: ".count)).trimmingCharacters(in: .whitespaces)
                let url = WorkspaceContextBridge.shared.resolveURL(for: path)
                idx += 1
                var addedLines: [String] = []
                while idx < endIdx && !rawLines[idx].hasPrefix("*** ") {
                    let l = rawLines[idx]
                    if l.hasPrefix("+") {
                        addedLines.append(String(l.dropFirst()))
                    } else if !l.isEmpty {
                        return "Error: invalid line inside '*** Add File: \(path)' (lines must start with '+')."
                    }
                    idx += 1
                }
                ops.append(.add(url: url, content: addedLines.joined(separator: "\n")))
            } else if line.hasPrefix("*** Delete File: ") {
                let path = String(line.dropFirst("*** Delete File: ".count)).trimmingCharacters(in: .whitespaces)
                let url = WorkspaceContextBridge.shared.resolveURL(for: path)
                guard fm.fileExists(atPath: url.path) else {
                    return "Error: cannot delete non-existent file: \(url.path)"
                }
                ops.append(.delete(url: url))
                idx += 1
            } else if line.hasPrefix("*** Update File: ") {
                let path = String(line.dropFirst("*** Update File: ".count)).trimmingCharacters(in: .whitespaces)
                let url = WorkspaceContextBridge.shared.resolveURL(for: path)
                idx += 1
                var moveTo: URL? = nil
                if idx < endIdx && rawLines[idx].hasPrefix("*** Move to: ") {
                    let destPath = String(rawLines[idx].dropFirst("*** Move to: ".count)).trimmingCharacters(in: .whitespaces)
                    moveTo = WorkspaceContextBridge.shared.resolveURL(for: destPath)
                    idx += 1
                }
                guard fm.fileExists(atPath: url.path) else {
                    return "Error: cannot find file for update: \(url.path)"
                }
                if let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                   fileSize > Self.maxEditFileBytes {
                    let formatted = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
                    return "Error: \(url.path) is too large for in-memory patch update (\(formatted), limit 10 MB)."
                }
                guard let origData = try? Data(contentsOf: url),
                      let origText = String(data: origData, encoding: .utf8) else {
                    return "Error: cannot read UTF-8 file for update: \(url.path)"
                }

                var hunks: [(oldLines: [String], newLines: [String])] = []
                var currentOld: [String] = []
                var currentNew: [String] = []
                var inHunk = false

                while idx < endIdx && !rawLines[idx].hasPrefix("*** ") {
                    let l = rawLines[idx]
                    if l.hasPrefix("@@") {
                        if inHunk && (!currentOld.isEmpty || !currentNew.isEmpty) {
                            hunks.append((currentOld, currentNew))
                            currentOld = []
                            currentNew = []
                        }
                        inHunk = true
                    } else if l.hasPrefix(" ") {
                        inHunk = true
                        let body = String(l.dropFirst())
                        currentOld.append(body)
                        currentNew.append(body)
                    } else if l.hasPrefix("-") {
                        inHunk = true
                        currentOld.append(String(l.dropFirst()))
                    } else if l.hasPrefix("+") {
                        inHunk = true
                        currentNew.append(String(l.dropFirst()))
                    } else if l == "*** End of File" {
                        break
                    }
                    idx += 1
                }
                if inHunk && (!currentOld.isEmpty || !currentNew.isEmpty) {
                    hunks.append((currentOld, currentNew))
                }

                let usesCRLF = origText.contains("\r\n")
                let nl = usesCRLF ? "\r\n" : "\n"
                var fileLines = origText.components(separatedBy: nl)
                var searchCursor = 0

                for (hunkIdx, hunk) in hunks.enumerated() {
                    if hunk.oldLines.isEmpty {
                        fileLines.append(contentsOf: hunk.newLines)
                        continue
                    }
                    guard let matchPos = seekSequence4Pass(in: fileLines, needle: hunk.oldLines, startAt: searchCursor) else {
                        var err = "Error: hunk #\(hunkIdx + 1) failed to match in \(url.path). Re-read the file with read_file."
                        if let guardHint = ThrashingCycleDetector.shared.recordFailure(tool: "apply_patch", target: url.path, errorText: err) {
                            err += "\n\n\(guardHint)"
                        }
                        return err
                    }
                    fileLines.replaceSubrange(matchPos..<(matchPos + hunk.oldLines.count), with: hunk.newLines)
                    searchCursor = matchPos + hunk.newLines.count
                }

                let updatedText = fileLines.joined(separator: nl)
                ops.append(.update(url: url, moveTo: moveTo, originalData: origData, originalText: origText, updatedText: updatedText))
            } else {
                idx += 1
            }
        }

        guard !ops.isEmpty else {
            return "Error: patch contained no file operations."
        }

        var appliedBackups: [(url: URL, previousData: Data?)] = []
        var summaries: [String] = []
        var diagnostics: [String] = []

        do {
            for op in ops {
                switch op {
                case .add(let url, let content):
                    let parent = url.deletingLastPathComponent()
                    if !fm.fileExists(atPath: parent.path) {
                        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    }
                    let prev = try? Data(contentsOf: url)
                    if saveCheckpoints {
                        if let prev {
                            EditCheckpointStore.savePreEditBackup(of: url, originalData: prev)
                        } else {
                            EditCheckpointStore.recordTurnFileTouch(url: url, originalData: nil)
                        }
                    }
                    try Data(content.utf8).write(to: url, options: .atomic)
                    HybridPPRContextOracle.invalidate(path: url.path)
                    appliedBackups.append((url, prev))
                    summaries.append("+ Added \(url.path)")
                    if let d = PostEditDiagnostics.check(url: url) { diagnostics.append(d) }

                case .delete(let url):
                    let prev = try? Data(contentsOf: url)
                    if saveCheckpoints, let prev { EditCheckpointStore.savePreEditBackup(of: url, originalData: prev) }
                    try fm.removeItem(at: url)
                    HybridPPRContextOracle.invalidate(path: url.path)
                    appliedBackups.append((url, prev))
                    summaries.append("- Deleted \(url.path)")

                case .update(let url, let moveTo, let origData, let origText, let updatedText):
                    if saveCheckpoints { EditCheckpointStore.savePreEditBackup(of: url, originalData: origData) }
                    let targetURL = moveTo ?? url
                    let targetPrev = targetURL == url ? origData : try? Data(contentsOf: targetURL)
                    let parent = targetURL.deletingLastPathComponent()
                    if !fm.fileExists(atPath: parent.path) {
                        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    }
                    try Data(updatedText.utf8).write(to: targetURL, options: .atomic)
                    HybridPPRContextOracle.invalidate(path: targetURL.path)
                    appliedBackups.append((targetURL, targetPrev))
                    if let moveTo, moveTo.path != url.path {
                        if saveCheckpoints {
                            EditCheckpointStore.recordTurnFileTouch(url: moveTo, originalData: targetPrev)
                        }
                        try fm.removeItem(at: url)
                        HybridPPRContextOracle.invalidate(path: url.path)
                        appliedBackups.append((url, origData))
                    }
                    let diff = buildCompactUnifiedDiff(original: origText, updated: updatedText, maxLines: 25)
                    summaries.append("~ Updated \(targetURL.path)\n\(diff)")
                    if let d = PostEditDiagnostics.check(url: targetURL) { diagnostics.append(d) }
                }
            }
            if saveCheckpoints && appliedBackups.count > 1 {
                EditCheckpointStore.recordBatchCheckpoint(entries: appliedBackups.map { ($0.url, $0.previousData) })
            }
        } catch {
            for entry in appliedBackups.reversed() {
                if let prev = entry.previousData {
                    try? prev.write(to: entry.url, options: .atomic)
                } else {
                    try? fm.removeItem(at: entry.url)
                }
            }
            return "Error applying patch (all changes rolled back): \(error.localizedDescription)"
        }

        var out = "Patch applied successfully (\(ops.count) file(s)):\n" + summaries.joined(separator: "\n\n")
        if !diagnostics.isEmpty {
            let diagBlock = diagnostics.joined(separator: "\n")
            out += "\n\n" + diagBlock
            if diagBlock.contains("syntax error") {
                if ops.count >= 2 {
                    out += "\nTip: use verify_in_shadow(auto_bisect: true) to isolate the exact failing file without touching the working tree."
                }
                if let guardHint = ThrashingCycleDetector.shared.recordFailure(tool: "apply_patch", target: "multi-file-patch", errorText: diagBlock) {
                    out += "\n\n\(guardHint)"
                }
            } else {
                ThrashingCycleDetector.shared.recordSuccess(tool: "apply_patch", target: "multi-file-patch")
            }
        } else {
            ThrashingCycleDetector.shared.recordSuccess(tool: "apply_patch", target: "multi-file-patch")
        }
        return out
    }

    /// Codex 4-pass sequence locator: exact -> rstrip -> trim -> Unicode-normalized.
    private func seekSequence4Pass(in haystack: [String], needle: [String], startAt: Int) -> Int? {
        let passes: [(String, String) -> Bool] = [
            { $0 == $1 },
            { $0.trimmingTrailingWhitespace() == $1.trimmingTrailingWhitespace() },
            { $0.trimmingCharacters(in: .whitespaces) == $1.trimmingCharacters(in: .whitespaces) },
            { $0.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces) == $1.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces) },
        ]
        let limit = haystack.count - needle.count
        guard limit >= 0 else { return nil }
        let clampedStart = max(0, min(startAt, limit))

        for compare in passes {
            for i in clampedStart...limit {
                var ok = true
                for j in 0..<needle.count {
                    if !compare(haystack[i + j], needle[j]) { ok = false; break }
                }
                if ok { return i }
            }
            if clampedStart > 0 {
                for i in 0..<clampedStart {
                    var ok = true
                    for j in 0..<needle.count {
                        if !compare(haystack[i + j], needle[j]) { ok = false; break }
                    }
                    if ok { return i }
                }
            }
        }
        return nil
    }

    // MARK: - 7. Shared Login Shell Environment & Truly Parallel Isolated /bin/zsh Runner

    func resolvedLoginEnvironment() -> [String: String] {
        LoginShellEnvironment.resolvedEnvironment()
    }

    func runShell(command: String, workingDirectory: String? = nil, timeoutSeconds: Int = 120) async -> String {
        await IsolatedShellRunner.run(
            command: command,
            workingDirectory: workingDirectory,
            timeoutSeconds: timeoutSeconds
        )
    }
}

private extension String {
    nonisolated func trimmingTrailingWhitespace() -> String {
        var end = endIndex
        while end > startIndex {
            let prev = index(before: end)
            let ch = self[prev]
            if ch == " " || ch == "\t" || ch == "\r" {
                end = prev
            } else {
                break
            }
        }
        return String(self[..<end])
    }
}

// MARK: - Isolated Parallel /bin/zsh Runner (Zero Shared Pipes, Zero Sentinel Stealing, Full Process-Group Kill)

private nonisolated struct ShellCommandResult: Sendable {
    let output: String
    let exitCode: Int
    let timedOut: Bool
    let cancelled: Bool
    let timeoutSeconds: Int
}

/// Executes each `run_shell` call in its own isolated `/bin/zsh -f -c` subprocess with its own
/// stdout+stderr pipe and `setpgid` process group. Eliminates Swift actor-reentrancy pipe races
/// and sentinel stealing when the model invokes multiple shell commands in parallel.
private nonisolated enum IsolatedShellRunner {
    static func run(command: String, workingDirectory: String?, timeoutSeconds: Int) async -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Error: command cannot be empty." }

        let cwdURL = WorkspaceContextBridge.shared.resolveURL(for: workingDirectory)
        let clampedTimeout = max(5, min(timeoutSeconds, 600))

        let runner = IsolatedZshInvocation(
            command: trimmed,
            cwdURL: cwdURL,
            timeoutSeconds: clampedTimeout
        )

        let result = await withTaskCancellationHandler {
            await runner.execute()
        } onCancel: {
            runner.terminateProcessTree()
        }

        return formatShellOutput(result, command: trimmed, cwdURL: cwdURL)
    }

    private static func formatShellOutput(_ result: ShellCommandResult, command: String, cwdURL: URL) -> String {
        let maxInlineChars = 12_500
        let raw = result.output.trimmingCharacters(in: .newlines)

        if result.cancelled {
            let preview = raw.isEmpty ? "(no output)" : String(raw.suffix(2_000))
            return "Command cancelled (process group terminated).\n\(preview)"
        }

        if result.timedOut {
            let preview = raw.isEmpty ? "(no output)" : String(raw.suffix(3_000))
            return "Command timed out after \(result.timeoutSeconds)s (process group terminated).\n\(preview)"
        }

        var body: String
        if raw.count <= maxInlineChars {
            body = raw.isEmpty ? "(no output)" : raw
        } else {
            let logPath = "/tmp/agent_shell_\(UUID().uuidString.prefix(8)).log"
            try? raw.write(toFile: logPath, atomically: true, encoding: .utf8)
            let head = String(raw.prefix(4_000))
            let tail = String(raw.suffix(8_000))
            body = "\(head)\n\n… [Truncated \(raw.count - 12_000) chars; full log saved at \(logPath)] …\n\n\(tail)"
        }

        var response = "[exit \(result.exitCode)]\n\(body)"
        if result.exitCode != 0 {
            if let anchored = CompilerDiagnosticAnchorer.annotateIfNeeded(output: raw, workspaceRoot: cwdURL) {
                response += "\n\n\(anchored)"
            }
            if let guardHint = ThrashingCycleDetector.shared.recordFailure(tool: "run_shell", target: command, errorText: raw) {
                response += "\n\n\(guardHint)"
            }
        } else {
            ThrashingCycleDetector.shared.recordSuccess(tool: "run_shell", target: command)
        }
        return response
    }
}

private nonisolated final class IsolatedZshInvocation: @unchecked Sendable {
    private static let maxCaptureBytes = 4 * 1024 * 1024 // 4 MB cap prevents runaway command OOMs

    private let command: String
    private let cwdURL: URL
    private let timeoutSeconds: Int

    private struct State {
        var process: Process? = nil
        var pid: pid_t = 0
        var cancelled: Bool = false
    }

    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())

    init(command: String, cwdURL: URL, timeoutSeconds: Int) {
        self.command = command
        self.cwdURL = cwdURL
        self.timeoutSeconds = timeoutSeconds
    }

    func terminateProcessTree() {
        let (proc, pid): (Process?, pid_t) = stateLock.withLock { st in
            st.cancelled = true
            return (st.process, st.pid)
        }
        guard pid > 0 else { return }
        _ = kill(-pid, SIGTERM)
        if let proc, proc.isRunning {
            proc.terminate()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
            if let proc, proc.isRunning {
                _ = kill(-pid, SIGKILL)
            }
        }
    }

    func execute() async -> ShellCommandResult {
        await withCheckedContinuation { continuation in
            CodingWorkspaceEngine.ioQueue.async { [self] in
                if stateLock.withLock({ $0.cancelled }) {
                    continuation.resume(returning: ShellCommandResult(
                        output: "", exitCode: 130, timedOut: false, cancelled: true, timeoutSeconds: timeoutSeconds
                    ))
                    return
                }

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
                proc.arguments = ["-f", "-c", command]
                proc.currentDirectoryURL = FileManager.default.fileExists(atPath: cwdURL.path)
                    ? cwdURL
                    : URL(fileURLWithPath: NSHomeDirectory())
                proc.environment = LoginShellEnvironment.resolvedEnvironment()
                proc.standardInput = FileHandle.nullDevice

                let outPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = outPipe

                do {
                    try proc.run()
                } catch {
                    continuation.resume(returning: ShellCommandResult(
                        output: "Error launching /bin/zsh: \(error.localizedDescription)",
                        exitCode: 1,
                        timedOut: false,
                        cancelled: false,
                        timeoutSeconds: timeoutSeconds
                    ))
                    return
                }

                // Close parent's write end immediately so EOF fires cleanly the instant child & grandchildren exit
                try? outPipe.fileHandleForWriting.close()

                let pid = proc.processIdentifier
                if pid > 0 {
                    _ = setpgid(pid, pid)
                }

                let alreadyCancelled: Bool = stateLock.withLock { st in
                    st.process = proc
                    st.pid = pid
                    return st.cancelled
                }
                if alreadyCancelled {
                    terminateProcessTree()
                    continuation.resume(returning: ShellCommandResult(
                        output: "", exitCode: 130, timedOut: false, cancelled: true, timeoutSeconds: timeoutSeconds
                    ))
                    return
                }

                let readFD = outPipe.fileHandleForReading.fileDescriptor
                let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
                var buffer = Data()
                var overflowTruncated = false
                var chunk = [UInt8](repeating: 0, count: 16_384)
                var timedOut = false
                var cancelled = false
                var lastProgressEmit = Date.distantPast

                while true {
                    if stateLock.withLock({ $0.cancelled }) {
                        cancelled = true
                        break
                    }

                    let remaining = deadline.timeIntervalSinceNow
                    if remaining <= 0 {
                        timedOut = true
                        break
                    }

                    var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                    let pollMs = Int32(min(150, max(10, remaining * 1000)))
                    let ready = poll(&pfd, 1, pollMs)

                    if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                        let bytesRead = read(readFD, &chunk, chunk.count)
                        if bytesRead > 0 {
                            if buffer.count < Self.maxCaptureBytes {
                                let room = Self.maxCaptureBytes - buffer.count
                                buffer.append(contentsOf: chunk[0..<min(bytesRead, room)])
                                if bytesRead > room { overflowTruncated = true }
                            } else {
                                overflowTruncated = true
                            }
                            let now = Date()
                            if now.timeIntervalSince(lastProgressEmit) >= 0.25 {
                                lastProgressEmit = now
                                let tailSlice = String(decoding: chunk[0..<bytesRead], as: UTF8.self)
                                if let lastLine = tailSlice.components(separatedBy: .newlines)
                                    .reversed()
                                    .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                                    .first(where: { !$0.isEmpty }) {
                                    let clean = lastLine.count > 96 ? String(lastLine.prefix(96)) + "…" : lastLine
                                    ExecutionTraceBus.shared.emit(.toolProgress(
                                        toolName: "run_shell",
                                        target: command,
                                        statusLine: clean
                                    ))
                                }
                            }
                        } else {
                            break // Clean EOF
                        }
                    } else if ready > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                        // Drain any last buffered bytes before closing
                        while true {
                            let n = read(readFD, &chunk, chunk.count)
                            if n <= 0 { break }
                            if buffer.count < Self.maxCaptureBytes {
                                let room = Self.maxCaptureBytes - buffer.count
                                buffer.append(contentsOf: chunk[0..<min(n, room)])
                            }
                        }
                        break
                    } else if ready == 0 && !proc.isRunning {
                        // Process exited; do one final non-blocking drain check
                        var drainPfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                        if poll(&drainPfd, 1, 0) > 0 && (drainPfd.revents & Int16(POLLIN)) != 0 {
                            let n = read(readFD, &chunk, chunk.count)
                            if n > 0 && buffer.count < Self.maxCaptureBytes {
                                buffer.append(contentsOf: chunk[0..<min(n, Self.maxCaptureBytes - buffer.count)])
                            }
                            continue
                        }
                        break
                    }
                }

                if timedOut || cancelled {
                    terminateProcessTree()
                } else {
                    proc.waitUntilExit()
                }

                try? outPipe.fileHandleForReading.close()

                var text = String(data: buffer, encoding: .utf8)
                    ?? String(decoding: buffer, as: UTF8.self)
                if overflowTruncated {
                    text += "\n… [output exceeded 4 MB capture cap]"
                }

                let exitCode: Int = cancelled ? 130 : (timedOut ? 124 : Int(proc.terminationStatus))
                continuation.resume(returning: ShellCommandResult(
                    output: text,
                    exitCode: exitCode,
                    timedOut: timedOut,
                    cancelled: cancelled,
                    timeoutSeconds: timeoutSeconds
                ))
            }
        }
    }
}

// MARK: - Managed Background Process Manager (Dev Servers, Watchers, Test Runners)

/// Supervises long-running background processes (`start_process`, `read_process_output`, `stop_process`)
/// with per-process 256 KB lock-protected ring buffers, non-blocking kqueue `DispatchSourceRead`,
/// and guaranteed `setpgid` process-group `SIGTERM` -> `SIGKILL` teardown.
nonisolated final class ManagedBackgroundProcessManager: Sendable {
    static let shared = ManagedBackgroundProcessManager()

    private static let maxRingBytes = 256 * 1024
    private static let maxConcurrentProcesses = 12
    private static let maxFinishedProcesses = 12

    private final class ManagedProcess: @unchecked Sendable {
        let id: String
        let command: String
        let cwd: String
        let startedAt: Date
        let process: Process
        let pid: pid_t
        let outPipe: Pipe
        var readSource: (any DispatchSourceRead)?
        var ringBuffer = Data()
        var totalBytesSeen: Int = 0
        var isRunning: Bool = true
        var exitCode: Int32? = nil

        init(id: String, command: String, cwd: String, process: Process, pid: pid_t, outPipe: Pipe) {
            self.id = id
            self.command = command
            self.cwd = cwd
            self.startedAt = Date()
            self.process = process
            self.pid = pid
            self.outPipe = outPipe
        }
    }

    private let ioQueue = DispatchQueue(label: "akash.silicon.bgproc.io", qos: .userInitiated)
    private let lock = OSAllocatedUnfairLock<[String: ManagedProcess]>(uncheckedState: [:])

    private init() {}

    func startProcess(command: String, workingDirectory: String? = nil) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Error: command cannot be empty." }

        let activeCount = lock.withLockUnchecked { $0.values.filter(\.isRunning).count }
        if activeCount >= Self.maxConcurrentProcesses {
            return "Error: maximum concurrent background processes (\(Self.maxConcurrentProcesses)) reached. Stop an existing process first."
        }

        let cwdURL = WorkspaceContextBridge.shared.resolveURL(for: workingDirectory)
        let effectiveCwd = FileManager.default.fileExists(atPath: cwdURL.path)
            ? cwdURL
            : URL(fileURLWithPath: NSHomeDirectory())

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-f", "-c", trimmed]
        proc.currentDirectoryURL = effectiveCwd
        proc.environment = LoginShellEnvironment.resolvedEnvironment()
        proc.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = outPipe

        do {
            try proc.run()
        } catch {
            return "Error starting background process: \(error.localizedDescription)"
        }

        // Close parent write end immediately so EOF fires cleanly on exit.
        try? outPipe.fileHandleForWriting.close()

        let pid = proc.processIdentifier
        if pid > 0 { _ = setpgid(pid, pid) }

        let readFD = outPipe.fileHandleForReading.fileDescriptor
        let flags = fcntl(readFD, F_GETFL)
        if flags >= 0 { _ = fcntl(readFD, F_SETFL, flags | O_NONBLOCK) }

        let id = "proc_" + String(UUID().uuidString.prefix(8).lowercased())
        let entry = ManagedProcess(
            id: id,
            command: trimmed,
            cwd: effectiveCwd.path,
            process: proc,
            pid: pid,
            outPipe: outPipe
        )

        let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainFD(id: id, fd: readFD)
        }
        source.setCancelHandler {
            try? outPipe.fileHandleForReading.close()
        }
        entry.readSource = source

        proc.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.lock.withLockUnchecked { map in
                guard let item = map[id] else { return }
                item.isRunning = false
                item.exitCode = finished.terminationStatus
            }
        }

        lock.withLockUnchecked { map in
            map[id] = entry
            let finished = map.values
                .filter { !$0.isRunning && $0.readSource == nil }
                .sorted { $0.startedAt < $1.startedAt }
            for stale in finished.dropLast(Self.maxFinishedProcesses) {
                map.removeValue(forKey: stale.id)
            }
        }
        source.resume()

        return "Started background process \(id) (pid \(pid)) in \(effectiveCwd.path)\nCommand: \(trimmed)\nUse read_process_output(process_id: \"\(id)\") to inspect logs and stop_process(process_id: \"\(id)\") when done."
    }

    private func drainFD(id: String, fd: Int32) {
        var collected = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        var reachedEOF = false

        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                collected.append(contentsOf: chunk[0..<n])
                if collected.count >= 65_536 { break }
            } else if n == 0 {
                reachedEOF = true
                break
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else if errno == EINTR {
                continue
            } else {
                reachedEOF = true
                break
            }
        }

        let cancelSource: (any DispatchSourceRead)? = lock.withLockUnchecked { map in
            guard let item = map[id] else { return nil }
            if !collected.isEmpty {
                item.totalBytesSeen += collected.count
                item.ringBuffer.append(collected)
                // `Data.removeFirst` only moves the slice start and keeps the old storage alive, so
                // copy the tail into fresh storage (at 2x, to keep the copy cost amortized).
                if item.ringBuffer.count > Self.maxRingBytes * 2 {
                    item.ringBuffer = Data(Array(item.ringBuffer.suffix(Self.maxRingBytes)))
                }
            }
            if reachedEOF {
                let src = item.readSource
                item.readSource = nil
                return src
            }
            return nil
        }
        cancelSource?.cancel()
    }

    func readOutput(processID: String, tailLines: Int = 80) -> String {
        let key = processID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return "Error: process_id is required." }

        let snapshot: (command: String, cwd: String, running: Bool, exitCode: Int32?, uptime: TimeInterval, totalBytes: Int, data: Data)? = lock.withLockUnchecked { map in
            guard let item = map[key] else { return nil }
            return (item.command, item.cwd, item.isRunning, item.exitCode, Date().timeIntervalSince(item.startedAt), item.totalBytesSeen, item.ringBuffer)
        }

        guard let snapshot else {
            let active = lock.withLockUnchecked { Array($0.keys).sorted() }
            let hint = active.isEmpty ? "No active background processes." : "Known IDs: \(active.joined(separator: ", "))"
            return "Error: unknown process_id \"\(key)\". \(hint)"
        }

        let status = snapshot.running
            ? "running (uptime \(String(format: "%.1fs", snapshot.uptime)))"
            : "exited (code \(snapshot.exitCode ?? 0))"
        let text = String(decoding: snapshot.data, as: UTF8.self)
        let clamped = max(5, min(tailLines, 200))
        let lines = text.components(separatedBy: .newlines)
        let slice = lines.suffix(clamped).joined(separator: "\n").trimmingCharacters(in: .newlines)
        let capped = slice.count > 16_000 ? String(slice.suffix(16_000)) : slice
        let body = capped.isEmpty ? "(no output yet)" : capped
        return "Process \(key) [\(status)] | cwd: \(snapshot.cwd) | bytes: \(snapshot.totalBytes)\nCommand: \(snapshot.command)\n---\n\(body)"
    }

    func stopProcess(processID: String) -> String {
        let key = processID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return "Error: process_id is required." }

        let removed: ManagedProcess? = lock.withLockUnchecked { map in
            map.removeValue(forKey: key)
        }
        guard let entry = removed else {
            return "Error: process \"\(key)\" is not running or already stopped."
        }

        let src = entry.readSource
        entry.readSource = nil
        src?.cancel()

        let pid = entry.pid
        let proc = entry.process
        if pid > 0 {
            _ = kill(-pid, SIGTERM)
        }
        if proc.isRunning {
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                if proc.isRunning {
                    if pid > 0 { _ = kill(-pid, SIGKILL) }
                }
            }
        }

        let tail = String(decoding: entry.ringBuffer, as: UTF8.self)
            .components(separatedBy: .newlines)
            .suffix(15)
            .joined(separator: "\n")
            .trimmingCharacters(in: .newlines)
        let suffix = tail.isEmpty ? "" : "\nLast output:\n\(tail)"
        return "Stopped background process \(key) (pid \(pid), process group terminated).\(suffix)"
    }

    func stopAll() {
        let allIDs = lock.withLockUnchecked { Array($0.keys) }
        for id in allIDs {
            _ = stopProcess(processID: id)
        }
    }
}

// MARK: - One-Shot Project Diagnostics Engine (Auto-Detects Toolchain & Anchors Errors)

/// Auto-detects the workspace toolchain (SwiftPM, Xcode, TypeScript, Cargo, Go, Python, Gradle)
/// and runs a fast non-destructive typecheck/build returning structured `file:line:col` diagnostics
/// with anchored source context.
nonisolated enum ProjectDiagnosticsEngine {
    private struct DetectedToolchain {
        let label: String
        let command: String
    }

    static func run(path: String? = nil, timeoutSeconds: Int = 90) -> String {
        let rootURL = WorkspaceContextBridge.shared.resolveURL(for: path)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir) else {
            return "Error: path does not exist: \(rootURL.path)"
        }
        let dirURL = isDir.boolValue ? rootURL : rootURL.deletingLastPathComponent()
        let clampedTimeout = TimeInterval(max(10, min(timeoutSeconds, 300)))

        guard let toolchain = detectToolchain(in: dirURL) else {
            return "No supported project manifest detected in \(dirURL.path) (checked Package.swift, *.xcodeproj, tsconfig.json, Cargo.toml, go.mod, pyproject.toml, build.gradle). Use run_shell with your build command."
        }

        let result = CodingWorkspaceEngine.runBoundedProcess(
            executable: "/bin/zsh",
            arguments: ["-f", "-c", toolchain.command],
            cwd: dirURL,
            env: LoginShellEnvironment.resolvedEnvironment(),
            mergeStderr: true,
            timeoutSeconds: clampedTimeout,
            maxBytes: 2_097_152
        )

        if result.timedOut {
            return "Project diagnostics (\(toolchain.label)) timed out after \(Int(clampedTimeout))s.\nCommand: \(toolchain.command)"
        }

        let raw = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.exitCode == 0 {
            let warningLines = extractDiagnosticLines(from: raw, warningsOnly: true)
            if warningLines.isEmpty {
                return "Project diagnostics (\(toolchain.label)): 0 errors, 0 warnings.\nCommand: \(toolchain.command)"
            }
            let preview = warningLines.prefix(20).joined(separator: "\n")
            return "Project diagnostics (\(toolchain.label)): 0 errors, \(warningLines.count) warning(s).\nCommand: \(toolchain.command)\n\(preview)"
        }

        let diagLines = extractDiagnosticLines(from: raw, warningsOnly: false)
        let body: String
        if !diagLines.isEmpty {
            body = diagLines.prefix(40).joined(separator: "\n")
        } else {
            body = raw.count > 8_000 ? String(raw.suffix(8_000)) : raw
        }

        var response = "Project diagnostics (\(toolchain.label)) failed [exit \(result.exitCode)]:\nCommand: \(toolchain.command)\n\(body)"
        if let anchored = CompilerDiagnosticAnchorer.annotateIfNeeded(output: raw, workspaceRoot: dirURL) {
            response += "\n\n\(anchored)"
        }
        return response
    }

    private static func detectToolchain(in dirURL: URL) -> DetectedToolchain? {
        let fm = FileManager.default
        let exists: (String) -> Bool = { fm.fileExists(atPath: dirURL.appendingPathComponent($0).path) }

        if exists("Package.swift") {
            return DetectedToolchain(label: "SwiftPM", command: "swift build")
        }
        if let items = try? fm.contentsOfDirectory(atPath: dirURL.path),
           let xcodeproj = items.first(where: { $0.hasSuffix(".xcodeproj") }) {
            let escaped = xcodeproj.replacingOccurrences(of: "'", with: "'\\''")
            let scheme = String(xcodeproj.dropLast(".xcodeproj".count)).replacingOccurrences(of: "'", with: "'\\''")
            return DetectedToolchain(
                label: "Xcode (\(xcodeproj))",
                command: "xcodebuild -project '\(escaped)' -scheme '\(scheme)' CODE_SIGNING_ALLOWED=NO build"
            )
        }
        if exists("tsconfig.json") {
            return DetectedToolchain(label: "TypeScript", command: "npx --no-install tsc --noEmit 2>&1 || tsc --noEmit")
        }
        if exists("Cargo.toml") {
            return DetectedToolchain(label: "Rust / Cargo", command: "cargo check --message-format=short")
        }
        if exists("go.mod") {
            return DetectedToolchain(label: "Go", command: "go vet ./...")
        }
        if exists("pyproject.toml") || exists("setup.py") || exists("requirements.txt") {
            for pyright in ["/opt/homebrew/bin/pyright", "/usr/local/bin/pyright"] where fm.isExecutableFile(atPath: pyright) {
                return DetectedToolchain(label: "Python (Pyright)", command: "\(pyright)")
            }
            return DetectedToolchain(label: "Python (compileall)", command: "python3 -m compileall -q .")
        }
        if exists("build.gradle") || exists("build.gradle.kts") {
            let runner = exists("gradlew") ? "./gradlew" : "gradle"
            return DetectedToolchain(label: "Gradle", command: "\(runner) testClasses --console=plain")
        }
        return nil
    }

    private static func extractDiagnosticLines(from output: String, warningsOnly: Bool) -> [String] {
        var hits: [String] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            if warningsOnly {
                if lower.contains("warning:") { hits.append(line) }
            } else {
                if lower.contains("error:") || lower.contains("warning:") || lower.contains("error ts") || lower.contains("fatal error:") {
                    hits.append(line)
                }
            }
        }
        return hits
    }
}

// MARK: - Structured Git Inspection Engine (`status`, `diff`, `log`, `blame`)

/// Timeout-bounded, token-capped native git inspection engine (`git_inspect`).
nonisolated enum GitInspectEngine {
    private static let maxOutputChars = 24_000

    static func inspect(operation: String, path: String? = nil, target: String? = nil, limit: Int = 20) -> String {
        let op = operation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rootURL = WorkspaceContextBridge.shared.resolveURL(for: path)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir) else {
            return "Error: path does not exist: \(rootURL.path)"
        }
        let cwd = isDir.boolValue ? rootURL : rootURL.deletingLastPathComponent()
        let cleanTarget = target?.trimmingCharacters(in: .whitespacesAndNewlines)

        var args: [String]
        switch op {
        case "status":
            args = ["status", "--short", "--branch"]
        case "diff":
            if let t = cleanTarget, !t.isEmpty {
                if t == "staged" || t == "--staged" || t == "--cached" {
                    args = ["diff", "--cached"]
                } else {
                    args = ["diff", t]
                }
            } else {
                args = ["diff"]
            }
        case "log":
            let n = max(1, min(limit, 80))
            args = ["log", "-n", "\(n)", "--oneline", "--decorate", "--stat"]
            if let t = cleanTarget, !t.isEmpty {
                args.append(contentsOf: ["--", t])
            }
        case "blame":
            guard let t = cleanTarget, !t.isEmpty else {
                return "Error: git_inspect(operation: 'blame') requires 'target' (relative or absolute file path)."
            }
            let n = max(1, min(limit, 250))
            args = ["blame", "-L", "1,\(n)", "--", t]
        default:
            return "Error: unsupported git_inspect operation '\(op)'. Use 'status', 'diff', 'log', or 'blame'."
        }

        let result = CodingWorkspaceEngine.runBoundedProcess(
            executable: "/usr/bin/git",
            arguments: args,
            cwd: cwd,
            mergeStderr: true,
            timeoutSeconds: 15.0,
            maxBytes: 262_144
        )
        if result.timedOut {
            return "Error: git \(op) timed out after 15s."
        }
        let trimmed = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.exitCode != 0 {
            return "git \(op) failed [exit \(result.exitCode)]:\n\(trimmed)"
        }
        if trimmed.isEmpty {
            return "git \(op): (clean / no output)"
        }
        if trimmed.count > maxOutputChars {
            return String(trimmed.prefix(maxOutputChars)) + "\n… [Truncated at \(maxOutputChars) chars; narrow target or limit]"
        }
        return trimmed
    }
}
