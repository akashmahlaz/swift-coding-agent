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
    private static let maxIndexedFiles: Int = 600
    private static let maxFileBytes: Int = 512_000

    private static let ignoredDirs: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", "DerivedData", "Pods",
        "build", "dist", ".next", ".nuxt", "target", ".venv", "venv",
        "__pycache__", ".swiftpm", "xcuserdata", ".gradle", ".idea", "vendor"
    ]

    private static let sourceExts: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go",
        "c", "h", "cc", "cpp", "hpp", "m", "mm", "java", "kt", "kts", "rb", "metal", "sql"
    ]

    private static let defRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:^|\n)\s*(?:(?:public|private|fileprivate|internal|open|final|nonisolated|static|class|override|mutating|async|export|default|pub|suspend|data|sealed|abstract)\s+)*(?:struct|class|actor|enum|protocol|func|def|interface|type|function|fn|trait|fun|object)\s+([A-Za-z_][A-Za-z0-9_]{2,})"#,
        options: []
    )

    private static let stopIdentifiers: Set<String> = [
        "init", "body", "view", "main", "test", "data", "item", "node", "type", "value",
        "error", "state", "model", "index", "count", "start", "close", "reset", "build",
        "parse", "write", "check", "fetch", "query", "match", "split", "merge", "clean",
        "update", "delete", "create", "remove", "insert", "append", "render", "handle",
        "String", "Int", "Bool", "Double", "Float", "Data", "Date", "URL", "Error", "Result",
        "Array", "Dictionary", "Set", "Optional", "Sendable", "Codable", "Hashable", "Equatable",
        "Identifiable", "Observable", "View", "Task", "Actor", "MainActor", "NSObject"
    ]

    struct RankedFile: Sendable {
        let relativePath: String
        let url: URL
        let pprScore: Double
        let bm25Score: Double
        let isSeed: Bool
        let reasons: [String]
    }

    static func rankContext(
        query: String,
        seedFiles: [String] = [],
        topK: Int = 8,
        includeSkeletons: Bool = false,
        path: String? = nil
    ) -> String {
        let startClock = ContinuousClock.now
        let rootURL = WorkspaceContextBridge.shared.resolveURL(for: path).resolvingSymlinksInPath()
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            return "Error: rank_context requires a valid directory path (got \(rootURL.path))."
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty || !seedFiles.isEmpty else {
            return "Error: provide a non-empty query or at least one seed_file."
        }

        // 1. Collect source files deterministically (zero disk index)
        let files = collectSourceFiles(under: rootURL)
        let n = files.count
        guard n > 0 else {
            return "No source files found under \(rootURL.path)."
        }

        var pathToIdx: [String: Int] = [:]
        pathToIdx.reserveCapacity(n)
        for (idx, f) in files.enumerated() {
            pathToIdx[f.rel] = idx
        }

        // 2. Read file contents, extract defined symbols & tokens
        var fileContents = [String](repeating: "", count: n)
        var fileTokenCounts = [[String: Int]](repeating: [:], count: n)
        var fileDocLens = [Int](repeating: 1, count: n)
        var df: [String: Int] = [:]
        var symbolDefiners: [String: [Int]] = [:]
        var totalTokens = 0

        for idx in 0..<n {
            guard let data = try? Data(contentsOf: files[idx].url),
                  !data.isEmpty,
                  !data.prefix(1024).contains(0),
                  let text = String(data: data, encoding: .utf8) else { continue }
            fileContents[idx] = text

            // Extract defined symbols
            if let defRegex {
                let ns = text as NSString
                let matches = defRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
                var localSeen = Set<String>()
                for m in matches {
                    let sym = ns.substring(with: m.range(at: 1))
                    if !stopIdentifiers.contains(sym), localSeen.insert(sym).inserted {
                        symbolDefiners[sym, default: []].append(idx)
                    }
                }
            }

            // Tokenize filename + content for q-log BM25
            let toks = tokenizeCode(files[idx].rel + " " + text)
            fileDocLens[idx] = max(1, toks.count)
            totalTokens += toks.count
            var tf: [String: Int] = [:]
            tf.reserveCapacity(min(toks.count, 512))
            for t in toks { tf[t, default: 0] += 1 }
            fileTokenCounts[idx] = tf
            for t in tf.keys { df[t, default: 0] += 1 }
        }

        // Keep only discriminative symbols (defined in 1..6 files)
        let discriminativeSymbols = symbolDefiners.filter { $0.value.count <= 6 }
        let symbolKeys = Set(discriminativeSymbols.keys)

        // 3. Build fused weighted directed graph: static symbol references + git co-change
        var rawAdj = [[Int: Double]](repeating: [:], count: n)
        var refEdgeReasons = [[Int: String]](repeating: [:], count: n)
        var totalEdgeCount = 0

        // 3a. Static symbol reference edges (theta_ref = 1.0, reverse = 0.35)
        let identRegex = try? NSRegularExpression(pattern: #"\b[A-Za-z_][A-Za-z0-9_]{2,}\b"#, options: [])
        if let identRegex {
            for src in 0..<n {
                let text = fileContents[src]
                guard !text.isEmpty else { continue }
                let ns = text as NSString
                var mentionedSymbols = Set<String>()
                for m in identRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let sym = ns.substring(with: m.range)
                    if symbolKeys.contains(sym) {
                        mentionedSymbols.insert(sym)
                    }
                }
                for sym in mentionedSymbols {
                    guard let targets = discriminativeSymbols[sym] else { continue }
                    let weightPerTarget = thetaRef / Double(targets.count)
                    for dst in targets where dst != src {
                        rawAdj[src][dst, default: 0.0] += weightPerTarget
                        rawAdj[dst][src, default: 0.0] += weightPerTarget * (thetaRevRef / thetaRef)
                        if refEdgeReasons[dst][src] == nil {
                            refEdgeReasons[dst][src] = "symbol:\(sym)"
                        }
                    }
                }
            }
        }

        // 3b. Git Co-Change edges (theta_co = 1.4 * log(1 + support))
        let coGraph = GitCoChangeEngine.shared.coChangeGraph(for: rootURL.path)
        var coChangeEdgeCount = 0
        for (fileA, neighbors) in coGraph {
            guard let idxA = pathToIdx[fileA] else { continue }
            for (fileB, support) in neighbors {
                guard let idxB = pathToIdx[fileB], idxA != idxB, support > 0 else { continue }
                let w = thetaCoChange * log(1.0 + Double(support))
                rawAdj[idxA][idxB, default: 0.0] += w
                coChangeEdgeCount += 1
            }
        }

        // Normalize outgoing edge weights into row-stochastic transition lists
        var transitions = [[(dst: Int, prob: Double)]](repeating: [], count: n)
        var danglingNodes: [Int] = []
        for src in 0..<n {
            let neighbors = rawAdj[src]
            if neighbors.isEmpty {
                danglingNodes.append(src)
                continue
            }
            let sumW = neighbors.values.reduce(0.0, +)
            guard sumW > 0 else {
                danglingNodes.append(src)
                continue
            }
            var list: [(Int, Double)] = []
            list.reserveCapacity(neighbors.count)
            for (dst, w) in neighbors {
                list.append((dst, w / sumW))
            }
            transitions[src] = list
            totalEdgeCount += list.count
        }

        // 4. Build Personalization Vector v0 (q-log BM25 + 3x explicit seed_files boost)
        let queryTokens = tokenizeCode(trimmedQuery)
        let avgdl = max(1.0, Double(totalTokens) / Double(n))
        let k1 = 1.5
        let b = 0.75
        let q = 0.05
        let nDouble = Double(n)

        var bm25Scores = [Double](repeating: 0.0, count: n)
        var maxBM25 = 0.0
        if !queryTokens.isEmpty {
            for idx in 0..<n {
                let tfMap = fileTokenCounts[idx]
                let dl = Double(fileDocLens[idx])
                var score = 0.0
                for qt in queryTokens {
                    guard let tf = tfMap[qt], tf > 0 else { continue }
                    let nt = Double(df[qt] ?? 1)
                    let odds = max(1.0001, (nDouble - nt + 0.5) / (nt + 0.5) + 1.0)
                    let idf = (pow(odds, 1.0 - q) - 1.0) / (1.0 - q)
                    let denom = Double(tf) + k1 * (1.0 - b + b * (dl / avgdl))
                    score += idf * (Double(tf) * (k1 + 1.0)) / denom
                }
                // Extra boost for filename stem match
                let lowerName = files[idx].url.lastPathComponent.lowercased()
                for qt in queryTokens where qt.count >= 3 && lowerName.contains(qt) {
                    score += 2.5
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
            if let idx = pathToIdx[rel] {
                seedIndices.insert(idx)
            } else if let suffixMatch = files.firstIndex(where: { $0.rel.hasSuffix(trimmed) || $0.url.lastPathComponent == trimmed }) {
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

        // 5. Personalized PageRank Power Iteration with Accelerate vDSP L1 Convergence
        var r = v0
        var rNext = [Double](repeating: 0.0, count: n)
        var diffBuf = [Double](repeating: 0.0, count: n)
        var iterationsRun = 0
        var finalResidual = 0.0

        for iter in 1...maxIterations {
            iterationsRun = iter
            var danglingMass = 0.0
            for d in danglingNodes { danglingMass += r[d] }

            // Teleportation + dangling mass redistribution: rNext = ((1 - alpha) + alpha * danglingMass) * v0
            var teleportScale = (1.0 - dampingAlpha) + dampingAlpha * danglingMass
            vDSP_vsmulD(v0, 1, &teleportScale, &rNext, 1, vDSP_Length(n))

            // Sparse matrix-vector walk: rNext[dst] += alpha * r[src] * prob
            for src in 0..<n {
                let mass = dampingAlpha * r[src]
                guard mass > 0 else { continue }
                for edge in transitions[src] {
                    rNext[edge.dst] += mass * edge.prob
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

        // 6. Rank top-K files with transparent signal provenance
        let cappedK = max(1, min(topK, min(20, n)))
        let rankedIndices = (0..<n).sorted { a, b in
            if r[a] != r[b] { return r[a] > r[b] }
            return bm25Scores[a] > bm25Scores[b]
        }.prefix(cappedK)

        let elapsed = ContinuousClock.now - startClock
        let elapsedMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)

        var lines: [String] = [
            String(
                format: "Hybrid PPR Context Oracle (%d files, %d graph edges, %d co-change edges · converged in %d iters, L1=%.2e, %d ms):",
                n, totalEdgeCount, coChangeEdgeCount / 2, iterationsRun, finalResidual, elapsedMs
            )
        ]

        var topRankedURLs: [(rel: String, url: URL)] = []
        for (rank, idx) in rankedIndices.enumerated() {
            let f = files[idx]
            topRankedURLs.append((f.rel, f.url))
            var tags: [String] = []
            if seedIndices.contains(idx) { tags.append("seed") }
            if bm25Scores[idx] > 0.01 { tags.append(String(format: "bm25=%.1f", bm25Scores[idx])) }
            if let coNeighbors = coGraph[f.rel], !coNeighbors.isEmpty {
                tags.append("co-change:\(coNeighbors.count)")
            }
            if !refEdgeReasons[idx].isEmpty {
                let uniqueReasons = Array(Set(refEdgeReasons[idx].values)).sorted().prefix(2).joined(separator: ",")
                tags.append(uniqueReasons)
            }
            let tagStr = tags.isEmpty ? "" : "  [\(tags.joined(separator: " · "))]"
            lines.append(String(format: "  %d. %@  (ppr=%.4f)%@", rank + 1, f.rel, r[idx], tagStr))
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

    private static func collectSourceFiles(under rootURL: URL) -> [(rel: String, url: URL)] {
        let fm = FileManager.default
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        var results: [(rel: String, url: URL)] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]) else {
                continue
            }
            if vals.isDirectory == true {
                if ignoredDirs.contains(name) || (name.hasPrefix(".") && name != ".github") {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard vals.isRegularFile == true,
                  let size = vals.fileSize, size > 0, size <= maxFileBytes,
                  sourceExts.contains(url.pathExtension.lowercased()) else { continue }
            let rel = url.path.hasPrefix(rootPrefix) ? String(url.path.dropFirst(rootPrefix.count)) : name
            results.append((rel, url))
            if results.count >= maxIndexedFiles { break }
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
