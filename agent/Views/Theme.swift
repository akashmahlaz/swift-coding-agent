//
//  Theme.swift
//  agent
//

import AppKit
import SwiftUI

/// "Lit graphite" palette. In dark mode, depth comes from two rules: surfaces get lighter as they
/// come forward, and their edges catch light from above. Light mode keeps the system look.
nonisolated enum Theme {
    // MARK: Surfaces, back to front

    static let nsCanvas = dynamic(dark: rgb(0x0B0C0E), light: .windowBackgroundColor)
    static let canvas = Color(nsColor: nsCanvas)
    static let sidebar = Color(nsColor: dynamic(dark: rgb(0x111216), light: .clear))
    /// Tab strips and other window chrome.
    static let chrome = Color(nsColor: dynamic(dark: rgb(0x111216), light: .labelColor.withAlphaComponent(0.03)))
    /// Code blocks, tables.
    static let surface = Color(nsColor: dynamic(dark: rgb(0x141519), light: .labelColor.withAlphaComponent(0.028)))
    /// Composer, user messages, active tab.
    static let raised = Color(nsColor: dynamic(dark: rgb(0x1B1C21), light: .labelColor.withAlphaComponent(0.048)))
    static let popover = Color(nsColor: dynamic(dark: rgb(0x1E1F25), light: .windowBackgroundColor))

    // MARK: Ink

    static let inkStrong = Color(nsColor: dynamic(dark: .white, light: .labelColor))
    static let ink = Color(nsColor: dynamic(dark: rgb(0xE6E8EC), light: .labelColor.withAlphaComponent(0.90)))
    static let inkSoft = Color(nsColor: dynamic(dark: rgb(0xA6AAB4), light: .secondaryLabelColor))
    static let inlineCode = Color(nsColor: dynamic(dark: rgb(0xCFDAF3), light: .labelColor.withAlphaComponent(0.88)))
    static let nsFolder = dynamic(dark: rgb(0x8A97B1), light: NSColor(red: 0.44, green: 0.64, blue: 0.96, alpha: 0.92))
    static let folder = Color(nsColor: nsFolder)

    // MARK: Lines

    static let hairline = Color(nsColor: dynamic(dark: .white.withAlphaComponent(0.075), light: .labelColor.withAlphaComponent(0.09)))
    /// Border when the surface has keyboard focus.
    static let hairlineFocused = Color(nsColor: dynamic(dark: .white.withAlphaComponent(0.16), light: .labelColor.withAlphaComponent(0.14)))
    /// Light caught by the top edge. Clear in light mode.
    static let highlight = Color(nsColor: dynamic(dark: .white.withAlphaComponent(0.22), light: .clear))

    /// The terminal stays dark in both appearances.
    static let nsTerminal = rgb(0x0E0F12)
    static let nsTerminalHeader = rgb(0x15161A)

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
            green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }

    /// `light` is built on every lookup, under the appearance being drawn. `withAlphaComponent` freezes a
    /// system color to the appearance current at that moment, so building it once would keep dark ink
    /// after switching to light.
    private static func dynamic(dark: NSColor, light: @escaping @autoclosure @Sendable () -> NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            guard appearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua else { return dark }
            var color = NSColor.clear
            appearance.performAsCurrentDrawingAppearance { color = light().usingColorSpace(.sRGB) ?? light() }
            return color
        }
    }
}

extension View {
    /// Card with a solid fill and a lit border.
    func litCard(_ fill: Color = Theme.surface, cornerRadius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background { shape.fill(fill) }
            .clipShape(shape)
            .overlay { LitEdge(cornerRadius: cornerRadius) }
    }

    /// Floating panel. Dark mode draws one opaque shape with its shadow, which is much cheaper to
    /// composite than glass; light mode keeps Liquid Glass.
    func floatingSurface(_ fill: Color, cornerRadius: CGFloat, isFocused: Bool = false) -> some View {
        modifier(FloatingSurface(fill: fill, cornerRadius: cornerRadius, isFocused: isFocused))
    }
}

private struct FloatingSurface: ViewModifier {
    let fill: Color
    let cornerRadius: CGFloat
    let isFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if colorScheme == .dark {
            content
                .background { shape.fill(fill).shadow(color: .black.opacity(0.45), radius: 20, y: 8) }
                .overlay { LitEdge(cornerRadius: cornerRadius, isFocused: isFocused) }
        } else {
            content
                .glassEffect(.clear.interactive(), in: shape)
                .overlay { LitEdge(cornerRadius: cornerRadius, isFocused: isFocused) }
                .shadow(color: .black.opacity(0.07), radius: 20, y: 8)
        }
    }
}

/// Solid border plus a one-point highlight along the top. A gradient stroke would look similar, but
/// Core Animation keeps a full-size bitmap for each one (about 11 MB for one chat screen).
private struct LitEdge: View {
    let cornerRadius: CGFloat
    var isFocused = false

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(isFocused ? Theme.hairlineFocused : Theme.hairline, lineWidth: 1)
            .overlay(alignment: .top) {
                LinearGradient(
                    colors: [Theme.highlight.opacity(0), Theme.highlight, Theme.highlight.opacity(0)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 1)
                .padding(.horizontal, cornerRadius)
                .opacity(isFocused ? 1 : 0.7)
            }
            .animation(.easeOut(duration: 0.15), value: isFocused)
            .allowsHitTesting(false)
    }
}
