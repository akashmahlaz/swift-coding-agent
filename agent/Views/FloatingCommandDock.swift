//
//  FloatingCommandDock.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct FloatingCommandDock: View {
    @Binding var draftText: String
    @Binding var attachments: [DraftAttachment]
    @Binding var selectedModelID: String
    let runtime: AgentRuntime
    var isHeroCentered: Bool = false
    let onSend: () -> Void
    let onStop: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isComposerFocused: Bool
    @State private var isDropTargeted: Bool = false
    @State private var attachBounceCount: Int = 0
    @State private var isHoveringAttach: Bool = false
    @State private var isHoveringTools: Bool = false
    @State private var isHoveringMic: Bool = false
    @State private var hoveredAttachmentID: UUID?
    @State private var voiceInput = VoiceInputService()

    private var hasContent: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var canSend: Bool {
        hasContent && !runtime.isGenerating
    }

    var body: some View {
        VStack(spacing: 10) {
            if let approval = runtime.pendingApproval {
                approvalBar(approval)
            }

            composerCard
        }
        .frame(maxWidth: isHeroCentered ? 680 : 720)
        .padding(.horizontal, 28)
        .padding(.bottom, isHeroCentered ? 0 : 20)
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
            .font(.system(size: 15, weight: .regular))
            .lineSpacing(3.5)
            .lineLimit(1...6)
            .focused($isComposerFocused)
            .onSubmit {
                if canSend {
                    voiceInput.stop()
                    onSend()
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)

            HStack(alignment: .center, spacing: 8) {
                attachMenuButton

                if runtime.isGenerating {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)

                        Text(runtime.activeStatusText.isEmpty ? "Responding…" : runtime.activeStatusText)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 2)
                    .transition(.opacity)
                } else if case .recording = voiceInput.state {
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
                } else if case .preparing(let status) = voiceInput.state {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(status)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 2)
                    .transition(.opacity)
                } else if case .error(let message) = voiceInput.state {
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
                        Text("Drop files or images to attach")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    .padding(.leading, 2)
                    .transition(.opacity)
                }

                Spacer(minLength: 8)

                toolsToggleButton

                ModelSelectorButton(selectedModelID: $selectedModelID)

                voiceInputButton

                actionButton
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, attachments.isEmpty ? 15 : 13)
        .padding(.bottom, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(
                    isDropTargeted
                        ? AnyShapeStyle(Color.accentColor.opacity(0.85))
                        : AnyShapeStyle(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(colorScheme == .dark ? 0.16 : 0.45),
                                    Color.white.opacity(colorScheme == .dark ? 0.04 : 0.12)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        ),
                    lineWidth: isDropTargeted ? 1.5 : 0.6
                )
                .allowsHitTesting(false)
        )
        .shadow(
            color: isDropTargeted
                ? Color.accentColor.opacity(0.22)
                : Color.black.opacity(colorScheme == .dark ? (isHeroCentered ? 0.42 : 0.28) : (isHeroCentered ? 0.08 : 0.05)),
            radius: isHeroCentered ? 28 : 14,
            x: 0,
            y: isHeroCentered ? 10 : 4
        )
        .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedProviders(providers)
        }
        .animation(.snappy(duration: 0.2), value: attachments.count)
        .animation(.easeInOut(duration: 0.16), value: runtime.isGenerating)
        .animation(.easeInOut(duration: 0.15), value: isDropTargeted)
        .onAppear {
            if isHeroCentered {
                isComposerFocused = true
            }
        }
        .onDisappear {
            voiceInput.stop()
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

    private var attachMenuButton: some View {
        Menu {
            Button {
                attachBounceCount += 1
                presentAttachmentOpenPanel(
                    allowedTypes: DocumentAttachmentCodec.documentContentTypes,
                    message: "Select PDF, Word (.docx), RTF, Markdown, or text documents to attach"
                )
            } label: {
                Label("Attach PDF or Document…", systemImage: "doc.richtext")
            }

            Button {
                attachBounceCount += 1
                presentAttachmentOpenPanel(
                    allowedTypes: DocumentAttachmentCodec.codeContentTypes,
                    message: "Select Swift, Python, TypeScript, JSON, CSV, YAML, or code files to attach"
                )
            } label: {
                Label("Attach Code or Data File…", systemImage: "chevron.left.forwardslash.chevron.right")
            }

            Button {
                attachBounceCount += 1
                presentAttachmentOpenPanel(
                    allowedTypes: [.image],
                    message: "Select images to attach"
                )
            } label: {
                Label("Attach Image…", systemImage: "photo.badge.plus")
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

    private func presentAttachmentOpenPanel(allowedTypes: [UTType], message: String) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = allowedTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Attach"
        panel.message = message

        guard panel.runModal() == .OK else { return }
        let loaded = panel.urls.compactMap { DocumentAttachmentCodec.makeDraftAttachment(from: $0) }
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

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers {
            if provider.canLoadObject(ofClass: URL.self) {
                accepted = true
                _ = provider.loadObject(ofClass: URL.self) { fileURL, _ in
                    guard let fileURL,
                          let draft = DocumentAttachmentCodec.makeDraftAttachment(from: fileURL) else {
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

    // MARK: - Opt-In Autonomous Agent Tools Toggle

    private var toolsToggleButton: some View {
        Button {
            withAnimation(.snappy(duration: 0.18)) {
                runtime.toolsEnabled.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 12, weight: .medium))
                if runtime.toolsEnabled {
                    Text("Tools")
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .foregroundStyle(runtime.toolsEnabled ? Color.accentColor : (isHoveringTools ? .primary : .secondary))
            .padding(.horizontal, runtime.toolsEnabled ? 9 : 0)
            .frame(minWidth: 30, minHeight: 30)
            .background(
                Capsule()
                    .fill(
                        runtime.toolsEnabled
                            ? Color.accentColor.opacity(0.14)
                            : (isHoveringTools ? Color.primary.opacity(0.08) : Color.clear)
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isHoveringTools = hovering
            }
        }
        .help(runtime.toolsEnabled ? "Agent Tools On (Web, Fetch, Math, Chats) — click to disable" : "Enable Agent Tools (Web Search, Fetch, Math, Past Chats)")
        .accessibilityLabel(runtime.toolsEnabled ? "Disable Agent Tools" : "Enable Agent Tools")
    }

    // MARK: - Native macOS 27 Voice Input Button (SpeechAnalyzer)

    private var voiceInputButton: some View {
        let isRecording = voiceInput.state.isRecording
        let isPreparing: Bool = {
            if case .preparing = voiceInput.state { return true }
            return false
        }()

        return Button {
            voiceInput.toggle(existingText: draftText) { updatedText in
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
        .disabled(runtime.isGenerating)
        .opacity(runtime.isGenerating ? 0.45 : 1)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isHoveringMic = hovering
            }
        }
        .help(isRecording ? "Stop dictation" : "Dictate with Apple Speech")
        .accessibilityLabel(isRecording ? "Stop voice dictation" : "Start voice dictation")
    }

    // MARK: - Interactive Liquid Glass Send / Stop Orb (SF Symbols Magic Replace)

    @ViewBuilder
    private var actionButton: some View {
        if runtime.isGenerating {
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.primary.opacity(0.11)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop generating")
            .help("Stop generating")
        } else if canSend {
            Button {
                voiceInput.stop()
                onSend()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.accentColor))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: [.command])
            .accessibilityLabel("Send message")
            .help("Send (⌘Return)")
        } else {
            Button(action: {}) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.secondary.opacity(0.5))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(true)
            .accessibilityLabel("Send message")
        }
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
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
