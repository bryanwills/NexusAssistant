import AVFoundation
import Observation
import os
import Speech

/// Continuous speech-to-text with silence-based utterance segmentation.
///
/// Voice mode pauses recognition while Nexus speaks and resumes it after. Playing a reply can
/// stop the audio engine (an audio route or configuration change, which AVSpeechSynthesizer is
/// known to trigger) or leave the session in a playback-only state. If nothing restarts the mic,
/// the first answer works and every follow-up is never heard. So `resume()` re-arms the session
/// and engine, stale recognition callbacks are ignored, and a watchdog restarts the engine if
/// audio stops arriving while we are supposed to be listening.
@Observable
final class SpeechRecognizer {
    var transcript = ""
    var isListening = false
    /// Normalized RMS level in 0…1 for UI visualization.
    var audioLevel: Float = 0
    var error: String?

    @ObservationIgnored private let recognizer: SFSpeechRecognizer?
    @ObservationIgnored private let audioEngine = AVAudioEngine()
    @ObservationIgnored private nonisolated let requestBox = OSAllocatedUnfairLock<SFSpeechAudioBufferRecognitionRequest?>(uncheckedState: nil)
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var onUtterance: ((String) -> Void)?
    @ObservationIgnored private var isPaused = false
    @ObservationIgnored private var silenceTask: Task<Void, Never>?
    @ObservationIgnored private var committed = ""
    @ObservationIgnored private var partial = ""
    @ObservationIgnored private var delivered = false
    @ObservationIgnored private var awaitingResume = false
    @ObservationIgnored private var lastHeard = Date.distantPast
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    /// Bumped whenever the current recognition request is replaced or abandoned, so late
    /// callbacks from a cancelled request can't inject old words or trigger extra restarts.
    @ObservationIgnored private var requestGeneration = 0
    /// Set when the audio route or engine configuration changed; the engine is rebuilt on next use.
    @ObservationIgnored private var engineNeedsRestart = false
    @ObservationIgnored private var lastEngineStart = Date.distantPast
    @ObservationIgnored private var sessionObservers: [NSObjectProtocol] = []
    /// When the mic tap last delivered audio. Written on the audio thread.
    @ObservationIgnored private nonisolated let lastBufferAt = OSAllocatedUnfairLock<Date>(initialState: .distantPast)

    /// How long the tap may go without delivering audio before the engine is restarted.
    private static let audioStallTimeout: TimeInterval = 2.0

    init(locale: Locale = .current) {
        recognizer = SFSpeechRecognizer(locale: locale)
    }

    static func requestAuthorization() async -> Bool {
        let speechOK: Bool = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
        guard speechOK else { return false }
        return await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    func start(onUtterance: @escaping (String) -> Void) throws {
        guard let recognizer, recognizer.isAvailable else {
            throw SpeechRecognizerError.unavailable
        }
        stop()
        self.onUtterance = onUtterance
        try configureSession()
        try startEngine()
        observeAudioSession()
        isListening = true
        beginRecognitionRequest()
        error = nil
    }

    func pause() {
        isPaused = true
        awaitingResume = true
        requestGeneration += 1
        silenceTask?.cancel()
        silenceTask = nil
        restartTask?.cancel()
        restartTask = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        endActiveRequest()
        audioLevel = 0
    }

    func resume() {
        guard isListening else { return }
        isPaused = false
        awaitingResume = false
        committed = ""
        partial = ""
        transcript = ""
        lastHeard = Date()
        // Re-arm the mic: speaking the reply may have stopped the engine or changed the session.
        ensureAudioRunning()
        beginRecognitionRequest()
    }

    func stop() {
        requestGeneration += 1
        removeSessionObservers()
        silenceTask?.cancel()
        silenceTask = nil
        restartTask?.cancel()
        restartTask = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        endActiveRequest()
        if audioEngine.isRunning {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        isListening = false
        isPaused = false
        awaitingResume = false
        onUtterance = nil
        audioLevel = 0
    }

    // MARK: - Audio session & engine

    private func configureSession() throws {
        engineNeedsRestart = false
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetoothHFP, .duckOthers]
        )
        try session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private func startEngine() throws {
        lastEngineStart = Date()
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        let input = audioEngine.inputNode
        input.removeTap(onBus: 0)
        // Read the format fresh each time: it changes when the route does (speaker, AirPods, car).
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw SpeechRecognizerError.noInput
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.makeTap(for: self))
        audioEngine.prepare()
        try audioEngine.start()
        engineNeedsRestart = false
        lastBufferAt.withLock { $0 = Date() }
    }

    /// Makes sure the session is in record mode and the engine is running with a live tap.
    private func ensureAudioRunning() {
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playAndRecord || session.mode != .voiceChat {
                try configureSession()
                engineNeedsRestart = true
            } else {
                try session.setActive(true, options: .notifyOthersOnDeactivation)
            }
            if engineNeedsRestart || !audioEngine.isRunning {
                try startEngine()
            }
        } catch {
            self.error = "Couldn't restart the microphone: \(error.localizedDescription)"
        }
    }

    /// Rebuilds the engine after it stalled, keeping whatever was already heard.
    private func restartEngineAfterStall() {
        // Don't thrash: give a fresh start a moment to deliver audio.
        guard Date().timeIntervalSince(lastEngineStart) > Self.audioStallTimeout else { return }
        engineNeedsRestart = true
        ensureAudioRunning()
        // A request that never got audio may be stuck; start a clean one if nothing was heard yet.
        if Self.join(committed, partial).isEmpty, !isPaused {
            beginRecognitionRequest()
        }
    }

    // MARK: - Session notifications

    private func observeAudioSession() {
        removeSessionObservers()
        let center = NotificationCenter.default

        sessionObservers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAudioConfigurationChange() }
        })

        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Route changes are frequent and usually harmless; just rebuild on the next resume.
            MainActor.assumeIsolated { self?.markEngineStale() }
        })

        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleAudioConfigurationChange() }
        })

        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let ended = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .ended
            MainActor.assumeIsolated { self?.handleInterruption(ended: ended) }
        })
    }

    private func removeSessionObservers() {
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        sessionObservers.removeAll()
    }

    private func markEngineStale() {
        guard isListening else { return }
        engineNeedsRestart = true
    }

    private func handleAudioConfigurationChange() {
        guard isListening else { return }
        engineNeedsRestart = true
        // While paused (Nexus is speaking) the rebuild waits for resume(), so the reply isn't cut off.
        // Right after a start, leave it to the stall watchdog so a noisy route can't cause a restart loop.
        if !isPaused, Date().timeIntervalSince(lastEngineStart) > 1 {
            ensureAudioRunning()
        }
    }

    private func handleInterruption(ended: Bool) {
        guard isListening else { return }
        engineNeedsRestart = true
        if ended, !isPaused {
            ensureAudioRunning()
            beginRecognitionRequest()
        }
    }

    // MARK: - Recognition lifecycle

    private func beginRecognitionRequest() {
        guard let recognizer, !isPaused else { return }
        requestGeneration += 1
        let generation = requestGeneration
        recognitionTask?.cancel()
        recognitionTask = nil
        endActiveRequest()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        let old = requestBox.withLockUnchecked { stored in
            let previous = stored
            stored = request
            return previous
        }
        old?.endAudio()
        delivered = false
        lastHeard = Date()

        recognitionTask = recognizer.recognitionTask(
            with: request,
            resultHandler: Self.makeResultHandler(for: self, generation: generation)
        )
        scheduleSilenceWatch()
    }

    private func handleRecognition(result: SFSpeechRecognitionResult?, error: Error?, generation: Int) {
        // Ignore callbacks from a request we already replaced or abandoned (e.g. the one cancelled
        // when the last utterance was delivered). Without this, its late final result could resend
        // the previous question or kick off a restart that kills the fresh request.
        guard generation == requestGeneration else { return }
        if let result {
            let text = result.bestTranscription.formattedString
            if result.isFinal {
                mergeCommitted(text)
                partial = ""
            } else {
                partial = text
            }
            transcript = Self.join(committed, partial)
            if !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lastHeard = Date()
            }
            if result.isFinal {
                tryFinalizeUtterance()
            }
        }

        if let error {
            let ns = error as NSError
            let benign = ns.domain == "kAFAssistantErrorDomain" && (ns.code == 216 || ns.code == 1110)
            if !benign, !delivered {
                self.error = error.localizedDescription
            }
        }

        let taskEnded = result?.isFinal == true || error != nil
        if taskEnded, !partial.isEmpty {
            // Keep words heard so far when a request ends mid-utterance (e.g. the recognizer's time limit).
            mergeCommitted(partial)
            partial = ""
        }
        if taskEnded, isListening, !isPaused, !awaitingResume {
            scheduleRecognitionRestart()
        }
    }

    private func scheduleRecognitionRestart() {
        restartTask?.cancel()
        restartTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, isListening, !isPaused else { return }
            beginRecognitionRequest()
        }
    }

    private func scheduleSilenceWatch() {
        silenceTask?.cancel()
        silenceTask = Task { @MainActor in
            while !Task.isCancelled, isListening, !isPaused {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, isListening, !isPaused else { break }
                let sinceAudio = Date().timeIntervalSince(lastBufferAt.withLock { $0 })
                if sinceAudio > Self.audioStallTimeout {
                    restartEngineAfterStall()
                }
                let quiet = Date().timeIntervalSince(lastHeard)
                let timeout = AppSettings.shared.silenceTimeout
                if quiet >= timeout {
                    tryFinalizeUtterance()
                }
            }
        }
    }

    private func tryFinalizeUtterance() {
        let finalText = Self.join(committed, partial)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finalText.isEmpty, !delivered, !isPaused else { return }
        delivered = true
        awaitingResume = true
        requestGeneration += 1
        silenceTask?.cancel()
        recognitionTask?.cancel()
        recognitionTask = nil
        endActiveRequest()
        onUtterance?(finalText)
        committed = ""
        partial = ""
        transcript = ""
        delivered = false
    }

    private func mergeCommitted(_ text: String) {
        let merged = Self.join(committed, text)
        committed = merged
    }

    private func endActiveRequest() {
        let old = requestBox.withLockUnchecked { stored in
            let previous = stored
            stored = nil
            return previous
        }
        old?.endAudio()
    }

    // MARK: - Off-main callbacks

    // These run on audio / recognition threads, so they must not inherit the class's MainActor isolation.

    nonisolated private static func makeTap(for owner: SpeechRecognizer) -> AVAudioNodeTapBlock {
        { [weak owner] buffer, _ in
            guard let owner else { return }
            owner.lastBufferAt.withLock { $0 = Date() }
            owner.requestBox.withLockUnchecked { $0?.append(buffer) }
            let level = rmsLevel(buffer)
            Task { @MainActor in owner.audioLevel = level }
        }
    }

    nonisolated private static func makeResultHandler(
        for owner: SpeechRecognizer,
        generation: Int
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { [weak owner] result, error in
            guard let owner else { return }
            nonisolated(unsafe) let result = result
            Task { @MainActor in owner.handleRecognition(result: result, error: error, generation: generation) }
        }
    }

    // MARK: - Helpers

    private static func join(_ a: String, _ b: String) -> String {
        let lhs = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = b.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (lhs.isEmpty, rhs.isEmpty) {
        case (true, true): return ""
        case (true, false): return rhs
        case (false, true): return lhs
        case (false, false): return "\(lhs) \(rhs)"
        }
    }

    nonisolated private static func rmsLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?.pointee else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count { sum += data[i] * data[i] }
        let rms = sqrt(sum / Float(count))
        return min(1, max(0, rms * 12))
    }
}

enum SpeechRecognizerError: LocalizedError {
    case unavailable
    case noInput

    var errorDescription: String? {
        switch self {
        case .unavailable: "Speech recognition is not available on this device."
        case .noInput: "No microphone input is available right now."
        }
    }
}