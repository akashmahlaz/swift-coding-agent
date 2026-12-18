//
//  CodingWorkspaceEngine.swift
//  agent
//

import Darwin
import Foundation
import os

// MARK: - Lock-Protected Active Workspace Context Bridge

/// Thread-safe bridge storing the active thread's default working directory (`cwd`).
/// This is NEVER a sandbox/cage: relative paths resolve against `activeWorkspacePath`
/// (falling back to `$HOME`), while absolute paths anywhere on the Mac work directly.
nonisolated final class WorkspaceContextBridge: Sendable {
    static let shared = WorkspaceContextBridge()

    private let lock = OSAllocatedUnfairLock<String?>(initialState: nil)

    private init() {}

    var activeWorkspacePath: String? {
        lock.withLock { $0 }
    }

    func setActiveWorkspacePath(_ path: String?) {
        let cleaned = path?.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock { $0 = (cleaned?.isEmpty == true) ? nil : cleaned }
    }

    /// Resolves a user/model path into a standardized file URL without restricting access.
    func resolveURL(for rawPath: String?) -> URL {
        let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let defaultRoot = activeWorkspacePath ?? NSHomeDirectory()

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
        return URL(fileURLWithPath: defaultRoot)
            .appendingPathComponent(trimmed)
            .standardizedFileURL
    }
}

// MARK: - Native Off-MainActor Coding Engine (Zero Bloat, Zero Permission Popups)

/// Dedicated Swift `actor` handling all local filesystem inspection, symbol repo-mapping,
/// atomic Search/Replace patching, code search, and persistent `/bin/zsh` execution
/// completely off `@MainActor` so SwiftUI stays locked at 120fps.
actor CodingWorkspaceEngine {
    static let shared = CodingWorkspaceEngine()

    private static let ignoredDirectoryNames: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", "DerivedData", "Pods",
        "build", "dist", ".next", ".nuxt", "target", ".venv", "venv",
        "__pycache__", ".swiftpm", "xcuserdata", ".gradle", ".idea", "vendor"
    ]

    private static let sourceExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go",
        "c", "h", "cc", "cpp", "hpp", "m", "mm", "java", "kt", "kts", "rb", "sh", "zsh"
    ]

    private static let symbolRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^\s*(?:(?:public|private|fileprivate|internal|open|final|nonisolated|static|class|override|mutating|async|export|default|pub|async)\s+)*(?:struct|class|actor|enum|protocol|extension|func|def|interface|type|function|fn|trait|impl)\s+[A-Za-z_][A-Za-z0-9_<>:\s,\(\)\-\>\.\?]*"#,
        options: []
    )

    private var shellSession: PersistentZshSession?

    private init() {}

    // MARK: - 1. Compact Symbol Repo Map (~1k tokens)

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
        var skippedDirs = 0

        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            guard let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]) else {
                continue
            }
            if values.isDirectory == true {
                if Self.ignoredDirectoryNames.contains(name) || (name.hasPrefix(".") && name != ".github") {
                    enumerator.skipDescendants()
                    skippedDirs += 1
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
                lines.append("… [Repo map reached \(charBudget) char budget; pass a narrower subdirectory path to inspect more]")
                break
            }
            lines.append(block)
            totalChars += block.count + 1
        }

        if totalFound > cappedMaxFiles {
            lines.append("[Showing \(cappedMaxFiles) of \(totalFound)+ files. Pass a subdirectory path to drill in.]")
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

    // MARK: - 2. Token-Safe Line-Range File Reader

    func readFile(path: String, startLine: Int? = nil, endLine: Int? = nil) -> String {
        let url = WorkspaceContextBridge.shared.resolveURL(for: path)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return "Error: file not found at \(url.path)"
        }
        if isDir.boolValue {
            return "Error: \(url.path) is a directory. Use repo_map to inspect directories."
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

        let charBudget = 24_000
        var out: [String] = ["File: \(url.path) (lines \(requestedStart)-\(clampedEnd) of \(totalLines))"]
        var charCount = out[0].count
        var actualEnd = requestedStart - 1

        for lineIdx in (requestedStart - 1)..<clampedEnd {
            let formatted = "\(lineIdx + 1): \(allLines[lineIdx])"
            if charCount + formatted.count + 1 > charBudget && actualEnd >= requestedStart {
                out.append("… [Truncated at \(charBudget) chars; call read_file with start_line=\(lineIdx + 1) to continue]")
                break
            }
            out.append(formatted)
            charCount += formatted.count + 1
            actualEnd = lineIdx + 1
        }

        if actualEnd < totalLines {
            out.append("[Showing lines \(requestedStart)-\(actualEnd) of \(totalLines). Pass start_line/end_line for more.]")
        }
        return out.joined(separator: "\n")
    }

    // MARK: - 3. High-Speed Native Code Search (ripgrep if present, pure-Swift fallback)

    func searchCode(query: String, path: String? = nil, fileGlob: String? = nil, maxMatches: Int = 40) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Error: query cannot be empty." }

        let rootURL = WorkspaceContextBridge.shared.resolveURL(for: path).resolvingSymlinksInPath()
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootURL.path) else {
            return "Error: search path does not exist: \(rootURL.path)"
        }

        let limit = max(1, min(maxMatches, 80))

        // Fast path: native ripgrep if installed on this Mac (respects .gitignore automatically)
        let rgCandidates = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg"]
        if let rgPath = rgCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
            if let rgOutput = runRipgrep(rgPath: rgPath, query: trimmed, rootURL: rootURL, fileGlob: fileGlob, limit: limit) {
                return rgOutput
            }
        }

        // Pure-Swift zero-dependency fallback
        return runPureSwiftSearch(query: trimmed, rootURL: rootURL, fileGlob: fileGlob, limit: limit)
    }

    private func runRipgrep(
        rgPath: String,
        query: String,
        rootURL: URL,
        fileGlob: String?,
        limit: Int
    ) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: rgPath)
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
        process.arguments = args

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let text = String(data: data, encoding: .utf8) ?? ""
        let rawLines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        if rawLines.isEmpty {
            return "No matches for \"\(query)\" in \(rootURL.path)."
        }

        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        var formatted: [String] = []
        for line in rawLines.prefix(limit) {
            let rel = line.hasPrefix(rootPrefix) ? String(line.dropFirst(rootPrefix.count)) : line
            formatted.append(rel.count > 220 ? String(rel.prefix(220)) + "…" : rel)
        }
        if rawLines.count > limit {
            formatted.append("[Showing first \(limit) of \(rawLines.count) matches. Narrow query or path.]")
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

    // MARK: - 4. Atomic Search/Replace Editor & File Creator (Zero Permission Popups)

    func editFile(
        path: String,
        oldText: String?,
        newText: String,
        replaceAll: Bool = false
    ) -> String {
        let url = WorkspaceContextBridge.shared.resolveURL(for: path)
        let fm = FileManager.default
        let targetOld = oldText ?? ""

        // Creating a new file or full overwrite when old_text is omitted/empty
        if targetOld.isEmpty {
            do {
                let parent = url.deletingLastPathComponent()
                if !fm.fileExists(atPath: parent.path) {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                guard let data = newText.data(using: .utf8) else {
                    return "Error: failed to UTF-8 encode content."
                }
                let existed = fm.fileExists(atPath: url.path)
                try data.write(to: url, options: .atomic)
                let lineCount = newText.isEmpty ? 0 : newText.components(separatedBy: .newlines).count
                return existed
                    ? "Wrote \(url.path) (\(lineCount) lines, atomic)."
                    : "Created \(url.path) (\(lineCount) lines, atomic)."
            } catch {
                return "Error writing \(url.path): \(error.localizedDescription)"
            }
        }

        // Exact Search/Replace patch on existing file
        guard fm.fileExists(atPath: url.path) else {
            return "Error: file does not exist at \(url.path). Omit old_text to create a new file."
        }
        guard let existingData = try? Data(contentsOf: url),
              let content = String(data: existingData, encoding: .utf8) else {
            return "Error: could not read UTF-8 text from \(url.path)."
        }

        let matchRanges = findAllRanges(of: targetOld, in: content)
        if matchRanges.isEmpty {
            return "Error: old_text not found in \(url.path). Re-read the target lines with read_file to match exact whitespace and indentation."
        }
        if matchRanges.count > 1 && !replaceAll {
            let lineNumbers = matchRanges.prefix(6).map { range -> String in
                let prefix = content[..<range.lowerBound]
                let line = prefix.reduce(into: 1) { if $1 == "\n" { $0 += 1 } }
                return "L\(line)"
            }.joined(separator: ", ")
            return "Error: old_text matched \(matchRanges.count) locations (\(lineNumbers)) in \(url.path). Include 1-2 more surrounding lines to make it unique, or set replace_all=true."
        }

        let updated: String
        if replaceAll {
            updated = content.replacingOccurrences(of: targetOld, with: newText)
        } else {
            var mutable = content
            mutable.replaceSubrange(matchRanges[0], with: newText)
            updated = mutable
        }

        do {
            guard let outData = updated.data(using: .utf8) else {
                return "Error: failed to encode updated file."
            }
            try outData.write(to: url, options: .atomic)
            let removedLines = targetOld.components(separatedBy: .newlines).count * (replaceAll ? matchRanges.count : 1)
            let addedLines = newText.components(separatedBy: .newlines).count * (replaceAll ? matchRanges.count : 1)
            let countNote = replaceAll && matchRanges.count > 1 ? " across \(matchRanges.count) occurrences" : ""
            return "Edited \(url.path)\(countNote) (-\(removedLines)/+\(addedLines) lines, atomic)."
        } catch {
            return "Error saving \(url.path): \(error.localizedDescription)"
        }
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

    // MARK: - 5. Persistent Native /bin/zsh Shell Runner (Token-Capped + Timeout Safe)

    func runShell(command: String, workingDirectory: String? = nil, timeoutSeconds: Int = 60) async -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Error: command cannot be empty." }

        let cwdURL = WorkspaceContextBridge.shared.resolveURL(for: workingDirectory)
        let clampedTimeout = max(5, min(timeoutSeconds, 300))

        if shellSession == nil || shellSession?.isRunning == false {
            shellSession = try? PersistentZshSession(initialDirectory: cwdURL.path)
        }
        guard let session = shellSession else {
            return "Error: failed to start persistent /bin/zsh session."
        }

        let explicitCwd: String? = {
            if let wd = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !wd.isEmpty {
                return cwdURL.path
            }
            if let active = WorkspaceContextBridge.shared.activeWorkspacePath,
               session.lastSyncedWorkspacePath != active {
                session.lastSyncedWorkspacePath = active
                return active
            }
            return nil
        }()

        let result = await session.execute(
            command: trimmed,
            cdPath: explicitCwd,
            timeoutSeconds: clampedTimeout
        )

        if result.timedOut {
            session.terminate()
            shellSession = nil
        }

        return formatShellOutput(result)
    }

    private func formatShellOutput(_ result: ShellCommandResult) -> String {
        let maxInlineChars = 12_000
        let raw = result.output.trimmingCharacters(in: .newlines)

        if result.timedOut {
            let preview = raw.isEmpty ? "(no output)" : String(raw.suffix(3_000))
            return "Command timed out after \(result.timeoutSeconds)s (shell restarted).\n\(preview)"
        }

        var body: String
        if raw.count <= maxInlineChars {
            body = raw.isEmpty ? "(no output)" : raw
        } else {
            let logPath = "/tmp/agent_shell_\(UUID().uuidString.prefix(8)).log"
            try? raw.write(toFile: logPath, atomically: true, encoding: .utf8)
            let head = String(raw.prefix(4_000))
            let tail = String(raw.suffix(7_500))
            body = "\(head)\n\n… [Truncated \(raw.count - 11_500) chars; full log saved at \(logPath)] …\n\n\(tail)"
        }

        return "[exit \(result.exitCode)]\n\(body)"
    }
}

// MARK: - Persistent /bin/zsh Process Session (Sentinel-Delimited)

private nonisolated struct ShellCommandResult: Sendable {
    let output: String
    let exitCode: Int
    let timedOut: Bool
    let timeoutSeconds: Int
}

private nonisolated final class PersistentZshSession: @unchecked Sendable {
    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    var lastSyncedWorkspacePath: String?

    var isRunning: Bool { process.isRunning }

    init(initialDirectory: String) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-f"] // fast clean zsh without slow rc prompts
        proc.currentDirectoryURL = URL(fileURLWithPath: initialDirectory)

        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "dumb"
        env["PAGER"] = "cat"
        env["GIT_PAGER"] = "cat"
        env["CLICOLOR"] = "0"
        let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = existing.contains("/opt/homebrew/bin") ? existing : "/opt/homebrew/bin:/usr/local/bin:\(existing)"
        } else {
            env["PATH"] = defaultPath
        }
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = outPipe // interleave stderr with stdout in chronological order

        try proc.run()
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.lastSyncedWorkspacePath = initialDirectory
    }

    func terminate() {
        if process.isRunning {
            process.terminate()
        }
    }

    func execute(command: String, cdPath: String?, timeoutSeconds: Int) async -> ShellCommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let sentinel = "__AGENT_SHELL_DONE_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))__"
                let cdPrefix: String = {
                    guard let cdPath else { return "" }
                    let escaped = cdPath.replacingOccurrences(of: "'", with: "'\\''")
                    return "cd '\(escaped)' && "
                }()

                let script = "\(cdPrefix){\n\(command)\n} < /dev/null\n__agent_ec=$?\nprintf '\\n\(sentinel):%d\\n' \"$__agent_ec\"\n"
                guard let payload = script.data(using: .utf8) else {
                    continuation.resume(returning: ShellCommandResult(output: "Error: invalid command encoding", exitCode: 1, timedOut: false, timeoutSeconds: timeoutSeconds))
                    return
                }

                do {
                    try stdinPipe.fileHandleForWriting.write(contentsOf: payload)
                } catch {
                    continuation.resume(returning: ShellCommandResult(output: "Error writing to shell: \(error.localizedDescription)", exitCode: 1, timedOut: false, timeoutSeconds: timeoutSeconds))
                    return
                }

                let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
                let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 8192)
                let sentinelPrefix = "\(sentinel):"

                while true {
                    let remaining = deadline.timeIntervalSinceNow
                    if remaining <= 0 {
                        let partial = String(data: buffer, encoding: .utf8) ?? ""
                        continuation.resume(returning: ShellCommandResult(output: partial, exitCode: 124, timedOut: true, timeoutSeconds: timeoutSeconds))
                        return
                    }

                    var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                    let pollMs = Int32(min(250, max(10, remaining * 1000)))
                    let ready = poll(&pfd, 1, pollMs)

                    if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                        let bytesRead = read(readFD, &chunk, chunk.count)
                        if bytesRead > 0 {
                            buffer.append(contentsOf: chunk[0..<bytesRead])
                            if let text = String(data: buffer, encoding: .utf8),
                               let markerRange = text.range(of: sentinelPrefix),
                               let newlineAfter = text[markerRange.upperBound...].firstIndex(of: "\n") {
                                let codeStr = String(text[markerRange.upperBound..<newlineAfter]).trimmingCharacters(in: .whitespacesAndNewlines)
                                let exitCode = Int(codeStr) ?? 0
                                let output = String(text[..<markerRange.lowerBound])
                                continuation.resume(returning: ShellCommandResult(output: output, exitCode: exitCode, timedOut: false, timeoutSeconds: timeoutSeconds))
                                return
                            }
                        } else {
                            let partial = String(data: buffer, encoding: .utf8) ?? ""
                            continuation.resume(returning: ShellCommandResult(output: partial, exitCode: Int(process.terminationStatus), timedOut: false, timeoutSeconds: timeoutSeconds))
                            return
                        }
                    } else if ready > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                        let partial = String(data: buffer, encoding: .utf8) ?? ""
                        continuation.resume(returning: ShellCommandResult(output: partial, exitCode: Int(process.terminationStatus), timedOut: false, timeoutSeconds: timeoutSeconds))
                        return
                    }
                }
            }
        }
    }
}
