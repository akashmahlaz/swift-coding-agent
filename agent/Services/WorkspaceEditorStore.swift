//
//  WorkspaceEditorStore.swift
//  agent
//

import AppKit
import CoreServices
import Foundation
import Observation

// MARK: - Sidebar Mode

/// The panels of the sidebar, in the order of the activity bar and of ⌘1, ⌘2, …
/// To add one: add a case here and its view to `ThreadSidebarView.panel`. Only the open panel exists.
enum WorkspaceSidebarMode: String, CaseIterable, Identifiable {
    case files
    case search
    case sourceControl
    case chats

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: return "Explorer"
        case .search: return "Search"
        case .sourceControl: return "Source Control"
        case .chats: return "Chats"
        }
    }

    var symbolName: String {
        switch self {
        case .files: return "folder"
        case .search: return "magnifyingglass"
        case .sourceControl: return "arrow.triangle.branch"
        case .chats: return "bubble.left.and.bubble.right"
        }
    }
}

// MARK: - Code Language Detection

enum CodeLanguage: String, Sendable {
    case swift = "Swift"
    case typescript = "TypeScript"
    case javascript = "JavaScript"
    case python = "Python"
    case rust = "Rust"
    case go = "Go"
    case cFamily = "C/C++"
    case json = "JSON"
    case yaml = "YAML"
    case markdown = "Markdown"
    case shell = "Shell"
    case html = "HTML"
    case css = "CSS"
    case plainText = "Plain Text"

    static func detect(for url: URL) -> CodeLanguage {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "swift": return .swift
        case "ts", "tsx", "mts", "cts": return .typescript
        case "js", "jsx", "mjs", "cjs": return .javascript
        case "py", "pyi": return .python
        case "rs": return .rust
        case "go": return .go
        case "c", "h", "cc", "cpp", "cxx", "hpp", "m", "mm": return .cFamily
        case "json", "xcproj", "xcstrings", "webmanifest": return .json
        case "yml", "yaml", "toml": return .yaml
        case "md", "markdown": return .markdown
        case "sh", "zsh", "bash", "fish": return .shell
        case "html", "htm", "xml", "svg", "plist", "entitlements": return .html
        case "css", "scss", "less": return .css
        default:
            let name = url.lastPathComponent.lowercased()
            if name == "makefile" || name == "dockerfile" || name == ".zshrc" || name == ".bashrc" {
                return .shell
            }
            return .plainText
        }
    }

    var symbolName: String {
        switch self {
        case .swift: return "swift"
        case .typescript, .javascript: return "curlybraces"
        case .python: return "chevron.left.forwardslash.chevron.right"
        case .rust, .go, .cFamily: return "cpu"
        case .json, .yaml: return "curlybraces.square"
        case .markdown: return "doc.richtext"
        case .shell: return "terminal"
        case .html, .css: return "globe"
        case .plainText: return "doc.text"
        }
    }

    var iconColor: NSColor {
        switch self {
        case .swift: return NSColor(red: 0.98, green: 0.44, blue: 0.25, alpha: 1)
        case .typescript: return NSColor(red: 0.28, green: 0.62, blue: 0.98, alpha: 1)
        case .javascript: return NSColor(red: 0.95, green: 0.80, blue: 0.28, alpha: 1)
        case .python: return NSColor(red: 0.35, green: 0.72, blue: 0.96, alpha: 1)
        case .rust: return NSColor(red: 0.90, green: 0.52, blue: 0.32, alpha: 1)
        case .go: return NSColor(red: 0.30, green: 0.82, blue: 0.92, alpha: 1)
        case .cFamily: return NSColor(red: 0.62, green: 0.56, blue: 0.98, alpha: 1)
        case .json, .yaml: return NSColor(red: 0.44, green: 0.84, blue: 0.56, alpha: 1)
        case .markdown: return NSColor(red: 0.46, green: 0.76, blue: 0.98, alpha: 1)
        case .shell: return NSColor(red: 0.56, green: 0.88, blue: 0.56, alpha: 1)
        case .html: return NSColor(red: 0.94, green: 0.50, blue: 0.34, alpha: 1)
        case .css: return NSColor(red: 0.42, green: 0.66, blue: 0.98, alpha: 1)
        case .plainText: return NSColor.secondaryLabelColor
        }
    }
}

// MARK: - Git File Status

enum GitFileStatus: String, Sendable {
    case modified = "M"
    case added = "A"
    case untracked = "?"
    case deleted = "D"
    case renamed = "R"

    var badgeColor: NSColor {
        let (red, green, blue): (CGFloat, CGFloat, CGFloat) = switch self {
        case .modified: (0.94, 0.74, 0.32)
        case .added: (0.36, 0.84, 0.54)
        case .untracked: (0.38, 0.82, 0.78)
        case .deleted: (0.94, 0.42, 0.42)
        case .renamed: (0.48, 0.70, 0.98)
        }
        return NSColor(name: nil) { appearance in
            // Darker on light backgrounds, where the bright shades are hard to read
            let shade: CGFloat = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 1 : 0.58
            return NSColor(red: red * shade, green: green * shade, blue: blue * shade, alpha: 1)
        }
    }
}

// MARK: - Lazy File Tree Node (Reference Identity for NSOutlineView)

@MainActor
final class FileTreeNode: NSObject {
    let url: URL
    let name: String
    let isDirectory: Bool
    let isHidden: Bool
    let isWorkspaceRoot: Bool
    let language: CodeLanguage
    var children: [FileTreeNode]? = nil

    static let ignoredDirectoryNames: Set<String> = [
        ".git", ".build", "DerivedData", "node_modules", ".swiftpm",
        "__pycache__", ".venv", "venv", ".DS_Store", "xcuserdata"
    ]

    init(url: URL, isDirectory: Bool, isHidden: Bool, isWorkspaceRoot: Bool = false) {
        self.url = url.standardizedFileURL
        self.name = url.lastPathComponent
        self.isDirectory = isDirectory
        self.isHidden = isHidden
        self.isWorkspaceRoot = isWorkspaceRoot
        self.language = isDirectory ? .plainText : CodeLanguage.detect(for: url)
        super.init()
    }

    var isDimmed: Bool {
        isHidden || Self.ignoredDirectoryNames.contains(name)
    }

    /// Lazily enumerates direct children of this directory only when expanded.
    @discardableResult
    func loadChildren(showHidden: Bool) -> [FileTreeNode] {
        guard isDirectory else { return [] }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey, .isPackageKey]
        let options: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
        guard let urls = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: options
        ) else {
            self.children = []
            return []
        }

        // Reuse existing child instances for unchanged URLs so NSOutlineView keeps expansion state cleanly.
        var existingByPath: [String: FileTreeNode] = [:]
        if let existing = self.children {
            for child in existing {
                existingByPath[child.url.path] = child
            }
        }

        var next: [FileTreeNode] = []
        next.reserveCapacity(urls.count)
        for childURL in urls {
            let name = childURL.lastPathComponent
            if name == ".DS_Store" { continue }
            let standardized = childURL.standardizedFileURL
            let values = try? standardized.resourceValues(forKeys: Set(keys))
            let isDir = values?.isDirectory ?? false
            let isHidden = (values?.isHidden ?? false) || name.hasPrefix(".")

            if let reused = existingByPath[standardized.path], reused.isDirectory == isDir {
                next.append(reused)
            } else {
                next.append(FileTreeNode(url: standardized, isDirectory: isDir, isHidden: isHidden))
            }
        }

        next.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        self.children = next
        return next
    }
}

// MARK: - Open Editor Tab Model

@MainActor
@Observable
final class EditorTab: Identifiable {
    let id: UUID = UUID()
    var url: URL
    /// Text as of the last load, save or `flush()`. While someone is typing, the text view holds the
    /// newest text and `liveText` reads it on demand, so a key press never copies the whole file.
    @ObservationIgnored private var storedText: String
    @ObservationIgnored var liveText: (() -> String)?
    @ObservationIgnored private var savedContent: String
    private(set) var isDirty = false
    var isBinary: Bool
    var fileSizeBytes: Int
    var lastDiskModDate: Date?
    var hasExternalConflict: Bool = false
    var cursorLine: Int = 1
    var cursorColumn: Int = 1
    var contentRevision: Int = 0
    /// One-based line to show once the editor has the text.
    var pendingLine: Int?

    var name: String { url.lastPathComponent }
    var language: CodeLanguage { CodeLanguage.detect(for: url) }

    var content: String { liveText?() ?? storedText }

    /// Marks unsaved typing; `source` supplies the text when something needs it.
    func edited(source: @escaping () -> String) {
        liveText = source
        if !isDirty { isDirty = true }
    }

    /// Takes the text out of the view before the view goes away.
    func flush() {
        guard let liveText else { return }
        storedText = liveText()
        self.liveText = nil
    }

    /// The text now matches the file on disk.
    func markSaved(_ text: String) {
        savedContent = text
        if isDirty { isDirty = false }
    }

    func replaceContent(_ text: String) {
        storedText = text
        liveText = nil
        markSaved(text)
    }

    /// Clears the unsaved mark when undo has brought the saved text back.
    func recheckAfterUndo(length: Int) {
        guard length == savedContent.utf16.count, content == savedContent else { return }
        isDirty = false
    }

    init(
        url: URL,
        content: String,
        isBinary: Bool = false,
        fileSizeBytes: Int = 0,
        lastDiskModDate: Date? = nil
    ) {
        self.url = url.standardizedFileURL
        self.storedText = content
        self.savedContent = content
        self.isBinary = isBinary
        self.fileSizeBytes = fileSizeBytes
        self.lastDiskModDate = lastDiskModDate
    }
}

// MARK: - Native CoreServices FSEvents Watcher

private final class FSEventsDirectoryWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "akash.silicon.fsevents", qos: .utility)
    private let onPathsChanged: @Sendable ([String]) -> Void

    init(rootPath: String, onPathsChanged: @escaping @Sendable ([String]) -> Void) {
        self.onPathsChanged = onPathsChanged
        start(rootPath: rootPath)
    }

    deinit {
        stop()
    }

    private func start(rootPath: String) {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, _, _ in
            guard let clientCallBackInfo else { return }
            let watcher = Unmanaged<FSEventsDirectoryWatcher>.fromOpaque(clientCallBackInfo).takeUnretainedValue()
            let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            var paths: [String] = []
            paths.reserveCapacity(numEvents)
            for i in 0..<numEvents {
                if let ptr = CFArrayGetValueAtIndex(cfArray, i) {
                    let cfStr = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue()
                    paths.append(cfStr as String)
                }
            }
            if !paths.isEmpty {
                watcher.onPathsChanged(paths)
            }
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        )

        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            [rootPath] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.18,
            flags
        ) else {
            return
        }

        let rootURL = URL(fileURLWithPath: rootPath)
        let exclusions = [
            rootURL.appendingPathComponent(".git/objects").path,
            rootURL.appendingPathComponent(".build").path,
            rootURL.appendingPathComponent("DerivedData").path,
            rootURL.appendingPathComponent("node_modules").path,
        ] as CFArray
        _ = FSEventStreamSetExclusionPaths(created, exclusions)

        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
        self.stream = created
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}

// MARK: - Workspace Editor Store

@MainActor
@Observable
final class WorkspaceEditorStore {
    private static let lastWorkspaceDefaultsKey = "silicon.lastWorkspacePath"
    private static let additionalWorkspacesDefaultsKey = "silicon.additionalWorkspacePaths"

    var sidebarMode: WorkspaceSidebarMode = .files
    /// Changes when a panel is asked for, so a hidden sidebar opens.
    private(set) var sidebarRevealCount = 0
    let search = WorkspaceSearch()
    let sourceControl = SourceControl()

    func showSidebar(_ mode: WorkspaceSidebarMode) {
        sidebarMode = mode
        sidebarRevealCount += 1
    }

    var rootURL: URL? = nil
    var additionalFolderURLs: [URL] = []
    var rootNodes: [FileTreeNode] = []

    var rootNode: FileTreeNode? {
        rootNodes.first
    }

    var allWorkspaceFolders: [URL] {
        var list: [URL] = []
        if let rootURL { list.append(rootURL) }
        for folder in additionalFolderURLs where !list.contains(where: { $0.path == folder.path }) {
            list.append(folder)
        }
        return list
    }

    var isMultiRoot: Bool {
        rootNodes.count > 1
    }

    var showHiddenFiles: Bool = false
    var fileTreeRevision: Int = 0
    var gitStatuses: [String: GitFileStatus] = [:]

    var openTabs: [EditorTab] = []
    var activeTabID: UUID? = nil

    var isAgentPanelOpen: Bool = true
    var isQuickOpenPresented: Bool = false
    var statusToast: String? = nil

    // Inline create/rename prompt state
    var pendingFileAction: PendingFileAction? = nil

    struct PendingFileAction: Identifiable {
        enum Kind {
            case newFile(parentDirectory: URL)
            case newFolder(parentDirectory: URL)
            case rename(targetURL: URL)
        }
        let id = UUID()
        let kind: Kind
        var draftName: String
    }

    private var fsWatchers: [String: FSEventsDirectoryWatcher] = [:]
    private var gitRefreshTask: Task<Void, Never>?
    private var gitRefreshPending = false

    var activeTab: EditorTab? {
        guard let activeTabID else { return openTabs.last }
        return openTabs.first(where: { $0.id == activeTabID })
    }

    var hasOpenEditorTabs: Bool {
        !openTabs.isEmpty
    }

    init() {
        if let savedPath = UserDefaults.standard.string(forKey: Self.lastWorkspaceDefaultsKey),
           FileManager.default.fileExists(atPath: savedPath) {
            let url = URL(fileURLWithPath: savedPath, isDirectory: true).standardizedFileURL
            openWorkspace(url: url, persist: false)
        }
        if let savedExtras = UserDefaults.standard.stringArray(forKey: Self.additionalWorkspacesDefaultsKey) {
            for path in savedExtras where FileManager.default.fileExists(atPath: path) {
                let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
                addWorkspaceFolder(url: url, persist: false)
            }
        }
    }

    // MARK: - Workspace Opening & Multi-Root Watching

    func presentOpenFolderPanel(onSelected: ((URL) -> Void)? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Folder"
        panel.message = "Choose a project folder to open in Silicon."
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                self?.openWorkspace(url: url)
                onSelected?(url)
            }
        }
    }

    func presentAddFolderPanel(onAdded: ((URL) -> Void)? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Folder"
        panel.message = "Add one or more folders to your Silicon workspace."
        panel.begin { [weak self] response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            Task { @MainActor in
                guard let self else { return }
                for url in panel.urls {
                    self.addWorkspaceFolder(url: url)
                    onAdded?(url)
                }
            }
        }
    }

    func addWorkspaceFolder(url: URL, persist: Bool = true) {
        let standardized = url.standardizedFileURL
        if rootURL == nil {
            openWorkspace(url: standardized, persist: persist)
            return
        }
        guard rootURL?.path != standardized.path,
              !additionalFolderURLs.contains(where: { $0.path == standardized.path }) else {
            return
        }
        additionalFolderURLs.append(standardized)
        if persist {
            persistAdditionalFolders()
        }
        let extraNode = FileTreeNode(url: standardized, isDirectory: true, isHidden: false, isWorkspaceRoot: true)
        extraNode.loadChildren(showHidden: showHiddenFiles)
        rootNodes.append(extraNode)
        startWatcher(for: standardized.path)
        WorkspaceContextBridge.shared.setAdditionalWorkspacePaths(additionalFolderURLs.map(\.path))
        fileTreeRevision += 1
        refreshGitStatus()
        if persist {
            showToast("Added \(standardized.lastPathComponent)")
        }
    }

    func removeAdditionalFolder(url: URL) {
        let path = url.standardizedFileURL.path
        additionalFolderURLs.removeAll { $0.path == path }
        rootNodes.removeAll { $0.url.path == path }
        fsWatchers.removeValue(forKey: path)?.stop()
        persistAdditionalFolders()
        WorkspaceContextBridge.shared.setAdditionalWorkspacePaths(additionalFolderURLs.map(\.path))
        fileTreeRevision += 1
        refreshGitStatus()
    }

    private func persistAdditionalFolders() {
        UserDefaults.standard.set(additionalFolderURLs.map(\.path), forKey: Self.additionalWorkspacesDefaultsKey)
    }

    private func startWatcher(for rootPath: String) {
        guard fsWatchers[rootPath] == nil else { return }
        fsWatchers[rootPath] = FSEventsDirectoryWatcher(rootPath: rootPath) { [weak self] changedPaths in
            Task { @MainActor [weak self] in
                self?.handleFileSystemEvents(changedPaths)
            }
        }
    }

    func openWorkspace(url: URL, persist: Bool = true) {
        let standardized = url.standardizedFileURL
        guard rootURL?.path != standardized.path || rootNodes.isEmpty else { return }

        if let oldPrimary = rootURL?.path {
            fsWatchers.removeValue(forKey: oldPrimary)?.stop()
        }

        rootURL = standardized
        additionalFolderURLs.removeAll { $0.path == standardized.path }
        if persist {
            UserDefaults.standard.set(standardized.path, forKey: Self.lastWorkspaceDefaultsKey)
            persistAdditionalFolders()
        }
        WorkspaceContextBridge.shared.setActiveWorkspacePath(standardized.path)
        WorkspaceContextBridge.shared.setAdditionalWorkspacePaths(additionalFolderURLs.map(\.path))

        let primaryRoot = FileTreeNode(url: standardized, isDirectory: true, isHidden: false, isWorkspaceRoot: true)
        primaryRoot.loadChildren(showHidden: showHiddenFiles)

        let existingExtras = rootNodes.filter { extra in additionalFolderURLs.contains(where: { $0.path == extra.url.path }) }
        rootNodes = [primaryRoot] + existingExtras
        fileTreeRevision += 1
        sidebarMode = .files

        startWatcher(for: standardized.path)
        refreshGitStatus()
    }

    func toggleHiddenFiles() {
        showHiddenFiles.toggle()
        refreshLoadedTreeNodes()
    }

    func refreshWorkspace() {
        refreshLoadedTreeNodes()
        refreshGitStatus()
        syncOpenTabsWithDisk()
    }

    private func handleFileSystemEvents(_ paths: [String]) {
        guard !rootNodes.isEmpty else { return }
        let changed = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        // `.git` internals never appear as tree changes; they only affect status badges.
        let worktreeChanges = changed.filter { !$0.hasSuffix("/.git") && !$0.contains("/.git/") }
        if !worktreeChanges.isEmpty {
            var treeChanged = false
            for root in rootNodes where refreshMatchingNodes(node: root, changedPaths: worktreeChanges) {
                treeChanged = true
            }
            if treeChanged { fileTreeRevision += 1 }
            syncOpenTabsWithDisk()
        }
        refreshGitStatus()
    }

    private func refreshLoadedTreeNodes() {
        var treeChanged = false
        for root in rootNodes where refreshLoadedRecursively(root) {
            treeChanged = true
        }
        if treeChanged { fileTreeRevision += 1 }
    }

    /// Re-enumerates `node` and reports whether its direct children actually changed.
    private func reloadChildren(of node: FileTreeNode) -> (children: [FileTreeNode], changed: Bool) {
        let previous = node.children ?? []
        let updated = node.loadChildren(showHidden: showHiddenFiles)
        return (updated, !previous.elementsEqual(updated, by: ===))
    }

    private func refreshLoadedRecursively(_ node: FileTreeNode) -> Bool {
        guard node.isDirectory, node.children != nil else { return false }
        var (updated, changed) = reloadChildren(of: node)
        for child in updated where child.isDirectory && child.children != nil {
            if refreshLoadedRecursively(child) { changed = true }
        }
        return changed
    }

    private func refreshMatchingNodes(node: FileTreeNode, changedPaths: Set<String>) -> Bool {
        guard node.isDirectory, node.children != nil else { return false }
        let nodePath = node.url.path
        let shouldReload = changedPaths.contains(nodePath) ||
            changedPaths.contains { $0.hasPrefix(nodePath + "/") || nodePath.hasPrefix($0 + "/") }
        guard shouldReload else { return false }
        var (updated, changed) = reloadChildren(of: node)
        for child in updated where child.isDirectory && child.children != nil {
            if refreshMatchingNodes(node: child, changedPaths: changedPaths) { changed = true }
        }
        return changed
    }

    // MARK: - Background Git Status

    /// Runs at most one `git status` pass at a time; requests arriving mid-pass coalesce into one rerun.
    func refreshGitStatus() {
        guard gitRefreshTask == nil else {
            gitRefreshPending = true
            return
        }
        gitRefreshTask = Task {
            repeat {
                try? await Task.sleep(for: .milliseconds(200))
                gitRefreshPending = false
                var merged: [String: GitFileStatus] = [:]
                for rootPath in allWorkspaceFolders.map(\.path) {
                    let partial = await Self.fetchGitStatusesOffMainActor(rootPath: rootPath)
                    merged.merge(partial) { _, new in new }
                }
                if merged != gitStatuses {
                    gitStatuses = merged
                    fileTreeRevision += 1
                }
                if sidebarMode == .sourceControl { await sourceControl.refresh(folder: rootURL) }
            } while gitRefreshPending
            gitRefreshTask = nil
        }
    }

    nonisolated private static func fetchGitStatusesOffMainActor(rootPath: String) async -> [String: GitFileStatus] {
        await CodingWorkspaceEngine.runOffCooperativePool {
            let res = CodingWorkspaceEngine.runBoundedProcess(
                executable: "/usr/bin/git",
                // Without `--no-optional-locks`, `git status` touches `.git/index.lock`, which wakes our
                // own FSEvents watcher and re-triggers this call forever.
                arguments: ["--no-optional-locks", "-C", rootPath, "status", "--porcelain=v1", "-uall"],
                timeoutSeconds: 8.0,
                maxBytes: 2 * 1024 * 1024
            )
            guard res.exitCode == 0 && !res.timedOut else {
                return [:]
            }
            var result: [String: GitFileStatus] = [:]
            let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
            for line in res.output.split(separator: "\n", omittingEmptySubsequences: true) {
                guard line.count >= 4 else { continue }
                let code = String(line.prefix(2))
                var rel = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                if let arrowRange = rel.range(of: " -> ") {
                    rel = String(rel[arrowRange.upperBound...])
                }
                if rel.hasPrefix("\"") && rel.hasSuffix("\"") && rel.count >= 2 {
                    rel = String(rel.dropFirst().dropLast())
                }
                let fullPath = rootURL.appendingPathComponent(rel).standardizedFileURL.path
                let status: GitFileStatus
                if code == "??" {
                    status = .untracked
                } else if code.contains("D") {
                    status = .deleted
                } else if code.contains("R") {
                    status = .renamed
                } else if code.contains("A") {
                    status = .added
                } else {
                    status = .modified
                }
                result[fullPath] = status
            }
            return result
        }
    }

    // MARK: - Open, Save & Live Disk Sync

    func openFile(url: URL, line: Int? = nil) {
        let standardized = url.standardizedFileURL
        if let existing = openTabs.first(where: { $0.url.path == standardized.path }) {
            activeTabID = existing.id
            existing.pendingLine = line
            return
        }
        // A deleted file must not open as an empty one that Save would bring back
        guard FileManager.default.fileExists(atPath: standardized.path) else {
            showToast("\(standardized.lastPathComponent) no longer exists")
            return
        }

        let (text, isBinary, byteCount, modDate) = Self.readFileCoordinated(url: standardized)
        let tab = EditorTab(
            url: standardized,
            content: text,
            isBinary: isBinary,
            fileSizeBytes: byteCount,
            lastDiskModDate: modDate
        )
        tab.pendingLine = line
        openTabs.append(tab)
        activeTabID = tab.id
    }

    func saveActiveTab() {
        guard let tab = activeTab else { return }
        saveTab(tab)
    }

    @discardableResult
    func saveTab(_ tab: EditorTab) -> Bool {
        guard !tab.isBinary else { return true }
        let url = tab.url
        let text = tab.content
        var coordError: NSError?
        var writeError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordError) { writingURL in
            do {
                try text.write(to: writingURL, atomically: true, encoding: .utf8)
            } catch {
                writeError = error
            }
        }
        if coordError == nil && writeError == nil {
            tab.markSaved(text)
            tab.hasExternalConflict = false
            tab.lastDiskModDate = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
            showToast("Saved \(tab.name)")
            refreshGitStatus()
            return true
        }
        showToast("Failed to save \(tab.name)")
        return false
    }

    func reloadTabFromDisk(_ tab: EditorTab) {
        let (text, isBinary, byteCount, modDate) = Self.readFileCoordinated(url: tab.url)
        tab.replaceContent(text)
        tab.isBinary = isBinary
        tab.fileSizeBytes = byteCount
        tab.lastDiskModDate = modDate
        tab.hasExternalConflict = false
        tab.contentRevision += 1
    }

    func closeTab(_ id: UUID) {
        guard let idx = openTabs.firstIndex(where: { $0.id == id }) else { return }
        openTabs.remove(at: idx)
        if activeTabID == id {
            if openTabs.isEmpty {
                activeTabID = nil
            } else {
                let nextIdx = min(idx, openTabs.count - 1)
                activeTabID = openTabs[nextIdx].id
            }
        }
    }

    func closeActiveTab() {
        guard let activeTab else { return }
        requestClose(activeTab)
    }

    /// Closes a tab, asking first when that would lose typing.
    func requestClose(_ tab: EditorTab) {
        guard tab.isDirty else {
            closeTab(tab.id)
            return
        }
        activeTabID = tab.id
        let alert = Self.unsavedAlert(for: [tab])
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn, !saveTab(tab) { return }
            if response != .alertSecondButtonReturn { closeTab(tab.id) }
        }
        if let window = NSApp.keyWindow { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    /// Called when the app quits. Returns false when the user cancels or a file can't be saved.
    func confirmUnsavedChanges() -> Bool {
        let unsaved = openTabs.filter(\.isDirty)
        guard !unsaved.isEmpty else { return true }
        switch Self.unsavedAlert(for: unsaved).runModal() {
        case .alertFirstButtonReturn: return unsaved.allSatisfy { saveTab($0) }
        case .alertSecondButtonReturn: return false
        default: return true
        }
    }

    private static func unsavedAlert(for tabs: [EditorTab]) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = tabs.count == 1 ? "Save the changes to \(tabs[0].name)?" : "Save the changes to \(tabs.count) files?"
        alert.informativeText = tabs.count == 1
            ? "Your changes will be lost if you don’t save them."
            : tabs.map(\.name).joined(separator: ", ")
        alert.addButton(withTitle: tabs.count == 1 ? "Save" : "Save All")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save").hasDestructiveAction = true
        return alert
    }

    func selectAdjacentTab(offset: Int) {
        guard openTabs.count > 1, let current = openTabs.firstIndex(where: { $0.id == activeTab?.id }) else { return }
        activeTabID = openTabs[(current + offset + openTabs.count) % openTabs.count].id
    }

    private func syncOpenTabsWithDisk() {
        let fm = FileManager.default
        for tab in openTabs {
            guard fm.fileExists(atPath: tab.url.path) else { continue }
            let attrs = try? fm.attributesOfItem(atPath: tab.url.path)
            let diskDate = attrs?[.modificationDate] as? Date
            guard let diskDate, diskDate != tab.lastDiskModDate else { continue }

            let (diskText, isBinary, byteCount, _) = Self.readFileCoordinated(url: tab.url)
            if diskText == tab.content {
                tab.markSaved(diskText)
                tab.lastDiskModDate = diskDate
                tab.hasExternalConflict = false
                continue
            }

            if !tab.isDirty {
                // Clean tab: auto-reload seamlessly (e.g. after Agent edit_file or git checkout)
                tab.replaceContent(diskText)
                tab.isBinary = isBinary
                tab.fileSizeBytes = byteCount
                tab.lastDiskModDate = diskDate
                tab.hasExternalConflict = false
                tab.contentRevision += 1
            } else {
                tab.hasExternalConflict = true
            }
        }
    }

    private static func readFileCoordinated(url: URL) -> (String, Bool, Int, Date?) {
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? Int) ?? 0
        let modDate = attrs?[.modificationDate] as? Date

        if size > 5 * 1024 * 1024 {
            return ("", true, size, modDate)
        }

        var data: Data?
        var coordError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { readingURL in
            data = try? Data(contentsOf: readingURL)
        }

        guard let data else {
            return ("", false, size, modDate)
        }

        // Check first 4KB for NUL bytes to detect binary files cleanly
        let sampleCount = min(data.count, 4096)
        if data.prefix(sampleCount).contains(0) {
            return ("", true, data.count, modDate)
        }

        if let utf8 = String(data: data, encoding: .utf8) {
            return (utf8, false, data.count, modDate)
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return (latin1, false, data.count, modDate)
        }
        return ("", true, data.count, modDate)
    }

    // MARK: - File CRUD Actions

    func promptNewFile(in directory: URL) {
        pendingFileAction = PendingFileAction(kind: .newFile(parentDirectory: directory), draftName: "")
    }

    func promptNewFolder(in directory: URL) {
        pendingFileAction = PendingFileAction(kind: .newFolder(parentDirectory: directory), draftName: "")
    }

    func promptRename(targetURL: URL) {
        pendingFileAction = PendingFileAction(
            kind: .rename(targetURL: targetURL),
            draftName: targetURL.lastPathComponent
        )
    }

    func commitPendingFileAction() {
        guard let action = pendingFileAction else { return }
        let trimmed = action.draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingFileAction = nil
        guard !trimmed.isEmpty else { return }

        let fm = FileManager.default
        switch action.kind {
        case .newFile(let dir):
            let newURL = dir.appendingPathComponent(trimmed).standardizedFileURL
            if !fm.fileExists(atPath: newURL.path) {
                fm.createFile(atPath: newURL.path, contents: Data())
            }
            refreshLoadedTreeNodes()
            openFile(url: newURL)

        case .newFolder(let dir):
            let newURL = dir.appendingPathComponent(trimmed).standardizedFileURL
            try? fm.createDirectory(at: newURL, withIntermediateDirectories: true)
            refreshLoadedTreeNodes()

        case .rename(let oldURL):
            let newURL = oldURL.deletingLastPathComponent().appendingPathComponent(trimmed).standardizedFileURL
            guard newURL.path != oldURL.path else { return }
            do {
                try fm.moveItem(at: oldURL, to: newURL)
                for tab in openTabs where tab.url.path == oldURL.path {
                    tab.url = newURL
                }
                refreshLoadedTreeNodes()
                refreshGitStatus()
            } catch {
                showToast("Rename failed: \(error.localizedDescription)")
            }
        }
    }

    func trashItem(at url: URL) {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            let path = url.standardizedFileURL.path
            let toClose = openTabs.filter { $0.url.path == path || $0.url.path.hasPrefix(path + "/") }
            for tab in toClose {
                closeTab(tab.id)
            }
            refreshLoadedTreeNodes()
            refreshGitStatus()
        } catch {
            showToast("Could not move to Trash")
        }
    }

    func revealInFinder(url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func workspaceRootName(for url: URL) -> String? {
        for root in allWorkspaceFolders {
            if url.path == root.path || url.path.hasPrefix(root.path + "/") {
                return root.lastPathComponent
            }
        }
        return nil
    }

    func copyRelativePath(url: URL) {
        let rel = relativePath(for: url)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rel, forType: .string)
        showToast("Copied \(rel)")
    }

    func relativePath(for url: URL) -> String {
        for root in allWorkspaceFolders {
            if url.path.hasPrefix(root.path + "/") {
                let sub = String(url.path.dropFirst(root.path.count + 1))
                if isMultiRoot {
                    return "\(root.lastPathComponent)/\(sub)"
                }
                return sub
            }
        }
        return url.lastPathComponent
    }

    // MARK: - Quick Open & @Mention Multi-Root File Enumeration

    nonisolated static func enumerateWorkspaceFiles(rootURLs: [URL], limit: Int = 3000) async -> [URL] {
        guard !rootURLs.isEmpty else { return [] }
        let perRootLimit = max(300, limit / max(1, rootURLs.count))
        var combined: [URL] = []
        for root in rootURLs {
            let batch = await enumerateWorkspaceFiles(rootURL: root, limit: perRootLimit)
            combined.append(contentsOf: batch)
            if combined.count >= limit { break }
        }
        return combined
    }

    nonisolated static func enumerateWorkspaceFiles(rootURL: URL, limit: Int = 2500) async -> [URL] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let fm = FileManager.default
                let skipDirs = FileTreeNode.ignoredDirectoryNames
                var results: [URL] = []
                guard let enumerator = fm.enumerator(
                    at: rootURL,
                    includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else {
                    continuation.resume(returning: [])
                    return
                }
                while let url = enumerator.nextObject() as? URL {
                    let name = url.lastPathComponent
                    let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                    if vals?.isDirectory == true {
                        if skipDirs.contains(name) {
                            enumerator.skipDescendants()
                        }
                        continue
                    }
                    if vals?.isRegularFile == true {
                        results.append(url.standardizedFileURL)
                        if results.count >= limit { break }
                    }
                }
                continuation.resume(returning: results)
            }
        }
    }

    private func showToast(_ message: String) {
        statusToast = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            if self.statusToast == message {
                self.statusToast = nil
            }
        }
    }
}
