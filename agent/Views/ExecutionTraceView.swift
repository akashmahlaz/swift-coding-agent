//
//  ExecutionTraceView.swift
//  agent
//

import AppKit
import QuartzCore
import SwiftUI

// MARK: - Working Animations
//
// Core Animation runs these outside the app. As repeating SwiftUI animations they redrew the view graph
// on the main thread for every frame, 5-8% CPU for as long as the agent worked.

/// A layer-backed view that adds its endless animations again whenever it returns to a window.
class LoopingLayerView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { restart() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restart()
    }

    override func layout() {
        super.layout()
        restart()
    }

    final func restart() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance { configure() }
        CATransaction.commit()
    }

    /// Sets colors and frames, and adds the animations.
    func configure() {}

    static func loop(_ keyPath: String, from: Any, to: Any, duration: Double, reverses: Bool = false) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.autoreverses = reverses
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: reverses ? .easeInEaseOut : .easeOut)
        return animation
    }
}

/// Minimal 14×14pt live progress dot: solid accent core with a soft expanding halo.
struct ActivePulseDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Circle().fill(Color.accentColor.opacity(0.9)).frame(width: 6.5, height: 6.5)
            } else {
                PulseLayers()
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
    }

    private struct PulseLayers: NSViewRepresentable {
        func makeNSView(context: Context) -> DotView { DotView() }
        func updateNSView(_ view: DotView, context: Context) {}
    }

    private final class DotView: LoopingLayerView {
        private let halo = CALayer()
        private let core = CALayer()

        override func configure() {
            guard let layer else { return }
            let accent = NSColor.controlAccentColor
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            for (dot, size, color) in [(halo, 7.0, accent.withAlphaComponent(0.28)), (core, 6.5, accent)] {
                if dot.superlayer == nil { layer.addSublayer(dot) }
                dot.bounds = CGRect(x: 0, y: 0, width: size, height: size)
                dot.cornerRadius = size / 2
                dot.position = center
                dot.backgroundColor = color.cgColor
            }
            halo.add(Self.loop("transform.scale", from: 0.95, to: 2.0, duration: 1.45), forKey: "scale")
            halo.add(Self.loop("opacity", from: 0.85, to: 0, duration: 1.45), forKey: "fade")
            core.add(Self.loop("opacity", from: 1, to: 0.65, duration: 1.2, reverses: true), forKey: "fade")
        }
    }
}

/// Status text with a highlight sweeping across it while work goes on.
struct ShimmerLabel: View {
    let text: String
    let isActive: Bool
    var font: Font = .system(size: 13, weight: .regular)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(.secondary)
            .overlay {
                if isActive && !reduceMotion && appearsActive {
                    Sweep().mask(Text(text).font(font)).accessibilityHidden(true)
                }
            }
    }

    private struct Sweep: NSViewRepresentable {
        func makeNSView(context: Context) -> SweepView { SweepView() }
        func updateNSView(_ view: SweepView, context: Context) {}
    }

    private final class SweepView: LoopingLayerView {
        private let gradient = CAGradientLayer()

        override func configure() {
            guard let layer else { return }
            if gradient.superlayer == nil { layer.addSublayer(gradient) }
            let ink = NSColor.labelColor
            gradient.colors = [ink.withAlphaComponent(0), ink.withAlphaComponent(0.72), ink.withAlphaComponent(0)].map(\.cgColor)
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            gradient.frame = bounds
            let sweep = Self.loop("locations", from: [-0.95, -0.7, -0.45], to: [1.45, 1.7, 1.95], duration: 1.9)
            sweep.timingFunction = CAMediaTimingFunction(name: .linear)
            gradient.add(sweep, forKey: "sweep")
        }
    }
}

// MARK: - Pre-Content Inline Working Line (Disappears Once First Segment Arrives)

struct InlineWorkingLine: View {
    let label: String
    @AppStorage("responseTextScale") private var textScaleRaw: String = ResponseTextScale.standard.rawValue

    private var traceFontSize: CGFloat {
        (ResponseTextScale(rawValue: textScaleRaw) ?? .standard).bodyFontSize - 0.5
    }

    var body: some View {
        HStack(spacing: 10) {
            ActivePulseDot()
            ShimmerLabel(
                text: label.isEmpty ? "Working…" : label,
                isActive: true,
                font: .system(size: traceFontSize, weight: .medium)
            )
            .lineLimit(1)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Inline ThinkingRunView (Apple macOS 27 HIG Content Layer + MUVX Copilot Pattern)

/// What the user folded or opened. Kept outside the views, because messages far off screen are rebuilt.
@Observable
final class FoldMemory {
    static let shared = FoldMemory()
    var closedRuns: Set<String> = []
    /// Tool steps and long prompts shown in full.
    var opened: Set<String> = []
    /// What reverting a tool step answered.
    var reverted: [String: String] = [:]
}

/// Interleaved inline thinking & tool-execution run:
/// - Zero background card or Liquid Glass in the content layer (Apple macOS 27 HIG).
/// - Strict 2-column internal alignment grid starting flush at `x = 0` (zero negative padding or
///   negative offsets): a fixed `14pt` leading gutter holds the pulse dot / checkmark, the
///   centered `1pt` vertical rail (`x = 7pt`), and centered `6pt` reasoning dots; content aligns
///   cleanly at `x = 22pt` (`14pt` gutter + `8pt` spacing).
/// - Auto-opens while active and deterministically auto-collapses the instant text begins
///   streaming or the run finishes.
/// - Long live-streaming reasoning is softly bounded (`maxHeight: 168`) and auto-scrolls smoothly
///   so it never pushes the conversation viewport off-screen; manually expanding a finished thought
///   reveals the full selectable reasoning text.
struct ThinkingRunView: View {
    let segments: [ThinkingRunSegment]
    let isActive: Bool
    let networkCalls: [NetworkCallMetrics]
    let usage: TokenUsageMetrics?
    let showTelemetryFooter: Bool

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("responseTextScale") private var textScaleRaw: String = ResponseTextScale.standard.rawValue
    @State private var folds = FoldMemory.shared
    @State private var isHovered: Bool = false

    private var foldID: String { segments.first?.id ?? "" }
    private var isOpen: Bool { !folds.closedRuns.contains(foldID) }

    private var traceFontSize: CGFloat {
        (ResponseTextScale(rawValue: textScaleRaw) ?? .standard).bodyFontSize - 0.5
    }

    fileprivate static let gutterWidth: CGFloat = 16
    fileprivate static let columnSpacing: CGFloat = 10
    private var gutterWidth: CGFloat { Self.gutterWidth }
    private var columnSpacing: CGFloat { Self.columnSpacing }

    init(
        segments: [ThinkingRunSegment],
        isActive: Bool,
        networkCalls: [NetworkCallMetrics] = [],
        usage: TokenUsageMetrics? = nil,
        showTelemetryFooter: Bool = false
    ) {
        self.segments = segments
        self.isActive = isActive
        self.networkCalls = networkCalls
        self.usage = usage
        self.showTelemetryFooter = showTelemetryFooter
    }

    private var allTools: [TraceStep] {
        segments.flatMap { seg -> [TraceStep] in
            if case .tools(_, let steps) = seg { return steps }
            return []
        }
    }

    private var activeTool: TraceStep? {
        allTools.last(where: { $0.status == .running })
    }

    private var totalReasoningMs: Int? {
        let sum = segments.compactMap { seg -> Int? in
            if case .reasoning(_, _, let ms) = seg { return ms }
            return nil
        }.reduce(0, +)
        return sum > 0 ? sum : nil
    }

    private var headerTitle: (primary: String, detail: String?) {
        if isActive {
            if let running = activeTool {
                return ("Working", running.runningTitle)
            }
            if !allTools.isEmpty {
                return ("Working", nil)
            }
            return ("Thinking", nil)
        }

        if allTools.isEmpty {
            if let ms = totalReasoningMs {
                return ("Thought for \(formatCompactDuration(ms: ms))", nil)
            }
            return ("Thought", nil)
        }

        if allTools.count == 1, let only = allTools.first {
            return (only.title, nil)
        }

        let allSearch = allTools.allSatisfy { $0.toolName.contains("search") }
        let allRead = allTools.allSatisfy { $0.toolName.contains("fetch") || $0.toolName.contains("read") }
        if allSearch {
            return ("Searched \(allTools.count) sources", nil)
        }
        if allRead {
            return ("Read \(allTools.count) sources", nil)
        }
        return ("Finished with \(allTools.count) steps", nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Full-scale flush disclosure trigger matching chat reading typography
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    if folds.closedRuns.remove(foldID) == nil { folds.closedRuns.insert(foldID) }
                }
            } label: {
                HStack(spacing: columnSpacing) {
                    ZStack {
                        if isActive {
                            ActivePulseDot()
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isHovered ? Color.primary.opacity(0.9) : Color.secondary.opacity(0.85))
                        }
                    }
                    .frame(width: gutterWidth, height: 18)

                    Text(headerTitle.primary)
                        .font(.system(size: traceFontSize, weight: .medium))
                        .foregroundStyle(
                            isActive || isHovered
                                ? AnyShapeStyle(.primary.opacity(0.94))
                                : AnyShapeStyle(.secondary)
                        )
                        .lineLimit(1)

                    if let detail = headerTitle.detail {
                        ShimmerLabel(
                            text: detail,
                            isActive: isActive,
                            font: .system(size: traceFontSize, weight: .regular)
                        )
                        .lineLimit(1)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isHovered ? .secondary : .tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .animation(.snappy(duration: 0.18), value: isOpen)
                }
                .padding(.vertical, 3)
                .padding(.trailing, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isHovered = hovering
            }

            // Expanded 1.25pt Vertical Rail Timeline (100% inside x >= 0)
            if isOpen {
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.11))
                        .frame(width: 1.25)
                        .frame(maxHeight: .infinity)
                        .padding(.leading, (gutterWidth - 1.25) / 2)
                        .padding(.vertical, 8)

                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                            switch segment {
                            case .reasoning(_, let text, _):
                                let isStreaming = isActive && index == segments.count - 1
                                ParkedOffscreen(keepsAlive: isStreaming) {
                                    ReasoningRow(text: text, isStreamingSegment: isStreaming, traceFontSize: traceFontSize).equatable()
                                }
                            case .tools(_, let steps):
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(steps) { step in
                                        ParkedOffscreen(keepsAlive: step.status == .running) {
                                            ToolStepRow(step: step, traceFontSize: traceFontSize).equatable()
                                        }
                                    }
                                }
                            }
                        }

                        if showTelemetryFooter, let summary = quietTelemetryLine {
                            quietTelemetryRailRow(summary)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .onChange(of: isActive) { wasActive, nowActive in
            if !wasActive && nowActive && !isOpen {
                withAnimation(.snappy(duration: 0.2)) {
                    _ = folds.closedRuns.remove(foldID)
                }
            }
        }
    }

    // MARK: - Quiet Inline Telemetry Tail (Inside Expanded Rail Only)

    private var quietTelemetryLine: String? {
        var parts: [String] = []
        if let net = networkCalls.last {
            if net.isOnDevice {
                if let ttfb = net.ttfbMs {
                    parts.append("On-Device · \(ttfb) ms")
                } else {
                    parts.append("On-Device")
                }
            } else {
                var netBits: [String] = []
                if let status = net.httpStatus { netBits.append("HTTP \(status)") }
                if let proto = net.networkProtocol, !proto.isEmpty { netBits.append(proto) }
                if let ttfb = net.ttfbMs { netBits.append("\(ttfb) ms TTFB") }
                if !netBits.isEmpty {
                    parts.append(netBits.joined(separator: " "))
                }
            }
        }
        if let usage {
            if usage.inputTokens > 0 || usage.outputTokens > 0 {
                parts.append("\(usage.inputTokens) in / \(usage.outputTokens) out")
            }
            if let tps = usage.tokensPerSecond, tps >= 1 {
                parts.append(String(format: "%.0f tok/s", tps))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func quietTelemetryRailRow(_ summary: String) -> some View {
        HStack(alignment: .center, spacing: columnSpacing) {
            ZStack {
                Circle()
                    .fill(Color.secondary.opacity(0.35))
                    .frame(width: 4.5, height: 4.5)
            }
            .frame(width: gutterWidth, height: 14)

            Text(summary)
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.top, 2)
    }
}

// MARK: - Rows of a Run
//
// Separate views that compare equal, so a new token redraws only the row it belongs to. As plain functions,
// every token rebuilt every earlier step and parsed all earlier reasoning as Markdown again.

/// 6pt dot centered in the gutter, reasoning text beside it.
private struct ReasoningRow: View, Equatable {
    let text: String
    let isStreamingSegment: Bool
    let traceFontSize: CGFloat

    private var gutterWidth: CGFloat { ThinkingRunView.gutterWidth }
    private var columnSpacing: CGFloat { ThinkingRunView.columnSpacing }

    var body: some View {
        let shouldBoundLiveStream = isStreamingSegment && text.utf8.count > 520
        let reasoningInk = Theme.inkSoft

        return HStack(alignment: .top, spacing: columnSpacing) {
            ZStack {
                Circle()
                    .fill(isStreamingSegment ? Color.accentColor : Color.secondary.opacity(0.55))
                    .frame(width: 6.5, height: 6.5)
            }
            .frame(width: gutterWidth, height: 22)

            Group {
                if shouldBoundLiveStream {
                    ScrollView(.vertical) {
                        formattedReasoningText(liveTail, isStreaming: true)
                            .font(.system(size: traceFontSize, weight: .regular))
                            .lineSpacing(5.5)
                            .foregroundStyle(reasoningInk)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .defaultScrollAnchor(.bottom, for: .sizeChanges)
                    .scrollEdgeEffectStyle(.soft, for: .vertical)
                    .scrollIndicators(.hidden)
                    .frame(minHeight: text.utf8.count > 2_400 ? 220 : nil, maxHeight: 220)
                } else {
                    formattedReasoningText(text, isStreaming: isStreamingSegment)
                        .font(.system(size: traceFontSize, weight: .regular))
                        .lineSpacing(5.5)
                        .foregroundStyle(reasoningInk)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// The end of a long thought. Laying out all of it for every token gets slower as the thought grows, and
    /// the box shows about ten lines. The start moves in steps, so the text does not reflow on every update.
    private var liveTail: String {
        let bytes = text.utf8
        guard bytes.count > 3_000 else { return text }
        let cut = (bytes.count - 1_500) / 1_500 * 1_500
        let start = bytes.index(bytes.startIndex, offsetBy: cut)
        guard let lineBreak = bytes[start...].firstIndex(where: { $0 == 10 || $0 == 32 }) else { return text }
        return "…" + text[lineBreak...]
    }

    /// Formats `**Heading**` markers inside completed reasoning traces cleanly without raw asterisks.
    /// While actively streaming, skips per-token Markdown reparsing so every character renders at 60 Hz with zero stutter.
    private func formattedReasoningText(_ raw: String, isStreaming: Bool) -> Text {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !isStreaming,
           let attributed = try? AttributedString(
               markdown: trimmed,
               options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
           ) {
            return Text(attributed)
        }
        return Text(trimmed)
    }
}

private struct ToolStepRow: View, Equatable {
    let step: TraceStep
    let traceFontSize: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(AgentRuntime.self) private var runtime: AgentRuntime?
    @State private var folds = FoldMemory.shared
    @State private var isHovered = false
    @State private var inspectedDiffSnapshot: EditCheckpointStore.CheckpointDiffSnapshot?

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.step == b.step && a.traceFontSize == b.traceFontSize
    }

    private var gutterWidth: CGFloat { ThinkingRunView.gutterWidth }
    private var columnSpacing: CGFloat { ThinkingRunView.columnSpacing }

    private func toolAccentColor(for step: TraceStep) -> Color {
        if step.status == .running { return Color.accentColor }
        if step.status == .denied { return Color.orange }
        let name = step.toolName.lowercased()
        if name.contains("search") || name.contains("fetch") || name.contains("web") {
            return Color(red: 0.36, green: 0.68, blue: 1.0)
        }
        if name.contains("edit") || name.contains("patch") || name.contains("write") {
            return Color(red: 0.32, green: 0.82, blue: 0.56)
        }
        if name.contains("shell") || name.contains("process") || name.contains("terminal") {
            return Color(red: 0.72, green: 0.56, blue: 1.0)
        }
        return Color.secondary
    }

    var body: some View {
        let isRunning = step.status == .running
        let isDenied = step.status == .denied
        let isDetailOpen = folds.opened.contains(step.id)
        let isStepHovered = isHovered
        let hasInspectableData = (step.detail?.isEmpty == false && step.detail != "{}") || (step.outputPreview?.isEmpty == false)
        let accent = toolAccentColor(for: step)

        return HStack(alignment: .top, spacing: columnSpacing) {
            ZStack {
                if isRunning {
                    ActivePulseDot()
                } else {
                    Circle()
                        .fill(isDenied ? Color.orange : accent.opacity(0.85))
                        .frame(width: 6.5, height: 6.5)
                }
            }
            .frame(width: gutterWidth, height: 28)

            VStack(alignment: .leading, spacing: 4) {
                Button {
                    guard hasInspectableData else { return }
                    withAnimation(.snappy(duration: 0.2)) {
                        if isDetailOpen {
                            folds.opened.remove(step.id)
                        } else {
                            folds.opened.insert(step.id)
                        }
                    }
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(accent.opacity(colorScheme == .dark ? 0.14 : 0.10))
                                .frame(width: 24, height: 24)

                            Image(systemName: isDenied ? "exclamationmark.triangle.fill" : AgentToolRegistry.symbolName(for: step.toolName))
                                .font(.system(size: 12, weight: .medium))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(accent)
                        }

                        if isRunning {
                            ShimmerLabel(
                                text: step.runningTitle,
                                isActive: true,
                                font: .system(size: traceFontSize, weight: .medium)
                            )
                            .lineLimit(1)
                        } else {
                            Text(step.title)
                                .font(.system(size: traceFontSize, weight: .medium))
                                .foregroundStyle(
                                    isDenied
                                        ? Color.orange
                                        : (colorScheme == .dark
                                            ? Color(red: 0.90, green: 0.91, blue: 0.94).opacity(isStepHovered ? 1.0 : 0.88)
                                            : Color.primary.opacity(isStepHovered ? 0.96 : 0.86))
                                )
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        if let shellCmd = extractShellCommand(from: step), let runtime {
                            Button {
                                runtime.requestRunInTerminal(shellCmd)
                            } label: {
                                Label("⌘J", systemImage: "terminal")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule()
                                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                                    )
                            }
                            .buttonStyle(.plain)
                            .help("Run this command in the integrated ⌘J terminal")
                        }

                        if let ms = step.durationMs, !isRunning {
                            Text(formatCompactDuration(ms: ms))
                                .font(.system(size: 12, weight: .medium, design: .monospaced).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }

                        if hasInspectableData {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isStepHovered ? .secondary : .tertiary)
                                .rotationEffect(.degrees(isDetailOpen ? 90 : 0))
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isHovered = hovering
                }

                if isDetailOpen && hasInspectableData {
                    HStack(alignment: .top, spacing: 0) {
                        Rectangle()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10))
                            .frame(width: 1)
                            .padding(.leading, 11.5)

                        VStack(alignment: .leading, spacing: 6) {
                            if let detail = step.detail, !detail.isEmpty, detail != "{}" {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 8) {
                                        Text("INPUT")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .tracking(0.5)
                                            .foregroundStyle(.tertiary)
                                        Spacer(minLength: 4)
                                        if let shellCmd = extractShellCommand(from: step), let runtime {
                                            Button {
                                                runtime.requestRunInTerminal(shellCmd)
                                            } label: {
                                                Label("Run in ⌘J", systemImage: "terminal")
                                                    .font(.system(size: 10.5, weight: .medium))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        Capsule()
                                                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                                                    )
                                            }
                                            .buttonStyle(.plain)
                                            .help("Send and execute in the integrated ⌘J terminal")
                                        }
                                    }
                                    Text(detail)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .lineLimit(6)
                                }
                            }

                            if let output = step.outputPreview, !output.isEmpty {
                                let editPath = extractEditedPath(from: step)
                                let isBatchTool = (step.toolName == "apply_patch" || step.toolName == "verify_in_shadow" || step.toolName == "race_in_shadow")
                                let canRevertBatch = isBatchTool && EditCheckpointStore.hasBatchCheckpoint()
                                let canRevertSingle = editPath.map { EditCheckpointStore.hasCheckpoint(for: $0) } ?? false
                                let showDiff = isDiffOutput(output, toolName: step.toolName)

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(showDiff ? "DIFF & DIAGNOSTICS" : "OUTPUT")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .tracking(0.5)
                                            .foregroundStyle(.tertiary)

                                        Spacer(minLength: 4)

                                        if canRevertSingle, let path = editPath, folds.reverted[step.id] == nil {
                                            Button {
                                                Task {
                                                    let snap = await CodingWorkspaceEngine.runOffCooperativePool {
                                                        EditCheckpointStore.diffAgainstCheckpoint(for: path)
                                                    }
                                                    if let snap {
                                                        inspectedDiffSnapshot = snap
                                                    }
                                                }
                                            } label: {
                                                Label("Inspect Diff", systemImage: "doc.text.magnifyingglass")
                                                    .font(.system(size: 10.5, weight: .medium))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        Capsule()
                                                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
                                                    )
                                            }
                                            .buttonStyle(.plain)
                                            .help("Open full per-hunk Histogram diff against pre-edit checkpoint")
                                        }

                                        if let revertStatus = folds.reverted[step.id] {
                                            Label(revertStatus, systemImage: "arrow.uturn.backward.circle.fill")
                                                .font(.system(size: 10.5, weight: .medium))
                                                .foregroundStyle(.green)
                                                .lineLimit(1)
                                        } else if canRevertBatch {
                                            Button {
                                                Task {
                                                    let result = await CodingWorkspaceEngine.runOffCooperativePool {
                                                        EditCheckpointStore.revertLastBatch()
                                                    }
                                                    withAnimation(.snappy(duration: 0.18)) {
                                                        folds.reverted[step.id] = result
                                                    }
                                                }
                                            } label: {
                                                Label("Revert All", systemImage: "arrow.uturn.backward")
                                                    .font(.system(size: 10.5, weight: .medium))
                                                    .foregroundStyle(.orange)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        Capsule()
                                                            .fill(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.12))
                                                    )
                                            }
                                            .buttonStyle(.plain)
                                            .help("Restore all files modified by this multi-file patch")
                                        } else if canRevertSingle, let path = editPath {
                                            Button {
                                                Task {
                                                    let result = await CodingWorkspaceEngine.runOffCooperativePool {
                                                        EditCheckpointStore.revertFile(at: path)
                                                    }
                                                    withAnimation(.snappy(duration: 0.18)) {
                                                        folds.reverted[step.id] = result
                                                    }
                                                }
                                            } label: {
                                                Label("Revert", systemImage: "arrow.uturn.backward")
                                                    .font(.system(size: 10.5, weight: .medium))
                                                    .foregroundStyle(.orange)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        Capsule()
                                                            .fill(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.12))
                                                    )
                                            }
                                            .buttonStyle(.plain)
                                            .help("Restore pre-edit checkpoint for this file")
                                        }
                                    }

                                    if showDiff {
                                        diffOutputView(output)
                                    } else {
                                        Text(output)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                            .lineLimit(10)
                                    }
                                }
                            }
                        }
                        .padding(.leading, 12)
                        .padding(.vertical, 4)
                    }
                    .transition(.opacity)
                }
            }
        }
        .sheet(item: $inspectedDiffSnapshot) { snapshot in
            DiffInspectorSheet(snapshot: snapshot) { statusMessage in
                withAnimation(.snappy(duration: 0.18)) {
                    folds.reverted[step.id] = statusMessage
                }
            }
        }
    }

    private func isDiffOutput(_ output: String, toolName: String) -> Bool {
        guard toolName == "edit_file" || toolName == "apply_patch" || toolName == "verify_in_shadow" || toolName == "race_in_shadow" else { return false }
        return output.contains("@@ ") || output.contains("\n+") || output.contains("\n-")
    }

    private func extractShellCommand(from step: TraceStep) -> String? {
        guard step.toolName == "run_shell" || step.toolName == "start_process" else { return nil }
        guard let detail = step.detail, !detail.isEmpty,
              let data = detail.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmd = obj["command"] as? String else {
            return nil
        }
        let trimmed = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func extractEditedPath(from step: TraceStep) -> String? {
        guard step.toolName == "edit_file" || step.toolName == "apply_patch" else { return nil }
        if let detail = step.detail, !detail.isEmpty,
           let data = detail.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let path = obj["path"] as? String, !path.isEmpty {
            return path
        }
        if let output = step.outputPreview {
            let prefixes = ["Edit applied successfully to ", "~ Updated ", "Wrote "]
            for line in output.components(separatedBy: .newlines) {
                for prefix in prefixes where line.hasPrefix(prefix) {
                    let rest = String(line.dropFirst(prefix.count))
                    if let token = rest.split(separator: " ").first {
                        let cleaned = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ".:"))
                        if !cleaned.isEmpty { return cleaned }
                    }
                }
            }
        }
        return nil
    }

    @ViewBuilder
    private func diffOutputView(_ output: String) -> some View {
        let lines = Array(output.components(separatedBy: .newlines).prefix(60))
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(diffLineColor(line))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(diffLineBackground(line))
                }
            }
            .textSelection(.enabled)
        }
        .frame(maxHeight: 220)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08), lineWidth: 0.75)
        )
    }

    private func diffLineColor(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return colorScheme == .dark ? Color(red: 0.48, green: 0.90, blue: 0.56) : Color(red: 0.08, green: 0.48, blue: 0.18)
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return colorScheme == .dark ? Color(red: 0.98, green: 0.52, blue: 0.52) : Color(red: 0.72, green: 0.14, blue: 0.14)
        }
        if line.hasPrefix("@@") {
            return .accentColor
        }
        if line.hasPrefix("Post-edit syntax check") {
            return .green
        }
        if line.hasPrefix("Post-edit diagnostics") {
            return .orange
        }
        return .secondary
    }

    private func diffLineBackground(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return Color.green.opacity(colorScheme == .dark ? 0.14 : 0.10)
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return Color.red.opacity(colorScheme == .dark ? 0.14 : 0.10)
        }
        if line.hasPrefix("@@") {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.12 : 0.08)
        }
        return .clear
    }
}

// MARK: - Forensic Telemetry Popover (On-Demand Network ms & Token Audit)

/// Accessible from the quiet timing label in the assistant message hover bar so users can inspect
/// exact DNS/TCP/TLS/TTFB/Total ms and token/cache counts even on simple text-only turns — without
/// cluttering the conversation canvas with a box above the answer.
struct TelemetryPopoverView: View {
    let trace: ExecutionTrace

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(trace.modelLabel)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if let totalMs = trace.totalDurationMs {
                    Text(formatCompactDuration(ms: totalMs))
                        .font(.system(size: 11.5, design: .monospaced).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if !trace.networkCalls.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("NETWORK")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(.tertiary)

                    ForEach(trace.networkCalls) { net in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Image(systemName: net.isOnDevice ? "cpu" : "network")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                Text(net.isOnDevice ? "Apple Silicon (On-Device)" : "\(net.host)\(net.path)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.primary.opacity(0.9))
                                    .lineLimit(1)
                                Spacer()
                                if let status = net.httpStatus, !net.isOnDevice {
                                    Text("\(status)")
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle((200...299).contains(status) ? Color.green : Color.red)
                                }
                                if let proto = net.networkProtocol, !proto.isEmpty {
                                    Text(proto)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                            }

                            let timings = networkTimingBits(net)
                            if !timings.isEmpty {
                                Text(timings.joined(separator: "  ·  "))
                                    .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            if let usage = trace.usage {
                Divider().opacity(0.4)
                VStack(alignment: .leading, spacing: 5) {
                    Text("USAGE")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(.tertiary)

                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                        if usage.inputTokens > 0 {
                            GridRow {
                                Text("Input").foregroundStyle(.secondary)
                                Text(usage.cachedInputTokens > 0 ? "\(usage.inputTokens) (\(usage.cachedInputTokens) cached)" : "\(usage.inputTokens)")
                                    .monospacedDigit()
                            }
                        }
                        if usage.reasoningTokens > 0 {
                            GridRow {
                                Text("Thinking").foregroundStyle(.secondary)
                                Text("\(usage.reasoningTokens)").monospacedDigit()
                            }
                        }
                        if usage.outputTokens > 0 {
                            GridRow {
                                Text("Output").foregroundStyle(.secondary)
                                Text("\(usage.outputTokens)").monospacedDigit()
                            }
                        }
                        if let tps = usage.tokensPerSecond, tps >= 1 {
                            GridRow {
                                Text("Speed").foregroundStyle(.secondary)
                                Text(String(format: "%.1f tok/s", tps)).monospacedDigit()
                            }
                        }
                        GridRow {
                            Text("Tools").foregroundStyle(.secondary)
                            Text("\(usage.activeToolCount) active").monospacedDigit()
                        }
                        let ctxSnap = SessionContextTelemetry.shared.latest
                        if ctxSnap.estimatedContextTokens > 0 {
                            GridRow {
                                Text("Context").foregroundStyle(.secondary)
                                let kVal = String(format: "%.1fk", Double(ctxSnap.estimatedContextTokens) / 1000.0)
                                let compNote = ctxSnap.compactedTurns > 0
                                    ? " (\(ctxSnap.compactedTurns) compacted)"
                                    : (ctxSnap.maskedToolOutputs > 0 ? " (\(ctxSnap.maskedToolOutputs) masked)" : "")
                                Text("~\(kVal) tok\(compNote)").monospacedDigit()
                            }
                        }
                    }
                    .font(.system(size: 11.5, design: .monospaced))
                }
            }
        }
        .padding(14)
        .frame(width: 310)
    }

    private func networkTimingBits(_ net: NetworkCallMetrics) -> [String] {
        var bits: [String] = []
        if let dns = net.dnsMs { bits.append("DNS \(dns)ms") }
        if let tcp = net.tcpMs { bits.append("TCP \(tcp)ms") }
        if let tls = net.tlsMs { bits.append("TLS \(tls)ms") }
        if let ttfb = net.ttfbMs { bits.append("TTFB \(ttfb)ms") }
        if let total = net.totalMs { bits.append("Total \(formatCompactDuration(ms: total))") }
        return bits
    }
}

// MARK: - 1-Click Turn Rewind & Inline Changed-Files Diff Bar

struct TurnChangedFilesBar: View {
    let turnID: UUID?
    let editedFiles: [String]

    @Environment(\.colorScheme) private var colorScheme
    @State private var inspectedSnapshot: EditCheckpointStore.CheckpointDiffSnapshot? = nil
    @State private var rewindStatus: String? = nil

    private var canRewindTurn: Bool {
        guard rewindStatus == nil, let turnID else { return false }
        return EditCheckpointStore.hasTurnCheckpoint(turnID: turnID)
    }

    var body: some View {
        if !editedFiles.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.badge.gearshape")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)

                    Text("\(editedFiles.count) \(editedFiles.count == 1 ? "file" : "files") changed")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 6)

                    if let rewindStatus {
                        Label(rewindStatus, systemImage: "arrow.uturn.backward.circle.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.green)
                    } else if canRewindTurn, let turnID {
                        Button {
                            Task {
                                let msg = await CodingWorkspaceEngine.runOffCooperativePool {
                                    EditCheckpointStore.revertTurn(turnID: turnID)
                                }
                                withAnimation(.snappy(duration: 0.18)) {
                                    rewindStatus = msg
                                }
                            }
                        } label: {
                            Label("Rewind Turn", systemImage: "arrow.uturn.backward")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule()
                                        .fill(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.11))
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Atomically revert all files edited or created in this turn")
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(editedFiles, id: \.self) { path in
                            let fileName = (path as NSString).lastPathComponent
                            Button {
                                Task {
                                    let snap = await CodingWorkspaceEngine.runOffCooperativePool {
                                        EditCheckpointStore.diffTurnFile(turnID: turnID, path: path)
                                    }
                                    if let snap {
                                        inspectedSnapshot = snap
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "doc.text.magnifyingglass")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.tertiary)
                                    Text(fileName)
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle(.primary.opacity(0.86))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07), lineWidth: 0.5)
                                )
                            }
                            .buttonStyle(.plain)
                            .help("Inspect per-hunk Histogram diff for \(path)")
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06), lineWidth: 0.5)
            )
            .sheet(item: $inspectedSnapshot) { snapshot in
                DiffInspectorSheet(
                    snapshot: snapshot,
                    turnID: turnID,
                    siblingFiles: editedFiles
                ) { statusMsg in
                    withAnimation(.snappy(duration: 0.18)) {
                        rewindStatus = statusMsg
                    }
                }
            }
        }
    }
}

// MARK: - Native Per-Hunk Diff & Review Drawer (Unified / Split + Per-Hunk Revert)

struct DiffInspectorSheet: View {
    enum ViewMode: String, CaseIterable {
        case unified = "Unified"
        case split = "Split"
    }

    let turnID: UUID?
    let siblingFiles: [String]
    let onReverted: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var activeSnapshot: EditCheckpointStore.CheckpointDiffSnapshot
    @State private var viewMode: ViewMode = .unified
    @State private var statusBanner: String? = nil
    @State private var isWorking: Bool = false

    init(
        snapshot: EditCheckpointStore.CheckpointDiffSnapshot,
        turnID: UUID? = nil,
        siblingFiles: [String] = [],
        onReverted: @escaping (String) -> Void
    ) {
        self._activeSnapshot = State(initialValue: snapshot)
        self.turnID = turnID
        self.siblingFiles = siblingFiles
        self.onReverted = onReverted
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top bar: file identity, +/- counts, Unified/Split switcher, Revert File, Done
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(activeSnapshot.fileName)
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(activeSnapshot.canonicalPath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()

                Picker("", selection: $viewMode) {
                    ForEach(ViewMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 132)

                HStack(spacing: 6) {
                    Text("+\(activeSnapshot.addedLines)")
                        .foregroundStyle(.green)
                    Text("-\(activeSnapshot.removedLines)")
                        .foregroundStyle(.red)
                }
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced).monospacedDigit())

                Button {
                    revertWholeFile()
                } label: {
                    Label("Revert File", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .disabled(isWorking)

                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            // Multi-file switcher strip when reviewing a multi-file turn
            if siblingFiles.count > 1 {
                Divider().opacity(0.6)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(siblingFiles, id: \.self) { path in
                            let isSelected = (path == activeSnapshot.canonicalPath)
                            Button {
                                switchToFile(path)
                            } label: {
                                Text((path as NSString).lastPathComponent)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(isSelected ? Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14) : Color.primary.opacity(0.04))
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }
            }

            if let statusBanner {
                Divider().opacity(0.6)
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(statusBanner)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.green.opacity(colorScheme == .dark ? 0.10 : 0.07))
            }

            Divider()

            if activeSnapshot.hunks.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                    Text("No differences remaining for \(activeSnapshot.fileName).")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(activeSnapshot.hunks) { hunk in
                            hunkCard(hunk)
                        }
                    }
                    .padding(14)
                }
            }
        }
        .frame(minWidth: 740, minHeight: 480)
    }

    // MARK: - Per-Hunk Card

    private func hunkCard(_ hunk: EditCheckpointStore.DiffHunk) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(hunk.header)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                Spacer()
                HStack(spacing: 5) {
                    if hunk.addedCount > 0 {
                        Text("+\(hunk.addedCount)").foregroundStyle(.green)
                    }
                    if hunk.removedCount > 0 {
                        Text("-\(hunk.removedCount)").foregroundStyle(.red)
                    }
                }
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced).monospacedDigit())

                Button {
                    revertSingleHunk(hunk)
                } label: {
                    Label("Revert Hunk", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.12))
                        )
                }
                .buttonStyle(.plain)
                .disabled(isWorking)
                .help("Atomically revert only this hunk back to its pre-edit lines")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(colorScheme == .dark ? 0.10 : 0.06))

            Divider().opacity(0.5)

            if viewMode == .unified {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(hunk.lines) { line in
                            unifiedLineRow(line)
                        }
                    }
                    .textSelection(.enabled)
                }
            } else {
                splitHunkView(hunk)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.09), lineWidth: 0.75)
        )
    }

    private func unifiedLineRow(_ line: EditCheckpointStore.DiffHunkLine) -> some View {
        HStack(spacing: 0) {
            Text(line.oldLineNumber.map(String.init) ?? "")
                .frame(width: 40, alignment: .trailing)
                .foregroundStyle(.tertiary)
                .padding(.trailing, 6)
            Text(line.newLineNumber.map(String.init) ?? "")
                .frame(width: 40, alignment: .trailing)
                .foregroundStyle(.tertiary)
                .padding(.trailing, 8)
            Text(prefixSymbol(for: line.kind))
                .frame(width: 14, alignment: .center)
                .foregroundStyle(kindColor(line.kind))
            Text(line.text.isEmpty ? " " : line.text)
                .foregroundStyle(kindColor(line.kind))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11.5, design: .monospaced).monospacedDigit())
        .padding(.horizontal, 8)
        .padding(.vertical, 1.5)
        .background(kindBackground(line.kind))
    }

    private func splitHunkView(_ hunk: EditCheckpointStore.DiffHunk) -> some View {
        let pairs = buildSplitPairs(from: hunk.lines)
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                HStack(spacing: 0) {
                    splitCell(pair.left, isRight: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08))
                        .frame(width: 1)
                    splitCell(pair.right, isRight: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func splitCell(_ line: EditCheckpointStore.DiffHunkLine?, isRight: Bool) -> some View {
        HStack(spacing: 0) {
            let num = isRight ? line?.newLineNumber : line?.oldLineNumber
            Text(num.map(String.init) ?? "")
                .frame(width: 36, alignment: .trailing)
                .foregroundStyle(.tertiary)
                .padding(.trailing, 6)
            Text(line?.text ?? " ")
                .foregroundStyle(line.map { kindColor($0.kind) } ?? .clear)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11, design: .monospaced).monospacedDigit())
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(line.map { kindBackground($0.kind) } ?? Color.primary.opacity(colorScheme == .dark ? 0.025 : 0.015))
    }

    private func buildSplitPairs(from lines: [EditCheckpointStore.DiffHunkLine]) -> [(left: EditCheckpointStore.DiffHunkLine?, right: EditCheckpointStore.DiffHunkLine?)] {
        var pairs: [(EditCheckpointStore.DiffHunkLine?, EditCheckpointStore.DiffHunkLine?)] = []
        var i = 0
        while i < lines.count {
            let current = lines[i]
            if current.kind == .context {
                pairs.append((current, current))
                i += 1
            } else {
                var removed: [EditCheckpointStore.DiffHunkLine] = []
                var added: [EditCheckpointStore.DiffHunkLine] = []
                while i < lines.count && lines[i].kind != .context {
                    if lines[i].kind == .removed { removed.append(lines[i]) }
                    else { added.append(lines[i]) }
                    i += 1
                }
                let count = max(removed.count, added.count)
                for k in 0..<count {
                    pairs.append((k < removed.count ? removed[k] : nil, k < added.count ? added[k] : nil))
                }
            }
        }
        return pairs
    }

    // MARK: - Off-MainActor Actions

    private func switchToFile(_ path: String) {
        let tid = turnID
        isWorking = true
        Task {
            let snap = await CodingWorkspaceEngine.runOffCooperativePool {
                EditCheckpointStore.diffTurnFile(turnID: tid, path: path)
            }
            if let snap {
                activeSnapshot = snap
                statusBanner = nil
            }
            isWorking = false
        }
    }

    private func revertSingleHunk(_ hunk: EditCheckpointStore.DiffHunk) {
        let path = activeSnapshot.canonicalPath
        let tid = turnID
        isWorking = true
        Task {
            let msg = await CodingWorkspaceEngine.runOffCooperativePool {
                EditCheckpointStore.revertHunk(at: path, hunk: hunk)
            }
            let refreshed = await CodingWorkspaceEngine.runOffCooperativePool {
                EditCheckpointStore.diffTurnFile(turnID: tid, path: path)
            }
            if let refreshed {
                activeSnapshot = refreshed
            }
            statusBanner = msg
            onReverted(msg)
            isWorking = false
        }
    }

    private func revertWholeFile() {
        let path = activeSnapshot.canonicalPath
        let tid = turnID
        isWorking = true
        Task {
            let msg = await CodingWorkspaceEngine.runOffCooperativePool {
                EditCheckpointStore.revertFile(at: path)
            }
            let refreshed = await CodingWorkspaceEngine.runOffCooperativePool {
                EditCheckpointStore.diffTurnFile(turnID: tid, path: path)
            }
            if let refreshed {
                activeSnapshot = refreshed
            }
            statusBanner = msg
            onReverted(msg)
            isWorking = false
        }
    }

    private func prefixSymbol(for kind: EditCheckpointStore.DiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .context: return " "
        }
    }

    private func kindColor(_ kind: EditCheckpointStore.DiffLineKind) -> Color {
        switch kind {
        case .added:
            return colorScheme == .dark ? Color(red: 0.48, green: 0.90, blue: 0.56) : Color(red: 0.08, green: 0.48, blue: 0.18)
        case .removed:
            return colorScheme == .dark ? Color(red: 0.98, green: 0.52, blue: 0.52) : Color(red: 0.72, green: 0.14, blue: 0.14)
        case .context:
            return .secondary
        }
    }

    private func kindBackground(_ kind: EditCheckpointStore.DiffLineKind) -> Color {
        switch kind {
        case .added:
            return Color.green.opacity(colorScheme == .dark ? 0.14 : 0.10)
        case .removed:
            return Color.red.opacity(colorScheme == .dark ? 0.14 : 0.10)
        case .context:
            return .clear
        }
    }
}

// MARK: - Duration Formatting

private func formatCompactDuration(ms: Int) -> String {
    if ms < 1000 {
        return "\(ms) ms"
    }
    let seconds = Double(ms) / 1000.0
    if seconds < 10 {
        return String(format: "%.1fs", seconds)
    }
    return String(format: "%.0fs", seconds)
}
