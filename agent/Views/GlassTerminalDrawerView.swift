//
//  GlassTerminalDrawerView.swift
//  agent
//

import AppKit
import Foundation
import SwiftUI

// MARK: - Native macOS 27 Liquid Glass Terminal Drawer (⌘J)

struct GlassTerminalDrawerView: View {
    let session: NativeTerminalSession
    let workspaceURL: URL?
    @Binding var drawerHeight: CGFloat
    var onSendToAgent: ((String) -> Void)? = nil
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var dragStartHeight: CGFloat? = nil

    private let minHeight: CGFloat = 190
    private let maxHeight: CGFloat = 560

    private var shortDirectoryName: String {
        let path = session.currentDirectory
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~/" + String(path.dropFirst(home.count + 1))
        }
        return path
    }

    var body: some View {
        VStack(spacing: 0) {
            // Smooth top resize handle
            ZStack {
                Capsule()
                    .fill(Color.primary.opacity(0.24))
                    .frame(width: 38, height: 4)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 14)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartHeight == nil {
                            dragStartHeight = drawerHeight
                        }
                        let base = dragStartHeight ?? drawerHeight
                        let proposed = base - value.translation.height
                        drawerHeight = max(minHeight, min(maxHeight, proposed))
                    }
                    .onEnded { _ in
                        dragStartHeight = nil
                    }
            )
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeUpDown.push()
                } else {
                    NSCursor.pop()
                }
            }

            // Glass Header Chrome
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(session.isRunning ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)

                    Image(systemName: "terminal")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Text(session.statusTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.9))
                        .lineLimit(1)

                    Text("·")
                        .foregroundStyle(.tertiary)

                    Text(shortDirectoryName)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer(minLength: 8)

                if let ws = workspaceURL, ws.path != session.currentDirectory {
                    Button {
                        session.changeDirectory(ws.path)
                    } label: {
                        Label("cd \(ws.lastPathComponent)", systemImage: "folder")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Change terminal directory to active project folder")
                }

                if let onSendToAgent {
                    Button {
                        let tail = TerminalBufferBridge.shared.readTail(maxLines: 50)
                        onSendToAgent(tail)
                    } label: {
                        Label("Send to Agent", systemImage: "sparkles")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Send recent terminal output to the agent composer")
                }

                Button {
                    session.clearScreen()
                } label: {
                    Image(systemName: "eraser")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Clear terminal (⌘K)")

                Button {
                    session.restart(in: workspaceURL?.path)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Restart zsh shell")

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Hide Terminal (⌘J)")
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            // Crisp Translucent Native PTY Surface (No Glass on dense scrolling text per Apple HIG)
            NativeTerminalTextView(session: session, shouldFocusOnAppear: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.black.opacity(colorScheme == .dark ? 0.56 : 0.84))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.08 : 0.14), lineWidth: 0.6)
                )
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
        }
        .frame(height: drawerHeight)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.14), radius: 18, y: 6)
        .onAppear {
            session.startIfNeeded(in: workspaceURL?.path)
        }
    }
}

// MARK: - AppKit NSViewRepresentable PTY Terminal Surface (Zero AttributeGraph Cycles)

private struct NativeTerminalTextView: NSViewRepresentable {
    let session: NativeTerminalSession
    let shouldFocusOnAppear: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = PTYInteractiveTextView()
        textView.session = session
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.textColor = NSColor(calibratedWhite: 0.93, alpha: 1.0)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.syncBuffer(force: true)

        if shouldFocusOnAppear {
            // Defer makeFirstResponder out of SwiftUI update/CA commit to prevent AttributeGraph cycles
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window else { return }
                if window.firstResponder !== textView {
                    window.makeFirstResponder(textView)
                }
            }
        }

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        _ = session.outputVersion
        context.coordinator.syncBuffer(force: false)
    }

    final class Coordinator {
        let session: NativeTerminalSession
        weak var textView: PTYInteractiveTextView?
        private var lastSyncedVersion: Int = -1

        init(session: NativeTerminalSession) {
            self.session = session
        }

        @MainActor
        func syncBuffer(force: Bool) {
            guard let textView else { return }
            let version = session.outputVersion
            guard force || version != lastSyncedVersion else { return }
            lastSyncedVersion = version

            textView.textStorage?.setAttributedString(session.buffer)
            let endRange = NSRange(location: textView.string.utf16.count, length: 0)
            textView.scrollRangeToVisible(endRange)
        }
    }
}

// MARK: - Keystroke-Intercepting NSTextView Subclass for Real PTY Control

private final class PTYInteractiveTextView: NSTextView {
    weak var session: NativeTerminalSession?

    override var acceptsFirstResponder: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportTerminalDimensions(for: newSize)
    }

    private func reportTerminalDimensions(for size: NSSize) {
        guard let session, size.width > 40, size.height > 20 else { return }
        let charWidth: CGFloat = 7.6
        let lineHeight: CGFloat = 16.5
        let cols = max(24, Int((size.width - 16) / charWidth))
        let rows = max(6, Int((size.height - 12) / lineHeight))
        session.resize(cols: cols, rows: rows)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "v":
                if let paste = NSPasteboard.general.string(forType: .string), !paste.isEmpty {
                    session?.write(paste)
                    return true
                }
            case "k":
                session?.clearScreen()
                return true
            case "c":
                if selectedRange().length > 0 {
                    copy(nil)
                    return true
                }
                // If nothing selected, treat Cmd+C? No — standard macOS keeps Cmd+C for copy and Ctrl+C for SIGINT
                return false
            case "j":
                // Let SwiftUI's ⌘J command toggle the terminal drawer
                return false
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard let session else {
            super.keyDown(with: event)
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Let Command shortcuts pass through to menus / SwiftUI
        if flags.contains(.command) {
            super.keyDown(with: event)
            return
        }

        // Control-key combinations (Ctrl+C -> SIGINT, Ctrl+D -> EOT, Ctrl+L -> clear, etc.)
        if flags.contains(.control), let raw = event.charactersIgnoringModifiers?.lowercased(), let scalar = raw.unicodeScalars.first {
            if scalar == "c" {
                session.sendInterrupt()
                return
            }
            if scalar.value >= 0x61 && scalar.value <= 0x7A { // a...z
                let ctrlByte = UInt8(scalar.value & 0x1F)
                session.writeBytes([ctrlByte])
                return
            }
            if scalar == "[" {
                session.writeBytes([0x1B])
                return
            }
        }

        // Hardware virtual key codes for special terminal keys
        switch event.keyCode {
        case 36, 76: // Return / Keypad Enter
            session.writeBytes([0x0D])
            return
        case 51: // Backspace (Mac Delete) -> DEL (0x7F)
            session.writeBytes([0x7F])
            return
        case 117: // Forward Delete
            session.write("\u{1B}[3~")
            return
        case 48: // Tab
            session.writeBytes([0x09])
            return
        case 53: // Escape
            session.writeBytes([0x1B])
            return
        case 126: // Up Arrow
            session.write("\u{1B}[A")
            return
        case 125: // Down Arrow
            session.write("\u{1B}[B")
            return
        case 124: // Right Arrow
            session.write("\u{1B}[C")
            return
        case 123: // Left Arrow
            session.write("\u{1B}[D")
            return
        case 115: // Home
            session.write("\u{1B}[H")
            return
        case 119: // End
            session.write("\u{1B}[F")
            return
        default:
            break
        }

        if let chars = event.characters, !chars.isEmpty {
            session.write(chars)
        }
    }
}
