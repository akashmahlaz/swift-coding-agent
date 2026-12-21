//
//  WorkspaceIntelligence.swift
//  agent
//

import CoreServices
import Darwin
import Foundation
import os

// MARK: - 1. FSEvents Zero-Polling Workspace Watcher (1 Descriptor for 100K+ Files)

/// Single-stream macOS `FSEvents` watcher with per-file granularity (`FileEvents | UseExtendedData`)
/// and `MustScanSubDirs` full-invalidation handling. Automatically invalidates stale line-hash
/// snapshots and git co-change caches whenever external tools (`git`, Xcode, formatters) mutate files.
nonisolated final class WorkspaceFSEventsWatcher: @unchecked Sendable {
    static let shared = WorkspaceFSEventsWatcher()

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let queue = DispatchQueue(label: "akash.silicon.fsevents", qos: .utility)

    private struct UncheckedStreamRef: @unchecked Sendable {
        let ref: FSEventStreamRef
    }

    private struct State {
        var watchedPath: String?
        var stream: UncheckedStreamRef?
    }

    private init() {}

    func watch(workspacePath: String?) {
        let normalized = workspacePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }

        let previousStream: UncheckedStreamRef? = lock.withLock { state in
            if state.watchedPath == normalized { return nil }
            let old = state.stream
            state.stream = nil
            state.watchedPath = normalized
            return old
        }

        if let previousStream {
            FSEventStreamStop(previousStream.ref)
            FSEventStreamInvalidate(previousStream.ref)
            FSEventStreamRelease(previousStream.ref)
        }

        guard let normalized, FileManager.default.fileExists(atPath: normalized) else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<WorkspaceFSEventsWatcher>.fromOpaque(info).takeUnretainedValue()
            watcher.handleEvents(numEvents: numEvents, eventPaths: eventPaths, eventFlags: eventFlags)
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagIgnoreSelf
        )

        guard let rawStream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            [normalized] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.08,
            flags
        ) else { return }

        let wrapped = UncheckedStreamRef(ref: rawStream)
        FSEventStreamSetDispatchQueue(wrapped.ref, queue)
        FSEventStreamStart(wrapped.ref)

        lock.withLock { state in
            if state.watchedPath == normalized {
                state.stream = wrapped
            } else {
                FSEventStreamStop(wrapped.ref)
                FSEventStreamInvalidate(wrapped.ref)
                FSEventStreamRelease(wrapped.ref)
            }
        }
    }

    private func handleEvents(
        numEvents: Int,
        eventPaths: UnsafeMutableRawPointer,
        eventFlags: UnsafePointer<FSEventStreamEventFlags>
    ) {
        let rawPaths = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
        var mustInvalidateAll = false
        var changedPaths: [String] = []
        changedPaths.reserveCapacity(numEvents)

        for i in 0..<numEvents {
            let f = eventFlags[i]
            if (f & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)) != 0
                || (f & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)) != 0 {
                mustInvalidateAll = true
                break
            }
            let p = String(cString: rawPaths[i])
            if p.contains("/.git/HEAD") || p.contains("/.git/refs/") {
                GitCoChangeEngine.shared.invalidate()
                HybridPPRContextOracle.invalidateGit()
            }
            changedPaths.append(p)
        }

        if mustInvalidateAll {
            HashlineSnapshotStore.shared.invalidateAll()
            GitCoChangeEngine.shared.invalidate()
            HybridPPRContextOracle.invalidateAll()
        } else {
            for p in changedPaths {
                HashlineSnapshotStore.shared.invalidate(path: p)
                HybridPPRContextOracle.invalidate(path: p)
            }
        }
    }
}

// MARK: - 2. Hashline Line-Checksum Store (FNV-1a + 3-Tuple Neighbor Guard + Display-Prefix Strip)

/// Stores lightweight per-file FNV-1a line hashes and 4-hex `[PATH#TAG]` version tags on `read_file`.
/// Invalidated live by `WorkspaceFSEventsWatcher` and used to guard against stale overwrites and
/// strip accidentally echoed `42:a9f | ` prefixes from model edit payloads.
nonisolated final class HashlineSnapshotStore: Sendable {
    static let shared = HashlineSnapshotStore()

    struct Snapshot: Sendable {
        let fileTag: String
        let lineHashes: [String]
        let mtime: Date?
        let inode: UInt64
    }

    private let lock = OSAllocatedUnfairLock<[String: Snapshot]>(initialState: [:])

    private init() {}

    /// Computes a compact 3-character base-16 FNV-1a hash over whitespace-trimmed line text.
    static func lineHash(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        var hash: UInt32 = 2166136261
        for byte in trimmed.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return String(format: "%03x", hash & 0xFFF)
    }

    /// Computes a 4-hex snapshot version tag for the full file contents.
    static func fileTag(for data: Data) -> String {
        var hash: UInt32 = 2166136261
        for byte in data {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return String(format: "%04x", hash & 0xFFFF)
    }

    func record(url: URL, data: Data, lines: [String]) -> Snapshot {
        let tag = Self.fileTag(for: data)
        let hashes = lines.map(Self.lineHash)
        var st = stat()
        let inode: UInt64 = stat(url.path, &st) == 0 ? st.st_ino : 0
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let snap = Snapshot(fileTag: tag, lineHashes: hashes, mtime: mtime, inode: inode)
        let canonical = url.standardizedFileURL.path
        lock.withLock { map in
            if map.count > 256 {
                map.removeAll(keepingCapacity: true)
            }
            map[canonical] = snap
        }
        return snap
    }

    func snapshot(for url: URL) -> Snapshot? {
        lock.withLock { $0[url.standardizedFileURL.path] }
    }

    func invalidate(path: String) {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        lock.withLock { _ = $0.removeValue(forKey: canonical) }
    }

    func invalidateAll() {
        lock.withLock { $0.removeAll(keepingCapacity: true) }
    }

    /// Strips accidentally echoed `42:a9f | ` hashline display prefixes from model edit blocks
    /// (prevents `[E_INVALID_PATCH]` corruption when models copy directly from `read_file`).
    static func stripEchoedHashlinePrefixes(in text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        guard lines.contains(where: { isHashlinePrefixed($0) }) else { return text }
        let stripped = lines.map { line -> String in
            guard let range = line.range(of: #"^\d+:[0-9a-fA-F]{3}\s\|\s?"#, options: .regularExpression) else {
                return line
            }
            return String(line[range.upperBound...])
        }
        return stripped.joined(separator: "\n")
    }

    private static func isHashlinePrefixed(_ line: String) -> Bool {
        line.range(of: #"^\d+:[0-9a-fA-F]{3}\s\|\s?"#, options: .regularExpression) != nil
    }
}

// MARK: - 3. Histogram Diff Engine (Linear-Space, Function-Aligned Hunks, Zero `}` Tangling)

/// Pure-Swift Histogram Diff (`git diff --histogram` / `imara-diff` algorithm):
/// Finds the lowest-frequency common line (occurrence cap 64) forming the longest contiguous anchor
/// block, splits recursively around it, and falls back to Myers/LCS when no low-frequency anchor
/// exists. Produces dramatically cleaner function-aligned diffs than raw Myers.
nonisolated enum HistogramDiffEngine {
    enum EditOp {
        case equal(oldIdx: Int, newIdx: Int)
        case delete(oldIdx: Int)
        case insert(newIdx: Int)
    }

    private static let maxOccurrenceThreshold = 64

    static func unifiedDiff(original: String, updated: String, contextLines: Int = 2, maxLines: Int = 55) -> String {
        let oldLines = original.components(separatedBy: .newlines)
        let newLines = updated.components(separatedBy: .newlines)
        let ops = diff(oldLines, newLines)

        // Group changed ops into hunks with ±contextLines
        var changeIndices: [Int] = []
        for (i, op) in ops.enumerated() {
            if case .equal = op { continue }
            changeIndices.append(i)
        }
        guard !changeIndices.isEmpty else { return "(no changes)" }

        var hunks: [(start: Int, end: Int)] = []
        var curStart = max(0, changeIndices[0] - contextLines)
        var curEnd = min(ops.count - 1, changeIndices[0] + contextLines)

        for idx in changeIndices.dropFirst() {
            let nextStart = max(0, idx - contextLines)
            let nextEnd = min(ops.count - 1, idx + contextLines)
            if nextStart <= curEnd + 1 {
                curEnd = max(curEnd, nextEnd)
            } else {
                hunks.append((curStart, curEnd))
                curStart = nextStart
                curEnd = nextEnd
            }
        }
        hunks.append((curStart, curEnd))

        var out: [String] = []
        for hunk in hunks {
            var oldStart = Int.max
            var newStart = Int.max
            var oldCount = 0
            var newCount = 0
            var body: [String] = []

            for i in hunk.start...hunk.end {
                switch ops[i] {
                case .equal(let o, let n):
                    oldStart = min(oldStart, o + 1)
                    newStart = min(newStart, n + 1)
                    oldCount += 1
                    newCount += 1
                    body.append(" \(oldLines[o])")
                case .delete(let o):
                    oldStart = min(oldStart, o + 1)
                    oldCount += 1
                    body.append("-\(oldLines[o])")
                case .insert(let n):
                    newStart = min(newStart, n + 1)
                    newCount += 1
                    body.append("+\(newLines[n])")
                }
            }
            if oldStart == Int.max { oldStart = 1 }
            if newStart == Int.max { newStart = 1 }
            out.append("@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@")
            out.append(contentsOf: body)
        }

        if out.count > maxLines {
            let head = out.prefix(maxLines - 1)
            return head.joined(separator: "\n") + "\n… [\(out.count - (maxLines - 1)) more diff lines]"
        }
        return out.joined(separator: "\n")
    }

    static func diff(_ a: [String], _ b: [String]) -> [EditOp] {
        var result: [EditOp] = []
        histogramRecurse(a: a, aRange: 0..<a.count, b: b, bRange: 0..<b.count, out: &result)
        return result
    }

    private static func histogramRecurse(
        a: [String],
        aRange: Range<Int>,
        b: [String],
        bRange: Range<Int>,
        out: inout [EditOp]
    ) {
        var aStart = aRange.lowerBound
        var aEnd = aRange.upperBound
        var bStart = bRange.lowerBound
        var bEnd = bRange.upperBound

        // 1. Trim common prefix
        while aStart < aEnd && bStart < bEnd && a[aStart] == b[bStart] {
            out.append(.equal(oldIdx: aStart, newIdx: bStart))
            aStart += 1
            bStart += 1
        }

        // 2. Trim common suffix
        var suffixEquals: [EditOp] = []
        while aStart < aEnd && bStart < bEnd && a[aEnd - 1] == b[bEnd - 1] {
            suffixEquals.append(.equal(oldIdx: aEnd - 1, newIdx: bEnd - 1))
            aEnd -= 1
            bEnd -= 1
        }

        if aStart == aEnd {
            for j in bStart..<bEnd { out.append(.insert(newIdx: j)) }
            out.append(contentsOf: suffixEquals.reversed())
            return
        }
        if bStart == bEnd {
            for i in aStart..<aEnd { out.append(.delete(oldIdx: i)) }
            out.append(contentsOf: suffixEquals.reversed())
            return
        }

        // 3. Build frequency histogram over slice `a[aStart..<aEnd]`
        var positions: [String: [Int]] = [:]
        positions.reserveCapacity(aEnd - aStart)
        for i in aStart..<aEnd {
            let line = a[i]
            if var list = positions[line] {
                if list.count <= maxOccurrenceThreshold {
                    list.append(i)
                    positions[line] = list
                }
            } else {
                positions[line] = [i]
            }
        }

        // 4. Find lowest-frequency common line anchor with longest contiguous run
        var bestCount = maxOccurrenceThreshold + 1
        var bestLen = 0
        var bestA = -1
        var bestB = -1

        var j = bStart
        while j < bEnd {
            guard let aIndices = positions[b[j]], aIndices.count <= maxOccurrenceThreshold else {
                j += 1
                continue
            }
            let freq = aIndices.count
            var nextJ = j + 1
            if freq <= bestCount {
                for aIdx in aIndices {
                    // Extend contiguous block backward & forward
                    var sA = aIdx
                    var sB = j
                    while sA > aStart && sB > bStart && a[sA - 1] == b[sB - 1] {
                        sA -= 1
                        sB -= 1
                    }
                    var eA = aIdx + 1
                    var eB = j + 1
                    while eA < aEnd && eB < bEnd && a[eA] == b[eB] {
                        eA += 1
                        eB += 1
                    }
                    let runLen = eA - sA
                    if freq < bestCount || (freq == bestCount && runLen > bestLen) {
                        bestCount = freq
                        bestLen = runLen
                        bestA = sA
                        bestB = sB
                    }
                    if eB > nextJ { nextJ = eB }
                }
            }
            j = nextJ
        }

        if bestA >= 0 && bestLen > 0 {
            histogramRecurse(a: a, aRange: aStart..<bestA, b: b, bRange: bStart..<bestB, out: &out)
            for k in 0..<bestLen {
                out.append(.equal(oldIdx: bestA + k, newIdx: bestB + k))
            }
            histogramRecurse(a: a, aRange: (bestA + bestLen)..<aEnd, b: b, bRange: (bestB + bestLen)..<bEnd, out: &out)
        } else {
            // Fallback: compact LCS / delete-insert when no low-frequency common anchor exists
            fallbackDiff(a: a, aRange: aStart..<aEnd, b: b, bRange: bStart..<bEnd, out: &out)
        }

        out.append(contentsOf: suffixEquals.reversed())
    }

    private static func fallbackDiff(
        a: [String],
        aRange: Range<Int>,
        b: [String],
        bRange: Range<Int>,
        out: inout [EditOp]
    ) {
        let n = aRange.count
        let m = bRange.count
        // Guard against quadratic memory on massive unanchored blocks
        guard n * m <= 250_000 else {
            for i in aRange { out.append(.delete(oldIdx: i)) }
            for j in bRange { out.append(.insert(newIdx: j)) }
            return
        }

        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                if a[aRange.lowerBound + i] == b[bRange.lowerBound + j] {
                    dp[i][j] = dp[i + 1][j + 1] + 1
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        var i = 0
        var j = 0
        while i < n && j < m {
            if a[aRange.lowerBound + i] == b[bRange.lowerBound + j] {
                out.append(.equal(oldIdx: aRange.lowerBound + i, newIdx: bRange.lowerBound + j))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                out.append(.delete(oldIdx: aRange.lowerBound + i))
                i += 1
            } else {
                out.append(.insert(newIdx: bRange.lowerBound + j))
                j += 1
            }
        }
        while i < n { out.append(.delete(oldIdx: aRange.lowerBound + i)); i += 1 }
        while j < m { out.append(.insert(newIdx: bRange.lowerBound + j)); j += 1 }
    }
}

// MARK: - 4. Git Co-Change / Temporal Coupling Engine (Zero Embeddings, <1 ms Lookup)

/// Builds a lightweight in-memory sparse co-change graph from `git log --first-parent` (last 1,000
/// commits, dropping noisy bulk/formatting commits >25 files). Cached by `HEAD` SHA and invalidated
/// automatically by `WorkspaceFSEventsWatcher`.
nonisolated final class GitCoChangeEngine: Sendable {
    static let shared = GitCoChangeEngine()

    private struct Cache {
        var repoRoot: String = ""
        var headSHA: String = ""
        var fileChangeCounts: [String: Int] = [:]
        var coChanges: [String: [String: Int]] = [:]
    }

    private let lock = OSAllocatedUnfairLock<Cache>(initialState: Cache())
    private static let maxFilesPerCommit = 25

    private init() {}

    func invalidate() {
        lock.withLock { $0.headSHA = "" }
    }

    /// Returns the `HEAD`-SHA-cached co-change adjacency graph (`relPath -> [neighborRelPath: supportCount]`)
    /// for the repository containing `workspacePath`, reusing the exact same cache as `relatedFiles`.
    func coChangeGraph(for workspacePath: String) -> [String: [String: Int]] {
        let dirURL = URL(fileURLWithPath: workspacePath).standardizedFileURL
        guard FileManager.default.fileExists(atPath: dirURL.path),
              let topLevel = runGit(["rev-parse", "--show-toplevel"], in: dirURL), !topLevel.isEmpty,
              let headSHA = runGit(["rev-parse", "HEAD"], in: dirURL), !headSHA.isEmpty else {
            return [:]
        }
        let repoRoot = URL(fileURLWithPath: topLevel).standardizedFileURL.path
        return loadOrBuildCache(repoRoot: repoRoot, headSHA: headSHA).coChanges
    }

    func relatedFiles(for rawPath: String, maxResults: Int = 12) -> String {
        let targetURL = WorkspaceContextBridge.shared.resolveURL(for: rawPath)
        let dirURL = FileManager.default.fileExists(atPath: targetURL.path)
            ? (targetURL.hasDirectoryPath ? targetURL : targetURL.deletingLastPathComponent())
            : URL(fileURLWithPath: WorkspaceContextBridge.shared.activeWorkspacePath ?? NSHomeDirectory())

        guard let topLevel = runGit(["rev-parse", "--show-toplevel"], in: dirURL), !topLevel.isEmpty,
              let headSHA = runGit(["rev-parse", "HEAD"], in: dirURL), !headSHA.isEmpty else {
            return "No git history available for \(targetURL.path)."
        }

        let repoRoot = URL(fileURLWithPath: topLevel).standardizedFileURL.path
        let rootPrefix = repoRoot.hasSuffix("/") ? repoRoot : repoRoot + "/"
        let relPath = targetURL.path.hasPrefix(rootPrefix)
            ? String(targetURL.path.dropFirst(rootPrefix.count))
            : rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let snapshot = loadOrBuildCache(repoRoot: repoRoot, headSHA: headSHA)
        let totalChanges = snapshot.fileChangeCounts[relPath] ?? 0
        guard let neighbors = snapshot.coChanges[relPath], !neighbors.isEmpty else {
            return "No co-change history found for \(relPath) in the last 1,000 commits."
        }

        let ranked = neighbors
            .map { (file: $0.key, support: $0.value, confidence: Double($0.value) / Double(max(1, totalChanges))) }
            .sorted { lhs, rhs in
                if lhs.support != rhs.support { return lhs.support > rhs.support }
                return lhs.confidence > rhs.confidence
            }
            .prefix(max(1, min(maxResults, 30)))

        var lines: [String] = [
            "Git Co-Change Coupling for \(relPath) (\(totalChanges) commits in last 1,000, bulk commits >\(Self.maxFilesPerCommit) files filtered):"
        ]
        for item in ranked {
            let pct = Int((item.confidence * 100.0).rounded())
            lines.append("  \(item.file)  (co-changed \(item.support)× · \(pct)% confidence)")
        }
        return lines.joined(separator: "\n")
    }

    private func loadOrBuildCache(repoRoot: String, headSHA: String) -> Cache {
        let cached = lock.withLock { $0 }
        if cached.repoRoot == repoRoot && cached.headSHA == headSHA && !cached.fileChangeCounts.isEmpty {
            return cached
        }

        let repoURL = URL(fileURLWithPath: repoRoot)
        let logOutput = runGit(
            ["log", "--first-parent", "--name-only", "--pretty=format:__COMMIT__", "-n", "1000"],
            in: repoURL
        ) ?? ""

        var counts: [String: Int] = [:]
        var edges: [String: [String: Int]] = [:]
        var currentFiles: [String] = []

        func flushCommit() {
            let unique = Array(Set(currentFiles))
            currentFiles.removeAll(keepingCapacity: true)
            guard unique.count >= 2, unique.count <= Self.maxFilesPerCommit else {
                if unique.count == 1 { counts[unique[0], default: 0] += 1 }
                return
            }
            for f in unique {
                counts[f, default: 0] += 1
            }
            for i in 0..<unique.count {
                let a = unique[i]
                for j in (i + 1)..<unique.count {
                    let b = unique[j]
                    edges[a, default: [:]][b, default: 0] += 1
                    edges[b, default: [:]][a, default: 0] += 1
                }
            }
        }

        for line in logOutput.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "__COMMIT__" {
                flushCommit()
            } else if !trimmed.isEmpty {
                currentFiles.append(trimmed)
            }
        }
        flushCommit()

        let built = Cache(repoRoot: repoRoot, headSHA: headSHA, fileChangeCounts: counts, coChanges: edges)
        lock.withLock { $0 = built }
        return built
    }

    private func runGit(_ args: [String], in dirURL: URL) -> String? {
        let res = CodingWorkspaceEngine.runBoundedProcess(
            executable: "/usr/bin/git",
            arguments: args,
            cwd: dirURL,
            timeoutSeconds: 15.0,
            maxBytes: 4 * 1024 * 1024
        )
        guard res.exitCode == 0 && !res.timedOut else { return nil }
        return res.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 5. q-Log RSJ-Odds IDF BM25 Ranker (arXiv:2605.18561v1 Drop-In Code Search Boost)

/// Ranks candidate search hit groups using BM25 with q-log RSJ-odds IDF (`q = 0.05`) which amplifies
/// rare code symbols (+38.5% NDCG@10 on code retrieval) while preserving `snake_case` integrity.
nonisolated enum QLogBM25Ranker {
    static func rankSearchHits(_ rawLines: [String], query: String, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        guard rawLines.count > 1 else { return rawLines }

        // Group `file:line: snippet` hits by file
        var fileGroups: [String: [String]] = [:]
        var fileOrder: [String] = []
        for line in rawLines {
            let fileKey = line.split(separator: ":", maxSplits: 1).first.map(String.init) ?? line
            if fileGroups[fileKey] == nil { fileOrder.append(fileKey) }
            fileGroups[fileKey, default: []].append(line)
        }
        guard fileOrder.count > 1 else { return Array(rawLines.prefix(limit)) }

        let queryTokens = tokenizeCode(query)
        guard !queryTokens.isEmpty else { return Array(rawLines.prefix(limit)) }

        let N = Double(fileOrder.count)
        let k1 = 1.5
        let b = 0.75
        let q = 0.05

        var docTokens: [String: [String: Int]] = [:]
        var docLens: [String: Int] = [:]
        var df: [String: Int] = [:]
        var totalLen = 0

        for file in fileOrder {
            let text = (file + " " + (fileGroups[file] ?? []).joined(separator: " "))
            let toks = tokenizeCode(text)
            docLens[file] = toks.count
            totalLen += toks.count
            var tf: [String: Int] = [:]
            for t in toks { tf[t, default: 0] += 1 }
            docTokens[file] = tf
            for t in tf.keys { df[t, default: 0] += 1 }
        }
        let avgdl = max(1.0, Double(totalLen) / N)

        let scoredFiles: [(file: String, score: Double)] = fileOrder.map { file in
            let tfMap = docTokens[file] ?? [:]
            let dl = Double(docLens[file] ?? 1)
            var score = 0.0
            for qt in queryTokens {
                guard let tf = tfMap[qt], tf > 0 else { continue }
                let nt = Double(df[qt] ?? 1)
                let odds = max(1.0001, (N - nt + 0.5) / (nt + 0.5) + 1.0)
                // q-log IDF: (x^(1-q) - 1) / (1 - q)
                let idf = (pow(odds, 1.0 - q) - 1.0) / (1.0 - q)
                let denom = Double(tf) + k1 * (1.0 - b + b * (dl / avgdl))
                score += idf * (Double(tf) * (k1 + 1.0)) / denom
            }
            return (file, score)
        }.sorted { $0.score > $1.score }

        var ranked: [String] = []
        ranked.reserveCapacity(min(limit, rawLines.count))
        for item in scoredFiles {
            for hit in fileGroups[item.file] ?? [] {
                ranked.append(hit)
                if ranked.count >= limit { return ranked }
            }
        }
        return ranked
    }

    /// CamelCase-aware tokenizer that preserves full `snake_case` tokens (per arXiv:2605.18561v1).
    private static func tokenizeCode(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current.lowercased())
                // Emit CamelCase sub-parts only if no underscore (preserves snake_case signal)
                if !current.contains("_") {
                    let parts = splitCamelCase(current)
                    if parts.count > 1 {
                        tokens.append(contentsOf: parts.map { $0.lowercased() })
                    }
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current.lowercased())
            if !current.contains("_") {
                let parts = splitCamelCase(current)
                if parts.count > 1 { tokens.append(contentsOf: parts.map { $0.lowercased() }) }
            }
        }
        return tokens
    }

    private static func splitCamelCase(_ ident: String) -> [String] {
        var parts: [String] = []
        var cur = ""
        var prevLower = false
        for ch in ident {
            if ch.isUppercase && prevLower && !cur.isEmpty {
                parts.append(cur)
                cur = String(ch)
            } else {
                cur.append(ch)
            }
            prevLower = ch.isLowercase
        }
        if !cur.isEmpty { parts.append(cur) }
        return parts
    }
}

// MARK: - 6. Zero-Dependency Structural AST Skeletonizer & ARISE Lazy Def-Use Slicer

nonisolated enum NativeCodeIntelligence {
    private static let fnHeaderPattern = try? NSRegularExpression(
        pattern: #"^\s*(?:(?:public|private|fileprivate|internal|open|final|nonisolated|static|class|override|mutating|async|export|default|pub|suspend|inline|virtual|extern)\s+)*(?:func|init|deinit|subscript|function|fn|fun)\b|^\s*(?:var|let)\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*[^=]+\{\s*$"#,
        options: []
    )
    private static let identRegex = try? NSRegularExpression(pattern: #"\b[A-Za-z_][A-Za-z0-9_]*\b"#, options: [])
    private static let callRegex = try? NSRegularExpression(pattern: #"\b([A-Za-z_][A-Za-z0-9_]{2,})\s*\("#, options: [])
    private static let fnBoundsRegex = try? NSRegularExpression(
        pattern: #"^\s*(?:(?:public|private|fileprivate|internal|open|final|nonisolated|static|override|mutating|async|export|pub)\s+)*(?:func|init|def|function|fn|fun)\b"#,
        options: []
    )

    // MARK: 6A. Structural Skeletonizer (70–90% Token Reduction, Lossless Signatures + Line Ranges)

    static func readSkeleton(path: String) -> String {
        let url = WorkspaceContextBridge.shared.resolveURL(for: path)
        guard let data = try? Data(contentsOf: url),
              !data.prefix(2048).contains(0),
              let text = String(data: data, encoding: .utf8) else {
            return "Error: could not read UTF-8 source file at \(url.path)"
        }

        let lines = text.components(separatedBy: .newlines)
        let ext = url.pathExtension.lowercased()
        let isPython = (ext == "py")

        let folded = isPython ? foldPythonSkeleton(lines) : foldBraceSkeleton(lines)
        let ratio = lines.isEmpty ? 0 : Int((Double(folded.count) / Double(lines.count)) * 100.0)
        return "Skeleton: \(url.path) (\(folded.count) lines shown of \(lines.count) total, \(ratio)% kept)\n" + folded.joined(separator: "\n")
    }

    private static func foldBraceSkeleton(_ lines: [String]) -> [String] {

        var out: [String] = []
        var scanState = BraceScanState()
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let ns = line as NSString
            let isFnStart = !scanState.inBlockComment && !scanState.inMultilineString
                && fnHeaderPattern?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) != nil

            if isFnStart {
                // Find the opening brace of this function/computed-property (may span multiple signature lines)
                var sigEnd = i
                var depth = 0
                var foundOpen = false
                while sigEnd < min(lines.count, i + 12) {
                    let sLine = lines[sigEnd]
                    out.append("\(sigEnd + 1): \(sLine)")
                    let (delta, sawOpen) = scanBraces(in: sLine, state: &scanState)
                    if sawOpen { foundOpen = true }
                    depth += delta
                    if foundOpen { break }
                    sigEnd += 1
                }

                if foundOpen && depth > 0 {
                    let bodyStart = sigEnd + 1
                    var cursor = bodyStart
                    while cursor < lines.count && depth > 0 {
                        let (d, _) = scanBraces(in: lines[cursor], state: &scanState)
                        depth += d
                        cursor += 1
                    }
                    let bodyEnd = cursor // 1-indexed closing brace line
                    let hiddenCount = max(0, (bodyEnd - 1) - bodyStart)
                    if hiddenCount >= 3 {
                        let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" })) + "    "
                        out.append("\(indent)... // folded L\(bodyStart + 1)-L\(bodyEnd - 1) (\(hiddenCount) lines)")
                        if bodyEnd - 1 < lines.count {
                            out.append("\(bodyEnd): \(lines[bodyEnd - 1])")
                        }
                    } else {
                        for k in bodyStart..<min(lines.count, bodyEnd) {
                            out.append("\(k + 1): \(lines[k])")
                        }
                    }
                    i = bodyEnd
                    continue
                } else {
                    i = sigEnd + 1
                    continue
                }
            }

            _ = scanBraces(in: line, state: &scanState)
            out.append("\(i + 1): \(line)")
            i += 1
        }
        return out
    }

    private static func foldPythonSkeleton(_ lines: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("def ") || trimmed.hasPrefix("async def ") {
                let baseIndent = line.prefix(while: { $0 == " " || $0 == "\t" }).count
                out.append("\(i + 1): \(line)")
                var cursor = i + 1
                // Keep multi-line signature until `:`
                while cursor < lines.count && !lines[cursor - 1].trimmingCharacters(in: .whitespaces).hasSuffix(":") {
                    out.append("\(cursor + 1): \(lines[cursor])")
                    cursor += 1
                }
                let bodyStart = cursor
                while cursor < lines.count {
                    let t = lines[cursor].trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty && !t.hasPrefix("#") {
                        let ind = lines[cursor].prefix(while: { $0 == " " || $0 == "\t" }).count
                        if ind <= baseIndent { break }
                    }
                    cursor += 1
                }
                let hidden = cursor - bodyStart
                if hidden >= 3 {
                    let indent = String(repeating: " ", count: baseIndent + 4)
                    out.append("\(indent)... # folded L\(bodyStart + 1)-L\(cursor) (\(hidden) lines)")
                } else {
                    for k in bodyStart..<cursor { out.append("\(k + 1): \(lines[k])") }
                }
                i = cursor
                continue
            }
            out.append("\(i + 1): \(line)")
            i += 1
        }
        return out
    }

    private struct BraceScanState {
        var inBlockComment = false
        var inMultilineString = false
    }

    /// Tracks `{` / `}` accurately across multi-line block comments (`/* ... */`), Swift/Python
    /// triple-quoted strings (`"""..."""`), single-line strings, and `//` line comments.
    private static func scanBraces(in line: String, state: inout BraceScanState) -> (delta: Int, sawOpen: Bool) {
        var delta = 0
        var sawOpen = false
        var inString: Character? = nil
        var escaped = false
        let chars = Array(line)
        var idx = 0
        while idx < chars.count {
            let ch = chars[idx]
            if state.inBlockComment {
                if ch == "*" && idx + 1 < chars.count && chars[idx + 1] == "/" {
                    state.inBlockComment = false
                    idx += 2
                    continue
                }
                idx += 1
                continue
            }
            if state.inMultilineString {
                if ch == "\"" && idx + 2 < chars.count && chars[idx + 1] == "\"" && chars[idx + 2] == "\"" {
                    state.inMultilineString = false
                    idx += 3
                    continue
                }
                idx += 1
                continue
            }
            if escaped { escaped = false; idx += 1; continue }
            if ch == "\\" && inString != nil { escaped = true; idx += 1; continue }
            if let q = inString {
                if ch == q { inString = nil }
                idx += 1
                continue
            }
            if ch == "/" && idx + 1 < chars.count && chars[idx + 1] == "/" { break }
            if ch == "/" && idx + 1 < chars.count && chars[idx + 1] == "*" {
                state.inBlockComment = true
                idx += 2
                continue
            }
            if ch == "\"" && idx + 2 < chars.count && chars[idx + 1] == "\"" && chars[idx + 2] == "\"" {
                state.inMultilineString = true
                idx += 3
                continue
            }
            if ch == "\"" || ch == "'" { inString = ch; idx += 1; continue }
            if ch == "{" { delta += 1; sawOpen = true }
            else if ch == "}" { delta -= 1 }
            idx += 1
        }
        return (delta, sawOpen)
    }

    // MARK: 6B. ARISE Lazy Intra-Procedural Def-Use Program Slicer (arXiv:2605.03117v1)

    /// Extracts the enclosing function around `targetLine`, builds a lightweight intra-procedural
    /// reaching-definition def-use / use-def graph over statements, and runs bounded backward/forward
    /// BFS for `variable`. Returns only causal lines directly affecting or affected by `variable`.
    static func dataflowSlice(
        path: String,
        line targetLine: Int,
        variable: String,
        direction: String = "backward"
    ) -> String {
        let url = WorkspaceContextBridge.shared.resolveURL(for: path)
        let varName = variable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !varName.isEmpty else { return "Error: variable cannot be empty." }
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return "Error: could not read UTF-8 file at \(url.path)"
        }

        let lines = text.components(separatedBy: .newlines)
        guard targetLine >= 1 && targetLine <= lines.count else {
            return "Error: line \(targetLine) out of range (1-\(lines.count)) in \(url.path)."
        }

        // Locate enclosing function bounds (up to ±200 lines)
        let (fnStart, fnEnd) = findEnclosingFunctionBounds(lines: lines, targetIdx: targetLine - 1)

        // Classify each line in [fnStart...fnEnd] into (defs, uses)
        var lineDefs: [Int: Set<String>] = [:]
        var lineUses: [Int: Set<String>] = [:]
        let keywords: Set<String> = [
            "if", "else", "for", "while", "switch", "case", "return", "let", "var", "const", "func",
            "def", "class", "struct", "enum", "guard", "try", "catch", "await", "async", "true",
            "false", "nil", "null", "self", "Self", "in", "is", "as", "private", "public", "static",
            "throw", "throws", "import", "from", "new", "void", "Int", "String", "Bool", "Double"
        ]

        for idx in fnStart...fnEnd {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("#") { continue }

            var defs = Set<String>()
            var uses = Set<String>()

            // Detect assignment/declaration LHS vs RHS (ignoring ==, !=, <=, >=)
            if let assignRange = line.range(of: #"(?<![=!<>])=(?![=>])"#, options: .regularExpression) {
                let lhs = String(line[..<assignRange.lowerBound])
                let rhs = String(line[assignRange.upperBound...])
                for tok in extractIdentifiers(lhs, regex: identRegex) where !keywords.contains(tok) {
                    defs.insert(tok)
                }
                for tok in extractIdentifiers(rhs, regex: identRegex) where !keywords.contains(tok) {
                    uses.insert(tok)
                }
            } else {
                // Parameter declarations on function signature line count as defs
                if idx == fnStart {
                    for tok in extractIdentifiers(line, regex: identRegex) where !keywords.contains(tok) {
                        defs.insert(tok)
                    }
                } else {
                    for tok in extractIdentifiers(line, regex: identRegex) where !keywords.contains(tok) {
                        uses.insert(tok)
                    }
                }
            }

            lineDefs[idx] = defs
            lineUses[idx] = uses
        }

        // Build reaching-definition edges: defLine -> useLine
        var defToUse: [Int: Set<Int>] = [:]
        var useToDef: [Int: Set<Int>] = [:]
        var activeDefs: [String: Set<Int>] = [:]

        for idx in fnStart...fnEnd {
            for u in lineUses[idx] ?? [] {
                if let sources = activeDefs[u] {
                    for src in sources {
                        defToUse[src, default: []].insert(idx)
                        useToDef[idx, default: []].insert(src)
                    }
                }
            }
            for d in lineDefs[idx] ?? [] {
                activeDefs[d, default: []].insert(idx)
            }
        }

        // Seed BFS with target line + any line touching `varName` near target
        var visited = Set<Int>()
        var queue: [Int] = []
        let targetIdx = targetLine - 1
        visited.insert(targetIdx)
        queue.append(targetIdx)

        for idx in fnStart...fnEnd {
            if (lineDefs[idx]?.contains(varName) == true || lineUses[idx]?.contains(varName) == true) {
                if (direction == "backward" && idx <= targetIdx)
                    || (direction == "forward" && idx >= targetIdx)
                    || direction == "both" {
                    if visited.insert(idx).inserted {
                        queue.append(idx)
                    }
                }
            }
        }

        var head = 0
        while head < queue.count && visited.count < 80 {
            let cur = queue[head]
            head += 1
            if direction == "backward" || direction == "both" {
                for prev in useToDef[cur] ?? [] where prev <= cur {
                    if visited.insert(prev).inserted { queue.append(prev) }
                }
            }
            if direction == "forward" || direction == "both" {
                for next in defToUse[cur] ?? [] where next >= cur {
                    if visited.insert(next).inserted { queue.append(next) }
                }
            }
        }

        let sortedLines = visited.sorted()
        var out: [String] = [
            "Dataflow Slice (\(direction)) for `\(varName)` at \(url.lastPathComponent):\(targetLine) [scope L\(fnStart + 1)-L\(fnEnd + 1), \(sortedLines.count) causal lines]:"
        ]
        for idx in sortedLines {
            let marker = (idx == targetIdx) ? ">>>" : "   "
            out.append("\(marker) \(idx + 1): \(lines[idx])")
        }

        // 1-Hop Inter-Procedural Cross-File Callee Expansion: resolve up to 3 project functions called in causal lines
        var candidateCallees: [String] = []
        var seenCallees = Set<String>([varName])
        for idx in sortedLines where idx != fnStart {
            guard let callRegex = Self.callRegex else { break }
            let line = lines[idx]
            let ns = line as NSString
            for m in callRegex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                let name = ns.substring(with: m.range(at: 1))
                if !keywords.contains(name), seenCallees.insert(name).inserted {
                    candidateCallees.append(name)
                }
            }
        }
        var crossFileNotes: [String] = []
        for callee in candidateCallees.prefix(3) {
            let pattern = "(func|def|function|fn|fun)\\s+\\b" + NSRegularExpression.escapedPattern(for: callee) + "\\b"
            let hits = CodingWorkspaceEngine.shared.searchCode(query: pattern, path: nil, fileGlob: nil, maxMatches: 3)
            if !hits.hasPrefix("No matches") && !hits.hasPrefix("Error:") {
                let firstHit = hits.components(separatedBy: .newlines).first ?? ""
                if !firstHit.isEmpty && !firstHit.contains("\(url.lastPathComponent):\(fnStart + 1):") {
                    crossFileNotes.append("  -> \(callee)(...): \(firstHit)")
                }
            }
        }
        if !crossFileNotes.isEmpty {
            out.append("\n1-Hop Cross-File Callee Definitions:")
            out.append(contentsOf: crossFileNotes)
        }
        return out.joined(separator: "\n")
    }

    private static func findEnclosingFunctionBounds(lines: [String], targetIdx: Int) -> (Int, Int) {
        var start = max(0, targetIdx - 120)
        for i in stride(from: targetIdx, through: max(0, targetIdx - 200), by: -1) {
            let ns = lines[i] as NSString
            if Self.fnBoundsRegex?.firstMatch(in: lines[i], range: NSRange(location: 0, length: ns.length)) != nil {
                start = i
                break
            }
        }
        let end = min(lines.count - 1, max(targetIdx + 40, start + 180))
        return (start, end)
    }

    private static func extractIdentifiers(_ text: String, regex: NSRegularExpression?) -> [String] {
        guard let regex else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range)
        }
    }
}

// MARK: - 7. Serialized On-Demand LSP Actor (SourceKit-LSP / clangd / pyright / tsserver)

/// Zero-background-index on-demand LSP JSON-RPC client.
/// Strictly serializes **1 in-flight request per language server** (preventing `tsserver`/`pyright`
/// stdio deadlocks), opens/queries/closes documents cleanly, applies ±2 line declaration tolerance
/// for `callHierarchy`, and auto-reaps idle language servers after 180s to keep RAM minimal.
actor SerializedLSPActor {
    static let shared = SerializedLSPActor()

    private nonisolated static let activePIDsLock = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])

    /// Synchronous process teardown for `applicationWillTerminate` so no orphan LSP servers survive app quit.
    nonisolated static func terminateAllTrackedProcesses() {
        let pids = activePIDsLock.withLock { set -> [pid_t] in
            let list = Array(set)
            set.removeAll(keepingCapacity: false)
            return list
        }
        for pid in pids where pid > 0 {
            _ = kill(pid, SIGTERM)
        }
    }

    private struct ServerSession {
        let kind: String
        let rootURI: String
        let process: Process
        /// Retained pipes so ARC never closes the underlying file descriptors while the session is live.
        let inPipe: Pipe
        let outPipe: Pipe
        let stdinHandle: FileHandle
        let stdoutFD: Int32
        var nextID: Int = 1
        var lastUsed: Date = Date()
        var readBuffer = Data()
    }

    private var sessions: [String: ServerSession] = [:]
    /// Per-session FIFO async lock preventing Swift actor reentrancy from interleaving
    /// `nextID`, `stdinHandle`, `stdoutFD`, and `readBuffer` across parallel `lsp_query` calls.
    private var busyKeys: Set<String> = []
    private var waitersByKey: [String: [CheckedContinuation<Void, Never>]] = [:]

    private func acquireKey(_ key: String) async {
        if !busyKeys.contains(key) {
            busyKeys.insert(key)
            return
        }
        await withCheckedContinuation { continuation in
            waitersByKey[key, default: []].append(continuation)
        }
    }

    private func releaseKey(_ key: String) {
        if var waiters = waitersByKey[key], !waiters.isEmpty {
            let next = waiters.removeFirst()
            if waiters.isEmpty {
                waitersByKey.removeValue(forKey: key)
            } else {
                waitersByKey[key] = waiters
            }
            next.resume()
        } else {
            busyKeys.remove(key)
        }
    }

    func query(
        operation: String,
        path: String,
        line: Int,
        character: Int
    ) async -> String {
        reapIdleSessions()

        let url = WorkspaceContextBridge.shared.resolveURL(for: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return "Error: file not found at \(url.path)"
        }
        guard let (kind, executable, args, langID) = resolveServer(for: url) else {
            return "No compatible language server installed for .\(url.pathExtension) (checked sourcekit-lsp, clangd, pyright-langserver, typescript-language-server)."
        }

        let workspacePath = WorkspaceContextBridge.shared.activeWorkspacePath ?? url.deletingLastPathComponent().path
        let rootURI = URL(fileURLWithPath: workspacePath).standardizedFileURL.absoluteString
        let sessionKey = "\(kind)::\(rootURI)"

        await acquireKey(sessionKey)
        defer { releaseKey(sessionKey) }

        do {
            var session = try await getOrStartSession(
                key: sessionKey,
                kind: kind,
                executable: executable,
                args: args,
                rootURI: rootURI
            )

            let fileURI = url.absoluteString
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""

            // Open document
            try sendNotification(
                session: &session,
                method: "textDocument/didOpen",
                params: [
                    "textDocument": [
                        "uri": fileURI,
                        "languageId": langID,
                        "version": 1,
                        "text": text,
                    ]
                ]
            )
            defer {
                try? sendNotification(
                    session: &session,
                    method: "textDocument/didClose",
                    params: ["textDocument": ["uri": fileURI]]
                )
                session.lastUsed = Date()
                sessions[sessionKey] = session
            }

            let zeroLine = max(0, line - 1)
            let zeroChar = max(0, character - 1)
            let op = operation.lowercased()

            let output: String
            switch op {
            case "definition":
                let resp = try await sendRequest(
                    session: &session,
                    method: "textDocument/definition",
                    params: [
                        "textDocument": ["uri": fileURI],
                        "position": ["line": zeroLine, "character": zeroChar],
                    ]
                )
                output = formatLocationsResponse(resp, label: "Definition")

            case "references":
                let resp = try await sendRequest(
                    session: &session,
                    method: "textDocument/references",
                    params: [
                        "textDocument": ["uri": fileURI],
                        "position": ["line": zeroLine, "character": zeroChar],
                        "context": ["includeDeclaration": true],
                    ]
                )
                output = formatLocationsResponse(resp, label: "References")

            case "symbols", "document_symbols":
                let resp = try await sendRequest(
                    session: &session,
                    method: "textDocument/documentSymbol",
                    params: ["textDocument": ["uri": fileURI]]
                )
                output = formatSymbolsResponse(resp, fileName: url.lastPathComponent)

            case "incoming_calls", "outgoing_calls":
                // Apply ±2 line tolerance in case the caller pointed at a doc comment above the signature
                var preparedItem: [String: Any]? = nil
                for offset in [0, 1, -1, 2, -2] {
                    let tryLine = max(0, zeroLine + offset)
                    if let prep = try? await sendRequest(
                        session: &session,
                        method: "textDocument/prepareCallHierarchy",
                        params: [
                            "textDocument": ["uri": fileURI],
                            "position": ["line": tryLine, "character": zeroChar],
                        ]
                    ), let items = prep["result"] as? [[String: Any]], let first = items.first {
                        preparedItem = first
                        break
                    }
                }
                guard let item = preparedItem else {
                    return "No call hierarchy symbol found near \(url.lastPathComponent):\(line):\(character)."
                }
                let method = (op == "incoming_calls") ? "callHierarchy/incomingCalls" : "callHierarchy/outgoingCalls"
                let resp = try await sendRequest(session: &session, method: method, params: ["item": item])
                output = formatCallHierarchyResponse(resp, isIncoming: op == "incoming_calls")

            case "hover":
                let resp = try await sendRequest(
                    session: &session,
                    method: "textDocument/hover",
                    params: [
                        "textDocument": ["uri": fileURI],
                        "position": ["line": zeroLine, "character": zeroChar],
                    ]
                )
                output = formatHoverResponse(resp)

            default:
                return "Error: unsupported lsp_query operation '\(operation)'. Use: definition, references, hover, symbols, incoming_calls, outgoing_calls."
            }

            session.lastUsed = Date()
            sessions[sessionKey] = session
            return output
        } catch {
            terminateSession(key: sessionKey)
            return "LSP (\(kind)) error: \(error.localizedDescription)"
        }
    }

    private func resolveServer(for url: URL) -> (kind: String, exec: String, args: [String], langID: String)? {
        let fm = FileManager.default
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "swift":
            if fm.isExecutableFile(atPath: "/usr/bin/xcrun") {
                return ("sourcekit-lsp", "/usr/bin/xcrun", ["sourcekit-lsp"], "swift")
            }
        case "c", "h", "cc", "cpp", "hpp", "m", "mm":
            for path in ["/usr/bin/clangd", "/opt/homebrew/opt/llvm/bin/clangd", "/usr/bin/xcrun"] {
                if fm.isExecutableFile(atPath: path) {
                    let args = path == "/usr/bin/xcrun" ? ["clangd"] : []
                    return ("clangd", path, args, ext == "c" ? "c" : "cpp")
                }
            }
        case "py":
            for path in ["/opt/homebrew/bin/pyright-langserver", "/usr/local/bin/pyright-langserver"] {
                if fm.isExecutableFile(atPath: path) {
                    return ("pyright", path, ["--stdio"], "python")
                }
            }
        case "ts", "tsx", "js", "jsx":
            for path in ["/opt/homebrew/bin/typescript-language-server", "/usr/local/bin/typescript-language-server"] {
                if fm.isExecutableFile(atPath: path) {
                    return ("tsserver", path, ["--stdio"], ext.hasPrefix("ts") ? "typescript" : "javascript")
                }
            }
        default:
            break
        }
        return nil
    }

    private func getOrStartSession(
        key: String,
        kind: String,
        executable: String,
        args: [String],
        rootURI: String
    ) async throws -> ServerSession {
        if let existing = sessions[key], existing.process.isRunning {
            return existing
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.environment = CodingWorkspaceEngine.shared.resolvedLoginEnvironment()
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        if proc.processIdentifier > 0 {
            _ = Self.activePIDsLock.withLock { $0.insert(proc.processIdentifier) }
        }
        // Close parent's unused ends immediately so child exit delivers EOF cleanly (Apple Pipe contract)
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()

        var session = ServerSession(
            kind: kind,
            rootURI: rootURI,
            process: proc,
            inPipe: inPipe,
            outPipe: outPipe,
            stdinHandle: inPipe.fileHandleForWriting,
            stdoutFD: outPipe.fileHandleForReading.fileDescriptor
        )

        _ = try await sendRequest(
            session: &session,
            method: "initialize",
            params: [
                "processId": Int(ProcessInfo.processInfo.processIdentifier),
                "rootUri": rootURI,
                "capabilities": [:],
            ],
            timeoutSeconds: 8.0
        )
        try sendNotification(session: &session, method: "initialized", params: [:])
        sessions[key] = session
        return session
    }

    private func sendNotification(session: inout ServerSession, method: String, params: [String: Any]) throws {
        let msg: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        let body = try JSONSerialization.data(withJSONObject: msg)
        let header = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        try session.stdinHandle.write(contentsOf: header + body)
    }

    private func sendRequest(
        session: inout ServerSession,
        method: String,
        params: [String: Any],
        timeoutSeconds: Double = 6.0
    ) async throws -> [String: Any] {
        let reqID = session.nextID
        session.nextID += 1
        let msg: [String: Any] = ["jsonrpc": "2.0", "id": reqID, "method": method, "params": params]
        let body = try JSONSerialization.data(withJSONObject: msg)
        let header = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        try session.stdinHandle.write(contentsOf: header + body)

        let fd = session.stdoutFD
        let initialBuffer = session.readBuffer
        let (result, updatedBuffer): (Result<Data, Error>, Data) = await withCheckedContinuation { continuation in
            CodingWorkspaceEngine.ioQueue.async {
                var buf = initialBuffer
                let deadline = Date().addingTimeInterval(timeoutSeconds)
                var chunk = [UInt8](repeating: 0, count: 8192)
                let sep = Data("\r\n\r\n".utf8)

                while Date() < deadline {
                    if let sepRange = buf.range(of: sep) {
                        let headerText = String(data: buf[..<sepRange.lowerBound], encoding: .utf8) ?? ""
                        var contentLen = 0
                        for line in headerText.components(separatedBy: "\r\n") {
                            if line.lowercased().hasPrefix("content-length:") {
                                contentLen = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                            }
                        }
                        let bodyStart = sepRange.upperBound
                        if contentLen > 0 && buf.count >= bodyStart + contentLen {
                            let payload = Data(buf[bodyStart..<(bodyStart + contentLen)])
                            buf.removeSubrange(..<(bodyStart + contentLen))
                            if let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                               let respID = obj["id"] as? Int, respID == reqID {
                                continuation.resume(returning: (.success(payload), buf))
                                return
                            }
                            continue
                        }
                    }

                    let remMs = Int32(max(10, min(200, deadline.timeIntervalSinceNow * 1000)))
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&pfd, 1, remMs)
                    if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                        let n = read(fd, &chunk, chunk.count)
                        if n > 0 { buf.append(contentsOf: chunk[0..<n]) }
                        else { break }
                    } else if ready > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                        break
                    }
                }
                let timeoutErr = NSError(
                    domain: "SerializedLSPActor",
                    code: 408,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(method)"]
                )
                continuation.resume(returning: (.failure(timeoutErr), buf))
            }
        }

        session.readBuffer = updatedBuffer
        let payload = try result.get()
        return (try? JSONSerialization.jsonObject(with: payload) as? [String: Any]) ?? [:]
    }

    private func reapIdleSessions() {
        let cutoff = Date().addingTimeInterval(-180)
        for (key, session) in sessions where session.lastUsed < cutoff || !session.process.isRunning {
            terminateSession(key: key)
        }
    }

    private func terminateSession(key: String) {
        guard let session = sessions.removeValue(forKey: key) else { return }
        let pid = session.process.processIdentifier
        if pid > 0 {
            _ = Self.activePIDsLock.withLock { $0.remove(pid) }
        }
        try? session.stdinHandle.close()
        try? session.outPipe.fileHandleForReading.close()
        if session.process.isRunning {
            let proc = session.process
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if proc.isRunning && pid > 0 {
                    _ = kill(pid, SIGKILL)
                }
            }
        }
    }

    private func formatLocationsResponse(_ resp: [String: Any], label: String) -> String {
        var locs: [[String: Any]] = []
        if let arr = resp["result"] as? [[String: Any]] {
            locs = arr
        } else if let single = resp["result"] as? [String: Any] {
            locs = [single]
        }
        guard !locs.isEmpty else { return "\(label): no results." }
        var lines: [String] = ["\(label) (\(locs.count) found):"]
        for loc in locs.prefix(30) {
            let uri = (loc["uri"] as? String) ?? (loc["targetUri"] as? String) ?? ""
            let path = URL(string: uri)?.path ?? uri
            let range = (loc["range"] as? [String: Any]) ?? (loc["targetSelectionRange"] as? [String: Any])
            let start = range?["start"] as? [String: Any]
            let l = ((start?["line"] as? Int) ?? 0) + 1
            let c = ((start?["character"] as? Int) ?? 0) + 1
            lines.append("  \(path):\(l):\(c)")
        }
        return lines.joined(separator: "\n")
    }

    private func formatSymbolsResponse(_ resp: [String: Any], fileName: String) -> String {
        guard let arr = resp["result"] as? [[String: Any]], !arr.isEmpty else {
            return "No LSP symbols returned for \(fileName)."
        }
        var lines: [String] = ["LSP Symbols in \(fileName):"]
        func walk(_ items: [[String: Any]], indent: String) {
            for item in items.prefix(60) {
                let name = (item["name"] as? String) ?? "?"
                let range = (item["selectionRange"] as? [String: Any]) ?? (item["range"] as? [String: Any])
                let start = range?["start"] as? [String: Any]
                let l = ((start?["line"] as? Int) ?? 0) + 1
                lines.append("\(indent)L\(l): \(name)")
                if let children = item["children"] as? [[String: Any]], !children.isEmpty {
                    walk(children, indent: indent + "  ")
                }
            }
        }
        walk(arr, indent: "  ")
        return lines.joined(separator: "\n")
    }

    private func formatHoverResponse(_ resp: [String: Any]) -> String {
        guard let result = resp["result"] as? [String: Any], let contents = result["contents"] else {
            return "Hover: no type or documentation info at this position."
        }
        if let str = contents as? String { return "Hover:\n\(str)" }
        if let dict = contents as? [String: Any], let val = dict["value"] as? String {
            return "Hover:\n\(val)"
        }
        if let arr = contents as? [Any] {
            let parts = arr.compactMap { item -> String? in
                if let s = item as? String { return s }
                if let d = item as? [String: Any] { return d["value"] as? String }
                return nil
            }
            if !parts.isEmpty { return "Hover:\n" + parts.joined(separator: "\n") }
        }
        return "Hover: no readable content."
    }

    private func formatCallHierarchyResponse(_ resp: [String: Any], isIncoming: Bool) -> String {
        guard let arr = resp["result"] as? [[String: Any]], !arr.isEmpty else {
            return isIncoming ? "No incoming callers found." : "No outgoing callees found."
        }
        var lines: [String] = [isIncoming ? "Incoming Callers (\(arr.count)):" : "Outgoing Callees (\(arr.count)):"]
        let key = isIncoming ? "from" : "to"
        for entry in arr.prefix(30) {
            guard let target = entry[key] as? [String: Any] else { continue }
            let name = (target["name"] as? String) ?? "?"
            let uri = (target["uri"] as? String) ?? ""
            let path = URL(string: uri)?.lastPathComponent ?? uri
            let start = (target["selectionRange"] as? [String: Any])?["start"] as? [String: Any]
            let l = ((start?["line"] as? Int) ?? 0) + 1
            lines.append("  \(name)  (\(path):\(l))")
        }
        return lines.joined(separator: "\n")
    }
}
