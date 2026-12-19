//
//  GlassTerminalDrawerView.swift
//  agent
//

import AppKit
import Foundation
import Observation
import SwiftUI

// MARK: - Multi-Tab Terminal Panel Store (Supports `+` New Shell, Kill/Trash, Maximize)

@Observable
final class TerminalPanelStore {
    struct Tab: Identifiable {
        let id = UUID()
        let index: Int
        let session: NativeTerminalSession
    }

    var tabs: [Tab] = []
    var activeTabID: UUID?
    var isMaximized: Bool = false
    private var nextIndex: Int = 1

    init() {
        let initial = Tab(index: 1, session: NativeTerminalSession())
        self.tabs = [initial]
        self.activeTabID = initial.id
        self.nextIndex = 2
    }

    var activeTab: Tab {
        if let id = activeTabID, let match = tabs.first(where: { $0.id == id }) {
            return match
        }
        if let first = tabs.first {
            return first
        }
        let fresh = Tab(index: nextIndex, session: NativeTerminalSession())
        nextIndex += 1
        tabs = [fresh]
        activeTabID = fresh.id
        return fresh
    }

    var activeSession: NativeTerminalSession {
        activeTab.session
    }

    func ensureStarted(in directory: String?) {
        activeSession.startIfNeeded(in: directory)
    }

    func addTab(in directory: String?) {
        let session = NativeTerminalSession(initialDirectory: directory)
        let tab = Tab(index: nextIndex, session: session)
        nextIndex += 1
        tabs.append(tab)
        activeTabID = tab.id
        session.startIfNeeded(in: directory)
        TerminalBufferBridge.shared.update(cwd: session.currentDirectory, plainText: session.buffer.string)
    }

    func selectTab(_ id: UUID) {
        guard let match = tabs.first(where: { $0.id == id }) else { return }
        activeTabID = match.id
        TerminalBufferBridge.shared.update(cwd: match.session.currentDirectory, plainText: match.session.buffer.string)
    }

    func killActiveTab(workspaceDirectory: String?, onAllClosed: () -> Void) {
        guard let idx = tabs.firstIndex(where: { $0.id == activeTab.id }) else { return }
        let removed = tabs.remove(at: idx)
        removed.session.stop()

        if tabs.isEmpty {
            // Prepare a fresh clean shell for next ⌘J and close the panel (VS Code trash behavior)
            let fresh = Tab(index: 1, session: NativeTerminalSession(initialDirectory: workspaceDirectory))
            nextIndex = 2
            tabs = [fresh]
            activeTabID = fresh.id
            isMaximized = false
            TerminalBufferBridge.shared.update(cwd: fresh.session.currentDirectory, plainText: "")
            onAllClosed()
        } else {
            let nextIdx = min(idx, tabs.count - 1)
            activeTabID = tabs[nextIdx].id
            let current = tabs[nextIdx].session
            TerminalBufferBridge.shared.update(cwd: current.currentDirectory, plainText: current.buffer.string)
        }
    }
}

// MARK: - VS Code-Style Integrated Native Terminal Panel (⌘J)

struct GlassTerminalDrawerView: View {
    let store: TerminalPanelStore
    let workspaceURL: URL?
    @Binding var drawerHeight: CGFloat
    let availableHeight: CGFloat
    var onSendToAgent: ((String) -> Void)? = nil
    let onClose: () -> Void

    @State private var dragStartHeight: CGFloat? = nil
    @State private var hoveredAction: String? = nil

    private let minHeight: CGFloat = 150

    // Crisp VS Code Dark+ / Cursor integrated terminal palette
    private let headerBG = Color(nsColor: NSColor(srgbRed: 0.133, green: 0.133, blue: 0.141, alpha: 1.0))
    private let bodyBG = Color(nsColor: NSColor(srgbRed: 0.102, green: 0.102, blue: 0.110, alpha: 1.0))
    private let borderHairline = Color.white.opacity(0.09)

    private var activeSession: NativeTerminalSession {
        store.activeSession
    }

    private var effectiveHeight: CGFloat {
        if store.isMaximized {
            return max(minHeight, availableHeight)
        }
        let maxDocked = max(minHeight, availableHeight - 72)
        return max(minHeight, min(maxDocked, drawerHeight))
    }

    private var shortDirectoryName: String {
        let path = activeSession.currentDirectory
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~/" + String(path.dropFirst(home.count + 1))
        }
        return path
    }

    var body: some View {
        VStack(spacing: 0) {
            // Subtle edge-to-edge top border + invisible drag-to-resize seam (just like VS Code)
            ZStack {
                Rectangle()
                    .fill(borderHairline)
                    .frame(height: 1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 6)
            .background(headerBG)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { value in
                        if store.isMaximized {
                            store.isMaximized = false
                            dragStartHeight = availableHeight
                        }
                        if dragStartHeight == nil {
                            dragStartHeight = drawerHeight
                        }
                        let base = dragStartHeight ?? drawerHeight
                        let maxDocked = max(minHeight, availableHeight - 40)
                        let proposed = base - value.translation.height
                        drawerHeight = max(minHeight, min(maxDocked, proposed))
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

            // VS Code Integrated Terminal Header Strip
            HStack(spacing: 0) {
                // Left: Active `Terminal` tab + multi-shell switcher when >1 tab
                HStack(spacing: 14) {
                    VStack(spacing: 0) {
                        Text("Terminal")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.94))
                            .padding(.top, 5)
                            .padding(.bottom, 6)

                        Rectangle()
                            .fill(Color.white.opacity(0.85))
                            .frame(height: 1.5)
                    }
                    .fixedSize(horizontal: true, vertical: false)

                    if store.tabs.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(store.tabs) { tab in
                                    let isSelected = (tab.id == store.activeTab.id)
                                    Button {
                                        store.selectTab(tab.id)
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: "terminal")
                                                .font(.system(size: 10, weight: .medium))
                                            Text("zsh \(tab.index)")
                                                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                        }
                                        .foregroundStyle(Color.white.opacity(isSelected ? 0.92 : 0.55))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(
                                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                .fill(isSelected ? Color.white.opacity(0.11) : Color.clear)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    Text(shortDirectoryName)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.42))
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer(minLength: 8)

                // Right: VS Code-style compact icon action bar
                HStack(spacing: 2) {
                    // Active shell pill (`>_ zsh`)
                    HStack(spacing: 5) {
                        Image(systemName: "terminal")
                            .font(.system(size: 11, weight: .regular))
                        Text(activeSession.statusTitle.isEmpty ? "zsh" : activeSession.statusTitle)
                            .font(.system(size: 11.5, weight: .regular))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.white.opacity(0.75))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)

                    if let ws = workspaceURL, ws.path != activeSession.currentDirectory {
                        terminalIconButton(
                            id: "cd",
                            systemName: "folder",
                            help: "cd \(ws.lastPathComponent)"
                        ) {
                            activeSession.changeDirectory(ws.path)
                        }
                    }

                    // `+` New Terminal Tab
                    terminalIconButton(
                        id: "plus",
                        systemName: "plus",
                        help: "New Terminal"
                    ) {
                        store.addTab(in: workspaceURL?.path)
                    }

                    // Send recent output to Agent
                    if let onSendToAgent {
                        terminalIconButton(
                            id: "send",
                            systemName: "sparkles",
                            help: "Send terminal output to Agent"
                        ) {
                            let tail = TerminalBufferBridge.shared.readTail(maxLines: 60)
                            onSendToAgent(tail)
                        }
                    }

                    // Clear screen (⌘K)
                    terminalIconButton(
                        id: "clear",
                        systemName: "eraser",
                        help: "Clear Terminal (⌘K)"
                    ) {
                        activeSession.clearScreen()
                    }

                    // Trash / Kill active terminal
                    terminalIconButton(
                        id: "trash",
                        systemName: "trash",
                        help: "Kill Terminal"
                    ) {
                        store.killActiveTab(workspaceDirectory: workspaceURL?.path) {
                            onClose()
                        }
                    }

                    // Maximize / Full-height toggle
                    terminalIconButton(
                        id: "full",
                        systemName: store.isMaximized ? "chevron.down" : "chevron.up",
                        help: store.isMaximized ? "Restore Panel Size" : "Maximize Panel Size"
                    ) {
                        withAnimation(.snappy(duration: 0.2)) {
                            store.isMaximized.toggle()
                        }
                    }

                    // Close panel (⌘J)
                    terminalIconButton(
                        id: "close",
                        systemName: "xmark",
                        help: "Close Panel (⌘J)"
                    ) {
                        onClose()
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 31)
            .background(headerBG)

            Rectangle()
                .fill(borderHairline)
                .frame(height: 1)

            // Edge-to-Edge Native Scrollable PTY Canvas
            NativeTerminalTextView(session: activeSession, shouldFocusOnAppear: true)
                .id(store.activeTab.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(bodyBG)
        }
        .frame(maxWidth: .infinity)
        .frame(height: effectiveHeight)
        .background(bodyBG)
        .onAppear {
            store.ensureStarted(in: workspaceURL?.path)
        }
    }

    @ViewBuilder
    private func terminalIconButton(
        id: String,
        systemName: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(hoveredAction == id ? 0.96 : 0.68))
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(hoveredAction == id ? Color.white.opacity(0.11) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hoveredAction = inside ? id : (hoveredAction == id ? nil : hoveredAction)
        }
        .help(help)
    }
}

// MARK: - AppKit NSViewRepresentable PTY Terminal Surface (Free Scrolling Anywhere + Sticky Bottom)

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
        scrollView.autohidesScrollers = false
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScrollElasticity = .automatic
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(srgbRed: 0.102, green: 0.102, blue: 0.110, alpha: 1.0)
        scrollView.borderType = .noBorder

        let textView = PTYInteractiveTextView()
        textView.session = session
        textView.coordinator = context.coordinator
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = true
        textView.backgroundColor = NSColor(srgbRed: 0.102, green: 0.102, blue: 0.110, alpha: 1.0)
        textView.textContainerInset = NSSize(width: 12, height: 10)
        textView.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.textColor = NSColor(calibratedWhite: 0.93, alpha: 1.0)
        textView.insertionPointColor = NSColor.white
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor(srgbRed: 0.15, green: 0.31, blue: 0.47, alpha: 0.75)
        ]
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        scrollView.documentView = textView
        context.coordinator.scrollView = scrollView
        context.coordinator.textView = textView
        context.coordinator.syncBuffer(force: true)

        if shouldFocusOnAppear {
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
        weak var scrollView: NSScrollView?
        weak var textView: PTYInteractiveTextView?
        private var lastSyncedVersion: Int = -1
        var forceScrollToBottomOnNextSync: Bool = false

        init(session: NativeTerminalSession) {
            self.session = session
        }

        /// Returns true if the user is currently near the bottom of the scrollback (within 44pt).
        /// If the user scrolled up to read earlier logs, returns false so we NEVER yank them back down.
        @MainActor
        private func isNearBottom() -> Bool {
            guard let scrollView, let docView = scrollView.documentView else { return true }
            let visibleRect = scrollView.contentView.documentVisibleRect
            let contentHeight = docView.bounds.height
            if contentHeight <= visibleRect.height + 8 { return true }
            return visibleRect.maxY >= contentHeight - 44
        }

        @MainActor
        func syncBuffer(force: Bool) {
            guard let textView, let scrollView else { return }
            let version = session.outputVersion
            guard force || version != lastSyncedVersion else { return }
            lastSyncedVersion = version

            let shouldStickToBottom = force || forceScrollToBottomOnNextSync || isNearBottom()
            forceScrollToBottomOnNextSync = false
            let savedOrigin = scrollView.contentView.bounds.origin

            textView.textStorage?.setAttributedString(session.buffer)
            textView.layoutManager?.ensureLayout(for: textView.textContainer!)

            if shouldStickToBottom {
                let endRange = NSRange(location: textView.string.utf16.count, length: 0)
                textView.scrollRangeToVisible(endRange)
            } else {
                // Keep exact scroll position where the user is reading (top, middle, anywhere)
                scrollView.contentView.scroll(to: savedOrigin)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }

        @MainActor
        func scrollToBottomNow() {
            guard let textView else { return }
            let endRange = NSRange(location: textView.string.utf16.count, length: 0)
            textView.scrollRangeToVisible(endRange)
        }
    }
}

// MARK: - Keystroke-Intercepting NSTextView Subclass for Real PTY Control

private final class PTYInteractiveTextView: NSTextView {
    weak var session: NativeTerminalSession?
    weak var coordinator: NativeTerminalTextView.Coordinator?

    override var acceptsFirstResponder: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportTerminalDimensions(for: newSize)
    }

    private func reportTerminalDimensions(for size: NSSize) {
        guard let session, size.width > 40, size.height > 20 else { return }
        let charWidth: CGFloat = 7.6
        let lineHeight: CGFloat = 16.5
        let cols = max(24, Int((size.width - 24) / charWidth))
        let rows = max(6, Int((size.height - 20) / lineHeight))
        session.resize(cols: cols, rows: rows)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "v":
                if let paste = NSPasteboard.general.string(forType: .string), !paste.isEmpty {
                    coordinator?.forceScrollToBottomOnNextSync = true
                    session?.write(paste)
                    coordinator?.scrollToBottomNow()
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
                return false
            case "j":
                // Let SwiftUI's ⌘J command toggle the terminal panel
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

        // Let Command shortcuts pass through to menus / SwiftUI (including ⌘↑ / ⌘↓)
        if flags.contains(.command) {
            super.keyDown(with: event)
            return
        }

        // Scroll to bottom when user types into the prompt
        coordinator?.forceScrollToBottomOnNextSync = true

        // Control-key combinations (Ctrl+C -> SIGINT, Ctrl+D -> EOT, Ctrl+L -> clear, etc.)
        if flags.contains(.control), let raw = event.charactersIgnoringModifiers?.lowercased(), let scalar = raw.unicodeScalars.first {
            if scalar == "c" {
                session.sendInterrupt()
                coordinator?.scrollToBottomNow()
                return
            }
            if scalar.value >= 0x61 && scalar.value <= 0x7A { // a...z
                let ctrlByte = UInt8(scalar.value & 0x1F)
                session.writeBytes([ctrlByte])
                coordinator?.scrollToBottomNow()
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
            coordinator?.scrollToBottomNow()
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
            coordinator?.scrollToBottomNow()
        }
    }
}
