//
//  FileExplorerOutlineView.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI

// MARK: - Native AppKit NSOutlineView File Explorer (Lazy + Zero-Lag)

struct FileExplorerOutlineView: NSViewRepresentable {
    let store: WorkspaceEditorStore
    let revision: Int
    let activeFilePath: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let outlineView = FileExplorerNSOutlineView(frame: NSRect(x: 0, y: 0, width: 256, height: 600))
        outlineView.autoresizingMask = [.width, .height]
        outlineView.headerView = nil
        outlineView.backgroundColor = .clear
        outlineView.rowHeight = 26
        outlineView.intercellSpacing = NSSize(width: 0, height: 1)
        outlineView.indentationPerLevel = 14
        outlineView.selectionHighlightStyle = .regular
        outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outlineView.allowsMultipleSelection = false
        outlineView.allowsEmptySelection = true
        outlineView.floatsGroupRows = false
        outlineView.focusRingType = .none

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("FileTreeColumn"))
        column.isEditable = false
        column.minWidth = 160
        column.width = 248
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column

        outlineView.dataSource = context.coordinator
        outlineView.delegate = context.coordinator
        outlineView.target = context.coordinator
        outlineView.action = #selector(Coordinator.handleSingleClick(_:))
        outlineView.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        outlineView.menu = context.coordinator.makeContextMenu()

        scrollView.documentView = outlineView
        context.coordinator.outlineView = outlineView
        context.coordinator.lastRootSignature = store.allWorkspaceFolders.map(\.path).joined(separator: "|")
        context.coordinator.lastRevision = revision
        outlineView.reloadData()
        if store.isMultiRoot, let first = store.rootNodes.first {
            outlineView.expandItem(first)
        }
        outlineView.sizeLastColumnToFit()

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.store = store
        guard let outlineView = coordinator.outlineView else { return }

        let currentSignature = store.allWorkspaceFolders.map(\.path).joined(separator: "|")
        if coordinator.lastRootSignature != currentSignature {
            let expandedPaths = coordinator.captureExpandedPaths(in: outlineView)
            coordinator.lastRootSignature = currentSignature
            coordinator.lastRevision = revision
            outlineView.reloadData()
            coordinator.restoreExpandedPaths(expandedPaths, in: outlineView)
            if store.isMultiRoot {
                for root in store.rootNodes where !outlineView.isItemExpanded(root) {
                    if expandedPaths.isEmpty || root.url.path == store.rootURL?.path || !expandedPaths.contains(root.url.path) {
                        outlineView.expandItem(root)
                    }
                }
            }
            coordinator.selectActiveFile(path: activeFilePath, in: outlineView)
            return
        }

        if coordinator.lastRevision != revision {
            coordinator.lastRevision = revision
            let expandedPaths = coordinator.captureExpandedPaths(in: outlineView)
            outlineView.reloadData()
            coordinator.restoreExpandedPaths(expandedPaths, in: outlineView)
            coordinator.selectActiveFile(path: activeFilePath, in: outlineView)
        } else if coordinator.lastActiveFilePath != activeFilePath {
            coordinator.lastActiveFilePath = activeFilePath
            coordinator.selectActiveFile(path: activeFilePath, in: outlineView)
        }
    }

    // MARK: - Custom OutlineView Subclass

    private final class FileExplorerNSOutlineView: NSOutlineView {
        override func frameOfOutlineCell(atRow row: Int) -> NSRect {
            var frame = super.frameOfOutlineCell(atRow: row)
            if frame.width > 0 {
                frame.origin.x += 2
            }
            return frame
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        var store: WorkspaceEditorStore
        weak var outlineView: NSOutlineView?
        var lastRootSignature: String = ""
        var lastRevision: Int = -1
        var lastActiveFilePath: String?
        private var contextTargetNode: FileTreeNode?

        init(store: WorkspaceEditorStore) {
            self.store = store
            super.init()
        }

        // MARK: DataSource (Single-Root Flat vs. Multi-Root Collapsible Project Sections)

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            if item == nil {
                if store.isMultiRoot {
                    return store.rootNodes.count
                }
                guard let root = store.rootNode else { return 0 }
                let children = root.children ?? root.loadChildren(showHidden: store.showHiddenFiles)
                return children.count
            }
            guard let node = item as? FileTreeNode, node.isDirectory else { return 0 }
            let children = node.children ?? node.loadChildren(showHidden: store.showHiddenFiles)
            return children.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if item == nil {
                if store.isMultiRoot {
                    return store.rootNodes[index]
                }
                let children = store.rootNode?.children ?? []
                return children[index]
            }
            let node = item as! FileTreeNode
            let children = node.children ?? []
            return children[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let node = item as? FileTreeNode else { return false }
            return node.isDirectory
        }

        // MARK: Delegate

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? FileTreeNode else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("FileTreeCell")
            let cell: FileTreeCellView
            if let reused = outlineView.makeView(withIdentifier: identifier, owner: self) as? FileTreeCellView {
                cell = reused
            } else {
                cell = FileTreeCellView()
                cell.identifier = identifier
            }

            let status = store.gitStatuses[node.url.path]
            cell.configure(node: node, gitStatus: status, isMultiRootHeader: store.isMultiRoot && node.isWorkspaceRoot)
            return cell
        }

        func outlineViewItemWillExpand(_ notification: Notification) {
            guard let node = notification.userInfo?["NSObject"] as? FileTreeNode, node.isDirectory else { return }
            if node.children == nil {
                node.loadChildren(showHidden: store.showHiddenFiles)
            }
        }

        // MARK: Click Handling

        @objc func handleSingleClick(_ sender: Any?) {
            guard let outlineView else { return }
            let row = outlineView.clickedRow
            guard row >= 0, let node = outlineView.item(atRow: row) as? FileTreeNode else { return }
            if node.isDirectory {
                if outlineView.isItemExpanded(node) {
                    outlineView.collapseItem(node)
                } else {
                    outlineView.expandItem(node)
                }
            } else {
                store.openFile(url: node.url)
            }
        }

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let outlineView else { return }
            let row = outlineView.clickedRow
            guard row >= 0, let node = outlineView.item(atRow: row) as? FileTreeNode else { return }
            if !node.isDirectory {
                store.openFile(url: node.url)
            }
        }

        // MARK: Expansion & Selection Preservation

        func captureExpandedPaths(in outlineView: NSOutlineView) -> Set<String> {
            var expanded: Set<String> = []
            for row in 0..<outlineView.numberOfRows {
                if let node = outlineView.item(atRow: row) as? FileTreeNode,
                   node.isDirectory,
                   outlineView.isItemExpanded(node) {
                    expanded.insert(node.url.path)
                }
            }
            return expanded
        }

        func restoreExpandedPaths(_ paths: Set<String>, in outlineView: NSOutlineView) {
            guard !paths.isEmpty else { return }
            var row = 0
            while row < outlineView.numberOfRows {
                if let node = outlineView.item(atRow: row) as? FileTreeNode,
                   node.isDirectory,
                   paths.contains(node.url.path),
                   !outlineView.isItemExpanded(node) {
                    outlineView.expandItem(node)
                }
                row += 1
            }
        }

        func selectActiveFile(path: String?, in outlineView: NSOutlineView) {
            guard let path else { return }
            for row in 0..<outlineView.numberOfRows {
                if let node = outlineView.item(atRow: row) as? FileTreeNode,
                   node.url.path == path {
                    if outlineView.selectedRow != row {
                        outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    }
                    return
                }
            }
        }

        // MARK: Context Menu

        func makeContextMenu() -> NSMenu {
            let menu = NSMenu()
            menu.delegate = self
            return menu
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let outlineView else { return }
            let clickedRow = outlineView.clickedRow
            let node = clickedRow >= 0 ? (outlineView.item(atRow: clickedRow) as? FileTreeNode) : nil
            contextTargetNode = node

            let newFileItem = NSMenuItem(title: "New File…", action: #selector(contextNewFile), keyEquivalent: "")
            newFileItem.target = self
            newFileItem.image = NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: nil)
            menu.addItem(newFileItem)

            let newFolderItem = NSMenuItem(title: "New Folder…", action: #selector(contextNewFolder), keyEquivalent: "")
            newFolderItem.target = self
            newFolderItem.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
            menu.addItem(newFolderItem)

            if let node {
                menu.addItem(.separator())

                if node.isWorkspaceRoot && node.url.path != store.rootURL?.path {
                    let removeRootItem = NSMenuItem(title: "Remove Folder from Workspace", action: #selector(contextRemoveWorkspaceFolder), keyEquivalent: "")
                    removeRootItem.target = self
                    removeRootItem.image = NSImage(systemSymbolName: "folder.badge.minus", accessibilityDescription: nil)
                    menu.addItem(removeRootItem)
                    menu.addItem(.separator())
                }

                if !node.isWorkspaceRoot {
                    let renameItem = NSMenuItem(title: "Rename…", action: #selector(contextRename), keyEquivalent: "")
                    renameItem.target = self
                    renameItem.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
                    menu.addItem(renameItem)
                }

                let copyPathItem = NSMenuItem(title: "Copy Relative Path", action: #selector(contextCopyRelativePath), keyEquivalent: "")
                copyPathItem.target = self
                copyPathItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
                menu.addItem(copyPathItem)

                let revealItem = NSMenuItem(title: "Reveal in Finder", action: #selector(contextRevealInFinder), keyEquivalent: "")
                revealItem.target = self
                revealItem.image = NSImage(systemSymbolName: "finder", accessibilityDescription: nil)
                menu.addItem(revealItem)

                if !node.isWorkspaceRoot {
                    menu.addItem(.separator())

                    let trashItem = NSMenuItem(title: "Move to Trash", action: #selector(contextMoveToTrash), keyEquivalent: "")
                    trashItem.target = self
                    trashItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
                    menu.addItem(trashItem)
                }
            }
        }

        @objc private func contextRemoveWorkspaceFolder() {
            guard let node = contextTargetNode else { return }
            store.removeAdditionalFolder(url: node.url)
        }

        private var targetDirectoryForCreation: URL? {
            if let node = contextTargetNode {
                return node.isDirectory ? node.url : node.url.deletingLastPathComponent()
            }
            return store.rootURL
        }

        @objc private func contextNewFile() {
            guard let dir = targetDirectoryForCreation else { return }
            store.promptNewFile(in: dir)
        }

        @objc private func contextNewFolder() {
            guard let dir = targetDirectoryForCreation else { return }
            store.promptNewFolder(in: dir)
        }

        @objc private func contextRename() {
            guard let node = contextTargetNode else { return }
            store.promptRename(targetURL: node.url)
        }

        @objc private func contextCopyRelativePath() {
            guard let node = contextTargetNode else { return }
            store.copyRelativePath(url: node.url)
        }

        @objc private func contextRevealInFinder() {
            guard let node = contextTargetNode else { return }
            store.revealInFinder(url: node.url)
        }

        @objc private func contextMoveToTrash() {
            guard let node = contextTargetNode else { return }
            store.trashItem(at: node.url)
        }
    }
}

// MARK: - Crisp Native Cell View

private final class FileTreeCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let badgeField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13, weight: .regular)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        badgeField.translatesAutoresizingMaskIntoConstraints = false
        badgeField.font = .monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        badgeField.alignment = .right
        badgeField.setContentHuggingPriority(.required, for: .horizontal)
        badgeField.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(iconView)
        addSubview(titleField)
        addSubview(badgeField)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),

            badgeField.leadingAnchor.constraint(greaterThanOrEqualTo: titleField.trailingAnchor, constant: 6),
            badgeField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            badgeField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func configure(node: FileTreeNode, gitStatus: GitFileStatus?, isMultiRootHeader: Bool = false) {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: isMultiRootHeader ? 12 : 12.5, weight: isMultiRootHeader ? .semibold : .medium)
        if isMultiRootHeader {
            iconView.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(symbolConfig)
            iconView.contentTintColor = NSColor.controlAccentColor
            titleField.font = .systemFont(ofSize: 11.5, weight: .semibold)
            titleField.stringValue = node.name.uppercased()
            titleField.textColor = NSColor.labelColor.withAlphaComponent(0.88)
            badgeField.stringValue = ""
            badgeField.isHidden = true
            return
        }

        titleField.font = .systemFont(ofSize: 13, weight: .regular)
        if node.isDirectory {
            iconView.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(symbolConfig)
            iconView.contentTintColor = node.isDimmed
                ? NSColor.secondaryLabelColor.withAlphaComponent(0.55)
                : NSColor(red: 0.44, green: 0.64, blue: 0.96, alpha: 0.92)
        } else {
            iconView.image = NSImage(systemSymbolName: node.language.symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(symbolConfig)
            iconView.contentTintColor = node.isDimmed
                ? NSColor.secondaryLabelColor.withAlphaComponent(0.55)
                : node.language.iconColor
        }

        titleField.stringValue = node.name
        if let gitStatus {
            badgeField.stringValue = gitStatus.rawValue
            badgeField.textColor = gitStatus.badgeColor
            badgeField.isHidden = false
            titleField.textColor = gitStatus == .modified
                ? NSColor(red: 0.96, green: 0.84, blue: 0.56, alpha: 1.0)
                : (node.isDimmed ? NSColor.secondaryLabelColor : NSColor.labelColor)
        } else {
            badgeField.stringValue = ""
            badgeField.isHidden = true
            titleField.textColor = node.isDimmed
                ? NSColor.secondaryLabelColor.withAlphaComponent(0.65)
                : NSColor.labelColor.withAlphaComponent(0.92)
        }
    }
}
