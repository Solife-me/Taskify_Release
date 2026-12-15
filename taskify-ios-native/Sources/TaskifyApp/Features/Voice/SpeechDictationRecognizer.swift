import AVFoundation
import Foundation
import Speech
import os
import TaskifyCore

/// Live speech-to-text for the voice dictation sheet, standing in for the PWA's Web Speech API
/// (`useVoiceSession.ts`'s `createSpeechRecognition`). Same shape of output -- a stream of final
/// segments plus a continuously-revised interim tail -- so the session logic in `VoiceSessionState`
/// is driven identically on both platforms.
///
/// Prefers on-device recognition where the device supports it, so the audio itself never leaves the
/// phone. Only the resulting text is sent anywhere, and only once the user stops speaking.
@Observable
@MainActor
final class SpeechDictationRecognizer {
    enum Availability: Equatable {
        case unknown
        case ready
        case denied(String)
        case unsupported(String)
    }

    private(set) var availability: Availability = .unknown
    private(set) var isListening = false
    private(set) var isFinishing = false
    var onStop: (() -> Void)?
    /// Text the recognizer has settled on, emitted segment by segment.
    var onCommit: ((String) -> Void)?
    /// The current best guess for speech still in progress; replaced wholesale as it firms up.
    var onInterim: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let audioEngine = AVAudioEngine()
    // The tap stays installed across recognition tasks. Only the current request gets audio.
    private let activeRequest = OSAllocatedUnfairLock<SFSpeechAudioBufferRecognitionRequest?>(initialState: nil)
    private var generation = 0
    private var tapInstalled = false
    private var emptyRestarts = 0
    private var flushTimeout: Task<Void, Never>?
    private var task: SFSpeechRecognitionTask?
    /// Keeps already-recognized time ranges when Speech returns only the words after a pause.
    private var transcriptAccumulator = SpeechTranscriptAccumulator()

    var isAvailable: Bool { availability == .ready }

    /// Asks for microphone and speech-recognition access. Both are required: speech recognition
    /// authorization alone still can't capture audio.
    func requestAuthorization() async {
        guard recognizer != nil else {
            availability = .unsupported("Speech recognition isn't available for English on this device.")
            return
        }

        let speechStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard speechStatus == .authorized else {
            availability = .denied("Taskify needs Speech Recognition access to turn what you say into tasks. You can enable it in Settings.")
            return
        }

        let micGranted = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
        guard micGranted else {
            availability = .denied("Taskify needs Microphone access to hear you. You can enable it in Settings.")
            return
        }

        availability = .ready
    }

    func start() {
        guard !isListening, let recognizer, recognizer.isAvailable else {
            if recognizer?.isAvailable == false {
                onError?("Speech recognition is temporarily unavailable. Try again in a moment.")
            }
            return
        }

        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

            let inputNode = audioEngine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw CocoaError(.featureUnsupported)
            }
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [activeRequest] buffer, _ in
                activeRequest.withLock { $0?.append(buffer) }
            }
            tapInstalled = true
            emptyRestarts = 0
            beginSegment(recognizer)
            audioEngine.prepare()
            try audioEngine.start()
            isListening = true
        } catch {
            cancel()
            onError?("Couldn't start recording. Make sure nothing else is using the microphone.")
        }
    }

    private func beginSegment(_ recognizer: SFSpeechRecognizer) {
        generation += 1
        let current = generation
        transcriptAccumulator.reset()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        activeRequest.withLock { $0 = request }
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.generation == current, self.isListening else { return }
                if let result {
                    let text = self.accumulate(result)
                    self.onInterim?(text)
                }
                guard error != nil || result?.isFinal == true else { return }
                if self.isFinishing {
                    self.completeStop()
                    return
                }

                // An automatic final result (pause or time limit) only ends this segment.
                // Preserve the last partial even if the task ended with an error.
                let text = self.transcriptAccumulator.transcript
                self.emptyRestarts = text.isEmpty ? self.emptyRestarts + 1 : 0
                if !text.isEmpty { self.onCommit?(text) }
                guard self.emptyRestarts <= 2, self.audioEngine.isRunning,
                      let recognizer = self.recognizer, recognizer.isAvailable else {
                    self.cancel()
                    self.onError?("Speech recognition stopped. You can continue recording or process the text so far.")
                    return
                }
                self.beginSegment(recognizer)
            }
        }
    }

    func stop() {
        guard isListening, !isFinishing else { return }
        isFinishing = true
        stopMicrophone()
        // Wait for the final result before extraction. Some recognizers never send one.
        flushTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.completeStop()
        }
    }

    private func completeStop() {
        guard isFinishing else { return }
        let text = transcriptAccumulator.transcript
        if !text.isEmpty { onCommit?(text) }
        cancel()
        onStop?()
    }

    func cancel() {
        generation += 1
        flushTimeout?.cancel()
        flushTimeout = nil
        if tapInstalled { stopMicrophone() }
        task?.cancel()
        task = nil
        isListening = false
        isFinishing = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func stopMicrophone() {
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
        let request = activeRequest.withLock { request in
            defer { request = nil }
            return request
        }
        request?.endAudio()
    }

    private func accumulate(_ result: SFSpeechRecognitionResult) -> String {
        let transcription = result.bestTranscription
        return transcriptAccumulator.update(
            segments: transcription.segments.map {
                SpeechTranscriptSegment(text: $0.substring, timestamp: $0.timestamp, duration: $0.duration)
            },
            fallbackText: transcription.formattedString
        )
    }
}
