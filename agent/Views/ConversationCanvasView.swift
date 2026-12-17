//
//  ConversationCanvasView.swift
//  agent
//

import Foundation
import SwiftUI

struct ConversationCanvasView: View {
    let thread: AgentThread
    let runtime: AgentRuntime
    let onStarterPrompt: (String) -> Void

    private let starterPrompts: [(title: String, subtitle: String, icon: String, prompt: String)] = [
        (
            "Test Raw Reasoning",
            "See unmodified Foundation Model reasoning",
            "brain.head.profile",
            "Explain the trade-offs between actors and locks in Swift 6 concurrency."
        ),
        (
            "Liquid Glass Architecture",
            "Ask directly about macOS 27 UI design",
            "square.stack.3d.up",
            "Design a concise 3-layer macOS 27 Liquid Glass UI architecture for a developer productivity app."
        ),
        (
            "Code Generation",
            "Direct Swift output with zero wrapper prompt",
            "chevron.left.forwardslash.chevron.right",
            "Write a clean Swift async LRU cache actor with a maximum capacity."
        ),
        (
            "Summarize & Structure",
            "Check default tone and formatting behavior",
            "text.alignleft",
            "Compare Core AI, MLX, and Foundation Models on Apple Silicon in 5 bullet points."
        )
    ]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if thread.sortedMessages.isEmpty {
                    emptyStateView
                        .frame(maxWidth: 740)
                        .padding(.horizontal, 36)
                        .padding(.top, 84)
                        .padding(.bottom, 160)
                        .frame(maxWidth: .infinity)
                } else {
                    LazyVStack(alignment: .leading, spacing: 26) {
                        ForEach(thread.sortedMessages) { message in
                            MessageRowView(message: message)
                                .id(message.id)
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("bottom-anchor")
                    }
                    .frame(maxWidth: 740, alignment: .leading)
                    .padding(.horizontal, 36)
                    .padding(.top, 28)
                    .padding(.bottom, 168)
                    .frame(maxWidth: .infinity)
                }
            }
            .onChange(of: thread.messages.count) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: thread.sortedMessages.last?.content) { _, _ in
                scrollToBottom(proxy)
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
        }
    }

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: thread.profile.systemImage)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.primary)
                    Text(thread.profile.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.5), in: Capsule())

                Text("What should we build next?")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.primary)

                Text(thread.profile.subtitle)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(.secondary)
            }

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 14),
                    GridItem(.flexible(), spacing: 14)
                ],
                spacing: 14
            ) {
                ForEach(starterPrompts, id: \.title) { starter in
                    Button {
                        onStarterPrompt(starter.prompt)
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Image(systemName: starter.icon)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.tint)

                            Text(starter.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.primary)

                            Text(starter.subtitle)
                                .font(.system(size: 13.5, weight: .regular))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, minHeight: 100, alignment: .topLeading)
                        .padding(18)
                        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(.separator.opacity(0.4), lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

private struct MessageRowView: View {
    let message: AgentMessage

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 96)
                Text(message.content)
                    .font(.system(size: 15, weight: .regular))
                    .lineSpacing(5)
                    .textSelection(.enabled)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }

        case .assistant, .system:
            VStack(alignment: .leading, spacing: 10) {
                if !message.sortedToolEvents.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(message.sortedToolEvents) { event in
                            ToolEventBadge(event: event)
                        }
                    }
                }

                if message.content.isEmpty && message.isStreaming {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Thinking…")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    MarkdownTextView(text: message.content)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ToolEventBadge: View {
    let event: ToolExecutionEvent

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: event.status.systemImage)
                .font(.caption)
                .foregroundStyle(statusColor)

            Text(event.toolName)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)

            Text(event.summary)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Text(event.status.label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(statusColor)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.35), in: Capsule())
    }

    private var statusColor: Color {
        switch event.status {
        case .running: return .accentColor
        case .awaitingApproval: return .orange
        case .completed: return .green
        case .denied: return .red
        }
    }
}

private struct MarkdownTextView: View {
    let text: String

    var body: some View {
        if let attributed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            Text(attributed)
                .font(.system(size: 15, weight: .regular))
                .lineSpacing(5.5)
                .textSelection(.enabled)
        } else {
            Text(text)
                .font(.system(size: 15, weight: .regular))
                .lineSpacing(5.5)
                .textSelection(.enabled)
        }
    }
}
