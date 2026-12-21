//
//  AgentEvalHarness.swift
//  agent
//

import Foundation
import os

// MARK: - Native Zero-Pollution APFS CoW End-to-End Eval & Benchmark Harness
//
// Runs reproducible, real-repository evaluations inside APFS Copy-on-Write shadow clones
// (zero working-tree pollution, zero disk index files) measuring:
// 1. Cold vs. Warm vs. Incremental FSEvents `rank_context` latency (target: <20 ms warm) & Recall@K
// 2. APFS CoW Shadow verification (`verify_in_shadow`) latency & zero-pollution invariant
// 3. Online `ThrashingCycleDetector` & `CompilerDiagnosticAnchorer` precision
// 4. `SessionContextTelemetry` compaction & active tool schema stats

nonisolated enum AgentEvalHarness {
    private static let logger = Logger(subsystem: "akash.silicon", category: "AgentEvalHarness")

    struct EvalTask: Sendable {
        let id: String
        let title: String
        let query: String
        let expectedFiles: [String]
        let seedFiles: [String]
        let topK: Int
        let shadowPatch: String?
        let shadowVerifyCommand: String?

        init(
            id: String,
            title: String,
            query: String,
            expectedFiles: [String],
            seedFiles: [String] = [],
            topK: Int = 5,
            shadowPatch: String? = nil,
            shadowVerifyCommand: String? = nil
        ) {
            self.id = id
            self.title = title
            self.query = query
            self.expectedFiles = expectedFiles
            self.seedFiles = seedFiles
            self.topK = topK
            self.shadowPatch = shadowPatch
            self.shadowVerifyCommand = shadowVerifyCommand
        }
    }

    struct EvalTaskResult: Sendable {
        let id: String
        let title: String
        let passed: Bool
        let coldRankMs: Int
        let warmRankMs: Int
        let incrementalRankMs: Int
        let recallAtK: Double
        let matchedFiles: [String]
        let shadowVerifyMs: Int?
        let shadowPassed: Bool?
        let notes: String
    }

    struct EvalSuiteReport: Sendable {
        let workspacePath: String
        let timestamp: Date
        let totalTasks: Int
        let passedTasks: Int
        let passAt1: Double
        let avgColdRankMs: Double
        let avgWarmRankMs: Double
        let avgIncrementalRankMs: Double
        let avgRecallAtK: Double
        let telemetry: SessionContextTelemetry.Snapshot
        let results: [EvalTaskResult]

        func formattedMarkdown() -> String {
            var lines: [String] = [
                "# Agent Native Eval & Benchmark Report",
                "- **Workspace**: `\(workspacePath)`",
                String(format: "- **Pass@1**: %.1f%% (%d/%d tasks)", passAt1 * 100.0, passedTasks, totalTasks),
                String(
                    format: "- **PPR Context Oracle Latency**: Cold avg %.1f ms · Warm avg %.1f ms · Incremental Δ avg %.1f ms",
                    avgColdRankMs, avgWarmRankMs, avgIncrementalRankMs
                ),
                String(format: "- **Mean Recall@K**: %.1f%%", avgRecallAtK * 100.0),
                "- **Telemetry Snapshot**: estTokens=\(telemetry.estimatedContextTokens), maskedOutputs=\(telemetry.maskedToolOutputs), compactedTurns=\(telemetry.compactedTurns), activeToolSchemas=\(telemetry.activeToolSchemaCount)",
                "",
                "| Task | Pass | Cold (ms) | Warm (ms) | Incr Δ (ms) | Recall@K | Shadow (ms) | Notes |",
                "|---|---:|---:|---:|---:|---:|---:|---|",
            ]

            for r in results {
                let status = r.passed ? "PASS" : "FAIL"
                let shadowStr: String = {
                    if let ms = r.shadowVerifyMs, let ok = r.shadowPassed {
                        return "\(ms) ms (\(ok ? "OK" : "FAIL"))"
                    }
                    return "—"
                }()
                lines.append(
                    String(
                        format: "| %@ | %@ | %d | %d | %d | %.0f%% | %@ | %@ |",
                        r.title, status, r.coldRankMs, r.warmRankMs, r.incrementalRankMs,
                        r.recallAtK * 100.0, shadowStr, r.notes
                    )
                )
            }
            return lines.joined(separator: "\n")
        }
    }

    /// Executes an evaluation suite against `workspacePath` with zero working-tree mutations.
    static func runSuite(
        workspacePath: String,
        tasks: [EvalTask]
    ) async -> EvalSuiteReport {
        let canonicalRoot = URL(fileURLWithPath: workspacePath).resolvingSymlinksInPath().standardizedFileURL.path
        WorkspaceContextBridge.shared.setActiveWorkspacePath(canonicalRoot)

        var results: [EvalTaskResult] = []
        results.reserveCapacity(tasks.count)

        for (index, task) in tasks.enumerated() {
            // Force a true cold build on the first task so cold vs. warm delta is accurately measured
            if index == 0 {
                HybridPPRContextOracle.invalidateAll()
            }

            // 1. Cold (or initial) rank_context measurement
            let tCold = ContinuousClock.now
            let coldOutput = HybridPPRContextOracle.rankContext(
                query: task.query,
                seedFiles: task.seedFiles,
                topK: task.topK,
                includeSkeletons: false,
                path: canonicalRoot
            )
            let coldMs = elapsedMs(since: tCold)

            // 2. Warm cache hit measurement (zero dirty paths)
            let tWarm = ContinuousClock.now
            let warmOutput = HybridPPRContextOracle.rankContext(
                query: task.query,
                seedFiles: task.seedFiles,
                topK: task.topK,
                includeSkeletons: false,
                path: canonicalRoot
            )
            let warmMs = elapsedMs(since: tWarm)

            // 3. Incremental 1-file FSEvents invalidation measurement
            let firstRankedPath = extractRankedPaths(from: warmOutput).first
            if let rel = firstRankedPath {
                let abs = URL(fileURLWithPath: canonicalRoot).appendingPathComponent(rel).path
                HybridPPRContextOracle.invalidate(path: abs)
            }
            let tIncr = ContinuousClock.now
            _ = HybridPPRContextOracle.rankContext(
                query: task.query,
                seedFiles: task.seedFiles,
                topK: task.topK,
                includeSkeletons: false,
                path: canonicalRoot
            )
            let incrMs = elapsedMs(since: tIncr)

            // Compute Recall@K against expectedFiles
            let ranked = extractRankedPaths(from: warmOutput)
            let matched = task.expectedFiles.filter { expected in
                ranked.contains { $0 == expected || $0.hasSuffix("/" + expected) || $0.hasSuffix(expected) }
            }
            let recall: Double = task.expectedFiles.isEmpty
                ? (ranked.isEmpty ? 0.0 : 1.0)
                : Double(matched.count) / Double(task.expectedFiles.count)

            // 4. Optional APFS CoW Shadow verification (strictly promoteOnSuccess: false — zero pollution!)
            var shadowMs: Int? = nil
            var shadowOK: Bool? = nil
            var noteParts: [String] = []
            if coldOutput.contains("[cold-build]") { noteParts.append("cold->warm verified") }
            if warmOutput.contains("[warm-cache]") { noteParts.append("warm-hit") }

            if let patch = task.shadowPatch, let verifyCmd = task.shadowVerifyCommand {
                let tShadow = ContinuousClock.now
                let shadowOut = await APFSShadowWorkspace.verifyPatchInShadow(
                    patchText: patch,
                    verifyCommand: verifyCmd,
                    timeoutSeconds: 60,
                    promoteOnSuccess: false,
                    autoBisect: false
                )
                shadowMs = elapsedMs(since: tShadow)
                shadowOK = shadowOut.contains("PASS") || shadowOut.contains("exit 0") || shadowOut.contains("Verified")
                noteParts.append(shadowOK == true ? "shadow-ok" : "shadow-fail")
            }

            let passed = recall >= 0.5 && warmMs < 50 && (shadowOK ?? true)
            results.append(
                EvalTaskResult(
                    id: task.id,
                    title: task.title,
                    passed: passed,
                    coldRankMs: coldMs,
                    warmRankMs: warmMs,
                    incrementalRankMs: incrMs,
                    recallAtK: recall,
                    matchedFiles: matched,
                    shadowVerifyMs: shadowMs,
                    shadowPassed: shadowOK,
                    notes: noteParts.joined(separator: ", ")
                )
            )
        }

        let total = results.count
        let passedCount = results.filter(\.passed).count
        let passAt1 = total > 0 ? Double(passedCount) / Double(total) : 0.0
        let avgCold = total > 0 ? Double(results.map(\.coldRankMs).reduce(0, +)) / Double(total) : 0.0
        let avgWarm = total > 0 ? Double(results.map(\.warmRankMs).reduce(0, +)) / Double(total) : 0.0
        let avgIncr = total > 0 ? Double(results.map(\.incrementalRankMs).reduce(0, +)) / Double(total) : 0.0
        let avgRecall = total > 0 ? results.map(\.recallAtK).reduce(0.0, +) / Double(total) : 0.0

        logger.info("Eval suite finished: Pass@1=\(Int((passAt1 * 100).rounded()))% warmAvg=\(Int(avgWarm.rounded()))ms")

        return EvalSuiteReport(
            workspacePath: canonicalRoot,
            timestamp: Date(),
            totalTasks: total,
            passedTasks: passedCount,
            passAt1: passAt1,
            avgColdRankMs: avgCold,
            avgWarmRankMs: avgWarm,
            avgIncrementalRankMs: avgIncr,
            avgRecallAtK: avgRecall,
            telemetry: SessionContextTelemetry.shared.latest,
            results: results
        )
    }

    /// Runs a built-in, zero-pollution benchmark suite tailored to any local repository
    /// (with specialized ground-truth tasks when run against the `agent` repository itself).
    static func runBuiltInSuite(workspacePath: String) async -> EvalSuiteReport {
        let rootURL = URL(fileURLWithPath: workspacePath).resolvingSymlinksInPath().standardizedFileURL
        let isAgentRepo = FileManager.default.fileExists(
            atPath: rootURL.appendingPathComponent("agent/Services/FrontierAlgorithms.swift").path
        )

        let tasks: [EvalTask]
        if isAgentRepo {
            let harmlessShadowPatch = """
            *** Begin Patch
            *** Add File: .eval_shadow_probe.swift
            +import Foundation
            +nonisolated enum EvalShadowProbe { static let ok = true }
            *** End Patch
            """
            tasks = [
                EvalTask(
                    id: "ppr-oracle",
                    title: "PPR Context Oracle Retrieval",
                    query: "HybridPPRContextOracle personalize PageRank vDSP_svemgD rankContext",
                    expectedFiles: ["agent/Services/FrontierAlgorithms.swift", "agent/Runtime/AgentTools.swift"],
                    topK: 5
                ),
                EvalTask(
                    id: "http-400-sanitizer",
                    title: "HTTP 400 Sanitizer & OAuth Refresh",
                    query: "sanitizeChatTurns flattenToCleanTextHistory ensureFreshAccessToken streamOpenAIResponses",
                    expectedFiles: [
                        "agent/Runtime/ExternalLanguageModel.swift",
                        "agent/Runtime/ProviderClient.swift",
                        "agent/Services/ChatGPTAuthService.swift",
                    ],
                    topK: 5
                ),
                EvalTask(
                    id: "apfs-shadow-verify",
                    title: "APFS CoW Shadow Zero-Pollution Verify",
                    query: "APFSShadowWorkspace verifyPatchInShadow racePatchesInShadow clonefile",
                    expectedFiles: ["agent/Services/APFSShadowWorkspace.swift"],
                    topK: 5,
                    shadowPatch: harmlessShadowPatch,
                    shadowVerifyCommand: "swiftc -frontend -parse .eval_shadow_probe.swift"
                ),
            ]
        } else {
            tasks = [
                EvalTask(
                    id: "generic-ppr",
                    title: "Generic Repo Warm PPR Benchmark",
                    query: "main init config error request handler",
                    expectedFiles: [],
                    topK: 5
                ),
            ]
        }

        return await runSuite(workspacePath: rootURL.path, tasks: tasks)
    }

    private static func extractRankedPaths(from output: String) -> [String] {
        var paths: [String] = []
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let dotRange = trimmed.range(of: ". "),
                  Int(trimmed[..<dotRange.lowerBound]) != nil else { continue }
            let rest = trimmed[dotRange.upperBound...]
            if let parenRange = rest.range(of: "  (ppr=") {
                paths.append(String(rest[..<parenRange.lowerBound]).trimmingCharacters(in: .whitespaces))
            }
        }
        return paths
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = ContinuousClock.now - start
        return Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }
}
