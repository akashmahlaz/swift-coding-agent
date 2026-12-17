//
//  FloatingCommandDock.swift
//  agent
//

import Foundation
import SwiftUI

struct FloatingCommandDock: View {
    @Binding var draftText: String
    @Binding var selectedModelID: String
    let runtime: AgentRuntime
    var isHeroCentered: Bool = false
    let onSend: () -> Void
    let onStop: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isComposerFocused: Bool
    @State private var isHoveringAction: Bool = false

    private var hasText: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSend: Bool {
        hasText && !runtime.isGenerating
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

    // MARK: - Native macOS 27 Liquid Glass Composer (Rock-Solid While Streaming)

    private var composerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Ask anything…", text: $draftText, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .regular))
                .lineSpacing(3.5)
                .lineLimit(1...6)
                .focused($isComposerFocused)
                .onSubmit {
                    if canSend { onSend() }
                }
                .padding(.horizontal, 4)
                .padding(.top, 2)

            HStack(alignment: .center, spacing: 8) {
                if runtime.isGenerating {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Responding…")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 4)
                    .transition(.opacity)
                }

                Spacer(minLength: 8)

                ModelSelectorButton(selectedModelID: $selectedModelID)

                actionButton
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 15)
        .padding(.bottom, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.16 : 0.45),
                            Color.white.opacity(colorScheme == .dark ? 0.04 : 0.12)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.6
                )
                .allowsHitTesting(false)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? (isHeroCentered ? 0.42 : 0.28) : (isHeroCentered ? 0.08 : 0.05)),
            radius: isHeroCentered ? 28 : 14,
            x: 0,
            y: isHeroCentered ? 10 : 4
        )
        .animation(.easeInOut(duration: 0.16), value: runtime.isGenerating)
        .onAppear {
            if isHeroCentered {
                isComposerFocused = true
            }
        }
    }

    // MARK: - Interactive Liquid Glass Send / Stop Orb

    @ViewBuilder
    private var actionButton: some View {
        if runtime.isGenerating {
            Button(action: onStop) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(Color.primary)
                    .frame(width: 10, height: 10)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Circle())
            .onHover { isHoveringAction = $0 }
            .accessibilityLabel("Stop generating")
            .help("Stop generating")
        } else if canSend {
            Button(action: onSend) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(.accentColor).interactive(), in: Circle())
            .onHover { isHoveringAction = $0 }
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
                .foregroundStyle(.orange)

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
