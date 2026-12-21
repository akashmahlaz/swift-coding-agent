//
//  ChatGPTAuthService.swift
//  agent
//

import AppKit
import CryptoKit
import Foundation
import Network
import Observation
import os
import SwiftData

// MARK: - Persisted ChatGPT Account Profile

nonisolated struct ChatGPTAccountProfile: Codable, Equatable, Sendable {
    let subject: String
    let issuedClientID: String
    let name: String
    let email: String
    let pictureURL: String?
    let hasPlanUsage: Bool
    let grantedScopes: [String]
    let expiresAt: Date

    var initials: String {
        let source = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? email : name
        let parts = source.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "@" })
        let letters = parts.prefix(2).compactMap { $0.first }.map { String($0).uppercased() }
        return letters.isEmpty ? "U" : letters.joined()
    }
}

// MARK: - Official OpenAI Sign in with ChatGPT (Open-Source / Local Desktop PKCE OAuth)

/// Native macOS implementation of OpenAI's official "Sign in with ChatGPT" (SIWC) protocol.
///
/// - Uses Apple's native `Network.framework` (`NWListener` on loopback) + `CryptoKit.SHA256` PKCE
///   with zero third-party dependencies and zero client secrets.
/// - Persists a stable per-device `ext_agent_host_id` (`urn:uuid:...`) across restarts.
/// - Stores OAuth tokens in `KeychainService` and auto-syncs a `"ChatGPT Plan"` provider into
///   SwiftData so eligible ChatGPT Plus & Pro subscribers can use their plan directly in Agent.
@Observable
final class ChatGPTAuthService {
    static let shared = ChatGPTAuthService()

    enum AuthState: Equatable {
        case signedOut
        case signingIn(String)
        case signedIn(ChatGPTAccountProfile)
        case error(String)
    }

    var state: AuthState = .signedOut
    var profile: ChatGPTAccountProfile? = nil

    var isSignedIn: Bool { profile != nil }

    private static let logger = Logger(subsystem: "akash.silicon", category: "ChatGPTAuth")
    private static let authHost = "auth.openai.com"
    private static let apiHost = "api.openai.com"
    private static let loopbackHost = "127.0.0.1"
    private static let accessTokenAccount = "chatgpt.siwc.access_token"
    private static let refreshTokenAccount = "chatgpt.siwc.refresh_token"
    private static let idTokenAccount = "chatgpt.siwc.id_token"
    nonisolated static let chatGPTProviderName = "ChatGPT Plan"

    private static var resourceURI: String {
        var components = URLComponents()
        components.scheme = "https"
        components.host = apiHost
        components.path = "/v1"
        return components.string ?? ""
    }

    private static var tokenEndpointURL: URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = authHost
        components.path = "/api/accounts/oauth/token"
        return components.url
    }

    private var activeCallbackServer: LoopbackOAuthServer?
    private var activeSignInTask: Task<Void, Never>?

    private init() {
        loadSavedProfile()
    }

    // MARK: - Persistent App Storage Paths

    private static var storageDirectory: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport.appendingPathComponent("akash.silicon", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static var hostIDFileURL: URL {
        storageDirectory.appendingPathComponent("chatgpt-host.json")
    }

    private static var profileFileURL: URL {
        storageDirectory.appendingPathComponent("chatgpt-profile.json")
    }

    /// Creates once and persists `ext_agent_host_id` (`urn:uuid:...`) per Mac installation.
    private func loadOrCreateHostID() -> String {
        if let data = try? Data(contentsOf: Self.hostIDFileURL),
           let dict = try? JSONDecoder().decode([String: String].self, from: data),
           let existing = dict["ext_agent_host_id"], !existing.isEmpty {
            return existing
        }
        let fresh = "urn:uuid:\(UUID().uuidString.lowercased())"
        if let data = try? JSONEncoder().encode(["ext_agent_host_id": fresh]) {
            try? data.write(to: Self.hostIDFileURL, options: .atomic)
        }
        return fresh
    }

    private func loadSavedProfile() {
        guard let data = try? Data(contentsOf: Self.profileFileURL),
              let saved = try? JSONDecoder().decode(ChatGPTAccountProfile.self, from: data) else {
            state = .signedOut
            profile = nil
            return
        }
        profile = saved
        state = .signedIn(saved)
    }

    private func persistProfile(_ profile: ChatGPTAccountProfile) {
        if let data = try? JSONEncoder().encode(profile) {
            try? data.write(to: Self.profileFileURL, options: .atomic)
        }
        self.profile = profile
        self.state = .signedIn(profile)
    }

    // MARK: - Sign In with ChatGPT (Authorization Code + PKCE + Dynamic Client Registration)

    func signIn(modelContainer: ModelContainer?) {
        cancelSignIn()
        state = .signingIn("Starting local callback…")

        activeSignInTask = Task { [weak self] in
            guard let self else { return }
            do {
                let server = try LoopbackOAuthServer()
                self.activeCallbackServer = server
                let port = try await server.start()

                var redirectComponents = URLComponents()
                redirectComponents.scheme = "http"
                redirectComponents.host = Self.loopbackHost
                redirectComponents.port = Int(port)
                redirectComponents.path = "/callback"
                guard let redirectURI = redirectComponents.string else {
                    throw AuthError.invalidAuthorizeURL
                }

                let hostID = self.loadOrCreateHostID()
                let verifier = Self.generateRandomURLSafeToken(byteCount: 32)
                let challenge = Self.pkceS256Challenge(for: verifier)
                let oauthState = Self.generateRandomURLSafeToken(byteCount: 24)
                let nonce = Self.generateRandomURLSafeToken(byteCount: 24)

                var components = URLComponents()
                components.scheme = "https"
                components.host = Self.authHost
                components.path = "/api/accounts/authorize"

                var queryItems: [URLQueryItem] = [
                    URLQueryItem(name: "response_type", value: "code"),
                    URLQueryItem(name: "redirect_uri", value: redirectURI),
                    URLQueryItem(name: "scope", value: "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"),
                    URLQueryItem(name: "resource", value: Self.resourceURI),
                    URLQueryItem(name: "code_challenge", value: challenge),
                    URLQueryItem(name: "code_challenge_method", value: "S256"),
                    URLQueryItem(name: "state", value: oauthState),
                    URLQueryItem(name: "nonce", value: nonce),
                    URLQueryItem(name: "ext_agent_host_id", value: hostID),
                ]

                if let existing = self.profile, !existing.issuedClientID.isEmpty {
                    queryItems.append(URLQueryItem(name: "client_id", value: existing.issuedClientID))
                    if let savedIDToken = KeychainService.read(for: Self.idTokenAccount) {
                        queryItems.append(URLQueryItem(name: "id_token_hint", value: savedIDToken))
                    } else if !existing.email.isEmpty {
                        queryItems.append(URLQueryItem(name: "login_hint", value: existing.email))
                    }
                } else {
                    queryItems.append(URLQueryItem(name: "client_id", value: "dynamic_agent_client"))
                    queryItems.append(URLQueryItem(name: "agent_name_hint", value: "Silicon"))
                }

                components.queryItems = queryItems
                guard let authURL = components.url else {
                    throw AuthError.invalidAuthorizeURL
                }

                self.state = .signingIn("Continue in your browser…")
                NSWorkspace.shared.open(authURL)

                let callback = try await server.waitForCallback(timeoutSeconds: 180)
                server.stop()
                self.activeCallbackServer = nil

                if let errorDesc = callback.errorDescription {
                    throw AuthError.oauthRejected(errorDesc)
                }
                guard callback.state == oauthState else {
                    throw AuthError.stateMismatch
                }
                guard let code = callback.code, !code.isEmpty else {
                    throw AuthError.missingAuthorizationCode
                }

                let issuedClientID = callback.clientID ?? self.profile?.issuedClientID ?? "dynamic_agent_client"
                self.state = .signingIn("Completing sign-in…")

                let tokenResponse = try await Self.exchangeAuthorizationCode(
                    code: code,
                    clientID: issuedClientID,
                    codeVerifier: verifier,
                    redirectURI: redirectURI
                )

                let claims = Self.decodeJWTClaims(tokenResponse.id_token)
                let grantedScopes = (tokenResponse.scope ?? "")
                    .split(separator: " ")
                    .map(String.init)
                let hasPlanUsage = grantedScopes.contains("chatgpt.tokens.use.direct")
                let expiresAt = Date().addingTimeInterval(TimeInterval(tokenResponse.expires_in ?? 3600))

                KeychainService.save(apiKey: tokenResponse.access_token, for: Self.accessTokenAccount)
                if let refresh = tokenResponse.refresh_token, !refresh.isEmpty {
                    KeychainService.save(apiKey: refresh, for: Self.refreshTokenAccount)
                }
                if let idToken = tokenResponse.id_token, !idToken.isEmpty {
                    KeychainService.save(apiKey: idToken, for: Self.idTokenAccount)
                }

                let newProfile = ChatGPTAccountProfile(
                    subject: claims.sub ?? UUID().uuidString,
                    issuedClientID: issuedClientID,
                    name: claims.name ?? claims.email?.components(separatedBy: "@").first ?? "ChatGPT User",
                    email: claims.email ?? "",
                    pictureURL: claims.picture,
                    hasPlanUsage: hasPlanUsage,
                    grantedScopes: grantedScopes,
                    expiresAt: expiresAt
                )
                self.persistProfile(newProfile)

                if let modelContainer {
                    await self.syncProviderIfConnected(in: modelContainer)
                }
            } catch is CancellationError {
                self.activeCallbackServer?.stop()
                self.activeCallbackServer = nil
                if let saved = self.profile {
                    self.state = .signedIn(saved)
                } else {
                    self.state = .signedOut
                }
            } catch {
                self.activeCallbackServer?.stop()
                self.activeCallbackServer = nil
                Self.logger.error("ChatGPT sign-in failed: \(error.localizedDescription, privacy: .public)")
                self.state = .error(error.localizedDescription)
            }
        }
    }

    func cancelSignIn() {
        activeSignInTask?.cancel()
        activeSignInTask = nil
        activeCallbackServer?.stop()
        activeCallbackServer = nil
        if let saved = profile {
            state = .signedIn(saved)
        } else {
            state = .signedOut
        }
    }

    func signOut(modelContainer: ModelContainer?) {
        cancelSignIn()
        KeychainService.delete(for: Self.accessTokenAccount)
        KeychainService.delete(for: Self.refreshTokenAccount)
        KeychainService.delete(for: Self.idTokenAccount)
        try? FileManager.default.removeItem(at: Self.profileFileURL)
        profile = nil
        state = .signedOut

        if let modelContainer {
            let context = ModelContext(modelContainer)
            var descriptor = FetchDescriptor<CustomProvider>(
                predicate: #Predicate<CustomProvider> { $0.name == "ChatGPT Plan" }
            )
            descriptor.fetchLimit = 5
            if let matches = try? context.fetch(descriptor) {
                for item in matches {
                    KeychainService.delete(for: item.keychainAccount)
                    context.delete(item)
                }
                try? context.save()
            }
        }
    }

    private var inFlightRefreshTask: Task<String?, Never>?

    /// On-demand, coalesced OAuth access-token refresh for `ChatGPT Plan`.
    /// Call before every `ChatGPT Plan` inference request (and with `forceRefresh: true` on HTTP 401)
    /// so long-running sessions never fail with expired 1-hour tokens.
    func ensureFreshAccessToken(
        forProviderAccount providerAccount: String? = nil,
        forceRefresh: Bool = false
    ) async -> String? {
        if let existingTask = inFlightRefreshTask {
            let token = await existingTask.value
            if let token, !token.isEmpty, let providerAccount, !providerAccount.isEmpty {
                KeychainService.save(apiKey: token, for: providerAccount)
            }
            return token
        }

        let currentProfile = profile
        let needsRefresh: Bool = {
            guard let currentProfile, currentProfile.hasPlanUsage else { return false }
            if forceRefresh { return true }
            return currentProfile.expiresAt.timeIntervalSinceNow < 300
        }()

        guard needsRefresh,
              let currentProfile,
              let refreshToken = KeychainService.read(for: Self.refreshTokenAccount),
              !refreshToken.isEmpty else {
            let existing = KeychainService.read(for: Self.accessTokenAccount)
                ?? providerAccount.flatMap { KeychainService.read(for: $0) }
            if let existing, !existing.isEmpty, let providerAccount, !providerAccount.isEmpty {
                KeychainService.save(apiKey: existing, for: providerAccount)
            }
            return existing
        }

        let task = Task<String?, Never> { [weak self] in
            guard let self else { return nil }
            do {
                let refreshed = try await Self.refreshAccessToken(
                    refreshToken: refreshToken,
                    clientID: currentProfile.issuedClientID
                )
                KeychainService.save(apiKey: refreshed.access_token, for: Self.accessTokenAccount)
                if let nextRefresh = refreshed.refresh_token, !nextRefresh.isEmpty {
                    KeychainService.save(apiKey: nextRefresh, for: Self.refreshTokenAccount)
                }
                let updated = ChatGPTAccountProfile(
                    subject: currentProfile.subject,
                    issuedClientID: currentProfile.issuedClientID,
                    name: currentProfile.name,
                    email: currentProfile.email,
                    pictureURL: currentProfile.pictureURL,
                    hasPlanUsage: currentProfile.hasPlanUsage,
                    grantedScopes: currentProfile.grantedScopes,
                    expiresAt: Date().addingTimeInterval(TimeInterval(refreshed.expires_in ?? 3600))
                )
                self.persistProfile(updated)
                Self.logger.info("Refreshed ChatGPT Plan OAuth access token (expires in \(refreshed.expires_in ?? 3600)s)")
                return refreshed.access_token
            } catch {
                Self.logger.error("ChatGPT Plan OAuth refresh failed: \(error.localizedDescription, privacy: .public)")
                return KeychainService.read(for: Self.accessTokenAccount)
            }
        }
        inFlightRefreshTask = task
        let result = await task.value
        inFlightRefreshTask = nil
        if let result, !result.isEmpty, let providerAccount, !providerAccount.isEmpty {
            KeychainService.save(apiKey: result, for: providerAccount)
        }
        return result
    }

    // MARK: - Sync ChatGPT Plan into SwiftData Providers + Auto Token Refresh

    func syncProviderIfConnected(in modelContainer: ModelContainer) async {
        guard let currentProfile = profile, currentProfile.hasPlanUsage else { return }

        guard var accessToken = await ensureFreshAccessToken(forceRefresh: false), !accessToken.isEmpty else {
            return
        }

        var probe = await ProviderClient.testAndFetchModels(
            kind: .openAI,
            baseURL: Self.resourceURI,
            apiKey: accessToken
        )

        // If the first model catalog probe failed (e.g. stale token), force-refresh once and retry.
        if probe.models.isEmpty,
           let refreshedToken = await ensureFreshAccessToken(forceRefresh: true),
           !refreshedToken.isEmpty,
           refreshedToken != accessToken {
            accessToken = refreshedToken
            probe = await ProviderClient.testAndFetchModels(
                kind: .openAI,
                baseURL: Self.resourceURI,
                apiKey: accessToken
            )
        }

        if probe.models.isEmpty {
            Self.logger.warning("ChatGPT Plan live model catalog returned empty (\(probe.message, privacy: .public)); using current SIWC fallback catalog.")
        }

        let context = ModelContext(modelContainer)
        var descriptor = FetchDescriptor<CustomProvider>(
            predicate: #Predicate<CustomProvider> { $0.name == "ChatGPT Plan" }
        )
        descriptor.fetchLimit = 1
        let existing = (try? context.fetch(descriptor))?.first

        // Current documented OpenAI SIWC / ChatGPT Plan models (gpt-5 & gpt-4.1 are rejected on ChatGPT accounts).
        let fallbackModels = ["gpt-6.2-sol", "gpt-6.1-sol", "gpt-6.1-terra"]
        let models = probe.models.isEmpty ? fallbackModels : probe.models

        if let provider = existing {
            provider.baseURL = Self.resourceURI
            provider.isEnabled = true
            provider.discoveredModels = models
            let validEnabled = provider.enabledModels.filter { models.contains($0) }
            provider.enabledModels = validEnabled.isEmpty ? Array(models.prefix(8)) : validEnabled
            if provider.modelIdentifier.isEmpty || !models.contains(provider.modelIdentifier) {
                provider.modelIdentifier = models.first ?? "gpt-6.2-sol"
            }
            KeychainService.save(apiKey: accessToken, for: provider.keychainAccount)
        } else {
            let defaultModel = models.first ?? "gpt-6.2-sol"
            let provider = CustomProvider(
                name: Self.chatGPTProviderName,
                kind: .openAI,
                baseURL: Self.resourceURI,
                modelIdentifier: defaultModel,
                isEnabled: true,
                catalogID: "openai"
            )
            provider.discoveredModels = models
            provider.enabledModels = Array(models.prefix(8))
            KeychainService.save(apiKey: accessToken, for: provider.keychainAccount)
            context.insert(provider)
        }
        try? context.save()
    }

    // MARK: - OAuth Token Requests & CryptoKit PKCE Helpers

    private struct TokenResponseDTO: Decodable {
        let access_token: String
        let refresh_token: String?
        let id_token: String?
        let expires_in: Int?
        let scope: String?
    }

    private struct IDTokenClaims: Decodable {
        let sub: String?
        let name: String?
        let email: String?
        let picture: String?
    }

    private enum AuthError: LocalizedError {
        case invalidAuthorizeURL
        case oauthRejected(String)
        case stateMismatch
        case missingAuthorizationCode
        case tokenExchangeFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidAuthorizeURL: return "Could not construct OpenAI sign-in URL."
            case .oauthRejected(let msg): return "Sign-in cancelled or rejected: \(msg)"
            case .stateMismatch: return "OAuth state verification failed. Please try again."
            case .missingAuthorizationCode: return "OpenAI did not return an authorization code."
            case .tokenExchangeFailed(let msg): return "Token exchange failed: \(msg)"
            }
        }
    }

    private static func exchangeAuthorizationCode(
        code: String,
        clientID: String,
        codeVerifier: String,
        redirectURI: String
    ) async throws -> TokenResponseDTO {
        let params: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("client_id", clientID),
            ("code", code),
            ("code_verifier", codeVerifier),
            ("redirect_uri", redirectURI),
            ("resource", resourceURI),
        ]
        return try await postTokenForm(params)
    }

    private static func refreshAccessToken(refreshToken: String, clientID: String) async throws -> TokenResponseDTO {
        let params: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("client_id", clientID),
            ("refresh_token", refreshToken),
            ("resource", resourceURI),
        ]
        return try await postTokenForm(params)
    }

    private static func postTokenForm(_ params: [(String, String)]) async throws -> TokenResponseDTO {
        guard let url = tokenEndpointURL else { throw AuthError.invalidAuthorizeURL }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        var components = URLComponents()
        components.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) }
        req.httpBody = (components.percentEncodedQuery ?? "").data(using: .utf8)

        let (data, response) = try await AgentHTTPClient.shortSession.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw AuthError.tokenExchangeFailed(String(body.prefix(240)))
        }
        return try JSONDecoder().decode(TokenResponseDTO.self, from: data)
    }

    private static func generateRandomURLSafeToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URLEncode(Data(bytes))
    }

    private static func pkceS256Challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URLEncode(Data(digest))
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decodeJWTClaims(_ jwt: String?) -> IDTokenClaims {
        guard let jwt else { return IDTokenClaims(sub: nil, name: nil, email: nil, picture: nil) }
        let segments = jwt.split(separator: ".")
        guard segments.count >= 2 else { return IDTokenClaims(sub: nil, name: nil, email: nil, picture: nil) }
        var base64 = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              let claims = try? JSONDecoder().decode(IDTokenClaims.self, from: data) else {
            return IDTokenClaims(sub: nil, name: nil, email: nil, picture: nil)
        }
        return claims
    }
}

// MARK: - Native Loopback HTTP Callback Server (Apple Network.framework, Zero Dependencies)

private nonisolated struct OAuthCallbackResult: Sendable {
    let code: String?
    let state: String?
    let clientID: String?
    let errorDescription: String?
}

private nonisolated final class LoopbackOAuthServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "akash.silicon.oauth.loopback")
    private let lock = OSAllocatedUnfairLock<CheckedContinuation<OAuthCallbackResult, Error>?>(initialState: nil)
    private var bufferedResult: OAuthCallbackResult?

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
            listener.stateUpdateHandler = { [weak self] newState in
                switch newState {
                case .ready:
                    guard let port = self?.listener.port?.rawValue else { return }
                    let shouldResume = resumed.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(returning: port)
                    }
                case .failed(let error):
                    let shouldResume = resumed.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }
            listener.start(queue: queue)
        }
    }

    func waitForCallback(timeoutSeconds: Int) async throws -> OAuthCallbackResult {
        try await withCheckedThrowingContinuation { continuation in
            let alreadyHave = lock.withLock { cont -> OAuthCallbackResult? in
                if let buffered = bufferedResult {
                    bufferedResult = nil
                    return buffered
                }
                cont = continuation
                return nil
            }
            if let alreadyHave {
                continuation.resume(returning: alreadyHave)
                return
            }

            queue.asyncAfter(deadline: .now() + .seconds(timeoutSeconds)) { [weak self] in
                guard let self else { return }
                let pending = self.lock.withLock { cont -> CheckedContinuation<OAuthCallbackResult, Error>? in
                    let c = cont
                    cont = nil
                    return c
                }
                pending?.resume(throwing: URLError(.timedOut))
            }
        }
    }

    func stop() {
        listener.cancel()
        let pending = lock.withLock { cont -> CheckedContinuation<OAuthCallbackResult, Error>? in
            let c = cont
            cont = nil
            return c
        }
        pending?.resume(throwing: CancellationError())
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let requestText = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }

            let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            let targetPath = parts.count >= 2 ? String(parts[1]) : "/"

            if let components = URLComponents(string: targetPath),
               components.path == "/callback" {
                let items = components.queryItems ?? []
                let code = items.first(where: { $0.name == "code" })?.value
                let state = items.first(where: { $0.name == "state" })?.value
                let clientID = items.first(where: { $0.name == "client_id" })?.value
                let error = items.first(where: { $0.name == "error_description" })?.value
                    ?? items.first(where: { $0.name == "error" })?.value

                let html = """
                <!doctype html><html><head><meta charset="utf-8"><title>Silicon</title>
                <style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0;background:#0e0e11;color:#f5f5f7}
                .card{padding:32px 40px;border-radius:20px;background:rgba(255,255,255,0.06);border:1px solid rgba(255,255,255,0.12);text-align:center}
                h2{margin:0 0 8px;font-weight:600}p{margin:0;color:rgba(245,245,247,0.68);font-size:14px}</style></head>
                <body><div class="card"><h2>Connected to Silicon</h2><p>You can close this tab and return to Silicon.</p></div></body></html>
                """
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })

                let result = OAuthCallbackResult(code: code, state: state, clientID: clientID, errorDescription: error)
                let pending = self.lock.withLock { cont -> CheckedContinuation<OAuthCallbackResult, Error>? in
                    let c = cont
                    cont = nil
                    if c == nil { self.bufferedResult = result }
                    return c
                }
                pending?.resume(returning: result)
            } else {
                let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(notFound.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }
}
