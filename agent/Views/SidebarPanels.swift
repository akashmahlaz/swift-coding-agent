//
//  SidebarPanels.swift
//  agent
//
//  The Search and Source Control panels of the sidebar.
//

import SwiftUI

// MARK: - Shared Pieces

/// Small caption above a list, like the folder row of the Explorer.
struct SidebarCaption<Trailing: View>: View {
    let title: String
    var count: Int?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let count {
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            trailing
        }
        .frame(minHeight: 22)
    }
}

struct SidebarIconButton: View {
    let symbol: String
    let help: String
    var isOn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct SidebarField: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
    }
}

private struct SidebarHint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 4)
    }
}

/// A row that lights up under the pointer.
private struct SidebarRow<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .padding(.horizontal, 6)
                .background(Color.primary.opacity(isHovered ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Search

struct SearchPanel: View {
    let store: WorkspaceEditorStore
    @FocusState private var isFocused: Bool

    private struct Request: Equatable {
        let query: String
        let matchCase: Bool
        let folders: [String]
    }

    var body: some View {
        @Bindable var search = store.search
        let results = search.results

        VStack(spacing: 6) {
            HStack(spacing: 4) {
                TextField("Search in files", text: $search.query)
                    .focused($isFocused)
                    .onExitCommand { search.query = "" }
                SidebarIconButton(symbol: "textformat", help: "Match Case", isOn: search.matchCase) { search.matchCase.toggle() }
                    .frame(height: 16)
            }
            .modifier(SidebarField())
            .padding(.horizontal, 12)

            if store.rootURL == nil {
                SidebarHint(text: "Open a folder to search in it.")
            } else if results.files.isEmpty {
                if !search.searchedQuery.isEmpty, search.searchedQuery == search.query {
                    SidebarHint(text: "No results.")
                }
            } else {
                SidebarHint(text: "\(results.count)\(results.isCutOff ? "+" : "") results in \(results.files.count) files")
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(results.files) { file in
                        let isClosed = search.closedFiles.contains(file.id)
                        SidebarRow {
                            if search.closedFiles.remove(file.id) == nil { search.closedFiles.insert(file.id) }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: isClosed ? "chevron.right" : "chevron.down")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 10)
                                FileNameLabel(name: file.url.lastPathComponent, folder: file.folder)
                                Spacer(minLength: 4)
                                Text("\(file.matches.count)")
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        if !isClosed {
                            ForEach(file.matches) { match in
                                SidebarRow {
                                    store.openFile(url: file.url, line: match.line)
                                } label: {
                                    Text("\(Text(match.before))\(Text(match.found).foregroundStyle(Color.accentColor).fontWeight(.semibold))\(Text(match.after))")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(Theme.inkSoft)
                                        .lineLimit(1)
                                        .padding(.leading, 15)
                                }
                                .help("Line \(match.line)")
                            }
                        }
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .task(id: Request(query: search.query, matchCase: search.matchCase, folders: store.allWorkspaceFolders.map(\.path))) {
            await search.run(in: store.allWorkspaceFolders)
        }
        .onAppear { isFocused = true }
        .onChange(of: store.sidebarRevealCount) { isFocused = true }
    }
}

private struct FileNameLabel: View {
    let name: String
    let folder: String
    var isStruck = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(name)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.ink)
                .strikethrough(isStruck)
                .lineLimit(1)
                .layoutPriority(1)
            Text(folder)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.head)
        }
    }
}

// MARK: - Source Control

struct SourceControlPanel: View {
    let store: WorkspaceEditorStore

    var body: some View {
        @Bindable var git = store.sourceControl
        let snapshot = git.snapshot

        VStack(alignment: .leading, spacing: 6) {
            if snapshot.repository == nil {
                if git.hasLoaded {
                    SidebarHint(text: store.rootURL == nil ? "Open a folder to see its changes." : "This folder is not a Git repository.")
                }
                Spacer(minLength: 0)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 11, weight: .medium))
                    Text(snapshot.branch).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    if snapshot.ahead > 0 { Text("↑\(snapshot.ahead)").help("Commits not pushed yet") }
                    if snapshot.behind > 0 { Text("↓\(snapshot.behind)").help("Commits not pulled yet") }
                    Spacer(minLength: 4)
                    if git.isWorking { ProgressView().controlSize(.mini) }
                    SidebarIconButton(symbol: "arrow.clockwise", help: "Refresh") { act { await git.refresh(folder: $0) } }
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)

                VStack(spacing: 6) {
                    TextField("Commit message", text: $git.message, axis: .vertical)
                        .lineLimit(1...5)
                        .modifier(SidebarField())
                    Button {
                        act { await git.commit(folder: $0) }
                    } label: {
                        Text("Commit").font(.system(size: 12, weight: .medium)).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(git.isWorking || snapshot.staged.isEmpty || git.message.allSatisfy(\.isWhitespace))
                    .help(snapshot.staged.isEmpty ? "Stage changes first" : "Commit the staged changes")
                }
                .padding(.horizontal, 12)

                if let error = git.errorText {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(6)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        section("Staged", snapshot.staged, symbol: "minus", help: "Unstage") { changes, folder in
                            await git.unstage(changes, folder: folder)
                        }
                        section("Changes", snapshot.changes, symbol: "plus", help: "Stage") { changes, folder in
                            await git.stage(changes, folder: folder)
                        }
                        if snapshot.staged.isEmpty, snapshot.changes.isEmpty { SidebarHint(text: "No changes.") }
                    }
                    .padding(.bottom, 8)
                }
            }
        }
        .task(id: store.rootURL) { await git.refresh(folder: store.rootURL) }
    }

    private func act(_ work: @escaping (URL?) async -> Void) {
        let folder = store.rootURL
        Task { await work(folder) }
    }

    @ViewBuilder
    private func section(
        _ title: String, _ changes: [SourceControl.Change], symbol: String, help: String,
        action: @escaping ([SourceControl.Change], URL?) async -> Void
    ) -> some View {
        if !changes.isEmpty {
            SidebarCaption(title: title, count: changes.count) {
                SidebarIconButton(symbol: symbol, help: "\(help) All") { act { await action(changes, $0) } }
            }
            .padding(.leading, 12)
            .padding(.trailing, 10)
            .padding(.top, 6)
            ForEach(changes) { change in
                let name = (change.path as NSString).lastPathComponent
                HStack(spacing: 0) {
                    SidebarRow {
                        guard let repository = store.sourceControl.snapshot.repository else { return }
                        store.openFile(url: URL(fileURLWithPath: repository).appending(path: change.path))
                    } label: {
                        HStack(spacing: 6) {
                            FileNameLabel(
                                name: name,
                                folder: (change.path as NSString).deletingLastPathComponent,
                                isStruck: change.status == .deleted
                            )
                            Spacer(minLength: 4)
                            Text(change.status == .untracked ? "U" : change.status.rawValue)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color(nsColor: change.status.badgeColor))
                        }
                    }
                    SidebarIconButton(symbol: symbol, help: "\(help) \(name)") { act { await action([change], $0) } }
                        .padding(.trailing, 10)
                }
            }
        }
    }
}
