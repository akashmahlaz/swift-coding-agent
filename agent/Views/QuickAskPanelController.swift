//
//  QuickAskPanelController.swift
//  agent
//

import AppKit
import Foundation
import SwiftData
import SwiftUI

/// Borderless `.nonactivatingPanel` floating above all Spaces and full-screen apps,
/// modeled on macOS 27 Spotlight & Liquid Glass quick-ask panels.
final class QuickAskFloatingPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

/// Manages the singleton `⌥Space` floating Quick-Ask panel lifecycle.
final class QuickAskPanelController: NSObject, NSWindowDelegate {
    static let shared = QuickAskPanelController()

    private var panel: QuickAskFloatingPanel?
    private var modelContainer: ModelContainer?
    private var runtime: AgentRuntime?
    private var onOpenMainWindow: (() -> Void)?

    private override init() {
        super.init()
    }

    func configure(
        modelContainer: ModelContainer,
        runtime: AgentRuntime,
        onOpenMainWindow: @escaping () -> Void
    ) {
        self.modelContainer = modelContainer
        self.runtime = runtime
        self.onOpenMainWindow = onOpenMainWindow
    }

    func toggle() {
        if let panel, panel.isVisible {
            dismiss()
        } else {
            present()
        }
    }

    func present() {
        guard let modelContainer, let runtime else { return }

        if panel == nil {
            let newPanel = QuickAskFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 120))
            newPanel.delegate = self

            let rootView = QuickAskPanelView(
                onDismiss: { [weak self] in
                    self?.dismiss()
                },
                onContinueInMainWindow: { [weak self] threadID in
                    runtime.requestOpenThread(id: threadID)
                    self?.dismiss()
                    self?.onOpenMainWindow?()
                    NSApp.activate()
                }
            )
            .environment(runtime)
            .modelContainer(modelContainer)

            let hosting = NSHostingView(rootView: rootView)
            hosting.sizingOptions = NSHostingSizingOptions.intrinsicContentSize
            newPanel.contentView = hosting
            self.panel = newPanel
        }

        guard let panel else { return }
        positionPanelOnActiveScreen(panel)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func dismiss() {
        panel?.orderOut(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        if runtime?.isGenerating != true {
            dismiss()
        }
    }

    private func positionPanelOnActiveScreen(_ panel: NSPanel) {
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouseLoc, $0.frame, false) } ?? NSScreen.main
        guard let visibleFrame = screen?.visibleFrame else { return }

        let width: CGFloat = 620
        let height = max(panel.frame.height, 120)
        let x = visibleFrame.midX - (width / 2)
        let y = visibleFrame.maxY - height - min(180, visibleFrame.height * 0.2)
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}

// MARK: - SwiftUI Liquid Glass Quick-Ask Panel Content

private struct QuickAskPanelView: View {
    let onDismiss: () -> Void
    let onContinueInMainWindow: (UUID) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AgentRuntime.self) private var runtime
    @AppStorage("defaultNewThreadModelID") private var defaultModelID: String = "apple.on_device"

    @State private var promptText: String = ""
    @State private var activeThread: AgentThread?
    @State private var voiceInput = VoiceInputService()
    @State private var copied: Bool = false
    @FocusState private var isPromptFocused: Bool

    private var latestAssistantMessage: AgentMessage? {
        activeThread?.sortedMessages.last(where: { $0.role == .assistant })
    }

    private var canSend: Bool {
        !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !runtime.isGenerating
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top Spotlight-style search/prompt bar
            HStack(spacing: 10) {
                Image(systemName: "apple.logo")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("Ask Agent anything…", text: $promptText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .regular))
                    .focused($isPromptFocused)
                    .onSubmit {
                        if canSend { submitQuickPrompt() }
                    }
                    .onExitCommand {
                        voiceInput.stop()
                        onDismiss()
                    }

                // Voice dictation button
                Button {
                    voiceInput.toggle(existingText: promptText) { updated in
                        promptText = updated
                    }
                } label: {
                    Image(systemName: voiceInput.state.isRecording ? "stop.circle.fill" : "mic")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(voiceInput.state.isRecording ? Color.red : .secondary)
                        .symbolEffect(.pulse, isActive: voiceInput.state.isRecording)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(voiceInput.state.isRecording ? "Stop dictation" : "Dictate")

                if runtime.isGenerating {
                    Button {
                        runtime.stopGenerating()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.primary.opacity(0.12)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Stop generating")
                } else {
                    Button {
                        submitQuickPrompt()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(canSend ? .white : .secondary.opacity(0.5))
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(canSend ? Color.accentColor : Color.primary.opacity(0.08)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            // Streaming answer drawer (expands smoothly once a prompt is sent)
            if let reply = latestAssistantMessage {
                Divider().opacity(0.45)

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if reply.content.isEmpty && reply.isStreaming {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(runtime.activeStatusText.isEmpty ? "Thinking…" : runtime.activeStatusText)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            RichMarkdownView(text: reply.content)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                }
                .frame(maxHeight: 340)

                Divider().opacity(0.45)

                HStack(spacing: 10) {
                    Text(runtime.activeProfileLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)

                    Spacer()

                    if !reply.content.isEmpty {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(reply.content, forType: .string)
                            withAnimation(.snappy) { copied = true }
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(1.5))
                                withAnimation(.snappy) { copied = false }
                            }
                        } label: {
                            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    if let thread = activeThread {
                        Button {
                            voiceInput.stop()
                            onContinueInMainWindow(thread.id)
                        } label: {
                            Label("Open in Main Window", systemImage: "arrow.up.forward.square")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4.5)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            } else {
                HStack(spacing: 8) {
                    Text("⌥Space to toggle · Esc to close")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button {
                        runtime.toolsEnabled.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "wrench.and.screwdriver")
                                .font(.system(size: 10.5, weight: .medium))
                            Text(runtime.toolsEnabled ? "Tools On" : "Tools Off")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(runtime.toolsEnabled ? Color.accentColor : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(
                                runtime.toolsEnabled
                                    ? Color.accentColor.opacity(0.14)
                                    : Color.primary.opacity(0.05)
                            )
                        )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 10)
            }
        }
        .frame(width: 620)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(
                    Color.white.opacity(colorScheme == .dark ? 0.16 : 0.45),
                    lineWidth: 0.7
                )
                .allowsHitTesting(false)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.5 : 0.16),
            radius: 32,
            x: 0,
            y: 14
        )
        .padding(20)
        .onAppear {
            isPromptFocused = true
        }
        .onDisappear {
            voiceInput.stop()
        }
    }

    private func submitQuickPrompt() {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        voiceInput.stop()

        let thread: AgentThread
        if let existing = activeThread {
            thread = existing
        } else {
            let created = AgentThread()
            created.selectedModelID = defaultModelID
            created.profile = (defaultModelID == "apple.private_cloud") ? .privateCloud : .onDevice
            modelContext.insert(created)
            activeThread = created
            thread = created
        }

        promptText = ""
        runtime.send(prompt: trimmed, in: thread, modelContext: modelContext)
    }
}
