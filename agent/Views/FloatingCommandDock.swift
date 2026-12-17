//
//  FloatingCommandDock.swift
//  agent
//

import Foundation
import SwiftUI

struct FloatingCommandDock: View {
    @Binding var draftText: String
    @Binding var selectedProfile: AgentProfileKind
    let runtime: AgentRuntime
    let onSend: () -> Void
    let onStop: () -> Void

    @Namespace private var dockNamespace
    @FocusState private var isComposerFocused: Bool

    private var canSend: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !runtime.isGenerating
    }

    var body: some View {
        GlassEffectContainer(spacing: 16) {
            VStack(spacing: 10) {
                if let approval = runtime.pendingApproval {
                    approvalGlassBar(approval)
                        .glassEffectID("dock-primary", in: dockNamespace)
                        .glassEffectTransition(.matchedGeometry)
                } else if runtime.isGenerating {
                    streamingGlassBar
                        .glassEffectID("dock-primary", in: dockNamespace)
                        .glassEffectTransition(.matchedGeometry)
                } else {
                    composerGlassBar
                        .glassEffectID("dock-primary", in: dockNamespace)
                        .glassEffectTransition(.matchedGeometry)
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.84), value: runtime.isGenerating)
            .animation(.spring(response: 0.34, dampingFraction: 0.84), value: runtime.pendingApproval?.id)
        }
        .frame(maxWidth: 740)
        .padding(.horizontal, 28)
        .padding(.bottom, 22)
    }

    // MARK: - Compose Bar

    private var composerGlassBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Message…", text: $draftText, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 15, weight: .regular))
                .lineLimit(1...6)
                .focused($isComposerFocused)
                .onSubmit {
                    if canSend { onSend() }
                }
                .padding(.horizontal, 6)
                .padding(.top, 2)

            HStack(spacing: 10) {
                Menu {
                    ForEach(AgentProfileKind.allCases) { profile in
                        Button {
                            selectedProfile = profile
                        } label: {
                            Label(profile.title, systemImage: profile.systemImage)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: selectedProfile.systemImage)
                            .font(.system(size: 12.5, weight: .medium))
                        Text(selectedProfile.title)
                            .font(.system(size: 13, weight: .medium))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .menuStyle(.button)
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .accessibilityLabel("Switch model")

                Spacer()

                Button(action: onSend) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .clipShape(Circle())
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: [.command])
                .accessibilityLabel("Send message")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    // MARK: - Streaming Bar

    private var streamingGlassBar: some View {
        HStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)

            Text(runtime.activeStatusText.isEmpty ? "Generating…" : runtime.activeStatusText)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)

            Spacer()

            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .clipShape(Circle())
            .tint(.red)
            .accessibilityLabel("Stop generating")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    // MARK: - Approval Bar

    private func approvalGlassBar(_ approval: PendingToolApproval) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 15))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text("Allow \(approval.toolName)?")
                    .font(.system(size: 14, weight: .semibold))
                Text(approval.detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("Deny") {
                approval.resolve(false)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)

            Button("Allow") {
                approval.resolve(true)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(.regular.tint(.orange.opacity(0.14)).interactive(), in: Capsule())
    }
}
