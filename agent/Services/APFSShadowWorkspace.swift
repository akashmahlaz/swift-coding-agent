//
//  APFSShadowWorkspace.swift
//  agent
//

import Darwin
import Foundation
import os

// MARK: - APFS Copy-on-Write Shadow Workspace (O(1) Instant Speculative Verification)

/// Native macOS APFS Copy-on-Write shadow workspace manager.
/// Uses Darwin `copyfile(3)` with `COPYFILE_CLONE | COPYFILE_RECURSIVE` (never raw directory
/// `clonefile(2)`, per Apple's `clonefile(2)` man page) to materialize an instant, ~0 MB extra-disk
/// shadow clone of the active workspace on the same APFS volume.
///
/// The agent can apply risky multi-file patches inside the shadow clone, run `swift test` /
/// `xcodebuild` / `pytest` / `npm test`, and atomically promote ONLY modified files back to the
/// real workspace if verification succeeds — or discard the clone with zero working-tree pollution.
nonisolated enum APFSShadowWorkspace {
    struct ShadowResult: Sendable {
        let succeeded: Bool
        let promoted: Bool
        let cloneTimeMs: Int
        let verifyExitCode: Int
        let patchSummary: String
        let verifyOutput: String
        let promotedFiles: [String]
    }

    /// Runs a full speculative patch + build/test verification inside an isolated APFS CoW shadow clone.
    /// When `autoBisect` is true and a multi-file patch (`>= 2` file ops) fails verification,
    /// automatically runs Zeller's `ddmin` delta debugging across APFS CoW shadow clones to isolate
    /// the 1-minimal failing file(s) (bounded to 10 shadow evaluations).
    static func verifyPatchInShadow(
        patchText: String,
        verifyCommand: String,
        timeoutSeconds: Int = 180,
        promoteOnSuccess: Bool = true,
        autoBisect: Bool = false
    ) async -> String {
        let workspaceRootPath = WorkspaceContextBridge.shared.activeWorkspacePath ?? NSHomeDirectory()
        let workspaceURL = URL(fileURLWithPath: workspaceRootPath).standardizedFileURL
        let fm = FileManager.default

        guard fm.fileExists(atPath: workspaceURL.path) else {
            return "Error: active workspace does not exist: \(workspaceURL.path)"
        }

        let cloneStart = ContinuousClock.now
        let shadowBase = sameVolumeShadowRoot(for: workspaceURL)
        let shadowID = UUID().uuidString.prefix(8)
        let shadowURL = shadowBase.appendingPathComponent("shadow_\(shadowID)", isDirectory: true)

        do {
            try await CodingWorkspaceEngine.runOffCooperativePool {
                let localFM = FileManager.default
                if !localFM.fileExists(atPath: shadowBase.path) {
                    try localFM.createDirectory(at: shadowBase, withIntermediateDirectories: true)
                }
                try cloneWorkspaceTree(from: workspaceURL, to: shadowURL)
            }
        } catch {
            removeShadowAsync(shadowURL)
            return "Error creating APFS shadow workspace: \(error.localizedDescription)"
        }

        defer {
            removeShadowAsync(shadowURL)
        }

        let cloneElapsed = ContinuousClock.now - cloneStart
        let cloneMs = Int(cloneElapsed.components.seconds * 1000) + Int(cloneElapsed.components.attoseconds / 1_000_000_000_000_000)

        // 1. Apply the patch strictly inside the shadow workspace (never touches user's real tree)
        let (patchOK, patchSummary, touchedRelPaths) = await CodingWorkspaceEngine.runOffCooperativePool {
            applyPatchInsideShadow(
                patchText: patchText,
                shadowRoot: shadowURL,
                realRoot: workspaceURL
            )
        }
        guard patchOK else {
            var msg = """
            [APFS Shadow Clone: \(cloneMs) ms · Patch Failed · Real Workspace Untouched]
            \(patchSummary)
            """
            if let guardHint = ThrashingCycleDetector.shared.recordFailure(
                tool: "verify_in_shadow",
                target: verifyCommand,
                errorText: patchSummary
            ) {
                msg += "\n\n\(guardHint)"
            }
            return msg
        }

        // 2. Execute verification command inside the shadow workspace with login shell env
        let verifyResult = await runShadowCommand(
            command: verifyCommand,
            in: shadowURL,
            timeoutSeconds: max(5, min(timeoutSeconds, 600))
        )

        guard verifyResult.exitCode == 0 && !verifyResult.timedOut && !verifyResult.cancelled else {
            let reason = verifyResult.timedOut
                ? "timed out after \(timeoutSeconds)s"
                : (verifyResult.cancelled ? "cancelled" : "exit \(verifyResult.exitCode)")
            var response = """
            [APFS Shadow Verification FAILED (\(reason)) · Clone \(cloneMs) ms · Real Workspace Untouched]
            Patch applied in shadow:
            \(patchSummary)

            Verification output (\(verifyCommand)):
            \(truncateOutput(verifyResult.output, limit: 8_000))
            """

            if let anchored = CompilerDiagnosticAnchorer.annotateIfNeeded(
                output: verifyResult.output,
                workspaceRoot: shadowURL
            ) {
                response += "\n\n\(anchored)"
            }

            if autoBisect && !verifyResult.timedOut && !verifyResult.cancelled {
                let fileOps = parsePatchFileBlocks(patchText)
                if fileOps.count >= 2 {
                    let bisectReport = await runDDMinBisection(
                        fileOps: fileOps,
                        verifyCommand: verifyCommand,
                        workspaceURL: workspaceURL,
                        timeoutSeconds: max(5, min(timeoutSeconds, 120))
                    )
                    response += "\n\n\(bisectReport)"
                }
            }

            if let guardHint = ThrashingCycleDetector.shared.recordFailure(
                tool: "verify_in_shadow",
                target: verifyCommand,
                errorText: verifyResult.output
            ) {
                response += "\n\n\(guardHint)"
            }
            return response
        }

        ThrashingCycleDetector.shared.recordSuccess(tool: "verify_in_shadow", target: verifyCommand)

        // 3. Optionally promote verified changes back to the real workspace atomically
        var promotedList: [String] = []
        if promoteOnSuccess {
            do {
                promotedList = try await CodingWorkspaceEngine.runOffCooperativePool {
                    try promoteChanges(
                        relativePaths: touchedRelPaths,
                        from: shadowURL,
                        to: workspaceURL
                    )
                }
            } catch {
                return """
                [APFS Shadow Verification PASSED · Promotion Error: \(error.localizedDescription)]
                Verification output:
                \(truncateOutput(verifyResult.output, limit: 4_000))
                """
            }
        }

        let promoNote = promoteOnSuccess
            ? "Promoted \(promotedList.count) verified file(s) atomically to \(workspaceURL.path): \(promotedList.joined(separator: ", "))"
            : "Verification passed (promote_on_success=false; real workspace unchanged)."

        return """
        [APFS Shadow Verification PASSED (exit 0) · Clone \(cloneMs) ms]
        \(promoNote)

        Patch summary:
        \(patchSummary)

        Verification output (\(verifyCommand)):
        \(truncateOutput(verifyResult.output, limit: 6_000))
        """
    }

    // MARK: - Parallel APFS Shadow Racing (Best-of-N Winner-Takes-All with Cooperative Cancellation)

    private struct RaceCandidateOutcome: Sendable {
        let index: Int
        let succeeded: Bool
        let cloneMs: Int
        let totalMs: Int
        let exitCode: Int
        let patchSummary: String
        let verifyOutput: String
        let shadowURL: URL?
        let touchedRelPaths: [String]
        let cancelled: Bool
    }

    /// Races 2–4 competing Codex-style patches concurrently in separate APFS CoW shadow clones
    /// across Apple Silicon cores. The instant the first candidate exits `0`, `group.cancelAll()`
    /// cooperatively terminates all losing process trees (`kill(-pid, SIGTERM)`) and atomically
    /// promotes ONLY the winning candidate to the real workspace.
    static func racePatchesInShadow(
        patches: [String],
        verifyCommand: String,
        timeoutSeconds: Int = 180,
        promoteWinner: Bool = true
    ) async -> String {
        let cleanedPatches = patches
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard cleanedPatches.count >= 2 && cleanedPatches.count <= 4 else {
            return "Error: race_in_shadow requires between 2 and 4 non-empty Codex-style patches (got \(cleanedPatches.count))."
        }

        let workspaceRootPath = WorkspaceContextBridge.shared.activeWorkspacePath ?? NSHomeDirectory()
        let workspaceURL = URL(fileURLWithPath: workspaceRootPath).standardizedFileURL
        let fm = FileManager.default
        guard fm.fileExists(atPath: workspaceURL.path) else {
            return "Error: active workspace does not exist: \(workspaceURL.path)"
        }

        let raceStart = ContinuousClock.now
        let shadowBase = sameVolumeShadowRoot(for: workspaceURL)
        try? fm.createDirectory(at: shadowBase, withIntermediateDirectories: true)
        let clampedTimeout = max(5, min(timeoutSeconds, 600))

        var winner: RaceCandidateOutcome? = nil
        var outcomes: [RaceCandidateOutcome] = []

        await withTaskGroup(of: RaceCandidateOutcome.self) { group in
            for (idx, patchText) in cleanedPatches.enumerated() {
                group.addTask {
                    let candStart = ContinuousClock.now
                    let shadowID = UUID().uuidString.prefix(8)
                    let shadowURL = shadowBase.appendingPathComponent("shadow_race_\(idx + 1)_\(shadowID)", isDirectory: true)

                    do {
                        try await CodingWorkspaceEngine.runOffCooperativePool {
                            try cloneWorkspaceTree(from: workspaceURL, to: shadowURL)
                        }
                    } catch {
                        removeShadowAsync(shadowURL)
                        return RaceCandidateOutcome(
                            index: idx,
                            succeeded: false,
                            cloneMs: 0,
                            totalMs: 0,
                            exitCode: 1,
                            patchSummary: "Clone error: \(error.localizedDescription)",
                            verifyOutput: "",
                            shadowURL: nil,
                            touchedRelPaths: [],
                            cancelled: false
                        )
                    }

                    let cloneElapsed = ContinuousClock.now - candStart
                    let cloneMs = Int(cloneElapsed.components.seconds * 1000) + Int(cloneElapsed.components.attoseconds / 1_000_000_000_000_000)

                    if Task.isCancelled {
                        removeShadowAsync(shadowURL)
                        return RaceCandidateOutcome(
                            index: idx, succeeded: false, cloneMs: cloneMs, totalMs: cloneMs,
                            exitCode: 130, patchSummary: "(cancelled before patch)", verifyOutput: "",
                            shadowURL: nil, touchedRelPaths: [], cancelled: true
                        )
                    }

                    let (patchOK, patchSummary, touchedRelPaths) = await CodingWorkspaceEngine.runOffCooperativePool {
                        applyPatchInsideShadow(
                            patchText: patchText,
                            shadowRoot: shadowURL,
                            realRoot: workspaceURL
                        )
                    }
                    guard patchOK else {
                        removeShadowAsync(shadowURL)
                        let tot = ContinuousClock.now - candStart
                        let totMs = Int(tot.components.seconds * 1000) + Int(tot.components.attoseconds / 1_000_000_000_000_000)
                        return RaceCandidateOutcome(
                            index: idx, succeeded: false, cloneMs: cloneMs, totalMs: totMs,
                            exitCode: 1, patchSummary: patchSummary, verifyOutput: "",
                            shadowURL: nil, touchedRelPaths: [], cancelled: false
                        )
                    }

                    let cmdRes = await runShadowCommand(
                        command: verifyCommand,
                        in: shadowURL,
                        timeoutSeconds: clampedTimeout
                    )
                    let tot = ContinuousClock.now - candStart
                    let totMs = Int(tot.components.seconds * 1000) + Int(tot.components.attoseconds / 1_000_000_000_000_000)
                    let passed = (cmdRes.exitCode == 0 && !cmdRes.timedOut && !cmdRes.cancelled)

                    if !passed {
                        removeShadowAsync(shadowURL)
                        return RaceCandidateOutcome(
                            index: idx, succeeded: false, cloneMs: cloneMs, totalMs: totMs,
                            exitCode: cmdRes.exitCode, patchSummary: patchSummary, verifyOutput: cmdRes.output,
                            shadowURL: nil, touchedRelPaths: touchedRelPaths, cancelled: cmdRes.cancelled
                        )
                    }

                    return RaceCandidateOutcome(
                        index: idx, succeeded: true, cloneMs: cloneMs, totalMs: totMs,
                        exitCode: 0, patchSummary: patchSummary, verifyOutput: cmdRes.output,
                        shadowURL: shadowURL, touchedRelPaths: touchedRelPaths, cancelled: false
                    )
                }
            }

            while let outcome = await group.next() {
                outcomes.append(outcome)
                if outcome.succeeded && winner == nil {
                    winner = outcome
                    group.cancelAll()
                } else if let leftoverShadow = outcome.shadowURL {
                    removeShadowAsync(leftoverShadow)
                }
            }
        }

        let raceElapsed = ContinuousClock.now - raceStart
        let raceMs = Int(raceElapsed.components.seconds * 1000) + Int(raceElapsed.components.attoseconds / 1_000_000_000_000_000)

        if let win = winner, let winShadow = win.shadowURL {
            defer { removeShadowAsync(winShadow) }
            ThrashingCycleDetector.shared.recordSuccess(tool: "race_in_shadow", target: verifyCommand)

            var promoNote = "Winning candidate #\(win.index + 1) passed (promote_winner=false; real workspace unchanged)."
            if promoteWinner {
                do {
                    let promoted = try await CodingWorkspaceEngine.runOffCooperativePool {
                        try promoteChanges(
                            relativePaths: win.touchedRelPaths,
                            from: winShadow,
                            to: workspaceURL
                        )
                    }
                    promoNote = "Atomically promoted candidate #\(win.index + 1) (\(promoted.count) file(s): \(promoted.joined(separator: ", "))) to \(workspaceURL.path)."
                } catch {
                    return "[APFS Shadow Race WON by Candidate #\(win.index + 1) · Promotion Error: \(error.localizedDescription)]"
                }
            }

            let standings = outcomes.sorted { $0.index < $1.index }.map { o -> String in
                let status = o.index == win.index
                    ? "WINNER (exit 0, \(o.totalMs) ms, clone \(o.cloneMs) ms)"
                    : (o.cancelled ? "cancelled cooperatively" : "failed (exit \(o.exitCode), \(o.totalMs) ms)")
                return "  Candidate #\(o.index + 1): \(status)"
            }.joined(separator: "\n")

            return """
            [APFS Parallel Shadow Race WON by Candidate #\(win.index + 1) · Total \(raceMs) ms]
            \(promoNote)

            Race standings:
            \(standings)

            Winning patch summary:
            \(win.patchSummary)

            Verification output (\(verifyCommand)):
            \(truncateOutput(win.verifyOutput, limit: 5_000))
            """
        }

        let summaryLines = outcomes.sorted { $0.index < $1.index }.map { o -> String in
            let snippet = truncateOutput(o.verifyOutput.isEmpty ? o.patchSummary : o.verifyOutput, limit: 1_800)
            return "--- Candidate #\(o.index + 1) (exit \(o.exitCode), \(o.totalMs) ms) ---\n\(snippet)"
        }.joined(separator: "\n\n")

        var failResponse = """
        [APFS Parallel Shadow Race FAILED (0/\(cleanedPatches.count) passed) · Total \(raceMs) ms · Real Workspace Untouched]

        \(summaryLines)
        """
        if let firstFail = outcomes.first(where: { !$0.verifyOutput.isEmpty }),
           let guardHint = ThrashingCycleDetector.shared.recordFailure(
               tool: "race_in_shadow",
               target: verifyCommand,
               errorText: firstFail.verifyOutput
           ) {
            failResponse += "\n\n\(guardHint)"
        }
        return failResponse
    }

    // MARK: - Zeller's `ddmin` Multi-File Patch Bisection

    private struct PatchFileBlock: Sendable {
        let label: String
        let rawLines: [String]
    }

    /// Splits a Codex-style patch envelope into individual file operation blocks (`*** Add/Update/Delete File:`).
    private static func parsePatchFileBlocks(_ patchText: String) -> [PatchFileBlock] {
        let rawLines = patchText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let beginIdx = rawLines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "*** Begin Patch" }),
              let endIdx = rawLines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "*** End Patch" }),
              beginIdx < endIdx else {
            return []
        }

        let opHeaders = ["*** Add File: ", "*** Update File: ", "*** Delete File: "]
        var blocks: [PatchFileBlock] = []
        var currentLabel: String? = nil
        var currentLines: [String] = []

        for idx in (beginIdx + 1)..<endIdx {
            let line = rawLines[idx]
            if let matchedHeader = opHeaders.first(where: { line.hasPrefix($0) }) {
                if let label = currentLabel, !currentLines.isEmpty {
                    blocks.append(PatchFileBlock(label: label, rawLines: currentLines))
                }
                currentLabel = String(line.dropFirst(matchedHeader.count)).trimmingCharacters(in: .whitespaces)
                currentLines = [line]
            } else if currentLabel != nil {
                currentLines.append(line)
            }
        }
        if let label = currentLabel, !currentLines.isEmpty {
            blocks.append(PatchFileBlock(label: label, rawLines: currentLines))
        }
        return blocks
    }

    /// Runs Zeller's `ddmin` delta debugging algorithm over `fileOps` to find the 1-minimal failing subset
    /// of file operations in at most `maxEvaluations` APFS CoW shadow evaluations.
    private static func runDDMinBisection(
        fileOps: [PatchFileBlock],
        verifyCommand: String,
        workspaceURL: URL,
        timeoutSeconds: Int,
        maxEvaluations: Int = 10
    ) async -> String {
        let bisectStart = ContinuousClock.now
        var subset = fileOps
        var n = 2
        var evaluations = 0
        let shadowBase = sameVolumeShadowRoot(for: workspaceURL)

        func failsInShadow(_ candidateOps: [PatchFileBlock]) async -> Bool {
            guard !candidateOps.isEmpty, evaluations < maxEvaluations else { return false }
            evaluations += 1
            let reconstructed = "*** Begin Patch\n"
                + candidateOps.flatMap(\.rawLines).joined(separator: "\n")
                + "\n*** End Patch"

            let shadowURL = shadowBase.appendingPathComponent("shadow_ddmin_\(UUID().uuidString.prefix(8))", isDirectory: true)
            do {
                try await CodingWorkspaceEngine.runOffCooperativePool {
                    try cloneWorkspaceTree(from: workspaceURL, to: shadowURL)
                }
            } catch {
                removeShadowAsync(shadowURL)
                return false
            }
            defer { removeShadowAsync(shadowURL) }

            let (ok, _, _) = await CodingWorkspaceEngine.runOffCooperativePool {
                applyPatchInsideShadow(patchText: reconstructed, shadowRoot: shadowURL, realRoot: workspaceURL)
            }
            guard ok else { return true }
            let res = await runShadowCommand(command: verifyCommand, in: shadowURL, timeoutSeconds: timeoutSeconds)
            return res.exitCode != 0 && !res.cancelled
        }

        while subset.count >= 2 && evaluations < maxEvaluations {
            let chunkSize = max(1, (subset.count + n - 1) / n)
            var reduced = false

            // 1. Try subsets (Delta_i): if any small subset alone fails, jump straight to it
            var start = 0
            while start < subset.count && evaluations < maxEvaluations {
                let end = min(subset.count, start + chunkSize)
                let delta = Array(subset[start..<end])
                if delta.count < subset.count {
                    if await failsInShadow(delta) {
                        subset = delta
                        n = 2
                        reduced = true
                        break
                    }
                }
                start = end
            }
            if reduced { continue }

            // 2. Try complements (Nabla_i = subset \ Delta_i) when n > 2
            if n > 2 {
                start = 0
                while start < subset.count && evaluations < maxEvaluations {
                    let end = min(subset.count, start + chunkSize)
                    let nabla = Array(subset[0..<start]) + Array(subset[end..<subset.count])
                    if !nabla.isEmpty && nabla.count < subset.count {
                        if await failsInShadow(nabla) {
                            subset = nabla
                            n = max(n - 1, 2)
                            reduced = true
                            break
                        }
                    }
                    start = end
                }
                if reduced { continue }
            }

            // 3. Increase granularity until 1-minimal
            if n >= subset.count { break }
            n = min(n * 2, subset.count)
        }

        let elapsed = ContinuousClock.now - bisectStart
        let elapsedMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        let culprits = subset.map(\.label).joined(separator: ", ")
        return "[Zeller ddmin Bisection: isolated \(subset.count) of \(fileOps.count) file(s) in \(evaluations) shadow evals (\(elapsedMs) ms) -> 1-minimal failing culprit(s): \(culprits)]"
    }

    // MARK: - APFS CoW Clone Implementation (`copyfile(3)` + `COPYFILE_CLONE | COPYFILE_RECURSIVE`)

    /// Reaps any orphaned `shadow_*` directories older than 1 hour (e.g. from a hard crash).
    static func cleanupStaleShadows(for workspaceURL: URL) {
        DispatchQueue.global(qos: .background).async {
            let root = sameVolumeShadowRoot(for: workspaceURL)
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            let cutoff = Date().addingTimeInterval(-3600)
            for item in items where item.lastPathComponent.hasPrefix("shadow_") {
                let mod = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if mod < cutoff {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    private static func sameVolumeShadowRoot(for workspaceURL: URL) -> URL {
        // Prefer user Caches or system temporaryDirectory on the SAME APFS volume — NEVER pollute
        // the user's parent directory (e.g. `~/work/.agent_shadows`).
        let fm = FileManager.default
        let cachesBase = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches", isDirectory: true)
        let tempBase = fm.temporaryDirectory

        var wsStat = stat()
        let hasWsStat = (stat(workspaceURL.path, &wsStat) == 0)

        for candidate in [cachesBase, tempBase] {
            let probePath = fm.fileExists(atPath: candidate.path)
                ? candidate.path
                : candidate.deletingLastPathComponent().path
            var candStat = stat()
            if hasWsStat && stat(probePath, &candStat) == 0 && wsStat.st_dev == candStat.st_dev {
                let target = candidate.appendingPathComponent("akash.silicon/shadows", isDirectory: true)
                if (try? fm.createDirectory(at: target, withIntermediateDirectories: true)) != nil {
                    return target
                }
            }
        }

        // Cross-volume fallback (external SSD): use tempBase cleanly (copyfile falls back to recursive copy)
        return tempBase.appendingPathComponent("akash.silicon/shadows", isDirectory: true)
    }

    private static func cloneWorkspaceTree(from src: URL, to dst: URL) throws {
        guard let state = copyfile_state_alloc() else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOMEM), userInfo: [NSLocalizedDescriptionKey: "copyfile_state_alloc failed"])
        }
        defer { copyfile_state_free(state) }

        // COPYFILE_CLONE attempts APFS CoW clone first and automatically falls back to data copy
        // if the underlying filesystem does not support clones (non-APFS / EXDEV).
        // Avoids C status callback pointer casts (PAC-safe on Apple Silicon arm64e & faster).
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW_SRC)
        let rc = copyfile(src.path, dst.path, state, flags)
        if rc != 0 {
            let err = errno
            if err == ENOTSUP || err == EXDEV {
                let fallbackFlags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW_SRC)
                let rc2 = copyfile(src.path, dst.path, state, fallbackFlags)
                if rc2 != 0 {
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(errno),
                        userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]
                    )
                }
            } else {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(err),
                    userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))]
                )
            }
        }

        // Remove any transient git lockfiles copied into the shadow clone so git commands never block
        let fm = FileManager.default
        for lockRel in [".git/index.lock", ".git/HEAD.lock", ".git/shallow.lock"] {
            let lockURL = dst.appendingPathComponent(lockRel)
            if fm.fileExists(atPath: lockURL.path) {
                try? fm.removeItem(at: lockURL)
            }
        }
    }

    // MARK: - Shadow Patch Application & Promotion

    private static func applyPatchInsideShadow(
        patchText: String,
        shadowRoot: URL,
        realRoot: URL
    ) -> (ok: Bool, summary: String, touchedRelativePaths: [String]) {
        // Rewrite absolute real-workspace paths inside patch headers to relative paths so
        // `applyPatch` resolves them strictly inside `shadowRoot`.
        let realPrefix = realRoot.path.hasSuffix("/") ? realRoot.path : realRoot.path + "/"
        var rewrittenLines: [String] = []
        var touchedRel: [String] = []

        for line in patchText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let headers = ["*** Add File: ", "*** Update File: ", "*** Delete File: ", "*** Move to: "]
            var matchedHeader: String? = nil
            for h in headers where line.hasPrefix(h) {
                matchedHeader = h
                break
            }
            if let h = matchedHeader {
                var rawPath = String(line.dropFirst(h.count)).trimmingCharacters(in: .whitespaces)
                if rawPath.hasPrefix(realPrefix) {
                    rawPath = String(rawPath.dropFirst(realPrefix.count))
                } else if rawPath.hasPrefix("/") {
                    // Refuse to mutate files outside the shadow workspace
                    return (false, "Error: shadow verification only allows paths inside the active workspace (\(realRoot.path)); got \(rawPath).", [])
                }
                touchedRel.append(rawPath)
                rewrittenLines.append("\(h)\(shadowRoot.appendingPathComponent(rawPath).standardizedFileURL.path)")
            } else {
                rewrittenLines.append(line)
            }
        }

        let rewrittenPatch = rewrittenLines.joined(separator: "\n")
        let result = CodingWorkspaceEngine.shared.applyPatch(rewrittenPatch, saveCheckpoints: false)
        let ok = !result.hasPrefix("Error")
        return (ok, result, Array(NSOrderedSet(array: touchedRel).compactMap { $0 as? String }))
    }

    private static func removeShadowAsync(_ url: URL) {
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func promoteChanges(
        relativePaths: [String],
        from shadowRoot: URL,
        to realRoot: URL
    ) throws -> [String] {
        let fm = FileManager.default
        var promoted: [String] = []
        var batchBackups: [(url: URL, originalData: Data?)] = []

        for rel in relativePaths {
            let shadowFile = shadowRoot.appendingPathComponent(rel).standardizedFileURL
            let realFile = realRoot.appendingPathComponent(rel).standardizedFileURL

            let prevData = try? Data(contentsOf: realFile)
            batchBackups.append((realFile, prevData))

            if fm.fileExists(atPath: shadowFile.path) {
                let parent = realFile.deletingLastPathComponent()
                if !fm.fileExists(atPath: parent.path) {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                let data = try Data(contentsOf: shadowFile)
                if let prevData {
                    EditCheckpointStore.savePreEditBackup(of: realFile, originalData: prevData)
                }
                try data.write(to: realFile, options: .atomic)
                HashlineSnapshotStore.shared.invalidate(path: realFile.path)
                HybridPPRContextOracle.invalidate(path: realFile.path)
                promoted.append(rel)
            } else if fm.fileExists(atPath: realFile.path) {
                if let prevData {
                    EditCheckpointStore.savePreEditBackup(of: realFile, originalData: prevData)
                }
                try fm.removeItem(at: realFile)
                HashlineSnapshotStore.shared.invalidate(path: realFile.path)
                HybridPPRContextOracle.invalidate(path: realFile.path)
                promoted.append("deleted:\(rel)")
            }
        }

        if !batchBackups.isEmpty {
            EditCheckpointStore.recordBatchCheckpoint(entries: batchBackups)
        }
        return promoted
    }

    // MARK: - Shadow Command Execution (Process-Group Isolated)

    private struct ShadowCmdOutcome: Sendable {
        let output: String
        let exitCode: Int
        let timedOut: Bool
        let cancelled: Bool
    }

    private static func runShadowCommand(
        command: String,
        in shadowRoot: URL,
        timeoutSeconds: Int
    ) async -> ShadowCmdOutcome {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-c", command]
        proc.currentDirectoryURL = shadowRoot
        proc.environment = CodingWorkspaceEngine.shared.resolvedLoginEnvironment()
        proc.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = outPipe

        do {
            try proc.run()
        } catch {
            return ShadowCmdOutcome(output: "Error launching verify command: \(error.localizedDescription)", exitCode: 1, timedOut: false, cancelled: false)
        }
        // Close parent's write end immediately so EOF arrives cleanly when the child exits.
        try? outPipe.fileHandleForWriting.close()

        let pid = proc.processIdentifier
        if pid > 0 { _ = setpgid(pid, pid) }
        let cancelFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        let maxCaptureBytes = 4 * 1024 * 1024

        func terminateTree() {
            if pid > 0 { _ = kill(-pid, SIGTERM) }
            if proc.isRunning { proc.terminate() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.45) {
                if proc.isRunning && pid > 0 {
                    _ = kill(-pid, SIGKILL)
                }
            }
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { try? outPipe.fileHandleForReading.close() }
                    let fd = outPipe.fileHandleForReading.fileDescriptor
                    let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
                    var data = Data()
                    var droppedBytes = 0
                    var buf = [UInt8](repeating: 0, count: 8192)
                    var lastProgressEmit = ContinuousClock.now - .seconds(1)

                    func emitTailProgress() {
                        let now = ContinuousClock.now
                        guard (now - lastProgressEmit) >= .milliseconds(250) else { return }
                        lastProgressEmit = now
                        let tailSlice = data.suffix(512)
                        if let s = String(data: tailSlice, encoding: .utf8), !s.isEmpty {
                            let lastLine = s.components(separatedBy: .newlines)
                                .reversed()
                                .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?
                                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            if !lastLine.isEmpty {
                                let clipped = lastLine.count > 72 ? String(lastLine.prefix(71)) + "…" : lastLine
                                ExecutionTraceBus.shared.emit(.toolProgress(
                                    toolName: "verify_in_shadow",
                                    target: command,
                                    statusLine: clipped
                                ))
                            }
                        }
                    }

                    func appendCapped(_ bytes: ArraySlice<UInt8>) {
                        if data.count < maxCaptureBytes {
                            let room = maxCaptureBytes - data.count
                            data.append(contentsOf: bytes.prefix(room))
                            if bytes.count > room { droppedBytes += (bytes.count - room) }
                        } else {
                            droppedBytes += bytes.count
                        }
                    }

                    while true {
                        if cancelFlag.withLock({ $0 }) {
                            terminateTree()
                            let text = String(data: data, encoding: .utf8) ?? ""
                            continuation.resume(returning: ShadowCmdOutcome(output: text, exitCode: 130, timedOut: false, cancelled: true))
                            return
                        }
                        let rem = deadline.timeIntervalSinceNow
                        if rem <= 0 {
                            terminateTree()
                            let text = String(data: data, encoding: .utf8) ?? ""
                            continuation.resume(returning: ShadowCmdOutcome(output: text, exitCode: 124, timedOut: true, cancelled: false))
                            return
                        }
                        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                        let ready = poll(&pfd, 1, Int32(min(200, max(10, rem * 1000))))
                        if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                            let n = read(fd, &buf, buf.count)
                            if n > 0 {
                                appendCapped(buf[0..<n])
                                emitTailProgress()
                            } else {
                                break
                            }
                        } else if ready > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                            break
                        } else if !proc.isRunning {
                            while true {
                                var dp = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                                guard poll(&dp, 1, 10) > 0, (dp.revents & Int16(POLLIN)) != 0 else { break }
                                let n = read(fd, &buf, buf.count)
                                if n > 0 { appendCapped(buf[0..<n]) } else { break }
                            }
                            break
                        }
                    }

                    proc.waitUntilExit()
                    let wasCancelled = cancelFlag.withLock { $0 }
                    var text = String(data: data, encoding: .utf8) ?? ""
                    if droppedBytes > 0 {
                        text += "\n… [output capped at 4 MB; \(droppedBytes) additional bytes omitted]"
                    }
                    continuation.resume(returning: ShadowCmdOutcome(
                        output: text,
                        exitCode: wasCancelled ? 130 : Int(proc.terminationStatus),
                        timedOut: false,
                        cancelled: wasCancelled
                    ))
                }
            }
        } onCancel: {
            cancelFlag.withLock { $0 = true }
            terminateTree()
        }
    }

    private static func truncateOutput(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed.isEmpty ? "(no output)" : trimmed }
        let head = String(trimmed.prefix(limit / 3))
        let tail = String(trimmed.suffix((limit * 2) / 3))
        return "\(head)\n… [truncated \(trimmed.count - limit) chars] …\n\(tail)"
    }
}
