//
//  GlassTerminalDrawerView.swift
//  agent
//

import AppKit
import CoreGraphics
import CoreText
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
        activeSession.activateBufferBridge()
    }

    func addTab(in directory: String?) {
        let session = NativeTerminalSession(initialDirectory: directory)
        let tab = Tab(index: nextIndex, session: session)
        nextIndex += 1
        tabs.append(tab)
        activeTabID = tab.id
        session.startIfNeeded(in: directory)
        session.activateBufferBridge()
    }

    func selectTab(_ id: UUID) {
        guard let match = tabs.first(where: { $0.id == id }) else { return }
        activeTabID = match.id
        match.session.activateBufferBridge()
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
            fresh.session.activateBufferBridge()
            onAllClosed()
        } else {
            let nextIdx = min(idx, tabs.count - 1)
            activeTabID = tabs[nextIdx].id
            tabs[nextIdx].session.activateBufferBridge()
        }
    }

    func stopAllTabs() {
        for tab in tabs {
            tab.session.stop()
        }
    }
}

// MARK: - VS Code-Instant Integrated Native Terminal Panel (⌘J — Zero-Latency 1-Frame Snap)

struct GlassTerminalDrawerView: View {
    let store: TerminalPanelStore
    let workspaceURL: URL?
    let isVisible: Bool
    @Binding var drawerHeight: CGFloat
    let availableHeight: CGFloat
    var onSendToAgent: ((String) -> Void)? = nil
    let onClose: () -> Void

    @State private var dragStartHeight: CGFloat? = nil
    @State private var hoveredAction: String? = nil
    @State private var isHoveringResizeHandle: Bool = false

    private let minHeight: CGFloat = 150

    // Crisp VS Code Dark+ integrated terminal palette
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
            // Subtle edge-to-edge top border + invisible drag-to-resize seam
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
                if hovering && !isHoveringResizeHandle {
                    isHoveringResizeHandle = true
                    NSCursor.resizeUpDown.push()
                } else if !hovering && isHoveringResizeHandle {
                    isHoveringResizeHandle = false
                    NSCursor.pop()
                }
            }
            .onDisappear {
                if isHoveringResizeHandle {
                    isHoveringResizeHandle = false
                    NSCursor.pop()
                }
            }

            // VS Code Integrated Terminal Header Strip
            HStack(spacing: 0) {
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

                    terminalIconButton(
                        id: "plus",
                        systemName: "plus",
                        help: "New Terminal"
                    ) {
                        store.addTab(in: workspaceURL?.path)
                    }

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

                    terminalIconButton(
                        id: "clear",
                        systemName: "eraser",
                        help: "Clear Terminal (⌘K)"
                    ) {
                        activeSession.clearScreen()
                    }

                    terminalIconButton(
                        id: "trash",
                        systemName: "trash",
                        help: "Kill Terminal"
                    ) {
                        store.killActiveTab(workspaceDirectory: workspaceURL?.path) {
                            onClose()
                        }
                    }

                    // Instant non-animated maximize / restore (VS Code 1-frame snap)
                    terminalIconButton(
                        id: "full",
                        systemName: store.isMaximized ? "chevron.down" : "chevron.up",
                        help: store.isMaximized ? "Restore Panel Size" : "Maximize Panel Size"
                    ) {
                        withTransaction(Transaction(animation: nil)) {
                            store.isMaximized.toggle()
                        }
                    }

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

            // Edge-to-Edge CoreText / CoreGraphics 2D VT100 Cell-Grid Terminal Canvas
            NativeTerminalGridView(session: activeSession, isVisible: isVisible)
                .id(store.activeTab.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(bodyBG)
        }
        .frame(maxWidth: .infinity)
        .frame(height: effectiveHeight)
        .background(bodyBG)
        .onAppear {
            if isVisible {
                store.ensureStarted(in: workspaceURL?.path)
            }
        }
        .onChange(of: isVisible) { _, visible in
            if visible {
                store.ensureStarted(in: workspaceURL?.path)
            }
        }
        .onChange(of: store.activeTab.id) { _, _ in
            if isVisible {
                store.ensureStarted(in: workspaceURL?.path)
            }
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

// MARK: - AppKit NSViewRepresentable 2D VT100 Cell-Grid Surface

private struct NativeTerminalGridView: NSViewRepresentable {
    let session: NativeTerminalSession
    let isVisible: Bool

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
        scrollView.backgroundColor = TerminalGridNSView.defaultBGColor
        scrollView.borderType = .noBorder

        let gridView = TerminalGridNSView(session: session)
        gridView.scrollView = scrollView
        gridView.autoresizingMask = [.width]

        scrollView.documentView = gridView
        scrollView.contentView.postsBoundsChangedNotifications = true

        context.coordinator.scrollView = scrollView
        context.coordinator.gridView = gridView
        context.coordinator.wasVisible = isVisible
        context.coordinator.syncGrid(force: true)

        if isVisible {
            context.coordinator.focusImmediately()
        }

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        _ = session.outputVersion
        let becameVisible = isVisible && !context.coordinator.wasVisible
        context.coordinator.wasVisible = isVisible
        if becameVisible {
            context.coordinator.gridView?.refreshDimensions()
        }
        context.coordinator.syncGrid(force: becameVisible)
        if becameVisible {
            context.coordinator.focusImmediately()
        }
    }

    final class Coordinator {
        let session: NativeTerminalSession
        weak var scrollView: NSScrollView?
        weak var gridView: TerminalGridNSView?
        var wasVisible: Bool = false
        private var lastSyncedVersion: Int = -1

        init(session: NativeTerminalSession) {
            self.session = session
        }

        @MainActor
        func focusImmediately() {
            guard let gridView else { return }
            if let window = gridView.window {
                if window.firstResponder !== gridView {
                    window.makeFirstResponder(gridView)
                }
            } else {
                DispatchQueue.main.async { [weak gridView] in
                    guard let gridView, let window = gridView.window else { return }
                    if window.firstResponder !== gridView {
                        window.makeFirstResponder(gridView)
                    }
                }
            }
        }

        @MainActor
        func syncGrid(force: Bool) {
            guard let gridView else { return }
            let version = session.outputVersion
            guard force || version != lastSyncedVersion else { return }
            lastSyncedVersion = version
            gridView.syncLayoutAndRedraw(forceStickToBottom: force)
        }
    }
}

// MARK: - High-Performance CoreText / CoreGraphics 2D Cell-Grid NSView

private final class TerminalGridNSView: NSView {
    static let defaultBGColor = NSColor(srgbRed: 0.102, green: 0.102, blue: 0.110, alpha: 1.0)
    static let defaultFGColor = NSColor(calibratedWhite: 0.93, alpha: 1.0)
    static let selectionColor = NSColor(srgbRed: 0.15, green: 0.31, blue: 0.47, alpha: 0.78)
    static let cursorColor = NSColor(calibratedWhite: 0.92, alpha: 0.85)

    let session: NativeTerminalSession
    weak var scrollView: NSScrollView?

    private let regularFont: NSFont
    private let boldFont: NSFont
    private let italicFont: NSFont
    private let boldItalicFont: NSFont
    private let cellWidth: CGFloat
    private let cellHeight: CGFloat
    private let baselineOffset: CGFloat
    private let horizontalInset: CGFloat = 12
    private let verticalInset: CGFloat = 8

    // 2D text selection in absolute grid coordinates
    private struct CellPos: Equatable {
        let row: Int
        let col: Int
    }
    private var selectionAnchor: CellPos? = nil
    private var selectionHead: CellPos? = nil
    private var forceScrollToBottomOnNextSync: Bool = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    init(session: NativeTerminalSession) {
        self.session = session
        let base = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        let bold = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        let italic = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
        let boldItalic = NSFontManager.shared.convert(bold, toHaveTrait: .italicFontMask)

        self.regularFont = base
        self.boldFont = bold
        self.italicFont = italic
        self.boldItalicFont = boldItalic

        // Exact CoreText glyph advance for crisp integer-aligned grid cells
        let sampleAttr = NSAttributedString(string: "W", attributes: [.font: base])
        let ctLine = CTLineCreateWithAttributedString(sampleAttr)
        let measuredWidth = ceil(CTLineGetTypographicBounds(ctLine, nil, nil, nil) * 2.0) / 2.0
        self.cellWidth = max(7.0, measuredWidth)
        let ascent = base.ascender
        let descent = abs(base.descender)
        let leading = max(1.0, base.leading)
        self.cellHeight = ceil(ascent + descent + leading + 2.0)
        self.baselineOffset = ceil(ascent + 1.0)

        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 320))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTerminalDimensions()
    }

    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        updateTerminalDimensions()
        syncLayoutAndRedraw(forceStickToBottom: false)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateTerminalDimensions()
    }

    func refreshDimensions() {
        updateTerminalDimensions()
    }

    private func updateTerminalDimensions() {
        guard let clipSize = scrollView?.contentView.bounds.size,
              clipSize.width > 40, clipSize.height > 20 else { return }
        let cols = max(24, Int(floor((clipSize.width - horizontalInset * 2) / cellWidth)))
        let rows = max(4, Int(floor((clipSize.height - verticalInset * 2) / cellHeight)))
        session.resize(cols: cols, rows: rows)
    }

    private func isNearBottom() -> Bool {
        guard let scrollView else { return true }
        let visibleRect = scrollView.contentView.documentVisibleRect
        let contentHeight = bounds.height
        if contentHeight <= visibleRect.height + 8 { return true }
        return visibleRect.maxY >= contentHeight - (cellHeight * 2.5)
    }

    func syncLayoutAndRedraw(forceStickToBottom: Bool) {
        guard let scrollView else {
            needsDisplay = true
            return
        }
        let metrics: (isAlt: Bool, totalLines: Int, cols: Int) = session.withGrid { grid in
            (grid.isUsingAlternateScreen, max(1, grid.totalLineCount), grid.cols)
        }
        let clipSize = scrollView.contentView.bounds.size
        let shouldStick = metrics.isAlt || forceStickToBottom || forceScrollToBottomOnNextSync || isNearBottom()
        forceScrollToBottomOnNextSync = false
        let savedOrigin = scrollView.contentView.bounds.origin

        let contentHeight = max(clipSize.height, CGFloat(metrics.totalLines) * cellHeight + verticalInset * 2)
        let targetWidth = max(clipSize.width, CGFloat(metrics.cols) * cellWidth + horizontalInset * 2)

        if abs(frame.size.height - contentHeight) > 0.5 || abs(frame.size.width - targetWidth) > 0.5 {
            super.setFrameSize(NSSize(width: targetWidth, height: contentHeight))
        }

        if shouldStick {
            scrollToBottomNow()
        } else {
            let maxY = max(0, contentHeight - clipSize.height)
            let clampedOrigin = NSPoint(x: 0, y: min(savedOrigin.y, maxY))
            scrollView.contentView.scroll(to: clampedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        needsDisplay = true
    }

    func scrollToBottomNow() {
        guard let scrollView else { return }
        let clipHeight = scrollView.contentView.bounds.height
        let targetY = max(0, bounds.height - clipHeight)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: - CoreText / CoreGraphics Retina Cell-Grid Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Fill base background
        Self.defaultBGColor.setFill()
        dirtyRect.fill()

        // Snapshot only the visible rows under the unfair lock so CoreText never blocks PTY I/O
        struct RenderSnapshot {
            let firstRow: Int
            let rows: [[TerminalCell]]
            let cols: Int
            let cursorAbsRow: Int
            let cursorCol: Int
            let showCursor: Bool
        }

        let minY = dirtyRect.minY
        let maxY = dirtyRect.maxY
        let vInset = verticalInset
        let cHeight = cellHeight
        let snapshot: RenderSnapshot? = session.withGrid { grid in
            let totalLines = grid.totalLineCount
            guard totalLines > 0 else { return nil }
            let firstRow = max(0, Int(floor((minY - vInset) / cHeight)))
            let lastRow = min(totalLines - 1, Int(ceil((maxY - vInset) / cHeight)))
            guard firstRow <= lastRow else { return nil }
            var rows: [[TerminalCell]] = []
            rows.reserveCapacity(lastRow - firstRow + 1)
            for r in firstRow...lastRow {
                rows.append(grid.line(at: r) ?? [])
            }
            return RenderSnapshot(
                firstRow: firstRow,
                rows: rows,
                cols: grid.cols,
                cursorAbsRow: grid.absoluteCursorRow,
                cursorCol: grid.cursorCol,
                showCursor: grid.cursorVisible
            )
        }

        guard let snapshot else { return }

        let normalizedSelection = normalizedSelectionRange()
        let cursorAbsRow = snapshot.cursorAbsRow
        let cursorCol = snapshot.cursorCol
        let showCursor = snapshot.showCursor
        let gridCols = snapshot.cols

        // Flip text matrix once for crisp CoreText drawing inside flipped NSView
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)

        for (offset, rowCells) in snapshot.rows.enumerated() {
            let rowIdx = snapshot.firstRow + offset
            guard !rowCells.isEmpty else { continue }
            let rowY = verticalInset + CGFloat(rowIdx) * cellHeight
            let colCount = rowCells.count

            // 1. Pass 1: Coalesced cell background fills & selection highlights
            var col = 0
            while col < colCount {
                let cell = rowCells[col]
                let isSelected = isCellSelected(row: rowIdx, col: col, range: normalizedSelection)
                let bgColor = resolvedBackgroundColor(for: cell.style, isSelected: isSelected)

                if let bgColor {
                    var runEnd = col + 1
                    while runEnd < colCount {
                        let nextSelected = isCellSelected(row: rowIdx, col: runEnd, range: normalizedSelection)
                        if resolvedBackgroundColor(for: rowCells[runEnd].style, isSelected: nextSelected) == bgColor {
                            runEnd += 1
                        } else {
                            break
                        }
                    }
                    let rect = CGRect(
                        x: horizontalInset + CGFloat(col) * cellWidth,
                        y: rowY,
                        width: CGFloat(runEnd - col) * cellWidth,
                        height: cellHeight
                    )
                    ctx.setFillColor(bgColor.cgColor)
                    ctx.fill(rect)
                    col = runEnd
                } else {
                    col += 1
                }
            }

            // 2. Pass 2: Coalesced same-style foreground text runs via CoreText
            col = 0
            while col < colCount {
                let cell = rowCells[col]
                if cell.char == " " && !cell.style.isUnderline {
                    col += 1
                    continue
                }
                let style = cell.style
                var runChars: [Character] = [cell.char]
                var runEnd = col + 1
                while runEnd < colCount {
                    let next = rowCells[runEnd]
                    if next.style == style && (next.char != " " || style.isUnderline) {
                        runChars.append(next.char)
                        runEnd += 1
                    } else {
                        break
                    }
                }

                let runString = String(runChars)
                let font = fontForStyle(style)
                let fgColor = resolvedForegroundColor(for: style)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: fgColor,
                ]
                let attrStr = NSAttributedString(string: runString, attributes: attrs)
                let ctLine = CTLineCreateWithAttributedString(attrStr)
                let runX = horizontalInset + CGFloat(col) * cellWidth
                ctx.textPosition = CGPoint(x: runX, y: rowY + baselineOffset)
                CTLineDraw(ctLine, ctx)

                if style.isUnderline {
                    let ulRect = CGRect(
                        x: runX,
                        y: rowY + baselineOffset + 2.0,
                        width: CGFloat(runEnd - col) * cellWidth,
                        height: 1.0
                    )
                    ctx.setFillColor(fgColor.cgColor)
                    ctx.fill(ulRect)
                }
                col = runEnd
            }

            // 3. Pass 3: Crisp block cursor on active cursor row
            if showCursor && rowIdx == cursorAbsRow && cursorCol >= 0 && cursorCol < max(colCount, gridCols) {
                let cursorRect = CGRect(
                    x: horizontalInset + CGFloat(cursorCol) * cellWidth,
                    y: rowY + 1.0,
                    width: cellWidth,
                    height: cellHeight - 2.0
                )
                let isFocused = (window?.firstResponder === self)
                if isFocused {
                    ctx.setFillColor(Self.cursorColor.cgColor)
                    ctx.fill(cursorRect)
                    if cursorCol < colCount {
                        let ch = rowCells[cursorCol].char
                        if ch != " " {
                            let attrs: [NSAttributedString.Key: Any] = [
                                .font: fontForStyle(rowCells[cursorCol].style),
                                .foregroundColor: Self.defaultBGColor,
                            ]
                            let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: String(ch), attributes: attrs))
                            ctx.textPosition = CGPoint(x: cursorRect.minX, y: rowY + baselineOffset)
                            CTLineDraw(ctLine, ctx)
                        }
                    }
                } else {
                    ctx.setStrokeColor(Self.cursorColor.cgColor)
                    ctx.setLineWidth(1.0)
                    ctx.stroke(cursorRect.insetBy(dx: 0.5, dy: 0.5))
                }
            }
        }

        ctx.restoreGState()
    }

    private func fontForStyle(_ style: TerminalCellStyle) -> NSFont {
        switch (style.isBold, style.isItalic) {
        case (true, true): return boldItalicFont
        case (true, false): return boldFont
        case (false, true): return italicFont
        case (false, false): return regularFont
        }
    }

    private func resolvedForegroundColor(for style: TerminalCellStyle) -> NSColor {
        let base: NSColor
        if style.isInverse {
            base = style.bg == .defaultBG ? Self.defaultBGColor : style.bg.resolveNSColor(defaultFG: Self.defaultFGColor, defaultBG: Self.defaultBGColor)
        } else {
            base = style.fg.resolveNSColor(defaultFG: Self.defaultFGColor, defaultBG: Self.defaultBGColor)
        }
        return style.isDim ? base.withAlphaComponent(0.58) : base
    }

    private func resolvedBackgroundColor(for style: TerminalCellStyle, isSelected: Bool) -> NSColor? {
        if isSelected { return Self.selectionColor }
        if style.isInverse {
            return style.fg == .defaultFG ? Self.defaultFGColor : style.fg.resolveNSColor(defaultFG: Self.defaultFGColor, defaultBG: Self.defaultBGColor)
        }
        if style.bg == .defaultBG { return nil }
        return style.bg.resolveNSColor(defaultFG: Self.defaultFGColor, defaultBG: Self.defaultBGColor)
    }

    // MARK: - Mouse Text Selection (Click, Drag, Double-Click Word)

    private func cellPosition(for event: NSEvent) -> CellPos {
        let pt = convert(event.locationInWindow, from: nil)
        let (total, cols) = session.withGrid { (max(1, $0.totalLineCount), $0.cols) }
        let row = max(0, min(total - 1, Int(floor((pt.y - verticalInset) / cellHeight))))
        let col = max(0, min(cols - 1, Int(floor((pt.x - horizontalInset) / cellWidth))))
        return CellPos(row: row, col: col)
    }

    private func normalizedSelectionRange() -> (CellPos, CellPos)? {
        guard let a = selectionAnchor, let b = selectionHead, a != b else { return nil }
        if a.row < b.row || (a.row == b.row && a.col <= b.col) {
            return (a, b)
        }
        return (b, a)
    }

    private func isCellSelected(row: Int, col: Int, range: (CellPos, CellPos)?) -> Bool {
        guard let (start, end) = range else { return false }
        if row < start.row || row > end.row { return false }
        if start.row == end.row { return col >= start.col && col <= end.col }
        if row == start.row { return col >= start.col }
        if row == end.row { return col <= end.col }
        return true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pos = cellPosition(for: event)
        if event.clickCount == 2, let rowCells = session.withGrid({ $0.line(at: pos.row) }) {
            // Double-click selects contiguous word
            let isWordChar: (Character) -> Bool = { ch in
                ch.isLetter || ch.isNumber || ch == "_" || ch == "-" || ch == "." || ch == "/"
            }
            var startC = pos.col
            var endC = pos.col
            while startC > 0 && startC - 1 < rowCells.count && isWordChar(rowCells[startC - 1].char) {
                startC -= 1
            }
            while endC + 1 < rowCells.count && isWordChar(rowCells[endC + 1].char) {
                endC += 1
            }
            selectionAnchor = CellPos(row: pos.row, col: startC)
            selectionHead = CellPos(row: pos.row, col: endC)
        } else {
            selectionAnchor = pos
            selectionHead = pos
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        selectionHead = cellPosition(for: event)
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    // MARK: - Keyboard, Paste (Bracketed), Copy, Clear & Full VT100 Key Encoding

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "v":
                if let paste = NSPasteboard.general.string(forType: .string), !paste.isEmpty {
                    forceScrollToBottomOnNextSync = true
                    if session.withGrid({ $0.bracketedPasteMode }) {
                        session.write("\u{1B}[200~\(paste)\u{1B}[201~")
                    } else {
                        session.write(paste)
                    }
                    scrollToBottomNow()
                    return true
                }
            case "k":
                selectionAnchor = nil
                selectionHead = nil
                session.clearScreen()
                return true
            case "c":
                if let (start, end) = normalizedSelectionRange() {
                    let selected = session.withGrid {
                        $0.extractText(
                            startRow: start.row,
                            startCol: start.col,
                            endRow: end.row,
                            endCol: end.col
                        )
                    }
                    if !selected.isEmpty {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(selected, forType: .string)
                        return true
                    }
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
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if flags.contains(.command) {
            super.keyDown(with: event)
            return
        }

        // Clear visual selection on typing
        if selectionAnchor != nil {
            selectionAnchor = nil
            selectionHead = nil
            needsDisplay = true
        }
        forceScrollToBottomOnNextSync = true

        // Control-key combinations (Ctrl+C -> SIGINT, Ctrl+D -> EOT, Ctrl+L -> clear, etc.)
        if flags.contains(.control), let raw = event.charactersIgnoringModifiers?.lowercased(), let scalar = raw.unicodeScalars.first {
            if scalar == "c" {
                session.sendInterrupt()
                scrollToBottomNow()
                return
            }
            if scalar.value >= 0x61 && scalar.value <= 0x7A {
                session.writeBytes([UInt8(scalar.value & 0x1F)])
                scrollToBottomNow()
                return
            }
            if scalar == "[" {
                session.writeBytes([0x1B])
                return
            }
            if scalar == "\\" {
                session.writeBytes([0x1C])
                return
            }
            if scalar == "]" {
                session.writeBytes([0x1D])
                return
            }
        }

        let appCursor = session.withGrid { $0.applicationCursorKeys }
        switch event.keyCode {
        case 36, 76: // Return / Keypad Enter
            session.writeBytes([0x0D])
            scrollToBottomNow()
            return
        case 51: // Backspace (Mac Delete) -> DEL (0x7F)
            session.writeBytes([0x7F])
            return
        case 117: // Forward Delete
            session.write("\u{1B}[3~")
            return
        case 48: // Tab (Shift+Tab sends BackTab CSI Z)
            if flags.contains(.shift) {
                session.write("\u{1B}[Z")
            } else {
                session.writeBytes([0x09])
            }
            return
        case 53: // Escape
            session.writeBytes([0x1B])
            return
        case 126: // Up Arrow
            session.write(appCursor ? "\u{1B}OA" : "\u{1B}[A")
            return
        case 125: // Down Arrow
            session.write(appCursor ? "\u{1B}OB" : "\u{1B}[B")
            return
        case 124: // Right Arrow
            session.write(appCursor ? "\u{1B}OC" : "\u{1B}[C")
            return
        case 123: // Left Arrow
            session.write(appCursor ? "\u{1B}OD" : "\u{1B}[D")
            return
        case 115: // Home
            session.write(appCursor ? "\u{1B}OH" : "\u{1B}[H")
            return
        case 119: // End
            session.write(appCursor ? "\u{1B}OF" : "\u{1B}[F")
            return
        case 116: // Page Up
            session.write("\u{1B}[5~")
            return
        case 121: // Page Down
            session.write("\u{1B}[6~")
            return
        default:
            break
        }

        if let chars = event.characters, !chars.isEmpty {
            session.write(chars)
            scrollToBottomNow()
        }
    }
}
