//
//  WorkspaceEditorPaneView.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI

// MARK: - Center Code Editor Pane (Tabs + Breadcrumbs + CodeEditorView + Status Bar)

struct WorkspaceEditorPaneView: View {
    @Bindable var store: WorkspaceEditorStore
    let leadingTabInset: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredTabID: UUID? = nil

    private var surfaceBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.047, green: 0.051, blue: 0.063)
            : Color(nsColor: .textBackgroundColor)
    }

    private var chromeBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.066, green: 0.071, blue: 0.086)
            : Color.primary.opacity(0.03)
    }

    var body: some View {
        VStack(spacing: 0) {
            tabStripBar
                .zIndex(2)

            if let tab = store.activeTab {
                breadcrumbBar(for: tab)
                    .zIndex(2)

                if tab.hasExternalConflict {
                    externalConflictBanner(for: tab)
                        .zIndex(2)
                }

                if tab.isBinary {
                    binaryFilePlaceholder(for: tab)
                } else {
                    CodeEditorView(
                        tab: tab,
                        colorScheme: colorScheme,
                        onSave: { store.saveTab(tab) }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                }

                statusBar(for: tab)
                    .zIndex(2)
            }
        }
        .background(surfaceBackground)
    }

    // MARK: - Tab Strip

    private var tabStripBar: some View {
        HStack(spacing: 0) {
            // Leave room for the floating top-left Liquid Glass sidebar/new-chat controls
            Color.clear
                .frame(width: leadingTabInset, height: 1)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(store.openTabs) { tab in
                        editorTabItem(tab)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Button {
                    store.isQuickOpenPresented = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11, weight: .medium))
                        Text("⌘P")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.05))
                    )
                }
                .buttonStyle(.plain)
                .help("Quick Open File (⌘P)")

                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        store.isAgentPanelOpen.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .medium))
                        Text("Agent")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(store.isAgentPanelOpen ? Color.primary : Color.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(
                                store.isAgentPanelOpen
                                    ? Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14)
                                    : Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.05)
                            )
                    )
                }
                .buttonStyle(.plain)
                .help("Toggle Agent Panel (⌘L)")
            }
            .padding(.trailing, 12)
        }
        .frame(height: 44)
        .background(chromeBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.08))
                .frame(height: 0.75)
        }
    }

    private func editorTabItem(_ tab: EditorTab) -> some View {
        let isActive = store.activeTab?.id == tab.id
        let isHovered = hoveredTabID == tab.id

        return HStack(spacing: 6) {
            Image(systemName: tab.language.symbolName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color(nsColor: tab.language.iconColor))

            Text(tab.name)
                .font(.system(size: 12.5, weight: isActive ? .medium : .regular))
                .foregroundStyle(isActive ? Color.primary : Color.secondary)
                .lineLimit(1)

            Button {
                store.closeTab(tab.id)
            } label: {
                ZStack {
                    if tab.isDirty && !isHovered {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 6.5, height: 6.5)
                    } else {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(isHovered ? Color.primary : Color.secondary.opacity(isActive ? 0.8 : 0.0))
                    }
                }
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close Tab (⌘W)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                    isActive
                        ? (colorScheme == .dark ? Color(red: 0.114, green: 0.122, blue: 0.148) : Color(nsColor: .textBackgroundColor))
                        : (isHovered ? Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.04) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isActive ? Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.09) : Color.clear,
                    lineWidth: 0.75
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            store.activeTabID = tab.id
        }
        .onHover { hovering in
            hoveredTabID = hovering ? tab.id : nil
        }
    }

    // MARK: - Breadcrumbs

    private func breadcrumbBar(for tab: EditorTab) -> some View {
        let rel = store.relativePath(for: tab.url)
        let components = rel.split(separator: "/").map(String.init)

        return HStack(spacing: 4) {
            ForEach(Array(components.enumerated()), id: \.offset) { idx, part in
                if idx > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.quaternary)
                }
                Text(part)
                    .font(.system(size: 11.5, weight: idx == components.count - 1 ? .medium : .regular))
                    .foregroundStyle(idx == components.count - 1 ? Color.primary.opacity(0.86) : Color.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if tab.isDirty {
                Button {
                    store.saveTab(tab)
                } label: {
                    Text("Save ⌘S")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10))
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(surfaceBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.06))
                .frame(height: 0.5)
        }
    }

    // MARK: - External Change Banner

    private func externalConflictBanner(for tab: EditorTab) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
            Text("This file changed on disk while you have unsaved edits.")
                .font(.system(size: 12))
                .foregroundStyle(.primary.opacity(0.9))
            Spacer()
            Button("Reload from Disk") {
                store.reloadTabFromDisk(tab)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Keep Mine") {
                tab.hasExternalConflict = false
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.10))
    }

    // MARK: - Binary / Large File Placeholder

    private func binaryFilePlaceholder(for tab: EditorTab) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.fill")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
            Text(tab.name)
                .font(.system(size: 15, weight: .medium))
            Text("Binary or large file (\(ByteCountFormatter.string(fromByteCount: Int64(tab.fileSizeBytes), countStyle: .file))) cannot be edited as plain text.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Reveal in Finder") {
                store.revealInFinder(url: tab.url)
            }
            .buttonStyle(.bordered)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Status Bar

    private func statusBar(for tab: EditorTab) -> some View {
        HStack(spacing: 14) {
            if let toast = store.statusToast {
                Text(toast)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            } else {
                Text(store.rootURL?.lastPathComponent ?? "No Workspace")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text("Ln \(tab.cursorLine), Col \(tab.cursorColumn)")
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(.secondary)

            Text("4 Spaces")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            Text("UTF-8")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            Text(tab.language.rawValue)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(height: 24)
        .background(chromeBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.08))
                .frame(height: 0.75)
        }
    }
}

// MARK: - Quick Open Overlay (⌘P)

struct QuickOpenPaletteView: View {
    @Bindable var store: WorkspaceEditorStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String = ""
    @State private var allFiles: [URL] = []
    @State private var selectedIndex: Int = 0
    @FocusState private var isSearchFocused: Bool

    private var filteredFiles: [URL] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Array(allFiles.prefix(30)) }
        let lower = trimmed.lowercased()
        let scored: [(URL, Int)] = allFiles.compactMap { url in
            let rel = store.relativePath(for: url).lowercased()
            let name = url.lastPathComponent.lowercased()
            if name == lower { return (url, 100) }
            if name.hasPrefix(lower) { return (url, 80) }
            if name.contains(lower) { return (url, 60) }
            if rel.contains(lower) { return (url, 40) }
            return nil
        }
        return scored
            .sorted { $0.1 > $1.1 }
            .prefix(30)
            .map(\.0)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Go to file…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14.5))
                    .focused($isSearchFocused)
                    .onSubmit {
                        openSelected()
                    }
                    .onExitCommand {
                        store.isQuickOpenPresented = false
                    }
                Text("ESC")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().opacity(0.3)

            if filteredFiles.isEmpty {
                Text(store.rootURL == nil ? "Open a folder first (⌘O)" : "No matching files")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 90)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(filteredFiles.enumerated()), id: \.element.path) { idx, url in
                            let lang = CodeLanguage.detect(for: url)
                            let isSelected = idx == selectedIndex
                            Button {
                                store.openFile(url: url)
                                store.isQuickOpenPresented = false
                            } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: lang.symbolName)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(Color(nsColor: lang.iconColor))
                                        .frame(width: 16)
                                    Text(url.lastPathComponent)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(store.relativePath(for: url))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                    Spacer()
                                    if store.isMultiRoot, let rootName = store.workspaceRootName(for: url) {
                                        Text(rootName)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(isSelected ? Color.accentColor.opacity(colorScheme == .dark ? 0.24 : 0.14) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 340)
            }
        }
        .frame(width: 520)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(colorScheme == .dark ? Color(red: 0.086, green: 0.092, blue: 0.112) : Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.12), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.55 : 0.18), radius: 28, y: 12)
        .onAppear {
            isSearchFocused = true
            let folders = store.allWorkspaceFolders
            if !folders.isEmpty {
                Task {
                    allFiles = await WorkspaceEditorStore.enumerateWorkspaceFiles(rootURLs: folders)
                }
            }
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
    }

    private func openSelected() {
        let items = filteredFiles
        guard !items.isEmpty else { return }
        let safeIdx = min(selectedIndex, items.count - 1)
        store.openFile(url: items[safeIdx])
        store.isQuickOpenPresented = false
    }
}
