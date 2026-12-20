//
//  VoiceInputService.swift
//  agent
//

import AVFAudio
import AVFoundation
import Foundation
import Observation
import Speech

/// Native macOS 27 on-device voice dictation powered by `SpeechAnalyzer`, `SpeechTranscriber`,
/// and `AnalyzerInputConverter`.
@Observable
final class VoiceInputService {
    enum State: Equatable {
        case idle
        case preparing(String)
        case recording
        case error(String)

        var isRecording: Bool {
            if case .recording = self { return true }
            return false
        }

        var isBusy: Bool {
            switch self {
            case .preparing, .recording: return true
            case .idle, .error: return false
            }
        }
    }

    var state: State = .idle

    private var capturePipeline: AudioCapturePipeline?
    private var analyzer: SpeechAnalyzer?
    private var resultsTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?

    private var prefixText: String = ""
    private var finalizedText: String = ""
    private var volatileText: String = ""
    private var onTextUpdate: ((String) -> Void)?

    func toggle(existingText: String, onTextUpdate: @escaping (String) -> Void) {
        if state.isBusy {
            stop()
        } else {
            start(existingText: existingText, onTextUpdate: onTextUpdate)
        }
    }

    func start(existingText: String, onTextUpdate: @escaping (String) -> Void) {
        stop()

        self.prefixText = existingText
        self.finalizedText = ""
        self.volatileText = ""
        self.onTextUpdate = onTextUpdate
        self.state = .preparing("Preparing microphone…")

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let granted = await self.requestMicrophonePermission()
                guard !Task.isCancelled else { return }
                guard granted else {
                    self.state = .error("Microphone permission denied")
                    return
                }

                let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)
                    ?? Locale(identifier: "en-US")
                let transcriber = SpeechTranscriber(
                    locale: locale,
                    preset: .progressiveTranscription
                )

                try await self.ensureSpeechAssetsInstalled(for: transcriber, locale: locale)
                guard !Task.isCancelled else { return }

                let converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
                guard !Task.isCancelled else { return }

                let (inputStream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
                let analyzer = SpeechAnalyzer(modules: [transcriber])
                self.analyzer = analyzer

                let pipeline = AudioCapturePipeline(
                    converter: converter,
                    continuation: continuation
                )
                try pipeline.start()
                self.capturePipeline = pipeline

                self.state = .recording

                self.resultsTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        for try await result in transcriber.results {
                            let fragment = String(result.text.characters)
                            if result.isFinal {
                                self.finalizedText = Self.appendSegment(self.finalizedText, fragment)
                                self.volatileText = ""
                            } else {
                                self.volatileText = fragment
                            }
                            self.emitCombinedText()
                        }
                    } catch is CancellationError {
                        // Normal cancellation on stop
                    } catch {
                        if self.state.isRecording {
                            self.state = .error(error.localizedDescription)
                        }
                    }
                }

                try await analyzer.start(inputSequence: inputStream)
            } catch is CancellationError {
                self.cleanup()
            } catch {
                self.cleanup()
                self.state = .error(error.localizedDescription)
            }
        }
    }

    func stop() {
        startTask?.cancel()
        startTask = nil
        onTextUpdate = nil

        let activePipeline = capturePipeline
        capturePipeline = nil
        activePipeline?.stop()

        let activeAnalyzer = analyzer
        analyzer = nil

        let activeResults = resultsTask
        resultsTask = nil

        if activeAnalyzer != nil {
            Task {
                try? await activeAnalyzer?.finalizeAndFinishThroughEndOfInput()
                activeResults?.cancel()
            }
        } else {
            activeResults?.cancel()
        }

        if case .error = state {
            // Keep brief error state visible until next action
        } else {
            state = .idle
        }
    }

    private func cleanup() {
        onTextUpdate = nil
        capturePipeline?.stop()
        capturePipeline = nil
        if let activeAnalyzer = analyzer {
            analyzer = nil
            Task { await activeAnalyzer.cancelAndFinishNow() }
        }
        resultsTask?.cancel()
        resultsTask = nil
    }

    private func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func ensureSpeechAssetsInstalled(
        for transcriber: SpeechTranscriber,
        locale: Locale
    ) async throws {
        let reserved = await AssetInventory.reservedLocales
        if !reserved.contains(locale) {
            _ = try? await AssetInventory.reserve(locale: locale)
        }

        let status = await AssetInventory.status(forModules: [transcriber])
        if status == .installed { return }

        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            state = .preparing("Downloading speech model…")
            try await request.downloadAndInstall()
        }
    }

    private func emitCombinedText() {
        let spoken = Self.appendSegment(finalizedText, volatileText)
        let trimmedPrefix = prefixText.trimmingCharacters(in: .whitespacesAndNewlines)
        let combined: String
        if trimmedPrefix.isEmpty {
            combined = spoken
        } else if spoken.isEmpty {
            combined = prefixText
        } else if prefixText.hasSuffix(" ") || prefixText.hasSuffix("\n") {
            combined = prefixText + spoken
        } else {
            combined = prefixText + " " + spoken
        }
        onTextUpdate?(combined)
    }

    private static func appendSegment(_ base: String, _ addition: String) -> String {
        let cleanAdd = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAdd.isEmpty else { return base }
        let cleanBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBase.isEmpty else { return cleanAdd }
        return cleanBase + " " + cleanAdd
    }
}

/// Runs `AVAudioEngine` tap and macOS 27 `AnalyzerInputConverter` completely off `@MainActor`.
private nonisolated final class AudioCapturePipeline: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let converter: AnalyzerInputConverter
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private var isRunning: Bool = false

    init(
        converter: AnalyzerInputConverter,
        continuation: AsyncStream<AnalyzerInput>.Continuation
    ) {
        self.converter = converter
        self.continuation = continuation
    }

    func start() throws {
        let inputNode = engine.inputNode
        let hardwareFormat = inputNode.outputFormat(forBus: 0)
        guard hardwareFormat.channelCount > 0, hardwareFormat.sampleRate > 0 else {
            throw NSError(
                domain: "AgentVoiceInput",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone input device found."]
            )
        }

        let converter = self.converter
        let continuation = self.continuation

        try inputNode.installAudioTap(
            onBus: 0,
            bufferSize: 4096,
            format: hardwareFormat
        ) { readOnlyBuffer, time in
            readOnlyBuffer.withUnsafeAudioBufferList { bufferListPtr in
                guard let pcmBuffer = AVAudioPCMBuffer(
                    pcmFormat: readOnlyBuffer.format,
                    bufferListNoCopy: bufferListPtr,
                    deallocator: nil
                ) else { return }
                pcmBuffer.frameLength = AVAudioFrameCount(readOnlyBuffer.frameLength)
                if let inputs = try? converter.convert(pcmBuffer, at: time) {
                    for input in inputs {
                        continuation.yield(input)
                    }
                }
            }
        }

        engine.prepare()
        try engine.start()
        isRunning = true
    }

    func stop() {
        guard isRunning else {
            continuation.finish()
            return
        }
        isRunning = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let flushed = try? converter.flush() {
            for input in flushed {
                continuation.yield(input)
            }
        }
        continuation.finish()
    }
}
