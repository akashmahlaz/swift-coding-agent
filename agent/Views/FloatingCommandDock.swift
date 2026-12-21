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

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isComposerFocused: Bool
    @State private var isDropTargeted: Bool = false
    @State private var attachBounceCount: Int = 0
    @State private var isHoveringAttach: Bool = false
    @State private var isHoveringMic: Bool = false
    @State private var hoveredAttachmentID: UUID?
    @State private var voiceInput: VoiceInputService? = nil
    @State private var isFileImporterPresented: Bool = false
    @State private var activeImportTypes: [UTType] = DocumentAttachmentCodec.supportedContentTypes

    private var isGeneratingThisThread: Bool {
        runtime.isGenerating(in: threadID)
    }

    private var hasContent: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var canSend: Bool {
        hasContent && !runtime.isGenerating
    }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(spacing: 10) {
                if isGeneratingThisThread, let approval = runtime.pendingApproval {
                    approvalBar(approval)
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
                attachments.isEmpty ? "Ask anything…" : "Ask about these files…",
                text: $draftText,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.system(size: 15.5, weight: .regular))
            .lineSpacing(4.0)
            .lineLimit(1...6)
            .focused($isComposerFocused)
            .onSubmit {
                if canSend {
                    voiceInput?.stop()
                    // Defer state mutation out of AppKit's synchronous NSTextField commit phase
                    // to prevent NSCGSTransactionCreatedDuringCommitError and 1-frame glass flashes.
                    DispatchQueue.main.async {
                        onSend()
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)

            HStack(alignment: .center, spacing: 8) {
                attachMenuButton

                if let folderURL = workspaceURL {
                    workspaceFolderPill(folderURL)
                }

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

                actionButton
            }
            .frame(height: 30)
        }
        .animation(.snappy(duration: 0.2), value: attachments.count)
        .padding(.horizontal, 18)
        .padding(.top, attachments.isEmpty ? 16 : 14)
        .padding(.bottom, 13)
        .background(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(colorScheme == .dark ? Color(red: 0.082, green: 0.088, blue: 0.106).opacity(0.92) : Color.clear)
        )
        .glassEffect(.clear.interactive(), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(
                    isDropTargeted
                        ? Color.accentColor.opacity(0.85)
                        : (colorScheme == .dark ? Color.white.opacity(0.11) : Color.primary.opacity(0.06)),
                    lineWidth: isDropTargeted ? 1.5 : 0.75
                )
                .allowsHitTesting(false)
        }
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.06), radius: 22, y: 8)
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

    // MARK: - Attach Button (Native Open Panel + Clipboard Paste)

    private func workspaceFolderPill(_ url: URL) -> some View {
        let folderName = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        return HStack(spacing: 5) {
            Button {
                pickWorkspaceFolder()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 11, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(Color.accentColor)
                    Text(folderName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .buttonStyle(.plain)
            .help("Active project folder: \(url.path) (Click to switch)")

            Button {
                withAnimation(.snappy(duration: 0.18)) {
                    workspaceURL = nil
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Clear active project folder")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4.5)
        .frame(maxWidth: 180)
        .background(
            Capsule()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
        )
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
        .transition(.scale(scale: 0.9).combined(with: .opacity))
    }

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
                pickWorkspaceFolder()
            } label: {
                Label(workspaceURL == nil ? "Set Project Folder…" : "Switch Project Folder…", systemImage: "folder.badge.plus")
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
        let isGenerating = isGeneratingThisThread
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
        .accessibilityLabel(isGenerating ? "Stop generating" : "Send message")
        .help(
            isGenerating
                ? "Stop generating"
                : (isAnotherThreadGenerating ? "Another conversation is responding" : "Send (⌘Return)")
        )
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
        .glassEffect(.clear.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
