//
//  WorkspaceSidebarTools.swift
//  agent
//
//  Data behind the Search and Source Control panels. Both run a short command only when their panel needs it
//  and keep nothing alive in between.
//

import Foundation
import Observation

// MARK: - Search

@Observable
final class WorkspaceSearch {
    nonisolated struct Match: Identifiable, Sendable, Equatable {
        let id: Int
        let line: Int
        let before: String
        let found: String
        let after: String
    }

    nonisolated struct FileMatches: Identifiable, Sendable, Equatable {
        let url: URL
        /// Folder shown beside the file name.
        let folder: String
        var matches: [Match]
        var id: String { url.path }
    }

    nonisolated struct Results: Sendable, Equatable {
        var files: [FileMatches] = []
        var count = 0
        var isCutOff = false
    }

    nonisolated static let maxMatches = 500

    var query = ""
    var matchCase = false
    var closedFiles: Set<String> = []
    private(set) var results = Results()
    private(set) var isSearching = false
    /// What `results` answers, so an empty list can tell "nothing found" from "not searched yet".
    private(set) var searchedQuery = ""

    /// Called again for every change; the view cancels the previous call.
    func run(in folders: [URL]) async {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty, !folders.isEmpty else {
            results = Results()
            searchedQuery = ""
            isSearching = false
            return
        }
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        isSearching = true
        let (text, matchCase) = (query, matchCase)
        let found = await CodingWorkspaceEngine.runOffCooperativePool {
            Self.search(text, matchCase: matchCase, folders: folders)
        }
        guard !Task.isCancelled else { return }
        results = found
        searchedQuery = text
        isSearching = false
    }

    nonisolated static func search(_ text: String, matchCase: Bool, folders: [URL]) -> Results {
        let ripgrep = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg"].first { FileManager.default.isExecutableFile(atPath: $0) }
        var results = Results()
        for folder in folders {
            // Both print `path NUL line:text`
            let output: CodingWorkspaceEngine.BoundedProcessResult
            if let ripgrep {
                output = CodingWorkspaceEngine.runBoundedProcess(
                    executable: ripgrep,
                    arguments: ["--no-config", "--null", "--line-number", "--no-heading", "--with-filename", "--color", "never",
                                "--fixed-strings", matchCase ? "--case-sensitive" : "--ignore-case", "--sort", "path",
                                "--max-count", "100", "--max-filesize", "2M", "-e", text, "--", folder.path],
                    timeoutSeconds: 15,
                    maxBytes: 1_048_576
                )
            } else {
                let skipped = [".git", "node_modules", ".build", "build", "dist", "DerivedData", "Pods", ".venv"]
                output = CodingWorkspaceEngine.runBoundedProcess(
                    executable: "/usr/bin/grep",
                    arguments: ["-rnIF", "--null", "-m", "100"] + (matchCase ? [] : ["-i"])
                        + skipped.map { "--exclude-dir=\($0)" } + ["-e", text, "--", folder.path],
                    timeoutSeconds: 15,
                    maxBytes: 1_048_576
                )
            }
            if output.timedOut { results.isCutOff = true }
            append(output.output, text: text, matchCase: matchCase, folder: folder, to: &results)
            if results.count >= maxMatches { break }
        }
        return results
    }

    nonisolated static func append(_ output: String, text: String, matchCase: Bool, folder: URL, to results: inout Results) {
        let base = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        for row in output.split(separator: "\n") {
            guard let null = row.firstIndex(of: "\0") else { continue }
            let rest = row[row.index(after: null)...]
            guard let colon = rest.firstIndex(of: ":"), let line = Int(rest[..<colon]) else { continue }
            guard results.count < maxMatches else {
                results.isCutOff = true
                return
            }
            let path = String(row[..<null])
            let content = rest[rest.index(after: colon)...]
            guard let range = content.range(of: text, options: matchCase ? [] : .caseInsensitive) else { continue }
            // Keep the match visible in a narrow column, also in very long lines
            let lead = content[..<range.lowerBound].drop { $0 == " " || $0 == "\t" }
            let match = Match(
                id: results.count,
                line: line,
                before: lead.count > 24 ? "…" + lead.suffix(20) : String(lead),
                found: String(content[range].prefix(200)),
                after: String(content[range.upperBound...].prefix(160))
            )
            results.count += 1
            if results.files.last?.url.path == path {
                results.files[results.files.count - 1].matches.append(match)
            } else {
                let relative = path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
                results.files.append(FileMatches(
                    url: URL(fileURLWithPath: path),
                    folder: (relative as NSString).deletingLastPathComponent,
                    matches: [match]
                ))
            }
        }
    }
}

// MARK: - Source Control

@Observable
final class SourceControl {
    nonisolated struct Change: Identifiable, Sendable, Equatable {
        /// Relative to the repository.
        let path: String
        let status: GitFileStatus
        let isStaged: Bool
        var id: String { (isStaged ? "S" : "C") + path }
    }

    nonisolated struct Snapshot: Sendable, Equatable {
        var repository: String?
        var branch = ""
        var ahead = 0
        var behind = 0
        var staged: [Change] = []
        var changes: [Change] = []
    }

    var message = ""
    private(set) var snapshot = Snapshot()
    private(set) var hasLoaded = false
    private(set) var isWorking = false
    var errorText: String?

    func refresh(folder: URL?) async {
        guard let folder else {
            snapshot = Snapshot()
            hasLoaded = true
            return
        }
        let fresh = await CodingWorkspaceEngine.runOffCooperativePool { Self.read(folder: folder.path) }
        if fresh != snapshot { snapshot = fresh }
        hasLoaded = true
    }

    func stage(_ changes: [Change], folder: URL?) async {
        await run(["add", "-A", "--"] + changes.map(\.path), folder: folder)
    }

    func unstage(_ changes: [Change], folder: URL?) async {
        await run(["reset", "-q", "--"] + changes.map(\.path), folder: folder)
    }

    /// Commits what is staged.
    func commit(folder: URL?) async {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !snapshot.staged.isEmpty else { return }
        if await run(["commit", "-m", text], folder: folder) { message = "" }
    }

    @discardableResult
    private func run(_ arguments: [String], folder: URL?) async -> Bool {
        guard let repository = snapshot.repository, !isWorking else { return false }
        isWorking = true
        errorText = nil
        let result = await CodingWorkspaceEngine.runOffCooperativePool {
            CodingWorkspaceEngine.runBoundedProcess(
                executable: "/usr/bin/git",
                // File names are names here, never patterns
                arguments: ["--literal-pathspecs", "-C", repository] + arguments,
                mergeStderr: true,
                timeoutSeconds: 120,
                maxBytes: 65_536
            )
        }
        let succeeded = result.exitCode == 0 && !result.timedOut
        if !succeeded {
            let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            errorText = result.timedOut ? "Git took too long and was stopped." : (output.isEmpty ? "Git failed." : output)
        }
        await refresh(folder: folder)
        isWorking = false
        return succeeded
    }

    nonisolated static func read(folder: String) -> Snapshot {
        func git(_ arguments: [String]) -> CodingWorkspaceEngine.BoundedProcessResult {
            CodingWorkspaceEngine.runBoundedProcess(
                executable: "/usr/bin/git",
                arguments: ["--no-optional-locks", "-C", folder] + arguments,
                timeoutSeconds: 8,
                maxBytes: 2_097_152
            )
        }
        let top = git(["rev-parse", "--show-toplevel"])
        guard top.exitCode == 0 else { return Snapshot() }
        // Status paths count from the repository, which may be above the open folder
        var snapshot = parse(git(["status", "--porcelain=v1", "-z", "-b", "-uall"]).output)
        snapshot.repository = top.output.trimmingCharacters(in: .newlines)
        return snapshot
    }

    nonisolated static func parse(_ output: String) -> Snapshot {
        var snapshot = Snapshot()
        var fields = output.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
        while let field = fields.next() {
            if field.hasPrefix("## ") {
                readBranch(field.dropFirst(3), into: &snapshot)
                continue
            }
            guard field.count > 3 else { continue }
            let index = field.first!
            let worktree = field[field.index(after: field.startIndex)]
            let path = String(field.dropFirst(3))
            // A rename is followed by its old name
            if index == "R" || index == "C" { _ = fields.next() }
            if index == "?" {
                snapshot.changes.append(Change(path: path, status: .untracked, isStaged: false))
                continue
            }
            let isConflict = index == "U" || worktree == "U" || (index == worktree && (index == "A" || index == "D"))
            if index != " ", !isConflict {
                snapshot.staged.append(Change(path: path, status: status(index), isStaged: true))
            }
            if worktree != " " || isConflict {
                snapshot.changes.append(Change(path: path, status: isConflict ? .modified : status(worktree), isStaged: false))
            }
        }
        return snapshot
    }

    nonisolated private static func status(_ letter: Character) -> GitFileStatus {
        switch letter {
        case "A", "C": .added
        case "D": .deleted
        case "R": .renamed
        default: .modified
        }
    }

    /// `main...origin/main [ahead 1, behind 2]`, `main`, `No commits yet on main` or `HEAD (no branch)`.
    nonisolated private static func readBranch(_ line: Substring, into snapshot: inout Snapshot) {
        var line = line
        if let bracket = line.range(of: " [", options: .backwards), line.hasSuffix("]") {
            for part in line[bracket.upperBound...].dropLast().components(separatedBy: ", ") {
                let words = part.split(separator: " ")
                guard words.count == 2, let count = Int(words[1]) else { continue }
                if words[0] == "ahead" { snapshot.ahead = count } else if words[0] == "behind" { snapshot.behind = count }
            }
            line = line[..<bracket.lowerBound]
        }
        if let dots = line.range(of: "...") { line = line[..<dots.lowerBound] }
        let fresh = "No commits yet on "
        snapshot.branch = line.hasPrefix("HEAD (") ? "Detached" : String(line.hasPrefix(fresh) ? line.dropFirst(fresh.count) : line)
    }
}
