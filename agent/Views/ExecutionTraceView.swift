//
//  ExecutionTraceView.swift
//  agent
//

import Foundation
import SwiftUI

/// 100% Transparent Live Execution Trace view displayed above every assistant response.
/// Replaces opaque "Thinking…" spinners with real macOS 27 `FoundationModels` reasoning,
/// `URLSessionTaskMetrics` millisecond network timing, live tool args/durations, and
/// real `LanguageModelSession.Usage` token & prompt-cache telemetry.
struct ExecutionTraceView: View {
    let trace: ExecutionTrace
    let isStreaming: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var isExpanded: Bool = false
    @State private var expandedToolStepIDs: Set<String> = []
    @State private var userToggledExpansion: Bool = false

    private var shouldAutoExpand: Bool {
        isStreaming && (!trace.reasoningText.isEmpty || !trace.toolSteps.isEmpty)
    }

    private var effectivelyExpanded: Bool {
        userToggledExpansion ? isExpanded : (isExpanded || shouldAutoExpand)
    }

    private var headerTitle: String {
        if isStreaming {
            if !trace.phaseLabel.isEmpty {
                return trace.phaseLabel
            }
            if !trace.reasoningText.isEmpty {
                return "Thinking…"
            }
            if let net = trace.latestNetworkCall, net.httpStatus == nil && !net.isOnDevice {
                return "Connecting to \(net.host)…"
            }
            return "Streaming…"
        }

        if let thinkMs = trace.reasoningDurationMs, thinkMs > 0 {
            return "Thought for \(formatDuration(ms: thinkMs))"
        }
        if !trace.toolSteps.isEmpty {
            let count = trace.toolSteps.count
            return count == 1 ? "Ran 1 tool" : "Ran \(count) tools"
        }
        if let net = trace.latestNetworkCall {
            return net.isOnDevice ? "On-Device · Apple Silicon" : net.host
        }
        return trace.modelLabel
    }

    private var compactTelemetrySummary: String {
        var parts: [String] = []

        if let net = trace.latestNetworkCall {
            if let ttfb = net.ttfbMs {
                parts.append("\(ttfb) ms TTFB")
            }
            if let status = net.httpStatus, !net.isOnDevice {
                parts.append("HTTP \(status)")
            }
            if let proto = net.networkProtocol, !proto.isEmpty, !net.isOnDevice {
                parts.append(proto)
            }
        }

        if let usage = trace.usage {
            if usage.totalTokens > 0 {
                parts.append("\(usage.totalTokens) tok")
            }
            if let tps = usage.tokensPerSecond, tps >= 1 {
                parts.append(String(format: "%.0f tok/s", tps))
            }
        }

        if let totalMs = trace.totalDurationMs, !isStreaming {
            parts.append(formatDuration(ms: totalMs))
        }

        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Compact clickable telemetry header
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    let next = !effectivelyExpanded
                    userToggledExpansion = true
                    isExpanded = next
                }
            } label: {
                HStack(spacing: 7) {
                    if isStreaming {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: trace.reasoningText.isEmpty ? "waveform.path.ecg" : "brain")
                            .font(.system(size: 11, weight: .medium))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.secondary)
                    }

                    Text(headerTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isStreaming ? AnyShapeStyle(.primary.opacity(0.88)) : AnyShapeStyle(.secondary))
                        .lineLimit(1)

                    if !compactTelemetrySummary.isEmpty {
                        Text("·")
                            .font(.system(size: 11))
                            .foregroundStyle(.quaternary)

                        Text(compactTelemetrySummary)
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)

                    Image(systemName: effectivelyExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Expandable full forensic timeline
            if effectivelyExpanded {
                Divider()
                    .opacity(0.35)
                    .padding(.horizontal, 10)

                VStack(alignment: .leading, spacing: 10) {
                    // 1. Network Call Timing (Real URLSessionTaskMetrics)
                    if !trace.networkCalls.isEmpty {
                        ForEach(trace.networkCalls) { net in
                            networkRow(net)
                        }
                    }

                    // 2. Live Model Reasoning / Thinking Stream
                    if !trace.reasoningText.isEmpty {
                        reasoningBlock
                    }

                    // 3. Tool Calls & Actions (Args, Duration ms, Output Preview)
                    if !trace.toolSteps.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(trace.toolSteps) { step in
                                toolStepRow(step)
                            }
                        }
                    }

                    // 4. Token & Prompt Cache Audit Footer
                    if let usage = trace.usage {
                        tokenAuditFooter(usage)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.048 : 0.032))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06), lineWidth: 0.6)
        )
    }

    // MARK: - Network Row

    private func networkRow(_ net: NetworkCallMetrics) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: net.isOnDevice ? "cpu" : "network")
                    .font(.system(size: 10.5, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 14)

                Text(net.isOnDevice ? "On-Device Inference" : "\(net.host)\(net.path)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)

                Spacer()

                if let status = net.httpStatus, !net.isOnDevice {
                    Text("HTTP \(status)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle((200...299).contains(status) ? Color.green.opacity(0.85) : Color.red)
                }
                if let proto = net.networkProtocol, !proto.isEmpty {
                    Text(proto)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }

            let timings = timingPills(for: net)
            if !timings.isEmpty {
                HStack(spacing: 6) {
                    ForEach(timings, id: \.self) { label in
                        Text(label)
                            .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.045))
                            )
                    }
                }
                .padding(.leading, 20)
            }
        }
    }

    private func timingPills(for net: NetworkCallMetrics) -> [String] {
        var items: [String] = []
        if let dns = net.dnsMs { items.append("DNS \(dns) ms") }
        if let tcp = net.tcpMs { items.append("TCP \(tcp) ms") }
        if let tls = net.tlsMs { items.append("TLS \(tls) ms") }
        if let ttfb = net.ttfbMs { items.append("TTFB \(ttfb) ms") }
        if let total = net.totalMs { items.append("Total \(formatDuration(ms: total))") }
        return items
    }

    // MARK: - Reasoning Block

    private var reasoningBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "brain")
                    .font(.system(size: 10.5, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 14)

                Text("Model Thinking")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)

                if let ms = trace.reasoningDurationMs {
                    Text(formatDuration(ms: ms))
                        .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                Spacer()
            }

            ScrollView {
                Text(trace.reasoningText)
                    .font(.system(size: 12, weight: .regular))
                    .lineSpacing(4)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 180)
            .padding(.leading, 20)
        }
    }

    // MARK: - Tool Step Row

    private func toolStepRow(_ step: TraceStep) -> some View {
        let isDetailOpen = expandedToolStepIDs.contains(step.id)
        let hasInspectableData = (step.detail?.isEmpty == false) || (step.outputPreview?.isEmpty == false)

        return VStack(alignment: .leading, spacing: 5) {
            Button {
                guard hasInspectableData else { return }
                withAnimation(.snappy(duration: 0.18)) {
                    if isDetailOpen {
                        expandedToolStepIDs.remove(step.id)
                    } else {
                        expandedToolStepIDs.insert(step.id)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if step.status == .running {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 14)
                    } else {
                        Image(systemName: step.status == .denied ? "xmark.circle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .medium))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(step.status == .denied ? Color.orange : Color.green.opacity(0.8))
                            .frame(width: 14)
                    }

                    Text(step.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineLimit(1)

                    Spacer()

                    if let ms = step.durationMs {
                        Text(formatDuration(ms: ms))
                            .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }

                    if hasInspectableData {
                        Image(systemName: isDetailOpen ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.quaternary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isDetailOpen {
                VStack(alignment: .leading, spacing: 6) {
                    if let detail = step.detail, !detail.isEmpty {
                        Text("Arguments")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                        Text(detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
                            )
                    }

                    if let preview = step.outputPreview, !preview.isEmpty {
                        Text("Output")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                        Text(preview)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(8)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
                            )
                    }
                }
                .padding(.leading, 20)
            }
        }
    }

    // MARK: - Token & Cache Audit Footer

    private func tokenAuditFooter(_ usage: TokenUsageMetrics) -> some View {
        HStack(spacing: 10) {
            if usage.inputTokens > 0 {
                let cacheNote = usage.cachedInputTokens > 0 ? " (\(usage.cachedInputTokens) cached)" : ""
                Text("In \(usage.inputTokens)\(cacheNote)")
            }
            if usage.reasoningTokens > 0 {
                Text("Think \(usage.reasoningTokens)")
            }
            if usage.outputTokens > 0 {
                Text("Out \(usage.outputTokens)")
            }
            if let tps = usage.tokensPerSecond, tps >= 1 {
                Text(String(format: "%.1f tok/s", tps))
            }
            Spacer()
            Text("Tools \(usage.activeToolCount)")
            if usage.attachmentCount > 0 {
                Text("Files \(usage.attachmentCount)")
            }
        }
        .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
        .foregroundStyle(.tertiary)
        .padding(.top, 2)
    }

    private func formatDuration(ms: Int) -> String {
        if ms < 1000 {
            return "\(ms) ms"
        }
        return String(format: "%.2fs", Double(ms) / 1000.0)
    }
}
