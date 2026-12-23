//
//  FrontierAlgorithms.swift
//  agent
//

import Accelerate
import Foundation
import os

// MARK: - 1. Hybrid Personalized PageRank (PPR) Context Oracle (Accelerate / vDSP Vectorized)

/// Zero-pollution, live in-memory code graph ranker fusing:
/// 1. Static symbol & import reference edges (theta_ref = 1.0, reverse = 0.35)
/// 2. Git temporal co-change edges from `GitCoChangeEngine` (theta_co = 1.4 * log(1 + support))
/// 3. Personalization teleportation vector seeded by q-log RSJ-odds BM25 (`q = 0.05`) + explicit seed files (3x weight)
///
/// Solves the stationary Personalized PageRank distribution:
///   V_{t+1} = (1 - alpha + alpha * danglingMass) * V_0 + alpha * M * V_t   (alpha = 0.85)
/// using Apple Silicon NEON-vectorized `Accelerate` (`vDSP_vsubD` + `vDSP_svemgD`) L1 convergence
/// checking (`< 1e-6`, max 25 iterations). Never writes any index or hidden file to disk.
nonisolated enum HybridPPRContextOracle {
    private static let dampingAlpha: Double = 0.85
    private static let thetaRef: Double = 1.0
    private static let thetaRevRef: Double = 0.35
    private static let thetaCoChange: Double = 1.4
    private static let maxIterations: Int = 25
    private static let convergenceEpsilon: Double = 1e-6
    private static let maxIndexedFiles: Int = 8_000
    private static let maxFileBytes: Int = 512_000
    private static let maxCachedWorkspaces: Int = 2
    private static let maxDirtyPathsPerWorkspace: Int = 500

    private static let ignoredDirs: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", "DerivedData", "Pods",
        "build", "dist", ".next", ".nuxt", "target", ".venv", "venv",
        "__pycache__", ".swiftpm", "xcuserdata", ".gradle", ".idea", "vendor",
        ".dart_tool", ".expo", ".turbo", ".cache", "coverage", ".mypy_cache", ".pytest_cache"
    ]

    private static let sourceExts: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go",
        "c", "h", "cc", "cpp", "hpp", "m", "mm", "java", "kt", "kts", "rb", "metal", "sql"
    ]

    /// Words that may precede a declaration keyword, and the declaration keywords themselves.
    private static let declModifiers: Set<UInt32> = hashes([
        "public", "private", "fileprivate", "internal", "open", "final", "nonisolated", "static", "class",
        "override", "mutating", "async", "export", "default", "pub", "suspend", "data", "sealed", "abstract"
    ])
    private static let declKeywords: Set<UInt32> = hashes([
        "struct", "class", "actor", "enum", "protocol", "func", "def", "interface", "type",
        "function", "fn", "trait", "fun", "object"
    ])

    private static func hashes(_ words: Set<String>) -> Set<UInt32> { Set(words.map(tokenHash)) }

    /// Tokens are stored as 32-bit hashes, not strings: about 10x less memory per indexed file.
    private static func tokenHash(_ token: String) -> UInt32 {
        var h = TokenHasher()
        for byte in token.utf8 { h.add(byte) }
        return h.value
    }

    private struct TokenHasher {
        private var state: UInt64 = 14695981039346656037
        @inline(__always) mutating func add(_ byte: UInt8) { state = (state ^ UInt64(byte)) &* 1099511628211 }
        @inline(__always) var value: UInt32 { UInt32(truncatingIfNeeded: state ^ (state >> 32)) }
    }

    private static let stopIdentifiers: Set<String> = [
        "init", "body", "view", "main", "test", "data", "item", "node", "type", "value",
        "error", "state", "model", "index", "count", "start", "close", "reset", "build",
        "parse", "write", "check", "fetch", "query", "match", "split", "merge", "clean",
        "update", "delete", "create", "remove", "insert", "append", "render", "handle",
        "String", "Int", "Bool", "Double", "Float", "Data", "Date", "URL", "Error", "Result",
        "Array", "Dictionary", "Set", "Optional", "Sendable", "Codable", "Hashable", "Equatable",
        "Identifiable", "Observable", "View", "Task", "Actor", "MainActor", "NSObject"
    ]
    private static let stopHashes = hashes(stopIdentifiers)

    struct RankedFile: Sendable {
        let relativePath: String
        let url: URL
        let pprScore: Double
        let bm25Score: Double
        let isSeed: Bool
        let reasons: [String]
    }

    // MARK: - In-Memory FSEvents-Driven Incremental Graph Cache (Zero Disk Pollution)

    private struct CachedFileRecord: Sendable {
        let rel: String
        let url: URL
        let lowerFileName: String
        let definedSymbols: [String]
        /// Sorted, unique hashes of identifiers mentioned in the file (case-sensitive).
        let mentionedIdents: [UInt32]
        /// Sorted, unique hashes of lowercased tokens, with their counts at the same index.
        let tokens: [UInt32]
        let counts: [UInt16]
        let docLen: Int

        func count(of token: UInt32) -> Int {
            var lo = 0, hi = tokens.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if tokens[mid] < token { lo = mid + 1 } else { hi = mid }
            }
            return lo < tokens.count && tokens[lo] == token ? Int(counts[lo]) : 0
        }
    }

    private struct WorkspaceGraphCache: Sendable {
        let rootPath: String
        var filesByRel: [String: CachedFileRecord]
        var orderedRels: [String]
        var pathToIdx: [String: Int]
        var df: [UInt32: Int32]
        var totalTokens: Int
        var coGraph: [String: [String: Int]]
        // Transition matrix in compressed sparse row form: edges of `src` are `rowStart[src]..<rowStart[src + 1]`.
        var rowStart: [Int32]
        var edgeDst: [Int32]
        var edgeProb: [Float]
        var danglingNodes: [Int]
        /// Up to two symbols per file that other files refer to.
        var refReasons: [[String]]
        var totalEdgeCount: Int
        var coChangeEdgeCount: Int
        var dirtyPaths: Set<String> = []
        var gitDirty: Bool = false
        var lastUsed: Date = Date()
    }

    struct CacheStats: Sendable {
        let isCached: Bool
        let fileCount: Int
        let edgeCount: Int
        let pendingDirtyPaths: Int
    }

    private static let cacheLock = OSAllocatedUnfairLock<[String: WorkspaceGraphCache]>(initialState: [:])

    /// Called by `WorkspaceFSEventsWatcher` when a single file is created, edited, or deleted.
    /// Marks only that path dirty so the next `rank_context` incrementally re-parses 1 file.
    static func invalidate(path: String) {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        cacheLock.withLock { store in
            var keysToDrop: [String] = []
            for (rootPath, var entry) in store {
                let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
                if canonical.hasPrefix(prefix) || canonical == rootPath {
                    entry.dirtyPaths.insert(canonical)
                    if entry.dirtyPaths.count > maxDirtyPathsPerWorkspace {
                        keysToDrop.append(rootPath)
                    } else {
                        store[rootPath] = entry
                    }
                }
            }
            for key in keysToDrop {
                store.removeValue(forKey: key)
            }
        }
    }

    /// Called by `WorkspaceFSEventsWatcher` when `.git/HEAD` or `.git/refs/` changes.
    static func invalidateGit() {
        cacheLock.withLock { store in
            for key in store.keys {
                store[key]?.gitDirty = true
            }
        }
    }

    /// Called by `WorkspaceFSEventsWatcher` on `MustScanSubDirs` / root rename.
    static func invalidateAll() {
        cacheLock.withLock { $0.removeAll() }
    }

    static func cacheStats(for workspacePath: String) -> CacheStats {
        let canonical = URL(fileURLWithPath: workspacePath).resolvingSymlinksInPath().standardizedFileURL.path
        return cacheLock.withLock { store in
            guard let entry = store[canonical] else {
                return CacheStats(isCached: false, fileCount: 0, edgeCount: 0, pendingDirtyPaths: 0)
            }
            return CacheStats(
                isCached: true,
                fileCount: entry.orderedRels.count,
                edgeCount: entry.totalEdgeCount,
                pendingDirtyPaths: entry.dirtyPaths.count
            )
        }
    }

    static func rankContext(
        query: String,
        seedFiles: [String] = [],
        topK: Int = 8,
        includeSkeletons: Bool = false,
        path: String? = nil
    ) -> String {
        let startClock = ContinuousClock.now
        let rootURL = WorkspaceContextBridge.shared.resolveURL(for: path).resolvingSymlinksInPath().standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            return "Error: rank_context requires a valid directory path (got \(rootURL.path))."
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty || !seedFiles.isEmpty else {
            return "Error: provide a non-empty query or at least one seed_file."
        }

        // 1. Acquire warm, incremental, or freshly built in-memory workspace graph (zero disk files)
        let (graph, cacheMode) = loadOrUpdateGraph(for: rootURL)
        let n = graph.orderedRels.count
        guard n > 0 else {
            return "No source files found under \(rootURL.path)."
        }

        // 2. Build Personalization Vector v0 (q-log BM25 + 3x explicit seed_files boost)
        let queryTokens = tokenizeCode(trimmedQuery)
        let avgdl = max(1.0, Double(graph.totalTokens) / Double(n))
        let k1 = 1.5
        let b = 0.75
        let q = 0.05
        let nDouble = Double(n)

        var bm25Scores = [Double](repeating: 0.0, count: n)
        var maxBM25 = 0.0
        if !queryTokens.isEmpty {
            // Precompute q-log RSJ-odds IDF once per query token (O(|Q|) instead of O(N*|Q|))
            var queryIDF: [(token: String, hash: UInt32, idf: Double)] = []
            queryIDF.reserveCapacity(queryTokens.count)
            for qt in queryTokens {
                let hash = tokenHash(qt)
                let nt = Double(graph.df[hash] ?? 1)
                let odds = max(1.0001, (nDouble - nt + 0.5) / (nt + 0.5) + 1.0)
                let idf = (pow(odds, 1.0 - q) - 1.0) / (1.0 - q)
                queryIDF.append((qt, hash, idf))
            }

            for idx in 0..<n {
                let rel = graph.orderedRels[idx]
                guard let rec = graph.filesByRel[rel] else { continue }
                let dl = Double(rec.docLen)
                let normFactor = k1 * (1.0 - b + b * (dl / avgdl))
                var score = 0.0
                for (qt, hash, idf) in queryIDF {
                    let tf = rec.count(of: hash)
                    if tf > 0 {
                        score += idf * (Double(tf) * (k1 + 1.0)) / (Double(tf) + normFactor)
                    }
                    if qt.count >= 3 && rec.lowerFileName.contains(qt) {
                        score += 2.5
                    }
                }
                bm25Scores[idx] = score
                if score > maxBM25 { maxBM25 = score }
            }
        }

        var seedIndices = Set<Int>()
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        for rawSeed in seedFiles {
            let trimmed = rawSeed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let resolved = WorkspaceContextBridge.shared.resolveURL(for: trimmed).resolvingSymlinksInPath().path
            let rel = resolved.hasPrefix(rootPrefix) ? String(resolved.dropFirst(rootPrefix.count)) : trimmed
            if let idx = graph.pathToIdx[rel] {
                seedIndices.insert(idx)
            } else if let suffixMatch = graph.orderedRels.firstIndex(where: { $0.hasSuffix(trimmed) || ($0 as NSString).lastPathComponent == trimmed }) {
                seedIndices.insert(suffixMatch)
            }
        }

        var v0 = [Double](repeating: 0.0, count: n)
        let seedWeight = 3.0 * max(maxBM25, 1.0)
        var v0Sum = 0.0
        for idx in 0..<n {
            var w = bm25Scores[idx]
            if seedIndices.contains(idx) {
                w += seedWeight
            }
            v0[idx] = w
            v0Sum += w
        }
        if v0Sum > 0 {
            var invSum = 1.0 / v0Sum
            vDSP_vsmulD(v0, 1, &invSum, &v0, 1, vDSP_Length(n))
        } else {
            let uniform = 1.0 / Double(n)
            for idx in 0..<n { v0[idx] = uniform }
        }

        // 3. Personalized PageRank Power Iteration with Accelerate vDSP L1 Convergence
        var r = v0
        var rNext = [Double](repeating: 0.0, count: n)
        var diffBuf = [Double](repeating: 0.0, count: n)
        var iterationsRun = 0
        var finalResidual = 0.0

        for iter in 1...maxIterations {
            iterationsRun = iter
            var danglingMass = 0.0
            for d in graph.danglingNodes { danglingMass += r[d] }

            // Teleportation + dangling mass redistribution: rNext = ((1 - alpha) + alpha * danglingMass) * v0
            var teleportScale = (1.0 - dampingAlpha) + dampingAlpha * danglingMass
            vDSP_vsmulD(v0, 1, &teleportScale, &rNext, 1, vDSP_Length(n))

            // Sparse matrix-vector walk: rNext[dst] += alpha * r[src] * prob
            for src in 0..<n {
                let mass = dampingAlpha * r[src]
                guard mass > 0 else { continue }
                for e in Int(graph.rowStart[src])..<Int(graph.rowStart[src + 1]) {
                    rNext[Int(graph.edgeDst[e])] += mass * Double(graph.edgeProb[e])
                }
            }

            // Accelerate NEON-vectorized L1 residual: ||rNext - r||_1
            vDSP_vsubD(r, 1, rNext, 1, &diffBuf, 1, vDSP_Length(n))
            var l1Delta: Double = 0.0
            vDSP_svemgD(diffBuf, 1, &l1Delta, vDSP_Length(n))
            finalResidual = l1Delta

            swap(&r, &rNext)
            if l1Delta < convergenceEpsilon {
                break
            }
        }

        // Graph rank alone favors hub files that everything refers to. Blending in the direct text
        // match puts the file that is about the query first; the graph still pulls in its neighbors.
        if maxBM25 > 0, let maxRank = r.max(), maxRank > 0 {
            for i in 0..<n { r[i] = 0.5 * r[i] / maxRank + 0.5 * bm25Scores[i] / maxBM25 }
        }

        // 4. Rank top-K files with transparent signal provenance
        let cappedK = max(1, min(topK, min(20, n)))
        let rankedIndices = (0..<n).sorted { a, b in
            if r[a] != r[b] { return r[a] > r[b] }
            return bm25Scores[a] > bm25Scores[b]
        }.prefix(cappedK)

        let elapsed = ContinuousClock.now - startClock
        let elapsedMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)

        var lines: [String] = [
            String(
                format: "Hybrid PPR Context Oracle [%@] (%d%@ files, %d graph edges, %d co-change edges · converged in %d iters, L1=%.2e, %d ms):",
                cacheMode, n, n >= maxIndexedFiles ? "+ (index limit reached)" : "", graph.totalEdgeCount, graph.coChangeEdgeCount / 2, iterationsRun, finalResidual, elapsedMs
            )
        ]

        var topRankedURLs: [(rel: String, url: URL)] = []
        for (rank, idx) in rankedIndices.enumerated() {
            let rel = graph.orderedRels[idx]
            guard let rec = graph.filesByRel[rel] else { continue }
            topRankedURLs.append((rel, rec.url))
            var tags: [String] = []
            if seedIndices.contains(idx) { tags.append("seed") }
            if bm25Scores[idx] > 0.01 { tags.append(String(format: "bm25=%.1f", bm25Scores[idx])) }
            if let coNeighbors = graph.coGraph[rel], !coNeighbors.isEmpty {
                tags.append("co-change:\(coNeighbors.count)")
            }
            if !graph.refReasons[idx].isEmpty {
                tags.append(graph.refReasons[idx].map { "symbol:\($0)" }.joined(separator: ","))
            }
            let tagStr = tags.isEmpty ? "" : "  [\(tags.joined(separator: " · "))]"
            lines.append(String(format: "  %d. %@  (score=%.3f)%@", rank + 1, rel, r[idx], tagStr))
        }

        if includeSkeletons {
            lines.append("\n--- Top File Skeletons ---")
            var budget = 14_000
            for item in topRankedURLs.prefix(min(cappedK, 4)) {
                let skel = NativeCodeIntelligence.readSkeleton(path: item.url.path)
                if skel.count <= budget {
                    lines.append(skel)
                    budget -= skel.count
                } else if budget > 600 {
                    lines.append(String(skel.prefix(budget)) + "\n… [skeleton truncated to fit context budget]")
                    break
                } else {
                    break
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Graph Cache Construction & FSEvents Incremental Patching

    private static func loadOrUpdateGraph(for rootURL: URL) -> (WorkspaceGraphCache, String) {
        let rootKey = rootURL.path
        let existing: WorkspaceGraphCache? = cacheLock.withLock { $0[rootKey] }

        if var cached = existing {
            if cached.dirtyPaths.isEmpty && !cached.gitDirty {
                let now = Date()
                cached.lastUsed = now
                cacheLock.withLock { $0[rootKey]?.lastUsed = now }
                return (cached, "warm-cache")
            }

            // Incremental update: re-parse ONLY FSEvents-dirty files (zero full-repo rescan!)
            let dirtyBatch = cached.dirtyPaths
            cached.dirtyPaths.removeAll(keepingCapacity: true)
            let rootPrefix = rootKey.hasSuffix("/") ? rootKey : rootKey + "/"
            var patchedCount = 0
            let fm = FileManager.default

            for absPath in dirtyBatch {
                guard absPath.hasPrefix(rootPrefix) else { continue }
                let rel = String(absPath.dropFirst(rootPrefix.count))
                let components = rel.split(separator: "/").map(String.init)
                if components.contains(where: { ignoredDirs.contains($0) || ($0.hasPrefix(".") && $0 != ".github") }) {
                    continue
                }
                let fileURL = URL(fileURLWithPath: absPath)
                let isSourceExt = sourceExts.contains(fileURL.pathExtension.lowercased())

                // Subtract old file's contribution to df / totalTokens if present
                if let oldRec = cached.filesByRel.removeValue(forKey: rel) {
                    cached.totalTokens = max(0, cached.totalTokens - oldRec.docLen)
                    for t in oldRec.tokens {
                        if let c = cached.df[t] {
                            if c <= 1 { cached.df.removeValue(forKey: t) }
                            else { cached.df[t] = c - 1 }
                        }
                    }
                    patchedCount += 1
                }

                // Re-parse file if it still exists and qualifies as a source file
                if isSourceExt,
                   fm.fileExists(atPath: absPath),
                   let attrs = try? fm.attributesOfItem(atPath: absPath),
                   let size = attrs[.size] as? Int, size > 0, size <= maxFileBytes,
                   let newRec = parseFileRecord(rel: rel, url: fileURL) {
                    cached.filesByRel[rel] = newRec
                    cached.totalTokens += newRec.docLen
                    for t in newRec.tokens {
                        cached.df[t, default: 0] += 1
                    }
                    patchedCount += 1
                }
            }

            if cached.gitDirty {
                cached.coGraph = GitCoChangeEngine.shared.coChangeGraph(for: rootKey)
                cached.gitDirty = false
            }

            if patchedCount > 0 || cached.rowStart.count != cached.filesByRel.count + 1 {
                rebuildTransitions(in: &cached)
            }
            cached.lastUsed = Date()
            storeCache(cached, forKey: rootKey)
            return (cached, "incremental:\(dirtyBatch.count)Δ")
        }

        // Cold build: scan once, parse in parallel across CPU cores, cache in memory
        let files = collectSourceFiles(under: rootURL)
        let parsedRecords: [CachedFileRecord]
        if files.count <= 8 {
            parsedRecords = files.compactMap { parseFileRecord(rel: $0.rel, url: $0.url) }
        } else {
            // Small batches keep every core busy even when a few files are much larger than the rest.
            let batchSize = 16
            let collected = OSAllocatedUnfairLock<[CachedFileRecord]>(initialState: [])
            DispatchQueue.concurrentPerform(iterations: (files.count + batchSize - 1) / batchSize) { batch in
                let start = batch * batchSize
                let local = files[start..<min(start + batchSize, files.count)].compactMap { file in
                    autoreleasepool { parseFileRecord(rel: file.rel, url: file.url) }
                }
                collected.withLock { $0.append(contentsOf: local) }
            }
            parsedRecords = collected.withLock { $0 }
        }

        var filesByRel: [String: CachedFileRecord] = [:]
        filesByRel.reserveCapacity(parsedRecords.count)
        var df: [UInt32: Int32] = [:]
        var totalTokens = 0

        for rec in parsedRecords {
            filesByRel[rec.rel] = rec
            totalTokens += rec.docLen
            for t in rec.tokens {
                df[t, default: 0] += 1
            }
        }

        let coGraph = GitCoChangeEngine.shared.coChangeGraph(for: rootKey)
        var built = WorkspaceGraphCache(
            rootPath: rootKey,
            filesByRel: filesByRel,
            orderedRels: [],
            pathToIdx: [:],
            df: df,
            totalTokens: totalTokens,
            coGraph: coGraph,
            rowStart: [],
            edgeDst: [],
            edgeProb: [],
            danglingNodes: [],
            refReasons: [],
            totalEdgeCount: 0,
            coChangeEdgeCount: 0
        )
        rebuildTransitions(in: &built)
        storeCache(built, forKey: rootKey)
        return (built, "cold-build")
    }

    private static func storeCache(_ cache: WorkspaceGraphCache, forKey key: String) {
        cacheLock.withLock { store in
            store[key] = cache
            if store.count > maxCachedWorkspaces {
                if let oldestKey = store.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key,
                   oldestKey != key {
                    store.removeValue(forKey: oldestKey)
                }
            }
        }
    }

    /// Single pass over the raw bytes: tokens, identifiers and declared symbols, with no regex and
    /// no per-token `String`.
    private static func parseFileRecord(rel: String, url: URL) -> CachedFileRecord? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty, !data.prefix(1024).contains(0) else { return nil }

        var allTokens = tokenizeCode(rel).map(tokenHash)
        var idents: [UInt32] = []
        var definedSymbols: [String] = []
        var seenSymbols = Set<UInt32>()

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            allTokens.reserveCapacity(bytes.count / 5)
            idents.reserveCapacity(bytes.count / 8)

            /// Tracks `modifier* keyword name` from the start of a line.
            enum Declaration { case possible, expectName, none }
            var declaration = Declaration.possible
            var isAttribute = false
            var i = 0

            while i < bytes.count {
                guard isIdentByte(bytes[i]) else {
                    switch bytes[i] {
                    case 10: declaration = .possible
                    case 32, 9, 13: break
                    case 64 where declaration == .possible: isAttribute = true // @Attribute
                    default: declaration = .none
                    }
                    i += 1
                    continue
                }

                let start = i
                var exact = TokenHasher(), lower = TokenHasher(), part = TokenHasher()
                var hasUnderscore = false, previousIsLower = false
                var partStart = start, partCount = 0
                let firstPartIndex = allTokens.count
                while i < bytes.count, isIdentByte(bytes[i]) {
                    let byte = bytes[i]
                    let isUpper = byte >= 65 && byte <= 90
                    let lowered = isUpper ? byte + 32 : byte
                    if isUpper && previousIsLower { // camelCase boundary
                        if i - partStart >= 2 { allTokens.append(part.value) }
                        partCount += 1
                        part = TokenHasher()
                        partStart = i
                    }
                    exact.add(byte)
                    lower.add(lowered)
                    part.add(lowered)
                    if byte == 95 { hasUnderscore = true }
                    previousIsLower = byte >= 97 && byte <= 122
                    i += 1
                }
                if hasUnderscore || partCount == 0 {
                    allTokens.removeSubrange(firstPartIndex...)
                } else if i - partStart >= 2 {
                    allTokens.append(part.value)
                }

                let length = i - start
                let hash = exact.value
                if length >= 2 { allTokens.append(lower.value) }
                let isName = length >= 3 && !(bytes[start] >= 48 && bytes[start] <= 57) && !stopHashes.contains(hash)
                if isName { idents.append(hash) }

                if isAttribute {
                    isAttribute = false
                } else if declaration != .none {
                    if declKeywords.contains(hash) {
                        declaration = .expectName
                    } else if declaration == .expectName {
                        if isName, seenSymbols.insert(hash).inserted {
                            definedSymbols.append(String(decoding: bytes[start..<i], as: UTF8.self))
                        }
                        declaration = .none
                    } else if !declModifiers.contains(hash) {
                        declaration = .none
                    }
                }
            }
        }

        let docLen = max(1, allTokens.count)
        allTokens.sort()
        var tokens: [UInt32] = []
        var counts: [UInt16] = []
        for token in allTokens {
            if tokens.last == token {
                if counts[counts.count - 1] < .max { counts[counts.count - 1] += 1 }
            } else {
                tokens.append(token)
                counts.append(1)
            }
        }
        idents.sort()
        var uniqueIdents: [UInt32] = []
        for ident in idents where uniqueIdents.last != ident { uniqueIdents.append(ident) }

        return CachedFileRecord(
            rel: rel,
            url: url,
            lowerFileName: url.lastPathComponent.lowercased(),
            definedSymbols: definedSymbols,
            // `Array(_:)` over a slice allocates exactly; the growth buffers above are over-sized.
            mentionedIdents: Array(uniqueIdents[...]),
            tokens: Array(tokens[...]),
            counts: Array(counts[...]),
            docLen: docLen
        )
    }

    @inline(__always)
    private static func isIdentByte(_ b: UInt8) -> Bool {
        (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 95
    }

    /// Rebuilds the row-stochastic transition matrix in RAM from cached symbols, identifiers and
    /// co-change counts (no disk I/O).
    private static func rebuildTransitions(in cache: inout WorkspaceGraphCache) {
        let orderedRels = cache.filesByRel.keys.sorted()
        let records = orderedRels.map { cache.filesByRel[$0]! }
        let n = records.count
        let pathToIdx = Dictionary(uniqueKeysWithValues: orderedRels.enumerated().map { ($1, $0) })

        // Symbols defined in more than 6 files say nothing about where to look.
        var definers: [UInt32: [(file: Int32, symbol: Int32)]] = [:]
        for (idx, rec) in records.enumerated() {
            for (s, symbol) in rec.definedSymbols.enumerated() {
                definers[tokenHash(symbol), default: []].append((Int32(idx), Int32(s)))
            }
        }
        definers = definers.filter { $0.value.count <= 6 }

        struct Edge { let key: UInt64; var weight: Float }
        func key(_ src: Int, _ dst: Int) -> UInt64 { UInt64(src) << 32 | UInt64(dst) }
        var edges: [Edge] = []
        var referenced = Set<UInt32>()

        for (src, rec) in records.enumerated() {
            for ident in rec.mentionedIdents {
                guard let targets = definers[ident] else { continue }
                let weight = Float(thetaRef / Double(targets.count))
                for target in targets where Int(target.file) != src {
                    let dst = Int(target.file)
                    edges.append(Edge(key: key(src, dst), weight: weight))
                    edges.append(Edge(key: key(dst, src), weight: weight * Float(thetaRevRef / thetaRef)))
                    referenced.insert(ident)
                }
            }
        }

        var refReasons = [[String]](repeating: [], count: n)
        for ident in referenced {
            for target in definers[ident] ?? [] {
                let file = Int(target.file)
                refReasons[file] = Array((refReasons[file] + [records[file].definedSymbols[Int(target.symbol)]]).sorted().prefix(2))
            }
        }

        var coChangeEdgeCount = 0
        for (fileA, neighbors) in cache.coGraph {
            guard let idxA = pathToIdx[fileA] else { continue }
            for (fileB, support) in neighbors {
                guard let idxB = pathToIdx[fileB], idxA != idxB, support > 0 else { continue }
                edges.append(Edge(key: key(idxA, idxB), weight: Float(thetaCoChange * log(1.0 + Double(support)))))
                coChangeEdgeCount += 1
            }
        }

        // Sort, merge duplicates, then normalize each row so its probabilities sum to 1.
        edges.sort { $0.key < $1.key }
        var merged: [Edge] = []
        for edge in edges {
            if merged.last?.key == edge.key {
                merged[merged.count - 1].weight += edge.weight
            } else {
                merged.append(edge)
            }
        }

        var rowStart = [Int32](repeating: 0, count: n + 1)
        var rowSum = [Float](repeating: 0, count: n)
        for edge in merged {
            rowStart[Int(edge.key >> 32) + 1] += 1
            rowSum[Int(edge.key >> 32)] += edge.weight
        }
        for i in 0..<n { rowStart[i + 1] += rowStart[i] }

        cache.orderedRels = orderedRels
        cache.pathToIdx = pathToIdx
        cache.rowStart = rowStart
        cache.edgeDst = merged.map { Int32(truncatingIfNeeded: $0.key & 0xFFFF_FFFF) }
        cache.edgeProb = merged.map { $0.weight / rowSum[Int($0.key >> 32)] }
        cache.danglingNodes = (0..<n).filter { rowStart[$0] == rowStart[$0 + 1] }
        cache.refReasons = refReasons
        cache.totalEdgeCount = merged.count
        cache.coChangeEdgeCount = coChangeEdgeCount
    }

    /// Walks the tree with `fts`, which returns name, type and size from one kernel pass.
    private static func collectSourceFiles(under rootURL: URL) -> [(rel: String, url: URL)] {
        let rootPath = rootURL.path
        let prefixLength = rootPath.utf8.count + (rootPath.hasSuffix("/") ? 0 : 1)
        var results: [(rel: String, url: URL)] = []

        rootPath.withCString { cRoot in
            var paths: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: cRoot), nil]
            guard let stream = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
            defer { fts_close(stream) }
            while let entry = fts_read(stream) {
                let info = Int32(entry.pointee.fts_info)
                guard info == FTS_D || info == FTS_F, entry.pointee.fts_level > 0 else { continue }
                let path = String(cString: entry.pointee.fts_path)
                let name = path[(path.lastIndex(of: "/").map(path.index(after:)) ?? path.startIndex)...]
                if info == FTS_D {
                    if ignoredDirs.contains(String(name)) || (name.hasPrefix(".") && name != ".github") {
                        fts_set(stream, entry, FTS_SKIP)
                    }
                    continue
                }
                guard let dot = name.lastIndex(of: "."), sourceExts.contains(name[name.index(after: dot)...].lowercased()),
                      let size = entry.pointee.fts_statp?.pointee.st_size, size > 0, size <= maxFileBytes else { continue }
                results.append((String(path.utf8.dropFirst(prefixLength)) ?? path, URL(fileURLWithPath: path, isDirectory: false)))
                if results.count >= maxIndexedFiles { break }
            }
        }
        results.sort { $0.rel < $1.rel }
        return results
    }

    private static func tokenizeCode(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                if current.count >= 2 {
                    tokens.append(current.lowercased())
                    if !current.contains("_") {
                        let parts = splitCamelCase(current)
                        if parts.count > 1 {
                            tokens.append(contentsOf: parts.filter { $0.count >= 2 }.map { $0.lowercased() })
                        }
                    }
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        if current.count >= 2 {
            tokens.append(current.lowercased())
            if !current.contains("_") {
                let parts = splitCamelCase(current)
                if parts.count > 1 {
                    tokens.append(contentsOf: parts.filter { $0.count >= 2 }.map { $0.lowercased() })
                }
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

// MARK: - 2. Compiler Error Deduplication + Auto-Anchored Hashline Diagnostic Windows

/// Parses compiler/test error output across Swift, Clang/C/C++, Rust, TypeScript, Go, and Python,
/// collapses cascading duplicate diagnostics per file to the first root-cause line(s), and
/// automatically inlines ±10-line FNV-1a hash-anchored code windows (`42:a9f | >>> ...`) directly
/// inside the failing tool response — saving an entire round-trip `read_file` turn.
nonisolated enum CompilerDiagnosticAnchorer {
    private struct ParsedDiagnostic {
        let filePath: String
        let lineNumber: Int
        let message: String
    }

    // Matches: path/to/File.swift:42:13: error: message   (Swift, Clang, GCC, Rust, Go)
    private static let colonErrorRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^\s*([^\s:]+\.[A-Za-z0-9]{1,8}):(\d+)(?::\d+)?:\s*(?:fatal\s+)?(?:error|E\d+):\s*(.+)$"#,
        options: [.caseInsensitive]
    )

    // Matches: path/to/file.ts(42,13): error TS2345: message
    private static let tsParenErrorRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^\s*([^\s(]+\.[A-Za-z0-9]{1,8})\((\d+),\d+\):\s*error\s+(.+)$"#,
        options: [.caseInsensitive]
    )

    // Matches: File "/path/to/file.py", line 42, in func_name
    private static let pythonTraceRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^\s*File\s+"([^"]+\.py)",\s*line\s+(\d+),\s*(.+)$"#,
        options: []
    )

    /// Extracts deduplicated root-cause diagnostics and returns formatted ±10-line hashline code windows.
    /// Returns `nil` if no resolvable local source error lines exist in `output`.
    static func annotateIfNeeded(
        output: String,
        workspaceRoot: URL? = nil,
        maxFiles: Int = 4,
        radius: Int = 10
    ) -> String? {
        let rootURL = (workspaceRoot ?? URL(fileURLWithPath: WorkspaceContextBridge.shared.activeWorkspacePath ?? NSHomeDirectory())).standardizedFileURL
        let lines = output.components(separatedBy: .newlines)
        var parsed: [ParsedDiagnostic] = []

        for rawLine in lines {
            if let hit = matchDiagnostic(in: rawLine) {
                parsed.append(hit)
            }
        }
        guard !parsed.isEmpty else { return nil }

        // Deduplicate & collapse cascading errors per file (keep up to 2 well-separated root-cause lines/file)
        let fm = FileManager.default
        var fileOrder: [String] = []
        var grouped: [String: [ParsedDiagnostic]] = [:]
        var collapsedCount = 0

        for diag in parsed {
            let resolvedURL = resolveDiagnosticURL(rawPath: diag.filePath, rootURL: rootURL)
            guard fm.fileExists(atPath: resolvedURL.path) else { continue }
            let key = resolvedURL.path
            if grouped[key] == nil {
                fileOrder.append(key)
                grouped[key] = [diag]
            } else {
                var existing = grouped[key] ?? []
                let isNearOrDup = existing.contains {
                    abs($0.lineNumber - diag.lineNumber) <= 5 || $0.message == diag.message
                }
                if isNearOrDup || existing.count >= 2 {
                    collapsedCount += 1
                } else {
                    existing.append(diag)
                    grouped[key] = existing
                }
            }
        }

        guard !fileOrder.isEmpty else { return nil }

        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        var sections: [String] = [
            "[Auto-Anchored Root-Cause Diagnostics: \(min(fileOrder.count, maxFiles)) file(s) shown"
                + (collapsedCount > 0 ? ", \(collapsedCount) cascading error(s) collapsed" : "")
                + "]"
        ]

        for canonicalPath in fileOrder.prefix(maxFiles) {
            guard let diags = grouped[canonicalPath],
                  let data = try? Data(contentsOf: URL(fileURLWithPath: canonicalPath)),
                  !data.prefix(1024).contains(0),
                  let text = String(data: data, encoding: .utf8) else { continue }

            let fileLines = text.components(separatedBy: .newlines)
            let displayPath = canonicalPath.hasPrefix(rootPrefix)
                ? String(canonicalPath.dropFirst(rootPrefix.count))
                : URL(fileURLWithPath: canonicalPath).lastPathComponent

            for diag in diags {
                guard diag.lineNumber >= 1 && diag.lineNumber <= fileLines.count else { continue }
                let start = max(1, diag.lineNumber - radius)
                let end = min(fileLines.count, diag.lineNumber + radius)
                var block: [String] = ["--- \(displayPath):\(diag.lineNumber) — \(diag.message) ---"]
                for ln in start...end {
                    let lineText = fileLines[ln - 1]
                    let h = HashlineSnapshotStore.lineHash(lineText)
                    let marker = (ln == diag.lineNumber) ? ">>>" : "   "
                    block.append("\(ln):\(h) | \(marker) \(lineText)")
                }
                sections.append(block.joined(separator: "\n"))
            }
        }

        guard sections.count > 1 else { return nil }
        return sections.joined(separator: "\n\n")
    }

    private static func matchDiagnostic(in line: String) -> ParsedDiagnostic? {
        let ns = line as NSString
        let range = NSRange(location: 0, length: ns.length)

        if let regex = colonErrorRegex, let m = regex.firstMatch(in: line, range: range) {
            let file = ns.substring(with: m.range(at: 1))
            let ln = Int(ns.substring(with: m.range(at: 2))) ?? 0
            let msg = ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces)
            if ln > 0 { return ParsedDiagnostic(filePath: file, lineNumber: ln, message: msg) }
        }
        if let regex = tsParenErrorRegex, let m = regex.firstMatch(in: line, range: range) {
            let file = ns.substring(with: m.range(at: 1))
            let ln = Int(ns.substring(with: m.range(at: 2))) ?? 0
            let msg = ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces)
            if ln > 0 { return ParsedDiagnostic(filePath: file, lineNumber: ln, message: msg) }
        }
        if let regex = pythonTraceRegex, let m = regex.firstMatch(in: line, range: range) {
            let file = ns.substring(with: m.range(at: 1))
            let ln = Int(ns.substring(with: m.range(at: 2))) ?? 0
            let msg = ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces)
            if ln > 0 { return ParsedDiagnostic(filePath: file, lineNumber: ln, message: msg) }
        }
        return nil
    }

    private static func resolveDiagnosticURL(rawPath: String, rootURL: URL) -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        return rootURL.appendingPathComponent(trimmed).standardizedFileURL
    }
}

// MARK: - 3. Online Thrashing / Cycle Detector (Lock-Protected Rolling Ring Buffer)

/// Detects when the agent repeats the same conceptual error on the same file or command
/// (`>= 2` occurrences in the rolling 16-event window) and injects a concise `<thrashing_guard>`
/// strategy-shift directive so it never burns tokens looping on a dead-end fix.
nonisolated final class ThrashingCycleDetector: Sendable {
    static let shared = ThrashingCycleDetector()

    private struct FailureEvent {
        let tool: String
        let target: String
        let signature: UInt64
    }

    private let lock = OSAllocatedUnfairLock<[FailureEvent]>(initialState: [])
    private static let ringCapacity = 16

    private init() {}

    /// Clears prior failure streak for `(tool, target)` once the operation succeeds cleanly.
    func recordSuccess(tool: String, target: String) {
        let canonical = canonicalizeTarget(target)
        lock.withLock { events in
            events.removeAll { $0.tool == tool && $0.target == canonical }
        }
    }

    /// Records a failure and returns a `<thrashing_guard>` hint if the same conceptual error
    /// has now occurred `>= 2` times on the same target.
    func recordFailure(tool: String, target: String, errorText: String) -> String? {
        let canonical = canonicalizeTarget(target)
        let sig = normalizedErrorSignature(errorText)

        let repeatCount: Int = lock.withLock { events in
            events.append(FailureEvent(tool: tool, target: canonical, signature: sig))
            if events.count > Self.ringCapacity {
                events.removeFirst(events.count - Self.ringCapacity)
            }
            return events.filter { $0.tool == tool && $0.target == canonical && $0.signature == sig }.count
        }

        guard repeatCount >= 2 else { return nil }
        return """
        <thrashing_guard>
        Repeated failure detected (\(repeatCount)× on `\(tool)` targeting `\(canonical)` with the same normalized error).
        STOP repeating the same patch/command. Switch strategy immediately:
        1. Re-read the surrounding lines with `read_file` or inspect dependencies via `rank_context` / `lsp_query`.
        2. Use `dataflow_slice` to verify the actual root cause before editing again.
        3. For multi-file patches, use `verify_in_shadow(auto_bisect: true)` to isolate the exact failing file, or `race_in_shadow` to test 2–3 distinct hypotheses in parallel.
        </thrashing_guard>
        """
    }

    /// Resets the detector state (useful between independent runs or unit tests).
    func reset() {
        lock.withLock { $0.removeAll(keepingCapacity: true) }
    }

    private func canonicalizeTarget(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "(workspace)" }
        if trimmed.count > 96 {
            return String(trimmed.prefix(96))
        }
        return trimmed
    }

    /// Strips volatile noise (line/col numbers, hex addresses, shadow IDs, UUIDs, whitespace)
    /// and hashes the canonical error stem with 64-bit FNV-1a.
    private func normalizedErrorSignature(_ text: String) -> UInt64 {
        let firstChunk = String(text.prefix(600)).lowercased()
        let stripped = firstChunk
            .replacingOccurrences(of: #"0x[0-9a-f]+"#, with: "0x#", options: .regularExpression)
            .replacingOccurrences(of: #"shadow_[0-9a-f]{4,12}"#, with: "shadow_#", options: .regularExpression)
            .replacingOccurrences(of: #"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#, with: "uuid", options: .regularExpression)
            .replacingOccurrences(of: #":\d+(?::\d+)?"#, with: ":#", options: .regularExpression)
            .replacingOccurrences(of: #"\bline\s+\d+\b"#, with: "line #", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var hash: UInt64 = 14695981039346656037
        for byte in stripped.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return hash
    }
}

// MARK: - 4. Live Session Context Telemetry (Zero-System-Prompt Compaction & Pressure Tracking)

/// Lock-protected, zero-allocation telemetry store tracking the latest deterministic context
/// compaction stats (estimated prompt tokens, masked tool outputs, compacted marathon turns)
/// so the UI can surface context pressure and token savings without bloating the prompt.
nonisolated final class SessionContextTelemetry: Sendable {
    static let shared = SessionContextTelemetry()

    struct Snapshot: Sendable {
        var estimatedContextTokens: Int = 0
        var maskedToolOutputs: Int = 0
        var compactedTurns: Int = 0
        var activeToolSchemaCount: Int = 0
    }

    private let lock = OSAllocatedUnfairLock<Snapshot>(initialState: Snapshot())

    private init() {}

    var latest: Snapshot {
        lock.withLock { $0 }
    }

    func record(
        estimatedContextTokens: Int,
        maskedToolOutputs: Int,
        compactedTurns: Int,
        activeToolSchemaCount: Int
    ) {
        lock.withLock { state in
            state.estimatedContextTokens = estimatedContextTokens
            state.maskedToolOutputs = maskedToolOutputs
            state.compactedTurns = compactedTurns
            state.activeToolSchemaCount = activeToolSchemaCount
        }
    }
}

// MARK: - 5. Memory Pressure Relief

/// Drops rebuildable caches when macOS reports memory pressure, before jetsam picks a victim.
nonisolated enum MemoryPressureRelief {
    private static let source: any DispatchSourceMemoryPressure = {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { releaseCaches() }
        return source
    }()

    static func start() {
        source.activate()
    }

    static func releaseCaches() {
        HybridPPRContextOracle.invalidateAll()
        GitCoChangeEngine.shared.releaseMemory()
        malloc_zone_pressure_relief(nil, 0)
    }
}
