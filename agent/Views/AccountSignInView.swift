//
//  AccountSignInView.swift
//  agent
//

import Foundation
import SwiftData
import SwiftUI

/// Native macOS 27 Liquid Glass Account & Sign in with ChatGPT sheet.
/// Lets users connect their ChatGPT Plus / Pro subscription via OpenAI's official PKCE OAuth flow
/// (`Sign in with ChatGPT`) without API keys, or continue locally with Apple Intelligence / BYOK providers.
struct AccountSignInView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) private var colorScheme
    @Environment(ChatGPTAuthService.self) private var authService

    @State private var isRefreshingModels: Bool = false

    private var macUserDisplayName: String {
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        return full.isEmpty ? NSUserName() : full
    }

    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar

                ScrollView {
                    VStack(spacing: 22) {
                        if let profile = authService.profile {
                            connectedAccountCard(profile)
                        } else {
                            signInHeroCard
                        }

                        highlightsGrid
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 8)
                    .padding(.bottom, 26)
                }
            }
        }
        .frame(width: 480, height: 540)
    }

    // MARK: - Top Dismiss Header

    private var headerBar: some View {
        HStack {
            Text("Account")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                if case .signingIn = authService.state {
                    authService.cancelSignIn()
                }
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11.5, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }

    // MARK: - Signed-Out Hero Card (Liquid Glass)

    private var signInHeroCard: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.accentColor.opacity(0.24),
                                Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 68, height: 68)

                Image(systemName: "person.crop.circle.badge.checkmark")
                    .font(.system(size: 30, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.primary)
            }

            VStack(spacing: 6) {
                Text("Sign in with ChatGPT")
                    .font(.system(size: 23, weight: .semibold))
                    .tracking(-0.4)

                Text("Bring your eligible ChatGPT Plus or Pro plan directly into Agent — no API key setup required.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
            }

            statusBanner

            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 10) {
                    if case .signingIn(let status) = authService.state {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text(status)
                                .font(.system(size: 13.5, weight: .medium))
                            Spacer()
                            Button("Cancel") {
                                authService.cancelSignIn()
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .glassEffect(.clear.interactive(), in: Capsule())
                    } else {
                        Button {
                            authService.signIn(modelContainer: modelContext.container)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("Continue with ChatGPT")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                    }

                    Button {
                        dismiss()
                    } label: {
                        Text("Continue locally as \(macUserDisplayName)")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                }
            }
        }
        .padding(24)
        .glassEffect(.clear.interactive(), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: - Signed-In Account Card

    private func connectedAccountCard(_ profile: ChatGPTAccountProfile) -> some View {
        VStack(spacing: 18) {
            UserAvatarBadge(profile: profile, size: 62)

            VStack(spacing: 4) {
                Text(profile.name)
                    .font(.system(size: 20, weight: .semibold))
                    .tracking(-0.3)

                if !profile.email.isEmpty {
                    Text(profile.email)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: profile.hasPlanUsage ? "checkmark.seal.fill" : "person.fill.checkmark")
                    .font(.system(size: 12.5))
                    .foregroundStyle(profile.hasPlanUsage ? Color.green : Color.accentColor)
                Text(profile.hasPlanUsage ? "ChatGPT Plan Usage Enabled" : "Connected (Identity Only)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(profile.hasPlanUsage ? Color.green : Color.primary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill((profile.hasPlanUsage ? Color.green : Color.accentColor).opacity(0.12))
            )

            statusBanner

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        isRefreshingModels = true
                        Task {
                            await authService.syncProviderIfConnected(in: modelContext.container)
                            isRefreshingModels = false
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if isRefreshingModels {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            Text("Sync Models")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .disabled(isRefreshingModels)

                    Button(role: .destructive) {
                        authService.signOut(modelContainer: modelContext.container)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                                .font(.system(size: 12, weight: .medium))
                            Text("Sign Out")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                }
            }
        }
        .padding(24)
        .glassEffect(.clear.interactive(), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    @ViewBuilder
    private var statusBanner: some View {
        if case .error(let message) = authService.state {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.orange.opacity(0.10))
            )
        }
    }

    // MARK: - Highlights

    private var highlightsGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            highlightRow(
                symbol: "bolt.shield.fill",
                title: "Zero API Keys Needed",
                detail: "Uses official OpenAI PKCE OAuth on 127.0.0.1 with your existing ChatGPT plan."
            )
            highlightRow(
                symbol: "internaldrive.fill",
                title: "Permanent Local Storage",
                detail: "All conversations, providers, and credentials persist safely across restarts and rebuilds."
            )
            highlightRow(
                symbol: "lock.fill",
                title: "Private by Design",
                detail: "Tokens stay encrypted locally in Keychain; Agent never accesses your ChatGPT chat history."
            )
        }
        .padding(16)
        .glassEffect(.clear, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func highlightRow(symbol: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Reusable Native User Avatar Badge (Used in Sidebar & Account Sheet)

struct UserAvatarBadge: View {
    let profile: ChatGPTAccountProfile?
    var size: CGFloat = 28

    private var fallbackInitials: String {
        if let profile { return profile.initials }
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = full.split(separator: " ")
        let letters = parts.prefix(2).compactMap(\.first).map { String($0).uppercased() }
        return letters.isEmpty ? "A" : letters.joined()
    }

    var body: some View {
        Group {
            if let raw = profile?.pictureURL, let url = URL(string: raw) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    default:
                        monogramCircle
                    }
                }
            } else {
                monogramCircle
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle()
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.6)
        )
    }

    private var monogramCircle: some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: [
                            Color.accentColor.opacity(0.85),
                            Color.accentColor.opacity(0.55)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Text(fallbackInitials)
                .font(.system(size: size * 0.40, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
        }
    }
}
