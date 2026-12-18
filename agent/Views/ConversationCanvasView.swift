//
//  ConversationCanvasView.swift
//  agent
//

import AppKit
import Foundation
import SwiftData
import SwiftUI

struct ConversationCanvasView: View {
    let thread: AgentThread
    let runtime: AgentRuntime

    @Environment(\.modelContext) private var modelContext
    @State private var isPinnedToBottom: Bool = true
    @State private var isScrollable: Bool = false
    @State private var previewAttachment: StoredAttachment?

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 28) {
                        ForEach(thread.sortedMessages) { message in
                            MessageRowView(
                                message: message,
                                liveTrace: runtime.effectiveTrace(for: message),
                                liveContent: runtime.effectiveContent(for: message),
                                isGenerating: runtime.isGenerating,
                                onPreviewAttachment: { att in
                                    previewAttachment = att
                                },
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
                                }
                            )
                            .id(message.id)
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("conversation-bottom-anchor")
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(.horizontal, 36)
                    .padding(.top, 60)
                    .padding(.bottom, 176)
                    .frame(maxWidth: .infinity)
                }
                .scrollEdgeEffectStyle(.soft, for: .vertical)
                .onScrollGeometryChange(for: ScrollBottomState.self) { geo in
                    let scrollable = geo.contentSize.height > geo.containerSize.height + 24
                    let maxY = max(0, geo.contentSize.height - geo.containerSize.height + geo.contentInsets.bottom)
                    let distanceFromBottom = maxY - geo.contentOffset.y
                    return ScrollBottomState(
                        isNearBottom: !scrollable || distanceFromBottom <= 120,
                        isScrollable: scrollable,
                        contentHeight: geo.contentSize.height
                    )
                } action: { oldState, newState in
                    let contentGrew = newState.contentHeight > oldState.contentHeight + 0.5
                    isScrollable = newState.isScrollable

                    // Never let a sudden streaming chunk (tool output, table, code fence) unpin the user.
                    if contentGrew && isPinnedToBottom {
                        proxy.scrollTo("conversation-bottom-anchor", anchor: .bottom)
                    } else {
                        isPinnedToBottom = newState.isNearBottom
                    }
                }
                .onChange(of: thread.id) { _, _ in
                    isPinnedToBottom = true
                    scrollToBottom(proxy: proxy, animated: false)
                }
                .onChange(of: thread.messages.count) { _, _ in
                    isPinnedToBottom = true
                    scrollToBottom(proxy: proxy, animated: true)
                }
                .onChange(of: runtime.streamingDisplayText) { _, _ in
                    guard isPinnedToBottom, runtime.isGenerating else { return }
                    proxy.scrollTo("conversation-bottom-anchor", anchor: .bottom)
                }
                .onChange(of: runtime.streamingTrace?.orderedParts.count) { _, _ in
                    guard isPinnedToBottom, runtime.isGenerating else { return }
                    proxy.scrollTo("conversation-bottom-anchor", anchor: .bottom)
                }
                .onChange(of: runtime.streamingTrace?.steps.count) { _, _ in
                    guard isPinnedToBottom, runtime.isGenerating else { return }
                    proxy.scrollTo("conversation-bottom-anchor", anchor: .bottom)
                }
                .onChange(of: thread.sortedMessages.last?.content) { _, _ in
                    guard isPinnedToBottom else { return }
                    proxy.scrollTo("conversation-bottom-anchor", anchor: .bottom)
                }

                if isScrollable && !isPinnedToBottom && !thread.sortedMessages.isEmpty {
                    Button {
                        isPinnedToBottom = true
                        scrollToBottom(proxy: proxy, animated: true)
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .padding(.bottom, 128)
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                    .accessibilityLabel("Scroll to bottom")
                    .help("Jump to latest message")
                }
            }
        }
        .animation(.snappy(duration: 0.2), value: isPinnedToBottom)
        .sheet(item: $previewAttachment) { attachment in
            AttachmentPreviewSheet(attachment: attachment)
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.22)) {
                proxy.scrollTo("conversation-bottom-anchor", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("conversation-bottom-anchor", anchor: .bottom)
        }
    }
}

private nonisolated struct ScrollBottomState: Equatable, Sendable {
    let isNearBottom: Bool
    let isScrollable: Bool
    let contentHeight: CGFloat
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
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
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

private struct MessageRowView: View {
    let message: AgentMessage
    let liveTrace: ExecutionTrace?
    let liveContent: String
    let isGenerating: Bool
    let onPreviewAttachment: (StoredAttachment) -> Void
    let onEditAndResend: (String) -> Void
    let onRegenerate: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("responseTextScale") private var textScaleRaw: String = ResponseTextScale.standard.rawValue
    @AppStorage("appTypographyStyle") private var typographyRaw: String = AppTypographyStyle.studio.rawValue

    @State private var isHovered: Bool = false
    @State private var copied: Bool = false
    @State private var isExpanded: Bool = false
    @State private var isEditing: Bool = false
    @State private var editDraft: String = ""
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
                                    .foregroundStyle(.primary.opacity(0.92))
                                    .lineLimit(isLongUserPrompt && !isExpanded ? 5 : nil)
                                    .textSelection(.enabled)

                                if isLongUserPrompt {
                                    Button {
                                        withAnimation(.snappy(duration: 0.22)) {
                                            isExpanded.toggle()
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
                            .padding(.horizontal, 18)
                            .padding(.vertical, 13)
                            .background(
                                Color.primary.opacity(colorScheme == .dark ? 0.085 : 0.048),
                                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.04), lineWidth: 0.5)
                            )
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
                if message.isStreaming && renderGroups.isEmpty {
                    InlineWorkingLine(label: trace?.phaseLabel ?? "Working…")
                }

                // Exact chronological interleaved rendering: thinking runs & text appear where they occurred
                ForEach(Array(renderGroups.enumerated()), id: \.element.id) { index, group in
                    let hasFollowingText = renderGroups[(index + 1)...].contains {
                        if case .text(_, let t) = $0 { return !t.isEmpty }
                        return false
                    }
                    let isLastGroup = message.isStreaming && index == renderGroups.count - 1
                    switch group {
                    case .thinkingRun(_, let segments):
                        let hasRunningTool = message.isStreaming && segments.contains { seg in
                            if case .tools(_, let steps) = seg {
                                return steps.contains(where: { $0.status == .running })
                            }
                            return false
                        }
                        let isRunActive = message.isStreaming && !hasFollowingText && (isLastGroup || hasRunningTool)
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

                if !message.isStreaming && !message.content.isEmpty {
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
                    .glassEffect(.regular.interactive(), in: Capsule())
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
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .glassEffect(.regular.interactive(), in: Capsule())
        .opacity(isHovered || copied ? 1 : 0)
        .animation(.easeInOut(duration: 0.16), value: isHovered)
    }

    private var userInlineEditor: some View {
        VStack(alignment: .trailing, spacing: 10) {
            TextField("Edit prompt…", text: $editDraft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: bodyFontSize, weight: .regular, design: userTextDesign))
                .lineSpacing(4.5)
                .lineLimit(1...8)
                .focused($isEditFieldFocused)
                .onSubmit {
                    commitInlineEdit()
                }

            HStack(spacing: 8) {
                Button("Cancel") {
                    withAnimation(.snappy(duration: 0.18)) {
                        isEditing = false
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .keyboardShortcut(.cancelAction)

                Button("Send") {
                    commitInlineEdit()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.accentColor))
                .disabled(editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && message.attachments.isEmpty)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minWidth: 280, maxWidth: 520)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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
