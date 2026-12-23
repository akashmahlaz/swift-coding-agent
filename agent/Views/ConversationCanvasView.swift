//
//  ConversationCanvasView.swift
//  agent
//

import AppKit
import Foundation
import SwiftData
import SwiftUI

/// Chat list. Deliberately not a `LazyVStack`: that guesses the height of rows it has not built, and every
/// correction while pinned to the bottom could leave the viewport on empty space (a blank chat after sending).
/// Here every height is real. Old messages load a page at a time, and `ParkedOffscreen` keeps long chats
/// as light as a lazy list.
struct ConversationCanvasView: View {
    let thread: AgentThread
    let runtime: AgentRuntime
    var bottomInset: CGFloat = 124
    var topInset: CGFloat = 24
    var onForkThread: ((AgentThread) -> Void)? = nil

    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var isNearBottom: Bool = true
    @State private var isScrollable: Bool = false
    @State private var previewAttachment: StoredAttachment?
    /// Unsent message edits. Kept here because off-screen rows lose their own state.
    @State private var editDrafts: [UUID: String] = [:]
    /// Index of the oldest loaded message, valid only for the thread it was set for.
    @State private var loaded: (threadID: UUID, start: Int)?
    @State private var heights = RowHeights()

    private static let pageSize = 8
    private static let rowSpacing: CGFloat = 28

    private func firstLoadedIndex(count: Int) -> Int {
        if let loaded, loaded.threadID == thread.id, loaded.start < count { return loaded.start }
        return max(0, count - Self.pageSize)
    }

    var body: some View {
        let messages = thread.sortedMessages
        let start = firstLoadedIndex(count: messages.count)

        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    ForEach(messages[start...]) { message in
                        let isNewest = message.id == messages.last?.id
                        ParkedOffscreen(keepsAlive: isNewest || editDrafts[message.id] != nil) {
                            MessageRowContainer(
                                message: message,
                                thread: thread,
                                runtime: runtime,
                                pendingEdit: $editDrafts[message.id],
                                onPreviewAttachment: { previewAttachment = $0 },
                                onForkThread: onForkThread
                            )
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                            heights.values[message.id] = $0
                            holdPositionAfterLoading()
                        }
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(.horizontal, 36)
                .padding(.top, topInset)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
            }
            .safeAreaPadding(.bottom, bottomInset)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .environment(\.holdScroll, { delta in
                guard !isNearBottom, heights.firstBeforeLoading == nil else { return }
                heights.offset += delta
                scrollPosition.scrollTo(y: heights.offset)
            })
            .scrollPosition($scrollPosition)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, offset in
                heights.offset = offset
                guard let shift = heights.pendingShift else { return }
                if offset < shift.target - heights.viewport / 2, shift.retries > 0 {
                    // A scroll in progress overrode the move; do it again from where the scroll is now
                    heights.pendingShift = (shift.amount, offset + shift.amount, shift.retries - 1)
                    scrollPosition.scrollTo(y: offset + shift.amount)
                } else {
                    heights.pendingShift = nil
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { heights.viewport = $1 }
            .onScrollGeometryChange(for: ChatScrollState.self) { geo in
                let totalHeight = geo.contentSize.height + geo.contentInsets.bottom
                let scrollable = totalHeight > geo.containerSize.height + 24
                let distanceFromBottom = max(0, totalHeight - geo.visibleRect.maxY)
                return ChatScrollState(
                    isNearBottom: !scrollable || distanceFromBottom <= 80,
                    isScrollable: scrollable,
                    isNearTop: geo.visibleRect.minY < geo.containerSize.height
                )
            } action: { _, newState in
                isScrollable = newState.isScrollable
                isNearBottom = newState.isNearBottom
                if newState.isNearTop { loadOlderMessages() }
            }
            .onChange(of: thread.id, initial: true) { _, _ in
                loaded = (thread.id, max(0, thread.messages.count - Self.pageSize))
                heights.values = [:]
                heights.firstBeforeLoading = nil
                heights.pendingShift = nil
                isNearBottom = true
                if isScrollable {
                    scrollPosition.scrollTo(edge: .bottom)
                }
            }
            .onChange(of: thread.messages.count) { _, _ in
                if isScrollable && !isNearBottom {
                    isNearBottom = true
                    withAnimation(.easeOut(duration: 0.2)) {
                        scrollPosition.scrollTo(edge: .bottom)
                    }
                }
            }

            if isScrollable && !isNearBottom && !messages.isEmpty {
                Button {
                    isNearBottom = true
                    withAnimation(.snappy(duration: 0.25)) {
                        scrollPosition.scrollTo(edge: .bottom)
                    }
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .padding(.bottom, bottomInset + 10)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
                .accessibilityLabel("Scroll to bottom")
                .help("Jump to latest message")
            }
        }
        .animation(.snappy(duration: 0.2), value: isNearBottom)
        .sheet(item: $previewAttachment) { attachment in
            AttachmentPreviewSheet(attachment: attachment)
        }
    }

    /// Older messages are inserted above the viewport; move down by their height so the text being read stays put.
    private func holdPositionAfterLoading() {
        guard let first = heights.firstBeforeLoading else { return }
        let messages = thread.sortedMessages
        var added: CGFloat = 0
        for message in messages[firstLoadedIndex(count: messages.count)...] {
            if message.id == first { break }
            guard let height = heights.values[message.id] else { return }
            added += height + Self.rowSpacing
        }
        guard added > 0 else { return }
        heights.firstBeforeLoading = nil
        if !isNearBottom {
            heights.pendingShift = (added, heights.offset + added, 3)
            scrollPosition.scrollTo(y: heights.offset + added)
        }
        // Very short messages may not fill the screen yet
        if heights.offset + added < heights.viewport { loadOlderMessages() }
    }

    private func loadOlderMessages() {
        let messages = thread.sortedMessages
        let start = firstLoadedIndex(count: messages.count)
        guard start > 0, heights.firstBeforeLoading == nil else { return }
        heights.firstBeforeLoading = messages[start].id
        loaded = (thread.id, max(0, start - Self.pageSize))
    }
}

/// Measured layout. A plain class so that recording a value never redraws the list.
private final class RowHeights {
    var values: [UUID: CGFloat] = [:]
    var offset: CGFloat = 0
    var viewport: CGFloat = 0
    var firstBeforeLoading: UUID?
    /// A move for newly loaded messages that has not shown up in the scroll offset yet.
    var pendingShift: (amount: CGFloat, target: CGFloat, retries: Int)?
}

private nonisolated struct ChatScrollState: Equatable, Sendable {
    let isNearBottom: Bool
    let isScrollable: Bool
    let isNearTop: Bool
}

// MARK: - Attachment Quick Preview Lightbox

private struct AttachmentPreviewSheet: View {
    let attachment: StoredAttachment
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: attachment.symbolName)
                        .font(.system(size: 13, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                    Text(attachment.filename)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    if !attachment.isImage {
                        Text(attachment.compactMetaLabel)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            if attachment.isImage, let nsImage = attachment.nsImage {
                Image(nsImage: nsImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 720, maxHeight: 540)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 18)
                    .padding(.bottom, 18)
            } else if let text = attachment.extractedText {
                Divider().opacity(0.45)
                ScrollView {
                    Text(text)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.9))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                }
                .frame(minWidth: 540, maxWidth: 740, minHeight: 360, maxHeight: 540)
            }
        }
        .frame(minWidth: 420, minHeight: 320)
    }
}

/// Isolates observation of the live stream to the row that is streaming. Token flushes re-evaluate
/// only that row; finished rows never re-read their persisted trace.
private struct MessageRowContainer: View {
    let message: AgentMessage
    let thread: AgentThread
    let runtime: AgentRuntime
    @Binding var pendingEdit: String?
    let onPreviewAttachment: (StoredAttachment) -> Void
    let onForkThread: ((AgentThread) -> Void)?

    @Environment(\.modelContext) private var modelContext

    var body: some View {
        MessageRowView(
            message: message,
            liveTrace: runtime.effectiveTrace(for: message),
            liveContent: runtime.effectiveContent(for: message),
            isActivelyStreaming: message.isStreaming && message.id == runtime.streamingMessageID,
            isGenerating: runtime.isGenerating,
            pendingEdit: $pendingEdit,
            onPreviewAttachment: onPreviewAttachment,
            onEditAndResend: { updatedText in
                runtime.editAndResend(
                    userMessage: message,
                    newContent: updatedText,
                    in: thread,
                    modelContext: modelContext
                )
            },
            onRegenerate: {
                runtime.regenerate(
                    assistantMessage: message,
                    in: thread,
                    modelContext: modelContext
                )
            },
            onFork: {
                let forked = runtime.forkThread(
                    from: message,
                    in: thread,
                    modelContext: modelContext
                )
                onForkThread?(forked)
            }
        )
    }
}

private struct MessageRowView: View {
    let message: AgentMessage
    let liveTrace: ExecutionTrace?
    let liveContent: String
    let isActivelyStreaming: Bool
    let isGenerating: Bool
    @Binding var pendingEdit: String?
    let onPreviewAttachment: (StoredAttachment) -> Void
    let onEditAndResend: (String) -> Void
    let onRegenerate: () -> Void
    let onFork: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("responseTextScale") private var textScaleRaw: String = ResponseTextScale.standard.rawValue
    @AppStorage("appTypographyStyle") private var typographyRaw: String = AppTypographyStyle.studio.rawValue

    @State private var isHovered: Bool = false
    @State private var copied: Bool = false
    @State private var folds = FoldMemory.shared

    private var isExpanded: Bool { folds.opened.contains(message.id.uuidString) }

    private var isEditing: Bool {
        get { pendingEdit != nil }
        nonmutating set { pendingEdit = newValue ? (pendingEdit ?? "") : nil }
    }

    private var editDraft: String {
        get { pendingEdit ?? "" }
        nonmutating set { pendingEdit = newValue }
    }

    @State private var isTelemetryPopoverPresented: Bool = false
    @FocusState private var isEditFieldFocused: Bool

    private var bodyFontSize: CGFloat {
        (ResponseTextScale(rawValue: textScaleRaw) ?? .standard).bodyFontSize
    }

    private var typographyStyle: AppTypographyStyle {
        AppTypographyStyle(rawValue: typographyRaw) ?? .studio
    }

    private var userTextDesign: Font.Design {
        typographyStyle == .editorial ? .serif : .default
    }

    private var isLongUserPrompt: Bool {
        message.content.count > 260 || message.content.components(separatedBy: .newlines).count > 5
    }

    var body: some View {
        switch message.role {
        case .user:
            let attachedImages = message.attachments
            HStack {
                Spacer(minLength: isEditing ? 48 : 96)

                VStack(alignment: .trailing, spacing: 6) {
                    if !attachedImages.isEmpty {
                        userAttachmentsGrid(attachedImages)
                    }

                    if isEditing {
                        userInlineEditor
                    } else {
                        if !message.content.isEmpty {
                            HStack(alignment: .top, spacing: 10) {
                                Text(message.content)
                                    .font(.system(size: bodyFontSize, weight: .regular, design: userTextDesign))
                                    .tracking(typographyStyle == .editorial ? 0.0 : -0.14)
                                    .lineSpacing(5.5)
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(isLongUserPrompt && !isExpanded ? 5 : nil)
                                    .textSelection(.enabled)

                                if isLongUserPrompt {
                                    Button {
                                        withAnimation(.snappy(duration: 0.22)) {
                                            if folds.opened.remove(message.id.uuidString) == nil { folds.opened.insert(message.id.uuidString) }
                                        }
                                    } label: {
                                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                                            .frame(width: 22, height: 22)
                                            .contentShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .padding(.top, 1)
                                    .help(isExpanded ? "Collapse prompt" : "Expand prompt")
                                }
                            }
                            .padding(.horizontal, 19)
                            .padding(.vertical, 13)
                            .litCard(Theme.raised, cornerRadius: 18)
                        }

                        userActionBar
                    }
                }
            }
            .onHover { hovering in
                isHovered = hovering
            }

        case .assistant, .system:
            let trace = liveTrace
            let effectiveText = liveContent
            let renderGroups: [MessageRenderGroup] = {
                if let trace {
                    return trace.buildRenderGroups(fallbackContent: effectiveText)
                }
                if !effectiveText.isEmpty {
                    return [.text(id: "body-\(message.id.uuidString)", text: effectiveText)]
                }
                return []
            }()

            let lastThinkingRunIndex = renderGroups.lastIndex(where: {
                if case .thinkingRun = $0 { return true }
                return false
            })

            VStack(alignment: .leading, spacing: 10) {
                // Single bare pulsing dot + shimmer line ONLY before the first segment arrives
                if isActivelyStreaming && renderGroups.isEmpty {
                    InlineWorkingLine(label: trace?.phaseLabel ?? "Working…")
                }

                // Exact chronological interleaved rendering: thinking runs & text appear where they occurred
                ForEach(Array(renderGroups.enumerated()), id: \.element.id) { index, group in
                    let hasFollowingText = renderGroups[(index + 1)...].contains {
                        if case .text(_, let t) = $0 { return !t.isEmpty }
                        return false
                    }
                    let isLastGroup = isActivelyStreaming && index == renderGroups.count - 1
                    switch group {
                    case .thinkingRun(_, let segments):
                        let hasRunningTool = isActivelyStreaming && segments.contains { seg in
                            if case .tools(_, let steps) = seg {
                                return steps.contains(where: { $0.status == .running })
                            }
                            return false
                        }
                        let isRunActive = isActivelyStreaming && !hasFollowingText && (isLastGroup || hasRunningTool)
                        ThinkingRunView(
                            segments: segments,
                            isActive: isRunActive,
                            networkCalls: trace?.networkCalls ?? [],
                            usage: trace?.usage,
                            showTelemetryFooter: index == lastThinkingRunIndex
                        )

                    case .text(_, let text):
                        RichMarkdownView(text: text, isStreaming: isLastGroup)
                    }
                }

                if !isActivelyStreaming, let edited = trace?.editedFiles, !edited.isEmpty {
                    TurnChangedFilesBar(turnID: trace?.turnID, editedFiles: edited)
                }

                if !isActivelyStreaming && !message.content.isEmpty {
                    HStack(spacing: 4) {
                        Button {
                            copyMessageText()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 11, weight: .medium))
                                    .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                                if copied {
                                    Text("Copied")
                                        .font(.system(size: 11, weight: .medium))
                                }
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Copy response")

                        if message.role == .assistant {
                            Button {
                                onRegenerate()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isGenerating)
                            .opacity(isGenerating ? 0.45 : 1)
                            .help("Regenerate response")

                            Button {
                                onFork()
                            } label: {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isGenerating)
                            .opacity(isGenerating ? 0.45 : 1)
                            .help("Fork conversation from here")
                        }

                        if let trace, trace.hasContent {
                            Button {
                                isTelemetryPopoverPresented.toggle()
                            } label: {
                                HStack(spacing: 4) {
                                    if let ttfb = trace.latestNetworkCall?.ttfbMs {
                                        Text("\(ttfb) ms")
                                    }
                                    if let ms = message.latencyMs {
                                        if trace.latestNetworkCall?.ttfbMs != nil {
                                            Text("·")
                                                .foregroundStyle(.quaternary)
                                        }
                                        Text(String(format: "%.1fs", Double(ms) / 1000.0))
                                    }
                                }
                                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("Inspect network timing & token usage")
                            .popover(isPresented: $isTelemetryPopoverPresented, arrowEdge: .bottom) {
                                TelemetryPopoverView(trace: trace)
                            }
                        } else if let ms = message.latencyMs {
                            Text(String(format: "%.1fs", Double(ms) / 1000.0))
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 6)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.05), lineWidth: 0.5)
                    )
                    .opacity(isHovered || copied || isTelemetryPopoverPresented ? 1 : 0)
                    .animation(.easeInOut(duration: 0.16), value: isHovered)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onHover { hovering in
                isHovered = hovering
            }
        }
    }

    private var userActionBar: some View {
        HStack(spacing: 4) {
            if !message.content.isEmpty {
                Button {
                    copyMessageText()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .contentTransition(.symbolEffect(.replace.magic(fallback: .downUp.byLayer)))
                        if copied {
                            Text("Copied")
                                .font(.system(size: 11, weight: .medium))
                        }
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Copy prompt")
            }

            Button {
                editDraft = message.content
                withAnimation(.snappy(duration: 0.2)) {
                    isEditing = true
                }
                isEditFieldFocused = true
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isGenerating)
            .opacity(isGenerating ? 0.45 : 1)
            .help("Edit & resend")

            Button {
                onFork()
            } label: {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isGenerating)
            .opacity(isGenerating ? 0.45 : 1)
            .help("Fork conversation from here")
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(
            Capsule()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
        )
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.05), lineWidth: 0.5)
        )
        .opacity(isHovered || copied ? 1 : 0)
        .animation(.easeInOut(duration: 0.16), value: isHovered)
    }

    private var userInlineEditor: some View {
        VStack(alignment: .trailing, spacing: 10) {
            TextField("Edit prompt…", text: Binding(get: { editDraft }, set: { if isEditing { editDraft = $0 } }), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: bodyFontSize, weight: .regular, design: userTextDesign))
                .lineSpacing(4.5)
                .lineLimit(1...8)
                .focused($isEditFieldFocused)
                .onSubmit {
                    commitInlineEdit()
                }

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button("Cancel") {
                        withAnimation(.snappy(duration: 0.18)) {
                            isEditing = false
                        }
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)

                    Button("Send") {
                        commitInlineEdit()
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .disabled(editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && message.attachments.isEmpty)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minWidth: 280, maxWidth: 520)
        .glassEffect(.clear.interactive(), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func commitInlineEdit() {
        let trimmed = editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !message.attachments.isEmpty else { return }
        isEditing = false
        onEditAndResend(trimmed)
    }

    private func copyMessageText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.content, forType: .string)
        withAnimation(.snappy) { copied = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation(.snappy) { copied = false }
        }
    }

    @ViewBuilder
    private func userAttachmentsGrid(_ items: [StoredAttachment]) -> some View {
        let imageItems = items.filter(\.isImage)
        let docItems = items.filter { !$0.isImage }

        VStack(alignment: .trailing, spacing: 8) {
            if !docItems.isEmpty {
                HStack(spacing: 8) {
                    ForEach(docItems) { doc in
                        Button {
                            onPreviewAttachment(doc)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: doc.symbolName)
                                    .font(.system(size: 14, weight: .medium))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(doc.kind == .pdf ? Color.red.opacity(0.85) : Color.accentColor)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(doc.filename)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(doc.compactMetaLabel)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.085 : 0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.06), lineWidth: 0.6)
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Preview \(doc.filename)")
                    }
                }
            }

            if imageItems.count == 1, let first = imageItems.first, let nsImage = first.nsImage {
                Button {
                    onPreviewAttachment(first)
                } label: {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(maxWidth: 240, maxHeight: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 0.6)
                        )
                }
                .buttonStyle(.plain)
                .help("Click to preview \(first.filename)")
            } else if !imageItems.isEmpty {
                HStack(spacing: 8) {
                    ForEach(imageItems) { item in
                        if let nsImage = item.nsImage {
                            Button {
                                onPreviewAttachment(item)
                            } label: {
                                Image(nsImage: nsImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 108, height: 108)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 0.6)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help("Click to preview \(item.filename)")
                        }
                    }
                }
            }
        }
    }
}
