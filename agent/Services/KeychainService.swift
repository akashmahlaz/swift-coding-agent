//
//  KeychainService.swift
//  agent
//

import CryptoKit
import Foundation
import os
import Security

/// Zero-prompt credential store for macOS 27:
/// 1. Uses Apple's modern Data Protection Keychain (`kSecUseDataProtectionKeychain: true`)
///    whenever the app is signed with a Team / Keychain Access Group entitlement.
/// 2. Automatically falls back to an AES-256-GCM encrypted vault inside the App Sandbox
///    container (`0600` owner-only permissions) during ad-hoc ("Sign to Run Locally") Xcode builds
///    where Data Protection Keychain returns `errSecMissingEntitlement` (-34018) — avoiding the
///    legacy file-based `login` keychain that triggers repeated password prompts on every rebuild.
/// 3. Keeps a thread-safe in-memory cache so SwiftUI views and model requests never stall on IPC.
nonisolated enum KeychainService {
    private static let service = "akash.silicon.providers"

    private struct CacheState: Sendable {
        var loadedVault: Bool = false
        var useSandboxVault: Bool = false
        var cache: [String: String] = [:]
        var missingAccounts: Set<String> = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: CacheState())

    // MARK: - Public API

    @discardableResult
    static func save(apiKey: String, for account: String) -> Bool {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return delete(for: account)
        }

        // 1. Try Apple's modern Data Protection Keychain (never triggers legacy login prompts)
        let dpStatus = saveToDataProtectionKeychain(data: data, account: account)
        if dpStatus == errSecSuccess {
            state.withLock { s in
                s.useSandboxVault = false
                s.cache[account] = trimmed
                s.missingAccounts.remove(account)
            }
            return true
        }

        // 2. If ad-hoc signed (-34018 errSecMissingEntitlement), store in AES-256-GCM sandbox vault
        if dpStatus == errSecMissingEntitlement {
            let saved = saveToSandboxVault(apiKey: trimmed, account: account)
            if saved {
                state.withLock { s in
                    s.useSandboxVault = true
                    s.loadedVault = true
                    s.cache[account] = trimmed
                    s.missingAccounts.remove(account)
                }
            }
            return saved
        }

        return false
    }

    static func read(for account: String) -> String? {
        // Fast O(1) in-memory cache hit
        let cached: (hit: Bool, value: String?, usingVault: Bool) = state.withLock { s in
            if let existing = s.cache[account] {
                return (true, existing, s.useSandboxVault)
            }
            if s.missingAccounts.contains(account) {
                return (true, nil, s.useSandboxVault)
            }
            return (false, nil, s.useSandboxVault)
        }
        if cached.hit {
            return cached.value
        }

        // 1. Try Apple's modern Data Protection Keychain first (if not already known to be ad-hoc)
        if !cached.usingVault {
            let (status, value) = readFromDataProtectionKeychain(account: account)
            if status == errSecSuccess, let value {
                state.withLock { s in
                    s.cache[account] = value
                    s.missingAccounts.remove(account)
                }
                return value
            }
            if status == errSecItemNotFound {
                // Also check sandbox vault in case user previously saved in ad-hoc mode
                if let vaultValue = readFromSandboxVault(account: account) {
                    state.withLock { s in
                        s.cache[account] = vaultValue
                        s.missingAccounts.remove(account)
                    }
                    return vaultValue
                }
                state.withLock { s in
                    _ = s.missingAccounts.insert(account)
                }
                return nil
            }
            if status == errSecMissingEntitlement {
                state.withLock { $0.useSandboxVault = true }
            }
        }

        // 2. Read from AES-256-GCM App Sandbox vault (zero password prompts)
        if let vaultValue = readFromSandboxVault(account: account) {
            state.withLock { s in
                s.cache[account] = vaultValue
                s.missingAccounts.remove(account)
            }
            return vaultValue
        }

        state.withLock { s in
            _ = s.missingAccounts.insert(account)
        }
        return nil
    }

    @discardableResult
    static func delete(for account: String) -> Bool {
        _ = deleteFromDataProtectionKeychain(account: account)
        _ = deleteFromSandboxVault(account: account)
        state.withLock { s in
            s.cache.removeValue(forKey: account)
            s.missingAccounts.insert(account)
        }
        return true
    }

    static func hasKey(for account: String) -> Bool {
        guard let value = read(for: account) else { return false }
        return !value.isEmpty
    }

    // MARK: - Apple Modern Data Protection Keychain

    private static func saveToDataProtectionKeychain(data: Data, account: String) -> OSStatus {
        _ = deleteFromDataProtectionKeychain(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecUseDataProtectionKeychain as String: true
        ]
        return SecItemAdd(query as CFDictionary, nil)
    }

    private static func readFromDataProtectionKeychain(account: String) -> (OSStatus, String?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return (status, nil)
        }
        return (errSecSuccess, value)
    }

    private static func deleteFromDataProtectionKeychain(account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        return SecItemDelete(query as CFDictionary)
    }

    // MARK: - AES-256-GCM App Sandbox Vault (Fallback for Ad-Hoc Dev Builds)

    private static var vaultDirectoryURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent("akash.silicon", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static var vaultFileURL: URL? {
        vaultDirectoryURL?.appendingPathComponent("credentials.vault")
    }

    private static var vaultKeyURL: URL? {
        vaultDirectoryURL?.appendingPathComponent(".vaultkey")
    }

    private static func loadOrCreateSymmetricKey() -> SymmetricKey? {
        guard let keyURL = vaultKeyURL else { return nil }
        if let existingData = try? Data(contentsOf: keyURL), existingData.count == 32 {
            return SymmetricKey(data: existingData)
        }
        let newKey = SymmetricKey(size: .bits256)
        let raw = newKey.withUnsafeBytes { Data($0) }
        do {
            try raw.write(to: keyURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            return newKey
        } catch {
            return nil
        }
    }

    private static func loadAllFromSandboxVault() -> [String: String] {
        guard let fileURL = vaultFileURL,
              let sealedData = try? Data(contentsOf: fileURL),
              let key = loadOrCreateSymmetricKey(),
              let sealedBox = try? AES.GCM.SealedBox(combined: sealedData),
              let plaintext = try? AES.GCM.open(sealedBox, using: key),
              let dict = try? JSONDecoder().decode([String: String].self, from: plaintext) else {
            return [:]
        }
        return dict
    }

    private static func persistAllToSandboxVault(_ dict: [String: String]) -> Bool {
        guard let fileURL = vaultFileURL,
              let key = loadOrCreateSymmetricKey(),
              let plaintext = try? JSONEncoder().encode(dict),
              let sealedBox = try? AES.GCM.seal(plaintext, using: key),
              let combined = sealedBox.combined else {
            return false
        }
        do {
            try combined.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            return false
        }
    }

    private static func readFromSandboxVault(account: String) -> String? {
        let all = loadAllFromSandboxVault()
        state.withLock { s in
            s.loadedVault = true
            for (k, v) in all {
                s.cache[k] = v
                s.missingAccounts.remove(k)
            }
        }
        return all[account]
    }

    private static func saveToSandboxVault(apiKey: String, account: String) -> Bool {
        var all = loadAllFromSandboxVault()
        all[account] = apiKey
        return persistAllToSandboxVault(all)
    }

    private static func deleteFromSandboxVault(account: String) -> Bool {
        var all = loadAllFromSandboxVault()
        guard all.removeValue(forKey: account) != nil else { return true }
        return persistAllToSandboxVault(all)
    }
}
