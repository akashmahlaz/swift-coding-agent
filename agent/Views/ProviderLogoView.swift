//
//  ProviderLogoView.swift
//  agent
//

import Foundation
import SwiftUI

/// Renders authentic vector brand SVG logos from Assets.xcassets and Apple SF Symbols.
struct ProviderLogoView: View {
    let kind: ProviderKind
    var logoAssetName: String? = nil
    var fallbackSymbol: String = "cpu"
    var size: CGFloat = 15

    init(
        kind: ProviderKind,
        logoAssetName: String? = nil,
        fallbackSymbol: String = "cpu",
        size: CGFloat = 15
    ) {
        self.kind = kind
        self.logoAssetName = logoAssetName
        self.fallbackSymbol = fallbackSymbol
        self.size = size
    }

    init(entry: ProviderCatalogEntry, size: CGFloat = 18) {
        self.kind = entry.kind
        self.logoAssetName = entry.logoAssetName
        self.fallbackSymbol = entry.fallbackSymbol
        self.size = size
    }

    init(provider: CustomProvider, size: CGFloat = 18) {
        self.kind = provider.kind
        self.logoAssetName = provider.resolvedLogoAssetName
        self.fallbackSymbol = provider.isLocalEndpoint ? "desktopcomputer" : "cpu"
        self.size = size
    }

    var body: some View {
        if let asset = resolvedAssetName {
            Image(asset)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
        } else {
            switch kind {
            case .appleOnDevice:
                Image(systemName: "apple.logo")
                    .font(.system(size: size, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: size + 2, height: size + 2)

            case .applePrivateCloud:
                Image(systemName: "lock.icloud.fill")
                    .font(.system(size: size - 1, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: size + 2, height: size + 2)

            default:
                Image(systemName: fallbackSymbol)
                    .font(.system(size: size - 1.5, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: size + 2, height: size + 2)
            }
        }
    }

    private var resolvedAssetName: String? {
        if let logoAssetName, !logoAssetName.isEmpty {
            return logoAssetName
        }
        switch kind {
        case .anthropic: return "LogoClaude"
        case .googleGemini: return "LogoGemini"
        case .openAI: return "LogoOpenAI"
        case .appleOnDevice, .applePrivateCloud, .coreAI, .custom: return nil
        }
    }
}
