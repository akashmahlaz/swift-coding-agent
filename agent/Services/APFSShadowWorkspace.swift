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
    static func verifyPatchInShadow(
        patchText: String,
        verifyCommand: String,
        timeoutSeconds: Int = 180,
        promoteOnSuccess: Bool = true
    ) async -> String {
        let workspaceRootPath = WorkspaceContextBridge.shared.activeWorkspacePath ?? NSHomeDirectory()
        let workspaceURL = URL(fileURLWithPath: workspaceRootPath).standardizedFileURL
        let fm = FileManager.default

        guard fm.fileExists(atPath: workspaceURL.path) else {
            return "Error: active workspace does not exist: \(workspaceURL.path)"
        }

        // Create shadow clone directory on the SAME volume as the workspace so APFS CoW succeeds
        // (avoids EXDEV cross-volume copy failures when workspace is on an external APFS SSD).
        let cloneStart = ContinuousClock.now
        let shadowBase = sameVolumeShadowRoot(for: workspaceURL)
        let shadowID = UUID().uuidString.prefix(8)
        let shadowURL = shadowBase.appendingPathComponent("shadow_\(shadowID)", isDirectory: true)

        do {
            if !fm.fileExists(atPath: shadowBase.path) {
                try fm.createDirectory(at: shadowBase, withIntermediateDirectories: true)
            }
            try cloneWorkspaceTree(from: workspaceURL, to: shadowURL)
        } catch {
            try? fm.removeItem(at: shadowURL)
            return "Error creating APFS shadow workspace: \(error.localizedDescription)"
        }

        defer {
            try? fm.removeItem(at: shadowURL)
        }

        let cloneElapsed = ContinuousClock.now - cloneStart
        let cloneMs = Int(cloneElapsed.components.seconds * 1000) + Int(cloneElapsed.components.attoseconds / 1_000_000_000_000_000)

        // 1. Apply the patch strictly inside the shadow workspace (never touches user's real tree)
        let (patchOK, patchSummary, touchedRelPaths) = applyPatchInsideShadow(
            patchText: patchText,
            shadowRoot: shadowURL,
            realRoot: workspaceURL
        )
        guard patchOK else {
            return """
            [APFS Shadow Clone: \(cloneMs) ms · Patch Failed · Real Workspace Untouched]
            \(patchSummary)
            """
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
            return """
            [APFS Shadow Verification FAILED (\(reason)) · Clone \(cloneMs) ms · Real Workspace Untouched]
            Patch applied in shadow:
            \(patchSummary)

            Verification output (\(verifyCommand)):
            \(truncateOutput(verifyResult.output, limit: 8_000))
            """
        }

        // 3. Optionally promote verified changes back to the real workspace atomically
        var promotedList: [String] = []
        if promoteOnSuccess {
            do {
                promotedList = try promoteChanges(
                    relativePaths: touchedRelPaths,
                    from: shadowURL,
                    to: workspaceURL
                )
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

    // MARK: - APFS CoW Clone Implementation (`copyfile(3)` + `COPYFILE_CLONE | COPYFILE_RECURSIVE`)

    private static func sameVolumeShadowRoot(for workspaceURL: URL) -> URL {
        // Place shadow root in user's home Caches if on the same volume as workspace,
        // otherwise place a hidden temp dir next to the workspace's parent on the same APFS volume.
        let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches", isDirectory: true)
        let sameDev: Bool = {
            var st1 = stat()
            var st2 = stat()
            guard stat(workspaceURL.path, &st1) == 0, stat(cachesBase.path, &st2) == 0 else { return false }
            return st1.st_dev == st2.st_dev
        }()
        if sameDev {
            return cachesBase.appendingPathComponent("akash.agent/shadows", isDirectory: true)
        }
        return workspaceURL.deletingLastPathComponent().appendingPathComponent(".agent_shadows", isDirectory: true)
    }

    private static func cloneWorkspaceTree(from src: URL, to dst: URL) throws {
        guard let state = copyfile_state_alloc() else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOMEM), userInfo: [NSLocalizedDescriptionKey: "copyfile_state_alloc failed"])
        }
        defer { copyfile_state_free(state) }

        // Skip transient git lockfiles that would poison a cloned repository
        let skipCallback: copyfile_callback_t = { what, stage, _, srcPath, _, _ in
            guard stage == COPYFILE_START, let srcPath else { return COPYFILE_CONTINUE }
            let path = String(cString: srcPath)
            if path.hasSuffix("/.git/index.lock")
                || path.hasSuffix("/.git/HEAD.lock")
                || path.hasSuffix("/.git/shallow.lock")
                || path.hasSuffix("/.agent_shadows") {
                return COPYFILE_SKIP
            }
            _ = what
            return COPYFILE_CONTINUE
        }

        var cb = skipCallback
        withUnsafePointer(to: &cb) { ptr in
            _ = copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), UnsafeRawPointer(ptr.pointee))
        }

        // COPYFILE_CLONE attempts APFS CoW clone first and automatically falls back to data copy
        // if the underlying filesystem does not support clones (non-APFS / EXDEV).
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW_SRC)
        let rc = copyfile(src.path, dst.path, state, flags)
        if rc != 0 {
            let err = errno
            // Explicit fallback to non-clone recursive copy if EXDEV / ENOTSUP
            if err == ENOTSUP || err == EXDEV {
                let fallbackFlags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW_SRC)
                let rc2 = copyfile(src.path, dst.path, state, fallbackFlags)
                if rc2 == 0 { return }
            }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(err))]
            )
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
                promoted.append(rel)
            } else if fm.fileExists(atPath: realFile.path) {
                if let prevData {
                    EditCheckpointStore.savePreEditBackup(of: realFile, originalData: prevData)
                }
                try fm.removeItem(at: realFile)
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

        let pid = proc.processIdentifier
        if pid > 0 { _ = setpgid(pid, pid) }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let fd = outPipe.fileHandleForReading.fileDescriptor
                    let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
                    var data = Data()
                    var buf = [UInt8](repeating: 0, count: 8192)

                    while true {
                        if Task.isCancelled {
                            if pid > 0 { _ = kill(-pid, SIGTERM) }
                            proc.terminate()
                            let text = String(data: data, encoding: .utf8) ?? ""
                            continuation.resume(returning: ShadowCmdOutcome(output: text, exitCode: 130, timedOut: false, cancelled: true))
                            return
                        }
                        let rem = deadline.timeIntervalSinceNow
                        if rem <= 0 {
                            if pid > 0 { _ = kill(-pid, SIGTERM) }
                            proc.terminate()
                            let text = String(data: data, encoding: .utf8) ?? ""
                            continuation.resume(returning: ShadowCmdOutcome(output: text, exitCode: 124, timedOut: true, cancelled: false))
                            return
                        }
                        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                        let ready = poll(&pfd, 1, Int32(min(200, max(10, rem * 1000))))
                        if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                            let n = read(fd, &buf, buf.count)
                            if n > 0 {
                                data.append(contentsOf: buf[0..<n])
                            } else {
                                break
                            }
                        } else if ready > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                            break
                        } else if !proc.isRunning {
                            // Drain remaining bytes
                            while true {
                                var dp = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                                guard poll(&dp, 1, 10) > 0, (dp.revents & Int16(POLLIN)) != 0 else { break }
                                let n = read(fd, &buf, buf.count)
                                if n > 0 { data.append(contentsOf: buf[0..<n]) } else { break }
                            }
                            break
                        }
                    }

                    proc.waitUntilExit()
                    let text = String(data: data, encoding: .utf8) ?? ""
                    continuation.resume(returning: ShadowCmdOutcome(
                        output: text,
                        exitCode: Int(proc.terminationStatus),
                        timedOut: false,
                        cancelled: false
                    ))
                }
            }
        } onCancel: {
            if pid > 0 { _ = kill(-pid, SIGTERM) }
            if proc.isRunning { proc.terminate() }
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
