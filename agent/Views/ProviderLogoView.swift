//
//  ProviderLogoView.swift
//  agent
//

import Foundation
import SwiftUI

/// Renders authentic vector brand logos from Assets.xcassets and Apple SF Symbols.
struct ProviderLogoView: View {
    let kind: ProviderKind
    var size: CGFloat = 15

    var body: some View {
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

        case .anthropic:
            Image("LogoClaude")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)

        case .googleGemini:
            Image("LogoGemini")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)

        case .openAI:
            Image("LogoOpenAI")
                .resizable()
                .renderingMode(.template)
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(.primary)
                .frame(width: size, height: size)

        case .custom:
            Image("LogoOllama")
                .resizable()
                .renderingMode(.template)
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
        }
    }
}
