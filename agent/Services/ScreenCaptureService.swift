//
//  ScreenCaptureService.swift
//  agent
//

import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Native macOS 27 ScreenCaptureKit window & display capture service using Apple's official
/// `SCContentSharingPicker` + `SCScreenshotManager.captureScreenshot(contentFilter:configuration:)`
/// (zero deprecated `CGWindowListCreateImage` APIs, zero MainActor image-encoding stalls).
@MainActor
final class ScreenCaptureService: NSObject, SCContentSharingPickerObserver {
    static let shared = ScreenCaptureService()

    enum CaptureStyle: Sendable {
        case window
        case display

        var shareableStyle: SCShareableContentStyle {
            switch self {
            case .window: return .window
            case .display: return .display
            }
        }

        var defaultFilename: String {
            let stamp = Int(Date().timeIntervalSince1970)
            switch self {
            case .window: return "Window Capture \(stamp).jpg"
            case .display: return "Display Capture \(stamp).jpg"
            }
        }
    }

    enum CaptureError: LocalizedError {
        case unavailable
        case alreadyPresenting
        case cancelled
        case noImageProduced
        case encodingFailed

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return "Screen capture is unavailable on this Mac."
            case .alreadyPresenting:
                return "A screen capture picker is already open."
            case .cancelled:
                return "Screen capture cancelled."
            case .noImageProduced:
                return "ScreenCaptureKit returned no image for the selected content."
            case .encodingFailed:
                return "Failed to encode captured screenshot."
            }
        }
    }

    private var activeContinuation: CheckedContinuation<SCContentFilter, any Error>?
    private var activeStyle: CaptureStyle = .window

    private override init() {
        super.init()
    }

    var isAvailable: Bool {
        SCContentSharingPicker.shared.isAvailable
    }

    /// Presents macOS's native system `SCContentSharingPicker`, captures a crisp SDR Retina
    /// screenshot via macOS 26+/27 `SCScreenshotManager.captureScreenshot`, and JPEG-encodes
    /// it off-MainActor into a ready-to-attach `DraftAttachment`.
    func captureAttachment(style: CaptureStyle) async throws -> DraftAttachment {
        guard SCContentSharingPicker.shared.isAvailable else {
            throw CaptureError.unavailable
        }
        guard activeContinuation == nil else {
            throw CaptureError.alreadyPresenting
        }

        activeStyle = style
        let filter = try await presentSystemPicker(style: style)

        let config = SCScreenshotConfiguration()
        config.showsCursor = false
        config.ignoreShadows = (style == .window)
        config.includeChildWindows = true
        config.dynamicRange = .sdr
        config.displayIntent = .canonical

        let output = try await SCScreenshotManager.captureScreenshot(
            contentFilter: filter,
            configuration: config
        )
        guard let cgImage = output.sdrImage else {
            throw CaptureError.noImageProduced
        }

        let filename = style.defaultFilename
        let draft: DraftAttachment? = await CodingWorkspaceEngine.runOffCooperativePool {
            guard let jpeg = ImageAttachmentCodec.encodeJPEG(cgImage) else { return nil }
            return ImageAttachmentCodec.makeDraftAttachment(from: jpeg, filename: filename)
        }
        guard let draft else {
            throw CaptureError.encodingFailed
        }
        return draft
    }

    private func presentSystemPicker(style: CaptureStyle) async throws -> SCContentFilter {
        try await withCheckedThrowingContinuation { continuation in
            self.activeContinuation = continuation
            let picker = SCContentSharingPicker.shared
            var config = picker.defaultConfiguration
            config.allowedPickerModes = style == .window ? [.singleWindow] : [.singleDisplay]
            config.allowsChangingSelectedContent = false
            picker.defaultConfiguration = config
            picker.maximumStreamCount = 1
            picker.add(self)
            picker.isActive = true
            picker.present(using: style.shareableStyle)
        }
    }

    private func finishPicker(with result: Result<SCContentFilter, any Error>) {
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
        guard let cont = activeContinuation else { return }
        activeContinuation = nil
        cont.resume(with: result)
    }

    // MARK: - SCContentSharingPickerObserver

    nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker,
        didUpdateWith filter: SCContentFilter,
        for stream: SCStream?
    ) {
        Task { @MainActor [weak self] in
            self?.finishPicker(with: .success(filter))
        }
    }

    nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker,
        didCancelFor stream: SCStream?
    ) {
        Task { @MainActor [weak self] in
            self?.finishPicker(with: .failure(CaptureError.cancelled))
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor [weak self] in
            self?.finishPicker(with: .failure(error))
        }
    }
}
