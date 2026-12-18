//
//  GlobalHotKeyService.swift
//  agent
//

import Carbon.HIToolbox
import Foundation

/// Registers a sandbox-safe system-wide global hotkey (`⌥Space`) via `Carbon.HIToolbox`
/// (`RegisterEventHotKey`) — works inside macOS App Sandbox with zero Accessibility permissions.
final class GlobalHotKeyService {
    static let shared = GlobalHotKeyService()
    static let enabledStorageKey = "globalQuickAskHotKeyEnabled"

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (@MainActor () -> Void)?

    private static let hotKeySignature: OSType = 0x41474E54 // "AGNT"
    private static let hotKeyID: UInt32 = 1

    private init() {}

    var isEnabled: Bool {
        if UserDefaults.standard.object(forKey: Self.enabledStorageKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: Self.enabledStorageKey)
    }

    func configure(onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
        if isEnabled {
            registerOptionSpace()
        }
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledStorageKey)
        if enabled {
            registerOptionSpace()
        } else {
            unregister()
        }
    }

    func registerOptionSpace() {
        unregister()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let userData, let eventRef else { return noErr }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr,
                      hotKeyID.signature == GlobalHotKeyService.hotKeySignature,
                      hotKeyID.id == GlobalHotKeyService.hotKeyID else {
                    return noErr
                }
                let service = Unmanaged<GlobalHotKeyService>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    service.handleHotKeyPressed()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )

        guard status == noErr else { return }

        let hkID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyID)
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            hkID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    private func handleHotKeyPressed() {
        onTrigger?()
    }
}
