//
//  ConversationCanvasView.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI

struct ConversationCanvasView: View {
    let thread: AgentThread
    let runtime: AgentRuntime

    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var isPinnedToBottom: Bool = true
    @State private var isScrollable: Bool = false

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    ForEach(thread.sortedMessages) { message in
                        MessageRowView(message: message)
                            .id(message.id)
                    }
                }
                .frame(maxWidth: 680, alignment: .leading)
                .padding(.horizontal, 36)
                .padding(.top, 60)
                .padding(.bottom, 176)
                .frame(maxWidth: .infinity)
            }
            .scrollPosition($scrollPosition)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .onScrollGeometryChange(for: ScrollBottomState.self) { geo in
                let scrollable = geo.contentSize.height > geo.containerSize.height + 24
                let maxY = max(0, geo.contentSize.height - geo.containerSize.height + geo.contentInsets.bottom)
                let distanceFromBottom = maxY - geo.contentOffset.y
                return ScrollBottomState(
                    isNearBottom: !scrollable || distanceFromBottom <= 56,
                    isScrollable: scrollable
                )
            } action: { _, newState in
                isPinnedToBottom = newState.isNearBottom
                isScrollable = newState.isScrollable
            }
            .onChange(of: thread.id) { _, _ in
                isPinnedToBottom = true
                scrollPosition.scrollTo(edge: .bottom)
            }
            .onChange(of: thread.messages.count) { _, _ in
                isPinnedToBottom = true
                withAnimation(.easeOut(duration: 0.22)) {
                    scrollPosition.scrollTo(edge: .bottom)
                }
            }
            .onChange(of: thread.sortedMessages.last?.content) { _, _ in
                guard isPinnedToBottom else { return }
                scrollPosition.scrollTo(edge: .bottom)
            }

            if isScrollable && !isPinnedToBottom && !thread.sortedMessages.isEmpty {
                Button {
                    isPinnedToBottom = true
                    withAnimation(.snappy(duration: 0.25)) {
                        scrollPosition.scrollTo(edge: .bottom)
                    }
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
        .animation(.snappy(duration: 0.2), value: isPinnedToBottom)
    }
}

private nonisolated struct ScrollBottomState: Equatable, Sendable {
    let isNearBottom: Bool
    let isScrollable: Bool
}

private struct MessageRowView: View {
    let message: AgentMessage

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("responseTextScale") private var textScaleRaw: String = ResponseTextScale.standard.rawValue
    @AppStorage("appTypographyStyle") private var typographyRaw: String = AppTypographyStyle.studio.rawValue

    @State private var isHovered: Bool = false
    @State private var copied: Bool = false
    @State private var isExpanded: Bool = false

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
            HStack {
                Spacer(minLength: 96)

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

        case .assistant, .system:
            VStack(alignment: .leading, spacing: 10) {
                if message.content.isEmpty && message.isStreaming {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Thinking…")
                            .font(.system(size: bodyFontSize, weight: .regular, design: userTextDesign))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    RichMarkdownView(text: message.content)

                    if !message.isStreaming && !message.content.isEmpty {
                        HStack(spacing: 8) {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(message.content, forType: .string)
                                withAnimation(.snappy) { copied = true }
                                Task { @MainActor in
                                    try? await Task.sleep(for: .seconds(1.5))
                                    withAnimation(.snappy) { copied = false }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 11, weight: .medium))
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

                            if let ms = message.latencyMs {
                                Text(String(format: "%.1fs", Double(ms) / 1000.0))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                    .padding(.trailing, 6)
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        .opacity(isHovered || copied ? 1 : 0)
                        .animation(.easeInOut(duration: 0.16), value: isHovered)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onHover { hovering in
                isHovered = hovering
            }
        }
    }
}
