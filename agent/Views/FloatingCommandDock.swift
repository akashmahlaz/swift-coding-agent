//
//  FloatingCommandDock.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct FloatingCommandDock: View {
    let threadID: UUID
    @Binding var draftText: String
    @Binding var attachments: [DraftAttachment]
    @Binding var selectedModelID: String
    @Binding var workspaceURL: URL?
    let runtime: AgentRuntime
    var isHeroCentered: Bool = false
    let onSend: () -> Void
    let onStop: () -> Void
    var onSendQueued: (UUID) -> Void = { _ in }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(WorkspaceEditorStore.self) private var editorStore
    @FocusState private var isComposerFocused: Bool
    @State private var isDropTargeted: Bool = false
    @State private var attachBounceCount: Int = 0
    @State private var isHoveringAttach: Bool = false
    @State private var isHoveringMic: Bool = false
    @State private var hoveredAttachmentID: UUID?
    @State private var voiceInput: VoiceInputService? = nil
    @State private var isFileImporterPresented: Bool = false
    @State private var activeImportTypes: [UTType] = DocumentAttachmentCodec.supportedContentTypes

    // @ Mentions & / Slash Commands Autocomplete State
    @State private var cachedWorkspaceFiles: [URL] = []
    @State private var lastIndexedRootSignature: String = ""
    @State private var suggestionSelectionIndex: Int = 0
    @State private var dismissedTriggerText: String? = nil

    private var isGeneratingThisThread: Bool {
        runtime.isGenerating(in: threadID)
    }

    private var hasContent: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var canSend: Bool {
        hasContent && (!runtime.isGenerating || isGeneratingThisThread)
    }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 10) {
                if isGeneratingThisThread, let approval = runtime.pendingApproval {
                    approvalBar(approval)
                }

                let queued = runtime.queuedMessages(in: threadID)
                if !queued.isEmpty {
                    queuedMessageList(queued)
                }

                if !activeSuggestions.isEmpty {
                    composerSuggestionPopover
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                composerCard
            }
        }
        .frame(maxWidth: 720)
        .padding(.horizontal, 28)
        .padding(.top, isHeroCentered ? 0 : 8)
        .padding(.bottom, isHeroCentered ? 0 : 18)
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: activeImportTypes,
            allowsMultipleSelection: true
        ) { result in
            handleFileImporterResult(result)
        }
    }

    // MARK: - Native macOS 27 Liquid Glass Composer (Multimodal + Rock-Solid While Streaming)

    private var composerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !attachments.isEmpty {
                attachmentTray
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            TextField(
                attachments.isEmpty ? "Ask anything… (@ to mention, / for commands)" : "Ask about these files…",
                text: $draftText,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.system(size: 15.5, weight: .regular))
            .lineSpacing(4.0)
            .lineLimit(1...6)
            .focused($isComposerFocused)
            .onKeyPress(.upArrow) {
                guard !activeSuggestions.isEmpty else { return .ignored }
                suggestionSelectionIndex = max(0, suggestionSelectionIndex - 1)
                return .handled
            }
            .onKeyPress(.downArrow) {
                guard !activeSuggestions.isEmpty else { return .ignored }
                suggestionSelectionIndex = min(activeSuggestions.count - 1, suggestionSelectionIndex + 1)
                return .handled
            }
            .onKeyPress(.tab) {
                guard !activeSuggestions.isEmpty else { return .ignored }
                applySuggestion(activeSuggestions[min(suggestionSelectionIndex, activeSuggestions.count - 1)])
                return .handled
            }
            .onKeyPress(.escape) {
                guard !activeSuggestions.isEmpty else { return .ignored }
                dismissedTriggerText = draftText
                return .handled
            }
            .onSubmit {
                if !activeSuggestions.isEmpty {
                    let idx = min(suggestionSelectionIndex, activeSuggestions.count - 1)
                    applySuggestion(activeSuggestions[idx])
                    return
                }
                if canSend {
                    voiceInput?.stop()
                    // Defer state mutation out of AppKit's synchronous NSTextField commit phase
                    // to prevent NSCGSTransactionCreatedDuringCommitError and 1-frame glass flashes.
                    DispatchQueue.main.async {
                        onSend()
                    }
                }
            }
            .onChange(of: draftText) { _, newValue in
                if dismissedTriggerText != nil && dismissedTriggerText != newValue {
                    dismissedTriggerText = nil
                }
                suggestionSelectionIndex = 0
                if activeMentionQuery != nil {
                    refreshMentionFileIndexIfNeeded()
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)

            HStack(alignment: .center, spacing: 8) {
                attachMenuButton

                Group {
                    if case .recording = voiceInput?.state {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 7, height: 7)
                            Text("Listening…")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 2)
                        .transition(.opacity)
                    } else if case .preparing(let status) = voiceInput?.state {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text(status)
                                .font(.system(size: 12, weight: .regular))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.leading, 2)
                        .transition(.opacity)
                    } else if case .error(let message) = voiceInput?.state {
                        Text(message)
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(Color.red.opacity(0.85))
                            .lineLimit(1)
                            .padding(.leading, 2)
                            .transition(.opacity)
                    } else if isDropTargeted {
                        HStack(spacing: 5) {
                            Image(systemName: "doc.badge.plus")
                                .font(.system(size: 12, weight: .medium))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(Color.accentColor)
                            Text("Drop a folder, files, or images")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(.leading, 2)
                        .transition(.opacity)
                    }
                }
                Spacer(minLength: 8)

                ModelSelectorButton(selectedModelID: $selectedModelID)

                voiceInputButton

                if isGeneratingThisThread && canSend {
                    Button(action: onStop) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 31, height: 31)
                            .background(Circle().fill(Color.primary.opacity(colorScheme == .dark ? 0.13 : 0.08)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop generating")
                    .help("Stop generating")
                }

                actionButton
            }
            .frame(height: 30)
        }
        .animation(.snappy(duration: 0.2), value: attachments.count)
        .padding(.horizontal, 18)
        .padding(.top, attachments.isEmpty ? 16 : 14)
        .padding(.bottom, 13)
        .floatingSurface(Theme.raised, cornerRadius: 22, isFocused: isComposerFocused)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedProviders(providers)
        }
        .onAppear {
            if isHeroCentered {
                isComposerFocused = true
            }
        }
        .onDisappear {
            voiceInput?.stop()
        }
    }

    // MARK: - Attachment Thumbnail Tray

    private var attachmentTray: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { item in
                    ZStack(alignment: .topTrailing) {
                        if item.isImage, let nsImage = item.nsImage {
                            Image(nsImage: nsImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 58, height: 58)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.6)
                                )
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: item.symbolName)
                                    .font(.system(size: 15, weight: .medium))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(item.kind == .pdf ? Color.red.opacity(0.85) : Color.accentColor)
                                    .frame(width: 24, height: 24)

                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(item.filename)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(item.compactMetaLabel)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(maxWidth: 196, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6)
                            )
                        }

                        Button {
                            withAnimation(.snappy(duration: 0.2)) {
                                attachments.removeAll { $0.id == item.id }
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.black.opacity(0.72))
                                .frame(width: 20, height: 20)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: 4, y: -4)
                        .opacity(hoveredAttachmentID == item.id ? 1 : 0.85)
                        .help("Remove \(item.filename)")
                    }
                    .padding(.top, 4)
                    .padding(.trailing, 4)
                    .onHover { hovering in
                        hoveredAttachmentID = hovering ? item.id : nil
                    }
                    .transition(.scale(scale: 0.82).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: - Attach Button (Native Open Panel + Multi-Folder + Clipboard Paste)

    private func pickWorkspaceFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Project Folder"
        panel.prompt = "Set Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = workspaceURL ?? FileManager.default.homeDirectoryForCurrentUser
        panel.begin { response in
            guard response == .OK, let selected = panel.url else { return }
            Task { @MainActor in
                withAnimation(.snappy(duration: 0.2)) {
                    workspaceURL = selected
                }
            }
        }
    }

    private var attachMenuButton: some View {
        Menu {
            Button {
                attachBounceCount += 1
                editorStore.presentAddFolderPanel { addedURL in
                    if workspaceURL == nil {
                        workspaceURL = addedURL
                    }
                }
            } label: {
                Label("Add Folder to Workspace…", systemImage: "folder.badge.plus")
            }

            Button {
                attachBounceCount += 1
                pickWorkspaceFolder()
            } label: {
                Label(workspaceURL == nil ? "Set Primary Folder…" : "Switch Primary Folder…", systemImage: "folder")
            }

            if !editorStore.allWorkspaceFolders.isEmpty {
                Menu("Workspace Folders (\(editorStore.allWorkspaceFolders.count))") {
                    ForEach(editorStore.allWorkspaceFolders, id: \.path) { folder in
                        let isPrimary = folder.path == editorStore.rootURL?.path
                        Button {
                            if !isPrimary {
                                editorStore.removeAdditionalFolder(url: folder)
                            }
                        } label: {
                            Label(
                                isPrimary ? "\(folder.lastPathComponent) (Primary)" : "Remove \(folder.lastPathComponent)",
                                systemImage: isPrimary ? "folder.fill" : "minus.circle"
                            )
                        }
                        .disabled(isPrimary)
                    }
                }
            }

            Divider()

            Button {
                attachBounceCount += 1
                activeImportTypes = DocumentAttachmentCodec.documentContentTypes
                isFileImporterPresented = true
            } label: {
                Label("Attach PDF or Document…", systemImage: "doc.richtext")
            }

            Button {
                attachBounceCount += 1
                activeImportTypes = DocumentAttachmentCodec.codeContentTypes
                isFileImporterPresented = true
            } label: {
                Label("Attach Code or Data File…", systemImage: "chevron.left.forwardslash.chevron.right")
            }

            Button {
                attachBounceCount += 1
                activeImportTypes = [.image]
                isFileImporterPresented = true
            } label: {
                Label("Attach Image…", systemImage: "photo.badge.plus")
            }

            if ScreenCaptureService.shared.isAvailable {
                Divider()

                Button {
                    attachBounceCount += 1
                    captureScreen(style: .window)
                } label: {
                    Label("Capture Window…", systemImage: "macwindow")
                }

                Button {
                    attachBounceCount += 1
                    captureScreen(style: .display)
                } label: {
                    Label("Capture Display…", systemImage: "display")
                }
            }

            Divider()

            Button {
                attachBounceCount += 1
                pasteImageFromClipboard()
            } label: {
                Label("Paste Image from Clipboard", systemImage: "doc.on.clipboard")
            }
            .disabled(!clipboardHasImage)

            if !attachments.isEmpty {
                Divider()
                Button(role: .destructive) {
                    withAnimation(.snappy(duration: 0.2)) {
                        attachments.removeAll()
                    }
                } label: {
                    Label("Clear All Attachments", systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isHoveringAttach ? .primary : .secondary)
                .symbolEffect(.bounce, value: attachBounceCount)
                .frame(width: 30, height: 30)
                .background(
                    Circle()
                        .fill(isHoveringAttach ? Color.primary.opacity(0.08) : Color.clear)
                )
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isHoveringAttach = hovering
            }
        }
        .help("Attach PDFs, code, text, or images (or drag & drop)")
        .accessibilityLabel("Attach files or images")
    }

    private var clipboardHasImage: Bool {
        let pb = NSPasteboard.general
        return pb.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    private func handleFileImporterResult(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        let loaded = urls.compactMap { DocumentAttachmentCodec.makeDraftAttachment(from: $0) }
        guard !loaded.isEmpty else { return }
        withAnimation(.snappy(duration: 0.22)) {
            attachments.append(contentsOf: loaded)
        }
    }

    private func pasteImageFromClipboard() {
        let pb = NSPasteboard.general
        if let images = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let first = images.first,
           let draft = ImageAttachmentCodec.makeDraftAttachment(from: first, filename: "Clipboard Image.jpg") {
            withAnimation(.snappy(duration: 0.22)) {
                attachments.append(draft)
            }
        }
    }

    private func captureScreen(style: ScreenCaptureService.CaptureStyle) {
        Task { @MainActor in
            do {
                let draft = try await ScreenCaptureService.shared.captureAttachment(style: style)
                withAnimation(.snappy(duration: 0.22)) {
                    attachments.append(draft)
                }
            } catch ScreenCaptureService.CaptureError.cancelled {
                // User dismissed system picker — no error banner needed.
            } catch {
                runtime.lastErrorMessage = error.localizedDescription
            }
        }
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers {
            if provider.canLoadObject(ofClass: URL.self) {
                accepted = true
                _ = provider.loadObject(ofClass: URL.self) { fileURL, _ in
                    guard let fileURL else { return }
                    let isDirectory = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? fileURL.hasDirectoryPath
                    if isDirectory {
                        Task { @MainActor in
                            withAnimation(.snappy(duration: 0.2)) {
                                workspaceURL = fileURL
                            }
                        }
                        return
                    }
                    guard let draft = DocumentAttachmentCodec.makeDraftAttachment(from: fileURL) else {
                        return
                    }
                    Task { @MainActor in
                        withAnimation(.snappy(duration: 0.22)) {
                            attachments.append(draft)
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                accepted = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data,
                          let draft = ImageAttachmentCodec.makeDraftAttachment(from: data, filename: "Dropped Image.jpg") else {
                        return
                    }
                    Task { @MainActor in
                        withAnimation(.snappy(duration: 0.22)) {
                            attachments.append(draft)
                        }
                    }
                }
            }
        }
        return accepted
    }


    // MARK: - Native macOS 27 Voice Input Button (SpeechAnalyzer)

    private var voiceInputButton: some View {
        let isRecording = voiceInput?.state.isRecording == true
        let isPreparing: Bool = {
            if case .preparing = voiceInput?.state { return true }
            return false
        }()

        return Button {
            let service = voiceInput ?? { let s = VoiceInputService(); voiceInput = s; return s }()
            service.toggle(existingText: draftText) { updatedText in
                draftText = updatedText
            }
        } label: {
            Group {
                if isPreparing {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: isRecording ? "stop.circle.fill" : "mic")
                        .font(.system(size: isRecording ? 15 : 13.5, weight: .medium))
                        .foregroundStyle(isRecording ? Color.red : (isHoveringMic ? .primary : .secondary))
                        .symbolEffect(.pulse, isActive: isRecording)
                        .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                }
            }
            .frame(width: 30, height: 30)
            .background(
                Circle()
                    .fill(
                        isRecording
                            ? Color.red.opacity(0.12)
                            : (isHoveringMic ? Color.primary.opacity(0.08) : Color.clear)
                    )
            )
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isGeneratingThisThread)
        .opacity(isGeneratingThisThread ? 0.45 : 1)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isHoveringMic = hovering
            }
        }
        .help(isRecording ? "Stop dictation" : "Dictate with Apple Speech")
        .accessibilityLabel(isRecording ? "Stop voice dictation" : "Start voice dictation")
    }

    // MARK: - Interactive Liquid Glass Send / Stop Orb (Single Persistent Glass Identity)

    private var actionButton: some View {
        // With text in the box, the orb queues it; the small stop button beside it still stops.
        let isGenerating = isGeneratingThisThread && !canSend
        let isAnotherThreadGenerating = runtime.isGenerating && !isGeneratingThisThread
        let isEnabled = isGenerating || canSend

        return Button {
            if isGenerating {
                onStop()
            } else if canSend {
                voiceInput?.stop()
                DispatchQueue.main.async {
                    onSend()
                }
            }
        } label: {
            Image(systemName: isGenerating ? "stop.fill" : "arrow.up")
                .font(.system(size: isGenerating ? 11 : 14, weight: .semibold))
                .foregroundStyle(
                    canSend
                        ? (colorScheme == .dark ? Color.black : Color.white)
                        : (isGenerating ? Color.primary : Color.secondary.opacity(0.5))
                )
                .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                .frame(width: 31, height: 31)
                .background(
                    Circle()
                        .fill(
                            canSend
                                ? (colorScheme == .dark ? Color.white : Color.accentColor)
                                : Color.primary.opacity(colorScheme == .dark ? 0.13 : 0.08)
                        )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .keyboardShortcut(.return, modifiers: [.command])
        .accessibilityLabel(isGenerating ? "Stop generating" : (isGeneratingThisThread ? "Queue message" : "Send message"))
        .help(
            isGenerating
                ? "Stop generating"
                : (isAnotherThreadGenerating
                    ? "Another conversation is responding"
                    : (isGeneratingThisThread ? "Send when the agent finishes (⌘Return)" : "Send (⌘Return)"))
        )
    }

    // MARK: - Queued Messages

    private func queuedMessageList(_ messages: [QueuedMessage]) -> some View {
        VStack(spacing: 0) {
            ForEach(messages) { message in
                HStack(spacing: 10) {
                    Image(systemName: "clock")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text(message.text.isEmpty ? message.attachments.map(\.filename).joined(separator: ", ") : message.text)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.primary.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Send now") { onSendQueued(message.id) }
                        .help(isGeneratingThisThread ? "Stop the current step and send this" : "Send this message")
                    Button("Edit") {
                        guard let taken = runtime.removeQueuedMessage(id: message.id) else { return }
                        draftText = draftText.isEmpty ? taken.text : taken.text + "\n" + draftText
                        attachments.insert(contentsOf: taken.attachments, at: 0)
                        isComposerFocused = true
                    }
                    Button {
                        runtime.removeQueuedMessage(id: message.id)
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Remove queued message")
                    .help("Remove")
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .frame(height: 34)
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    // MARK: - Approval Bar

    private func approvalBar(_ approval: PendingToolApproval) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 14))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.orange)
                .symbolEffect(.wiggle, value: approval.id)

            VStack(alignment: .leading, spacing: 2) {
                Text("Allow \(approval.toolName)?")
                    .font(.system(size: 13.5, weight: .semibold))
                Text(approval.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("Deny") {
                approval.resolve(false)
            }
            .buttonStyle(.glass)
            .controlSize(.small)

            Button("Allow") {
                approval.resolve(true)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .floatingSurface(Theme.popover, cornerRadius: 16)
    }

    // MARK: - @ Mentions & / Slash Commands

    private enum SlashCommandKind: String, CaseIterable {
        case fix
        case diff
        case commit
        case terminal
        case new
        case clear

        var title: String { "/\(rawValue)" }

        var subtitle: String {
            switch self {
            case .fix: return "Fix errors using active file & terminal"
            case .diff: return "Review current git changes"
            case .commit: return "Draft a commit message from git diff"
            case .terminal: return "Toggle integrated terminal drawer (⌘J)"
            case .new: return "Start a fresh chat session (⌘N)"
            case .clear: return "Clear draft text and attachments"
            }
        }

        var symbolName: String {
            switch self {
            case .fix: return "wrench.and.screwdriver"
            case .diff: return "arrow.triangle.branch"
            case .commit: return "checkmark.seal"
            case .terminal: return "terminal"
            case .new: return "square.and.pencil"
            case .clear: return "eraser"
            }
        }

        var tint: Color {
            switch self {
            case .fix: return .orange
            case .diff: return .purple
            case .commit: return .green
            case .terminal: return .cyan
            case .new: return .blue
            case .clear: return .secondary
            }
        }
    }

    private enum MentionContextKind: String {
        case terminal
        case diff
        case selection

        var title: String { "@\(rawValue)" }

        var subtitle: String {
            switch self {
            case .terminal: return "Attach last 60 lines of terminal output"
            case .diff: return "Attach current git diff"
            case .selection: return "Attach active open editor file"
            }
        }

        var symbolName: String {
            switch self {
            case .terminal: return "terminal"
            case .diff: return "arrow.triangle.branch"
            case .selection: return "doc.text.magnifyingglass"
            }
        }

        var tint: Color {
            switch self {
            case .terminal: return .cyan
            case .diff: return .purple
            case .selection: return .blue
            }
        }
    }

    private struct ComposerSuggestion: Identifiable {
        enum Kind {
            case slash(SlashCommandKind)
            case context(MentionContextKind)
            case folder(URL)
            case file(URL)
        }

        let id: String
        let title: String
        let subtitle: String
        let badge: String?
        let symbolName: String
        let tint: Color
        let kind: Kind
    }

    private var activeSlashQuery: String? {
        guard dismissedTriggerText != draftText else { return nil }
        guard draftText.hasPrefix("/"), !draftText.contains(where: { $0.isWhitespace }) else {
            return nil
        }
        return String(draftText.dropFirst()).lowercased()
    }

    private var activeMentionQuery: String? {
        guard dismissedTriggerText != draftText else { return nil }
        guard !draftText.isEmpty else { return nil }
        let token: Substring
        if let lastSpace = draftText.lastIndex(where: { $0.isWhitespace }) {
            let nextIdx = draftText.index(after: lastSpace)
            token = draftText[nextIdx...]
        } else {
            token = draftText[...]
        }
        guard token.hasPrefix("@") else { return nil }
        return String(token.dropFirst()).lowercased()
    }

    private var activeSuggestions: [ComposerSuggestion] {
        if let slashQuery = activeSlashQuery {
            return SlashCommandKind.allCases
                .filter { cmd in
                    slashQuery.isEmpty
                        || cmd.rawValue.contains(slashQuery)
                        || cmd.subtitle.lowercased().contains(slashQuery)
                }
                .map { cmd in
                    ComposerSuggestion(
                        id: "slash-\(cmd.rawValue)",
                        title: cmd.title,
                        subtitle: cmd.subtitle,
                        badge: nil,
                        symbolName: cmd.symbolName,
                        tint: cmd.tint,
                        kind: .slash(cmd)
                    )
                }
        }

        if let mentionQuery = activeMentionQuery {
            var results: [ComposerSuggestion] = []

            let contextItems: [MentionContextKind] = editorStore.activeTab != nil
                ? [.selection, .terminal, .diff]
                : [.terminal, .diff]

            for ctx in contextItems {
                if mentionQuery.isEmpty
                    || ctx.rawValue.contains(mentionQuery)
                    || ctx.subtitle.lowercased().contains(mentionQuery) {
                    let subtitle: String
                    if ctx == .selection, let activeTab = editorStore.activeTab {
                        subtitle = "Attach \(activeTab.name)"
                    } else {
                        subtitle = ctx.subtitle
                    }
                    results.append(
                        ComposerSuggestion(
                            id: "ctx-\(ctx.rawValue)",
                            title: ctx.title,
                            subtitle: subtitle,
                            badge: "Context",
                            symbolName: ctx.symbolName,
                            tint: ctx.tint,
                            kind: .context(ctx)
                        )
                    )
                }
            }

            let folders = editorStore.allWorkspaceFolders
            for folder in folders {
                let name = folder.lastPathComponent
                if mentionQuery.isEmpty || name.lowercased().contains(mentionQuery) {
                    results.append(
                        ComposerSuggestion(
                            id: "folder-\(folder.path)",
                            title: "@\(name)/",
                            subtitle: folder.path,
                            badge: editorStore.isMultiRoot ? "Folder" : "Workspace",
                            symbolName: "folder.fill",
                            tint: .blue,
                            kind: .folder(folder)
                        )
                    )
                }
            }

            let matchingFiles: [(url: URL, score: Int)] = cachedWorkspaceFiles.compactMap { url in
                let nameLower = url.lastPathComponent.lowercased()
                let relPath = editorStore.relativePath(for: url)
                let relLower = relPath.lowercased()
                if mentionQuery.isEmpty {
                    return (url, 1)
                } else if nameLower.hasPrefix(mentionQuery) {
                    return (url, 100)
                } else if nameLower.contains(mentionQuery) {
                    return (url, 60)
                } else if relLower.contains(mentionQuery) {
                    return (url, 30)
                }
                return nil
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
            }

            for item in matchingFiles.prefix(8) {
                let relPath = editorStore.relativePath(for: item.url)
                results.append(
                    ComposerSuggestion(
                        id: "file-\(item.url.path)",
                        title: "@\(item.url.lastPathComponent)",
                        subtitle: relPath,
                        badge: editorStore.isMultiRoot ? editorStore.workspaceRootName(for: item.url) : nil,
                        symbolName: "doc.text",
                        tint: .secondary,
                        kind: .file(item.url)
                    )
                )
            }

            return Array(results.prefix(8))
        }

        return []
    }

    private var composerSuggestionPopover: some View {
        let items = activeSuggestions
        let selectedIdx = min(max(0, suggestionSelectionIndex), max(0, items.count - 1))
        let headerTitle = activeSlashQuery != nil ? "Commands" : "Mention Context"

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(headerTitle)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .tracking(0.5)

                Spacer()

                Text("↑↓ · ↵ · Esc")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)

            Divider()
                .opacity(0.35)

            VStack(spacing: 2) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, suggestion in
                    let isSelected = index == selectedIdx
                    Button {
                        applySuggestion(suggestion)
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: suggestion.symbolName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(suggestion.tint)
                                .frame(width: 18)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(suggestion.title)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Text(suggestion.subtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: 8)

                            if let badge = suggestion.badge {
                                Text(badge)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        Capsule()
                                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                                    )
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(
                                    isSelected
                                        ? Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14)
                                        : Color.clear
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
        }
        .floatingSurface(Theme.popover, cornerRadius: 14)
    }

    private func refreshMentionFileIndexIfNeeded() {
        let roots = editorStore.allWorkspaceFolders
        let signature = roots.map(\.path).joined(separator: "|")
        guard signature != lastIndexedRootSignature || cachedWorkspaceFiles.isEmpty else { return }
        lastIndexedRootSignature = signature
        guard !roots.isEmpty else {
            cachedWorkspaceFiles = []
            return
        }

        Task {
            let files = await WorkspaceEditorStore.enumerateWorkspaceFiles(rootURLs: roots, limit: 1500)
            if self.lastIndexedRootSignature == signature {
                self.cachedWorkspaceFiles = files
            }
        }
    }

    private func replaceTrailingMentionToken(with replacement: String) {
        if let lastSpace = draftText.lastIndex(where: { $0.isWhitespace }) {
            let nextIdx = draftText.index(after: lastSpace)
            draftText.replaceSubrange(nextIdx..<draftText.endIndex, with: replacement)
        } else {
            draftText = replacement
        }
    }

    private func appendUniqueTextAttachment(filename: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let draft = DraftAttachment(
            kind: .document,
            filename: filename,
            mimeType: "text/plain",
            extractedText: text,
            byteCount: text.utf8.count
        )
        withAnimation(.snappy(duration: 0.2)) {
            attachments.removeAll { $0.filename == filename }
            attachments.append(draft)
        }
    }

    private func attachGitDiffContext() {
        Task {
            let diff = await CodingWorkspaceEngine.runOffCooperativePool {
                let rawDiff = GitInspectEngine.inspect(operation: "diff")
                if rawDiff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return GitInspectEngine.inspect(operation: "status")
                }
                return rawDiff
            }
            await MainActor.run {
                appendUniqueTextAttachment(filename: "Git Diff.patch", text: diff)
            }
        }
    }

    private func applySuggestion(_ suggestion: ComposerSuggestion) {
        suggestionSelectionIndex = 0
        dismissedTriggerText = nil

        switch suggestion.kind {
        case .slash(let cmd):
            switch cmd {
            case .new:
                draftText = ""
                runtime.requestNewConversation()
            case .terminal:
                draftText = ""
                runtime.requestToggleTerminal()
            case .clear:
                draftText = ""
                withAnimation(.snappy(duration: 0.2)) {
                    attachments.removeAll()
                }
            case .fix:
                draftText = "Fix the errors in the attached context and explain the root cause."
                if let tab = editorStore.activeTab {
                    appendUniqueTextAttachment(filename: tab.name, text: tab.content)
                }
                let tail = TerminalBufferBridge.shared.readTail(maxLines: 60)
                if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    appendUniqueTextAttachment(filename: "Terminal Output.txt", text: tail)
                }
            case .diff:
                draftText = "Review my current git changes for bugs, regressions, and edge cases."
                attachGitDiffContext()
            case .commit:
                draftText = "Write a clean, concise git commit message summarizing my current changes."
                attachGitDiffContext()
            }

        case .context(let ctx):
            switch ctx {
            case .terminal:
                replaceTrailingMentionToken(with: "@terminal ")
                let tail = TerminalBufferBridge.shared.readTail(maxLines: 60)
                appendUniqueTextAttachment(
                    filename: "Terminal Output.txt",
                    text: tail.isEmpty ? "(Terminal buffer is currently empty)" : tail
                )
            case .diff:
                replaceTrailingMentionToken(with: "@diff ")
                attachGitDiffContext()
            case .selection:
                if let tab = editorStore.activeTab {
                    replaceTrailingMentionToken(with: "@\(tab.name) ")
                    appendUniqueTextAttachment(filename: tab.name, text: tab.content)
                } else {
                    replaceTrailingMentionToken(with: "")
                }
            }

        case .folder(let folderURL):
            replaceTrailingMentionToken(with: "@\(folderURL.lastPathComponent)/ ")

        case .file(let fileURL):
            replaceTrailingMentionToken(with: "@\(fileURL.lastPathComponent) ")
            if let draft = DocumentAttachmentCodec.makeDraftAttachment(from: fileURL) {
                withAnimation(.snappy(duration: 0.2)) {
                    if !attachments.contains(where: { $0.filename == draft.filename }) {
                        attachments.append(draft)
                    }
                }
            }
        }
    }
}
