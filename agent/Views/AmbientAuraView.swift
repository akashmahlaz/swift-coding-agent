//
//  AmbientAuraView.swift
//  agent
//

import Foundation
import SwiftUI

/// Adaptive obsidian/alabaster studio canvas + living macOS 27 GPU MeshGradient aura
/// that refracts through the Liquid Glass composer and responds subtly to typing & generation.
struct AmbientAuraView: View {
    let providerKind: ProviderKind
    let isCompact: Bool
    var isActive: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var studioCanvasColor: Color {
        if colorScheme == .dark {
            // Deep velvety obsidian canvas so Liquid Glass catches specular highlights
            return Color(red: 0.055, green: 0.058, blue: 0.072)
        }
        return Color(nsColor: .windowBackgroundColor)
    }

    var body: some View {
        ZStack {
            studioCanvasColor

            TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: reduceMotion || (isCompact && !isActive))) { timeline in
                let speed = isActive ? 0.65 : 0.30
                let t = reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate * speed
                let amp: Double = isActive ? 0.10 : 0.07
                let dx = Float(sin(t) * amp)
                let dy = Float(cos(t * 0.82) * amp)

                MeshGradient(
                    width: 3,
                    height: 3,
                    points: [
                        [0.0, 0.0], [0.5, 0.0], [1.0, 0.0],
                        [0.0, 0.5], [0.5 + dx, 0.5 + dy], [1.0, 0.5],
                        [0.0, 1.0], [0.5, 1.0], [1.0, 1.0]
                    ],
                    colors: paletteColors
                )
                .mask(
                    RadialGradient(
                        stops: [
                            .init(color: .white, location: 0.0),
                            .init(color: .white.opacity(colorScheme == .dark ? 0.72 : 0.62), location: 0.44),
                            .init(color: .clear, location: 0.86)
                        ],
                        center: .center,
                        startRadius: 12,
                        endRadius: isCompact ? 320 : (isActive ? 470 : 420)
                    )
                )
                .opacity(auraOpacity)
                .blur(radius: colorScheme == .dark ? 44 : 34)
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.65), value: providerKind)
                .animation(.easeInOut(duration: 0.50), value: isCompact)
                .animation(.easeInOut(duration: 0.45), value: isActive)
            }
        }
    }

    private var auraOpacity: Double {
        if isCompact {
            return colorScheme == .dark ? (isActive ? 0.14 : 0.06) : 0.0
        }
        if colorScheme == .dark {
            return isActive ? 0.54 : 0.42
        } else {
            return isActive ? 0.30 : 0.23
        }
    }

    private var paletteColors: [Color] {
        let edge = colorScheme == .dark ? Color.clear : Color.clear
        switch providerKind {
        case .appleOnDevice, .applePrivateCloud, .coreAI:
            // Deep midnight sapphire & iris in dark mode; luminous sky-violet mist in light mode
            let c1 = colorScheme == .dark
                ? Color(red: 0.14, green: 0.28, blue: 0.72)
                : Color(red: 0.42, green: 0.72, blue: 1.0)
            let c2 = colorScheme == .dark
                ? Color(red: 0.26, green: 0.20, blue: 0.68)
                : Color(red: 0.64, green: 0.52, blue: 1.0)
            let c3 = colorScheme == .dark
                ? Color(red: 0.10, green: 0.42, blue: 0.76)
                : Color(red: 0.35, green: 0.82, blue: 0.98)
            return [
                edge, c1.opacity(0.55), edge,
                c3.opacity(0.60), c2.opacity(0.92), c1.opacity(0.60),
                edge, c3.opacity(0.50), edge
            ]

        case .anthropic:
            // Warm ember terracotta-amber in dark mode; soft apricot cream in light mode
            let c1 = colorScheme == .dark
                ? Color(red: 0.76, green: 0.36, blue: 0.20)
                : Color(red: 0.94, green: 0.58, blue: 0.38)
            let c2 = colorScheme == .dark
                ? Color(red: 0.84, green: 0.50, blue: 0.26)
                : Color(red: 0.96, green: 0.74, blue: 0.52)
            let c3 = colorScheme == .dark
                ? Color(red: 0.58, green: 0.22, blue: 0.18)
                : Color(red: 0.88, green: 0.48, blue: 0.35)
            return [
                edge, c2.opacity(0.50), edge,
                c1.opacity(0.62), c1.opacity(0.90), c2.opacity(0.55),
                edge, c3.opacity(0.45), edge
            ]

        case .googleGemini:
            // Deep cobalt-sapphire-iris aura
            let c1 = colorScheme == .dark
                ? Color(red: 0.14, green: 0.34, blue: 0.88)
                : Color(red: 0.28, green: 0.56, blue: 1.0)
            let c2 = colorScheme == .dark
                ? Color(red: 0.34, green: 0.24, blue: 0.82)
                : Color(red: 0.55, green: 0.46, blue: 0.98)
            let c3 = colorScheme == .dark
                ? Color(red: 0.10, green: 0.48, blue: 0.84)
                : Color(red: 0.24, green: 0.74, blue: 1.0)
            return [
                edge, c1.opacity(0.55), edge,
                c3.opacity(0.60), c1.opacity(0.95), c2.opacity(0.60),
                edge, c2.opacity(0.50), edge
            ]

        case .openAI:
            // Deep emerald-teal-cyan aura
            let c1 = colorScheme == .dark
                ? Color(red: 0.08, green: 0.56, blue: 0.44)
                : Color(red: 0.16, green: 0.76, blue: 0.62)
            let c2 = colorScheme == .dark
                ? Color(red: 0.12, green: 0.44, blue: 0.64)
                : Color(red: 0.30, green: 0.70, blue: 0.86)
            let c3 = colorScheme == .dark
                ? Color(red: 0.08, green: 0.42, blue: 0.38)
                : Color(red: 0.22, green: 0.64, blue: 0.58)
            return [
                edge, c1.opacity(0.50), edge,
                c2.opacity(0.52), c1.opacity(0.88), c3.opacity(0.52),
                edge, c2.opacity(0.45), edge
            ]

        case .custom:
            // Architectural slate-indigo mist
            let c1 = colorScheme == .dark
                ? Color(red: 0.26, green: 0.32, blue: 0.72)
                : Color(red: 0.48, green: 0.56, blue: 0.96)
            let c2 = colorScheme == .dark
                ? Color(red: 0.34, green: 0.40, blue: 0.68)
                : Color(red: 0.58, green: 0.66, blue: 0.92)
            return [
                edge, c1.opacity(0.48), edge,
                c2.opacity(0.52), c1.opacity(0.82), c2.opacity(0.52),
                edge, c2.opacity(0.40), edge
            ]
        }
    }
}
