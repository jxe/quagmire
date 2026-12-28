import AVFoundation
import Foundation
import Observation
import OSLog
import Quagmire
import Speech

public enum VoiceRecordingState: Equatable, Sendable {
    case idle
    case recording
    case transcribing
}

@MainActor
protocol VoiceRecording: AnyObject {
    var state: VoiceRecordingState { get }
    var unexpectedStopHandler: ((String) -> Void)? { get set }
    var microphoneLostHandler: ((String) -> Void)? { get set }
    func start(recordingAt url: URL) async throws
    func startLiveTranscription(
        savingAudioTo audioURL: URL?,
        onDraft: @escaping @MainActor @Sendable (String) -> Void
    ) async throws
    func stopAndTranscribe() async throws -> String
    func transcribeSavedRecording(at url: URL) async throws -> String
    func cancel(discardingAudio: Bool)
    func cancelTranscription()
}

@MainActor
@Observable
public final class VoiceRecorder: VoiceRecording {
    public private(set) var state: VoiceRecordingState = .idle {
        didSet {
            if state == .recording {
                if recordingIdleTimerLease == nil {
                    recordingIdleTimerLease = RecordingIdleTimer.shared.acquire()
                }
            } else {
                recordingIdleTimerLease = nil
            }
        }
    }
    public var unexpectedStopHandler: ((String) -> Void)?
    /// Called when a live recording's microphone stops and cannot be
    /// restarted: an iPhone call or Siri, or no input device left. The
    /// recording is still `.recording`; what was heard before is kept and
    /// stopping transcribes it.
    public var microphoneLostHandler: ((String) -> Void)?

    private let logger: Logger?
    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var healthMonitor: Task<Void, Never>?
    private var activeAnalyzer: SpeechAnalyzer?
    private var activeResultTask: Task<String, Error>?
    private var liveCapture: LiveAudioCapture?
    private var liveConversionTask: Task<Void, Error>?
    private var transcriptionWasCancelled = false
    private var recordingIdleTimerLease: RecordingIdleTimer.Lease?

    public init(loggingSubsystem: String? = nil) {
        logger = loggingSubsystem.map { Logger(subsystem: $0, category: "voice") }
    }

    public func start(recordingAt url: URL) async throws {
        guard state == .idle else { return }
        try await requestPermissions()
        try activateAudioSession()

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]

        let recorder: AVAudioRecorder
        do {
            recorder = try AVAudioRecorder(url: url, settings: settings)
        } catch {
            logger?.error("audio recorder initialization failed: \(String(describing: error), privacy: .public)")
            throw VoiceRecorderError.recordingFailed(underlying: (error as NSError).localizedDescription)
        }
        guard recorder.prepareToRecord() else {
            logger?.error("audio recorder preparation failed")
            throw VoiceRecorderError.recordingFailed(underlying: "prepareToRecord failed")
        }
        guard recorder.record() else {
            logger?.error("audio recorder did not start")
            throw VoiceRecorderError.recordingFailed(underlying: "record() returned false")
        }

        self.recorder = recorder
        recordingURL = url
        state = .recording
        startHealthMonitor(for: recorder)
        logger?.log("recording started file=\(url.lastPathComponent, privacy: .public)")
    }

    /// Starts live transcription. With an `audioURL`, the audio the
    /// transcriber hears is also written there as AAC, so the caller can keep
    /// it; a failure to write never interrupts the transcription.
    public func startLiveTranscription(
        savingAudioTo audioURL: URL? = nil,
        onDraft: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        guard state == .idle else { return }
        try await requestPermissions()
        try activateAudioSession()
        transcriptionWasCancelled = false

        guard let locale = await DictationTranscriber.supportedLocale(
            equivalentTo: .autoupdatingCurrent
        ) else {
            throw VoiceRecorderError.unsupportedLocale
        }

        let transcriber = DictationTranscriber(locale: locale, preset: Self.livePreset)
        try await installAssetsIfNeeded(for: transcriber)
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber]
        ) else {
            throw VoiceRecorderError.transcriptionUnavailable
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        // Hints only: dictation must not fail for want of them.
        try? await analyzer.setContext(Self.dictationContext)
        try await analyzer.prepareToAnalyze(in: analyzerFormat)
        let capture = LiveAudioCapture()
        let (inputSequence, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
        let audioWriter = audioURL.flatMap { url in
            LiveAudioFileWriter(url: url, format: analyzerFormat, logger: logger)
        }

        let resultTask = Task<String, Error> { @MainActor in
            var finalized: [String] = []
            var volatile = ""
            for try await result in transcriber.results {
                // Final results carry word timing (volatile ones don't):
                // mark pauses around spoken list commands.
                let text = (result.isFinal ? Self.punctuatingPauses(in: result.text) : String(result.text.characters))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if result.isFinal {
                    if !text.isEmpty { finalized.append(text) }
                    volatile = ""
                } else {
                    volatile = text
                }
                onDraft(Self.joinTranscript(finalized: finalized, volatile: volatile))
            }
            return Self.joinTranscript(finalized: finalized, volatile: volatile)
        }

        let conversionTask = Task<Void, Error> {
            defer { inputContinuation.finish() }
            let deliver: (AVAudioPCMBuffer) -> Void = { buffer in
                audioWriter?.write(buffer)
                inputContinuation.yield(AnalyzerInput(buffer: buffer))
            }
            // The microphone's format changes when the input device does
            // (AirPods connecting, a new Mac input), so each format gets its
            // own converter.
            var converter: AVAudioConverter?
            for await transferableBuffer in capture.buffers {
                try Task.checkCancellation()
                let buffer = transferableBuffer.value
                if converter?.inputFormat != buffer.format {
                    // A drained converter, not a dropped one: deliver its
                    // buffered tail first.
                    if let converter { try Self.finishConversion(using: converter, onBuffer: deliver) }
                    guard let next = AVAudioConverter(from: buffer.format, to: analyzerFormat) else {
                        throw VoiceRecorderError.recordingFailed(underlying: "audio conversion unavailable")
                    }
                    converter = next
                }
                let converted = try Self.convert(buffer, to: analyzerFormat, using: converter!)
                if converted.frameLength > 0 { deliver(converted) }
            }
            // A drained microphone stream is not a drained sample-rate converter.
            // Deliver its buffered tail before ending the analyzer input.
            if let converter { try Self.finishConversion(using: converter, onBuffer: deliver) }
            audioWriter?.close()
        }

        capture.onMicrophoneLost = { [weak self] message in
            guard let self, self.state == .recording, self.liveCapture === capture else { return }
            self.logger?.error("live microphone lost: \(message, privacy: .public)")
            self.microphoneLostHandler?(message)
        }
        do {
            try await analyzer.start(inputSequence: inputSequence)
            try capture.start()
        } catch {
            conversionTask.cancel()
            resultTask.cancel()
            await analyzer.cancelAndFinishNow()
            capture.stop()
            deactivateAudioSession()
            throw error
        }

        activeAnalyzer = analyzer
        activeResultTask = resultTask
        liveCapture = capture
        liveConversionTask = conversionTask
        state = .recording
        logger?.log("ephemeral live transcription started")
    }

    public func stopAndTranscribe() async throws -> String {
        guard state == .recording else { return "" }
        if liveCapture != nil {
            return try await stopLiveAndTranscribe()
        }
        guard let url = recordingURL else { return "" }
        healthMonitor?.cancel()
        healthMonitor = nil
        state = .transcribing
        recorder?.stop()
        recorder = nil
        deactivateAudioSession()
        transcriptionWasCancelled = false
        defer {
            recordingURL = nil
            state = .idle
        }
        return try await transcribeAudio(at: url)
    }

    public func transcribeSavedRecording(at url: URL) async throws -> String {
        guard state == .idle else { return "" }
        state = .transcribing
        transcriptionWasCancelled = false
        defer { state = .idle }
        return try await transcribeAudio(at: url)
    }

    public func cancel(discardingAudio: Bool = true) {
        healthMonitor?.cancel()
        healthMonitor = nil
        recorder?.stop()
        recorder = nil
        liveCapture?.stop()
        liveCapture = nil
        liveConversionTask?.cancel()
        liveConversionTask = nil
        deactivateAudioSession()
        if discardingAudio, let recordingURL {
            try? FileManager.default.removeItem(at: recordingURL)
        }
        cancelTranscription()
        activeResultTask?.cancel()
        activeResultTask = nil
        if let activeAnalyzer {
            Task { await activeAnalyzer.cancelAndFinishNow() }
        }
        activeAnalyzer = nil
        recordingURL = nil
        state = .idle
    }

    public func cancelTranscription() {
        guard state == .transcribing else { return }
        transcriptionWasCancelled = true
        activeResultTask?.cancel()
        if let activeAnalyzer {
            Task { await activeAnalyzer.cancelAndFinishNow() }
        }
        state = .idle
    }

    private func startHealthMonitor(for recorder: AVAudioRecorder) {
        healthMonitor?.cancel()
        healthMonitor = Task { @MainActor [weak self, weak recorder] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.state == .recording else { return }
                guard recorder?.isRecording == true else {
                    self.handleUnexpectedStop()
                    return
                }
            }
        }
    }

    private func handleUnexpectedStop() {
        healthMonitor?.cancel()
        healthMonitor = nil
        recorder = nil
        deactivateAudioSession()
        recordingURL = nil
        state = .idle
        logger?.error("audio recorder stopped unexpectedly")
        unexpectedStopHandler?(
            "Recording stopped unexpectedly. Any audio captured before it stopped was preserved."
        )
    }

    #if os(iOS)
    /// Session (de)activation is a synchronous round trip to the media
    /// server, often tens of milliseconds or more. Deactivation runs here so
    /// stopping never stalls the main thread (and the UI animating the stop);
    /// activation drains the queue first, so a quick restart cannot be
    /// deactivated by a stale request.
    private static let audioSessionQueue = DispatchQueue(
        label: "QuagmireExtras.VoiceRecorder.audioSession",
        qos: .userInitiated
    )
    #endif

    private func deactivateAudioSession() {
        #if os(iOS)
        let logger = logger
        Self.audioSessionQueue.async {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                logger?.error("audio session deactivation failed: \(String(describing: error), privacy: .public)")
            }
        }
        #endif
    }

    private func activateAudioSession() throws {
        #if os(iOS)
        Self.audioSessionQueue.sync {}
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker])
            // iOS mutes haptics while recording by default; the pinch lock's
            // arming tap and the editor's other gesture haptics land mid-recording.
            try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try session.setActive(true, options: [])
        } catch {
            logger?.error("audio session activation failed: \(String(describing: error), privacy: .public)")
            throw VoiceRecorderError.recordingFailed(underlying: (error as NSError).localizedDescription)
        }
        #endif
    }

    private func stopLiveAndTranscribe() async throws -> String {
        guard let capture = liveCapture,
              let analyzer = activeAnalyzer,
              let resultTask = activeResultTask else {
            throw VoiceRecorderError.recordingFailed(underlying: "live transcription state was incomplete")
        }

        state = .transcribing
        capture.stop()
        liveCapture = nil
        deactivateAudioSession()
        defer {
            recordingURL = nil
            liveConversionTask = nil
            activeAnalyzer = nil
            activeResultTask = nil
            state = .idle
        }

        do {
            if let liveConversionTask {
                try await liveConversionTask.value
            }
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            let transcript = try await resultTask.value
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Cancelling ends the results early rather than failing them:
            // a canceled transcription must not deliver what it had so far.
            try checkForTranscriptionCancellation()
            guard capture.capturedFrames > 0 else {
                throw VoiceRecorderError.noAudioCaptured
            }
            guard !transcript.isEmpty else {
                throw VoiceRecorderError.noTranscribableSpeech
            }
            return transcript
        } catch {
            resultTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    /// Live drafts without frequent finalization. `.progressiveShortDictation`
    /// finalizes every few words, and each finalized piece was punctuated on
    /// its own, so sentences came out chopped ("We should. Go to the park.
    /// Tomorrow."). Finalizing less often lets punctuation see whole
    /// sentences; volatile results still keep the draft live.
    nonisolated static let livePreset = DictationTranscriber.Preset(
        contentHints: [],
        transcriptionOptions: [.punctuation],
        reportingOptions: [.volatileResults],
        attributeOptions: [.audioTimeRange]
    )

    /// A result's text with commas where the speaker paused around a
    /// spoken list command (see `DictatedItems.punctuatingPauses`).
    nonisolated static func punctuatingPauses(in text: AttributedString) -> String {
        let words = text.runs.map { run in
            let range = run.audioTimeRange
            return DictatedItems.TimedWord(
                text: String(text[run.range].characters),
                start: range.map { $0.start.seconds },
                end: range.map { $0.end.seconds }
            )
        }
        return DictatedItems.punctuatingPauses(words)
    }

    /// The spoken list commands, as hints so the recognizer hears them.
    nonisolated static var dictationContext: AnalysisContext {
        let context = AnalysisContext()
        context.contextualStrings[.general] = DictatedItems.spokenPhrases
        return context
    }

    nonisolated private static func joinTranscript(
        finalized: [String],
        volatile: String
    ) -> String {
        (finalized + (volatile.isEmpty ? [] : [volatile])).joined(separator: " ")
    }

    nonisolated static func convert(
        _ input: AVAudioPCMBuffer,
        to outputFormat: AVAudioFormat,
        using converter: AVAudioConverter
    ) throws -> AVAudioPCMBuffer {
        let ratio = outputFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 32
        guard let output = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: max(capacity, 1)
        ) else {
            throw VoiceRecorderError.recordingFailed(underlying: "audio buffer allocation failed")
        }

        var suppliedInput = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if suppliedInput {
                inputStatus.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error {
            throw conversionError
                ?? VoiceRecorderError.recordingFailed(underlying: "audio conversion failed")
        }
        return output
    }

    nonisolated static func finishConversion(
        using converter: AVAudioConverter,
        onBuffer: (AVAudioPCMBuffer) -> Void
    ) throws {
        while true {
            try Task.checkCancellation()
            guard let output = AVAudioPCMBuffer(
                pcmFormat: converter.outputFormat,
                frameCapacity: 1_024
            ) else {
                throw VoiceRecorderError.recordingFailed(underlying: "audio buffer allocation failed")
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            if status == .error {
                throw error ?? VoiceRecorderError.recordingFailed(underlying: "audio conversion failed")
            }
            if output.frameLength > 0 { onBuffer(output) }
            if status == .endOfStream { return }
        }
    }

    private func requestPermissions() async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw VoiceRecorderError.microphonePermissionDenied
        }
        guard await Self.requestSpeechAuthorization() == .authorized else {
            throw VoiceRecorderError.speechPermissionDenied
        }
    }

    nonisolated private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }

    private func transcribeAudio(at url: URL) async throws -> String {
        try checkForTranscriptionCancellation()
        let audioFile = try AVAudioFile(forReading: url)
        guard audioFile.length > 0 else {
            throw VoiceRecorderError.noAudioCaptured
        }
        guard SpeechTranscriber.isAvailable else {
            throw VoiceRecorderError.transcriptionUnavailable
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .autoupdatingCurrent) else {
            throw VoiceRecorderError.unsupportedLocale
        }

        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        try await installAssetsIfNeeded(for: transcriber)
        try checkForTranscriptionCancellation()

        let resultTask = Task<String, Error> {
            var chunks: [String] = []
            for try await result in transcriber.results where result.isFinal {
                let text = String(result.text.characters)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { chunks.append(text) }
            }
            return chunks.joined(separator: " ")
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        // Hints only: dictation must not fail for want of them.
        try? await analyzer.setContext(Self.dictationContext)
        activeAnalyzer = analyzer
        activeResultTask = resultTask
        defer {
            activeAnalyzer = nil
            activeResultTask = nil
        }

        do {
            guard let lastSample = try await analyzer.analyzeSequence(from: audioFile) else {
                await analyzer.cancelAndFinishNow()
                throw VoiceRecorderError.noAudioCaptured
            }
            try checkForTranscriptionCancellation()
            try await analyzer.finalizeAndFinish(through: lastSample)
            let transcript = try await resultTask.value
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else {
                throw VoiceRecorderError.noTranscribableSpeech
            }
            logger?.log("transcription finished characters=\(transcript.count, privacy: .public)")
            return transcript
        } catch {
            resultTask.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private func checkForTranscriptionCancellation() throws {
        if transcriptionWasCancelled { throw CancellationError() }
    }

    private func installAssetsIfNeeded(for module: some SpeechModule) async throws {
        switch await AssetInventory.status(forModules: [module]) {
        case .installed:
            return
        case .supported, .downloading:
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else {
                return
            }
            try await request.downloadAndInstall()
        case .unsupported:
            throw VoiceRecorderError.transcriptionUnavailable
        @unknown default:
            throw VoiceRecorderError.transcriptionUnavailable
        }
    }
}

/// Writes the live stream to a compressed file for keeping after it is
/// transcribed. Only the conversion task touches it.
private final class LiveAudioFileWriter: @unchecked Sendable {
    private var file: AVAudioFile?
    private let logger: Logger?

    init?(url: URL, format: AVAudioFormat, logger: Logger?) {
        self.logger = logger
        do {
            // An .m4a is compressed for keeping; anything else (a recovery
            // store's .caf) is 16-bit PCM, like the toolbar recorder writes.
            let settings: [String: Any] = url.pathExtension == "m4a"
                ? [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: format.sampleRate,
                    AVNumberOfChannelsKey: format.channelCount
                ]
                : [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: format.sampleRate,
                    AVNumberOfChannelsKey: format.channelCount,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false
                ]
            file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
        } catch {
            logger?.error("live audio file could not be created: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        guard let file else { return }
        do {
            try file.write(from: buffer)
        } catch {
            logger?.error("live audio write failed: \(String(describing: error), privacy: .public)")
            close()
        }
    }

    func close() {
        file?.close()
        file = nil
    }
}

/// Captures the pinch microphone stream. The toolbar path uses
/// AVAudioRecorder instead, so its audio survives a crash for recovery.
///
/// The engine stops on its own when the input device changes or (iPhone) a
/// call or Siri interrupts. A device change restarts it on the new input;
/// anything it cannot restart from is reported through `onMicrophoneLost`.
/// Both are handled on the main queue.
private final class LiveAudioCapture: @unchecked Sendable {
    let buffers: AsyncStream<TransferableAudioBuffer>
    @MainActor var onMicrophoneLost: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private let continuation: AsyncStream<TransferableAudioBuffer>.Continuation
    private let lock = NSLock()
    private var storedFrames: AVAudioFramePosition = 0
    private var tapInstalled = false
    private var stopped = false
    private var observers: [NSObjectProtocol] = []

    init() {
        (buffers, continuation) = AsyncStream<TransferableAudioBuffer>.makeStream()
    }

    var capturedFrames: AVAudioFramePosition {
        lock.withLock { storedFrames }
    }

    func start() throws {
        try startEngine()
        observe()
    }

    private func startEngine() throws {
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceRecorderError.recordingFailed(underlying: "no microphone is available")
        }
        inputNode.installTap(
            onBus: 0,
            bufferSize: 1_024,
            format: format
        ) { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.withLock {
                if let copiedBuffer = Self.copy(buffer) {
                    self.storedFrames += AVAudioFramePosition(buffer.frameLength)
                    self.continuation.yield(TransferableAudioBuffer(value: copiedBuffer))
                }
            }
        }
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
            throw error
        }
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartAfterDeviceChange(attempt: 0) }
        })
        #if os(iOS)
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            guard type == .began else { return }
            MainActor.assumeIsolated {
                self?.reportLost("Recording stopped because another app or a call took the microphone.")
            }
        })
        #endif
    }

    /// The engine has stopped and its input format may have changed. A
    /// device mid-switch can briefly report no format, so try a few times.
    @MainActor
    private func restartAfterDeviceChange(attempt: Int) {
        guard !stopped, !engine.isRunning else { return }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        do {
            try startEngine()
        } catch {
            guard attempt < 3 else {
                reportLost("Recording stopped because the microphone changed and could not be restarted.")
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                self?.restartAfterDeviceChange(attempt: attempt + 1)
            }
        }
    }

    @MainActor
    private func reportLost(_ message: String) {
        guard !stopped else { return }
        onMicrophoneLost?(message)
    }

    func stop() {
        stopped = true
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        // Wait for a tap already copying its last buffer before closing the stream.
        lock.withLock { continuation.finish() }
    }

    private static func copy(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(
            pcmFormat: source.format,
            frameCapacity: source.frameLength
        ) else { return nil }
        copy.frameLength = source.frameLength

        let sourceBuffers = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard sourceBuffers.count == destinationBuffers.count else { return nil }
        for index in sourceBuffers.indices {
            guard let sourceData = sourceBuffers[index].mData,
                  let destinationData = destinationBuffers[index].mData else { continue }
            let byteCount = Int(sourceBuffers[index].mDataByteSize)
            memcpy(destinationData, sourceData, byteCount)
            destinationBuffers[index].mDataByteSize = sourceBuffers[index].mDataByteSize
        }
        return copy
    }
}

/// AVAudioPCMBuffer itself predates Swift concurrency. This box transfers the
/// deep copy made by the audio tap to exactly one conversion task; neither
/// side mutates it after transfer.
private struct TransferableAudioBuffer: @unchecked Sendable {
    let value: AVAudioPCMBuffer
}

public enum VoiceRecorderError: LocalizedError, Equatable {
    case microphonePermissionDenied
    case speechPermissionDenied
    case recordingFailed(underlying: String?)
    case noAudioCaptured
    case noTranscribableSpeech
    case transcriptionUnavailable
    case unsupportedLocale

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            "Microphone access is required to record audio."
        case .speechPermissionDenied:
            "Speech recognition permission is required to transcribe audio."
        case .recordingFailed(let underlying):
            if let underlying, !underlying.isEmpty {
                "Recording could not be started: \(underlying)"
            } else {
                "Recording could not be started."
            }
        case .noAudioCaptured:
            "No audio was captured. The recording stopped before any microphone samples arrived."
        case .noTranscribableSpeech:
            "No speech could be transcribed from the recording."
        case .transcriptionUnavailable:
            "Speech transcription is not available on this device."
        case .unsupportedLocale:
            "Speech transcription is not available for your current language."
        }
    }
}
