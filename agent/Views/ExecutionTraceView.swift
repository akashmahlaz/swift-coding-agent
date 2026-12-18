//
//  ExecutionTraceView.swift
//  agent
//

import Foundation
import SwiftUI

// MARK: - Active Progress Pulse Dot (MUVX Copilot-style, Apple-Native SwiftUI)

/// Minimal 12×12pt live progress dot: solid accent core with a soft expanding halo.
/// Respects macOS Reduce Motion automatically.
struct ActivePulseDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAnimating = false

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .fill(Color.accentColor.opacity(0.28))
                    .frame(width: 7, height: 7)
                    .scaleEffect(isAnimating ? 2.1 : 0.95)
                    .opacity(isAnimating ? 0 : 0.85)
                    .animation(
                        .easeOut(duration: 1.45).repeatForever(autoreverses: false),
                        value: isAnimating
                    )
            }

            Circle()
                .fill(Color.accentColor)
                .frame(width: 6.5, height: 6.5)
                .opacity(reduceMotion ? 0.9 : (isAnimating ? 0.65 : 1.0))
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true),
                    value: isAnimating
                )
        }
        .frame(width: 14, height: 14)
        .onAppear {
            isAnimating = true
        }
    }
}

// MARK: - Subtle Shimmer Label (Active Working Status)

struct ShimmerLabel: View {
    let text: String
    let isActive: Bool
    var font: Font = .system(size: 13, weight: .regular)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isActive && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let period = 1.9
                let phase = context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: period) / period
                let sweep = CGFloat(phase) * 2.4 - 0.7

                Text(text)
                    .font(font)
                    .foregroundStyle(.secondary)
                    .overlay {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: max(0, sweep - 0.25)),
                                .init(color: .primary.opacity(0.72), location: min(1, max(0, sweep))),
                                .init(color: .clear, location: min(1, sweep + 0.25)),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .mask(
                            Text(text)
                                .font(font)
                        )
                    }
            }
        } else {
            Text(text)
                .font(font)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Pre-Content Inline Working Line (Disappears Once First Segment Arrives)

struct InlineWorkingLine: View {
    let label: String

    var body: some View {
        HStack(spacing: 7) {
            ActivePulseDot()
            ShimmerLabel(
                text: label.isEmpty ? "Working…" : label,
                isActive: true,
                font: .system(size: 13, weight: .medium)
            )
            .lineLimit(1)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Inline ThinkingRunView (Zero Box / Zero Card — 1-Line Trigger + 1pt Vertical Rail)

/// Interleaved inline thinking & tool-execution run modeled on MUVX Copilot's `ThinkingRun`.
/// - Zero background card or border: sits directly on the conversation canvas.
/// - Auto-opens while active (streaming reasoning or executing tools) and auto-collapses into a
///   quiet 1-line summary (`Thought · 1.8s`, `Searched the web for "…"`, `Finished with 3 steps`)
///   the moment this run completes or text begins streaming.
/// - Expanded view renders a continuous 1pt vertical rail with a centered 6pt dot on the rail
///   for each reasoning block, clean per-tool rows with expandable Input/Output rails, and a
///   whisper-quiet telemetry line (real `URLSessionTaskMetrics` ms + `Usage` tokens).
struct ThinkingRunView: View {
    let segments: [ThinkingRunSegment]
    let isActive: Bool
    let networkCalls: [NetworkCallMetrics]
    let usage: TokenUsageMetrics?
    let showTelemetryFooter: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var isOpen: Bool
    @State private var userOverrodeOpen: Bool = false
    @State private var expandedToolIDs: Set<String> = []
    @State private var isHovered: Bool = false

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
        self._isOpen = State(initialValue: isActive)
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
        VStack(alignment: .leading, spacing: 4) {
            // 1-Line Borderless Inline Trigger
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    userOverrodeOpen = true
                    isOpen.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    if isActive {
                        ActivePulseDot()
                    } else {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary.opacity(0.8))
                            .frame(width: 14, height: 14)
                    }

                    Text(headerTitle.primary)
                        .font(.system(size: 13, weight: isActive ? .medium : .regular))
                        .foregroundStyle(isActive ? AnyShapeStyle(.primary.opacity(0.86)) : AnyShapeStyle(.secondary))
                        .lineLimit(1)

                    if let detail = headerTitle.detail {
                        ShimmerLabel(
                            text: detail,
                            isActive: isActive,
                            font: .system(size: 13, weight: .regular)
                        )
                        .lineLimit(1)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .animation(.snappy(duration: 0.18), value: isOpen)
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(isHovered ? (colorScheme == .dark ? 0.06 : 0.04) : 0))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isHovered = hovering
            }
            .padding(.leading, -5)

            // Expanded 1pt Vertical Rail Timeline
            if isOpen {
                HStack(alignment: .top, spacing: 0) {
                    // Continuous 1pt rail centered directly beneath the 14pt progress dot (x = 7pt)
                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.12))
                        .frame(width: 1)
                        .padding(.leading, 6.5)
                        .padding(.vertical, 3)

                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                            switch segment {
                            case .reasoning(_, let text, _):
                                reasoningRailRow(
                                    text: text,
                                    isStreamingSegment: isActive && index == segments.count - 1
                                )
                            case .tools(_, let steps):
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(steps) { step in
                                        toolRailRow(step)
                                    }
                                }
                            }
                        }

                        if showTelemetryFooter, let summary = quietTelemetryLine {
                            quietTelemetryRailRow(summary)
                        }
                    }
                    .padding(.leading, 14)
                    .padding(.vertical, 2)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .onChange(of: isActive) { wasActive, nowActive in
            if wasActive && !nowActive {
                if !userOverrodeOpen {
                    withAnimation(.snappy(duration: 0.22)) {
                        isOpen = false
                    }
                }
            } else if !wasActive && nowActive {
                userOverrodeOpen = false
                withAnimation(.snappy(duration: 0.2)) {
                    isOpen = true
                }
            }
        }
    }

    // MARK: - Reasoning Row (6pt Dot Centered Directly on the 1pt Rail)

    private func reasoningRailRow(text: String, isStreamingSegment: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            // 6pt dot centered on the 1pt rail: rail is at -14.5pt relative to this content column
            Circle()
                .fill(isStreamingSegment ? Color.accentColor : Color.secondary.opacity(0.55))
                .frame(width: 6, height: 6)
                .offset(x: -17.5, y: 5.5)

            formattedReasoningText(text)
                .font(.system(size: 12.5, weight: .regular))
                .italic()
                .lineSpacing(3.5)
                .foregroundStyle(.secondary.opacity(0.92))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Formats `**Heading**` markers inside reasoning traces cleanly without raw asterisks.
    private func formattedReasoningText(_ raw: String) -> Text {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let attributed = try? AttributedString(
            markdown: trimmed,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(trimmed)
    }

    // MARK: - Tool Step Row (Static Icon + Shimmering Active Label + Nested JSON Rail)

    private func toolRailRow(_ step: TraceStep) -> some View {
        let isRunning = step.status == .running
        let isDenied = step.status == .denied
        let isDetailOpen = expandedToolIDs.contains(step.id)
        let hasInspectableData = (step.detail?.isEmpty == false && step.detail != "{}") || (step.outputPreview?.isEmpty == false)

        return VStack(alignment: .leading, spacing: 4) {
            Button {
                guard hasInspectableData else { return }
                withAnimation(.snappy(duration: 0.18)) {
                    if isDetailOpen {
                        expandedToolIDs.remove(step.id)
                    } else {
                        expandedToolIDs.insert(step.id)
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: isDenied ? "exclamationmark.circle" : AgentToolRegistry.symbolName(for: step.toolName))
                        .font(.system(size: 11.5, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(isDenied ? Color.orange : Color.secondary.opacity(0.8))
                        .frame(width: 14, alignment: .center)

                    if isRunning {
                        ShimmerLabel(
                            text: step.runningTitle,
                            isActive: true,
                            font: .system(size: 12.5, weight: .regular)
                        )
                        .lineLimit(1)
                    } else {
                        Text(step.title)
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(isDenied ? Color.orange : Color.secondary)
                            .lineLimit(1)
                    }

                    if let ms = step.durationMs, !isRunning {
                        Text(formatCompactDuration(ms: ms))
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }

                    Spacer(minLength: 4)

                    if hasInspectableData {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.quaternary)
                            .rotationEffect(.degrees(isDetailOpen ? 90 : 0))
                    }
                }
                .padding(.vertical, 1.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isDetailOpen && hasInspectableData {
                HStack(alignment: .top, spacing: 0) {
                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.10))
                        .frame(width: 1)
                        .padding(.leading, 6.5)

                    VStack(alignment: .leading, spacing: 6) {
                        if let detail = step.detail, !detail.isEmpty, detail != "{}" {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("INPUT")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .tracking(0.5)
                                    .foregroundStyle(.tertiary)
                                Text(detail)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .lineLimit(6)
                            }
                        }

                        if let output = step.outputPreview, !output.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("OUTPUT")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .tracking(0.5)
                                    .foregroundStyle(.tertiary)
                                Text(output)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .lineLimit(8)
                            }
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.vertical, 2)
                }
                .transition(.opacity)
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
        ZStack(alignment: .topLeading) {
            Circle()
                .fill(Color.secondary.opacity(0.35))
                .frame(width: 4.5, height: 4.5)
                .offset(x: -16.75, y: 4.5)

            Text(summary)
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.top, 2)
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
