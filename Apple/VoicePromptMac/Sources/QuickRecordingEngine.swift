import AVFoundation
import Foundation
import OSLog

protocol QuickRecording: Sendable {
    /// Starts capture. `audioCaptured` receives the recording as 16 kHz mono little-endian PCM16, in
    /// capture order, on a background thread.
    func start(
        meterChanged: @escaping @MainActor @Sendable (QuickRecordingEngine.MeterReading) -> Void,
        audioCaptured: @escaping @Sendable (Data) -> Void
    ) async throws
    func resume() async throws
    func stop() async throws -> QuickRecordingEngine.Result
    func cancel() async throws
}

protocol QuickMicrophone: Sendable {
    func requestAccess() async -> Bool
    /// Opens a tap and returns its teardown. The recorder keeps the same capture across input changes.
    func open(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onConfigurationChange: @escaping @Sendable () -> Void
    ) throws -> () -> Void
}

private struct SystemMicrophone: QuickMicrophone {
    func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    func open(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onConfigurationChange: @escaping @Sendable () -> Void
    ) throws -> () -> Void {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw QuickRecordingEngine.RecordingError.couldNotRecord
        }
        input.installTap(onBus: 0, bufferSize: 4_096, format: format) { buffer, _ in onBuffer(buffer) }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in onConfigurationChange() }
        return {
            NotificationCenter.default.removeObserver(observer)
            input.removeTap(onBus: 0)
            engine.stop()
        }
    }
}

actor QuickRecordingEngine: QuickRecording {
    enum RecordingError: LocalizedError {
        case microphoneDenied
        case couldNotRecord
        case notRecording
        case cleanupFailed(fileURL: URL, underlying: any Error)

        var errorDescription: String? {
            switch self {
            case .microphoneDenied:
                return "Microphone access is denied. Enable it for VoicePrompt in System Settings."
            case .couldNotRecord:
                return "VoicePrompt could not start the microphone."
            case .notRecording:
                return "There is no active recording."
            case let .cleanupFailed(fileURL, underlying):
                return "The audio file could not be deleted: \(underlying.localizedDescription)\nAudio saved at: \(fileURL.path)"
            }
        }
    }

    struct Result: Sendable {
        let sessionID: UUID
        let fileURL: URL
        let durationMilliseconds: Int
        let audioIncomplete: Bool

        init(sessionID: UUID, fileURL: URL, durationMilliseconds: Int, audioIncomplete: Bool = false) {
            self.sessionID = sessionID
            self.fileURL = fileURL
            self.durationMilliseconds = durationMilliseconds
            self.audioIncomplete = audioIncomplete
        }
    }

    struct MeterReading: Sendable {
        let level: Double
        let duration: TimeInterval
        let isInterrupted: Bool
        let audioIncomplete: Bool

        init(level: Double, duration: TimeInterval, isInterrupted: Bool = false, audioIncomplete: Bool = false) {
            self.level = level
            self.duration = duration
            self.isInterrupted = isInterrupted
            self.audioIncomplete = audioIncomplete
        }
    }

    private struct Input {
        let id: UUID
        let stop: () -> Void
    }

    private struct Recording {
        let sessionID: UUID
        let fileURL: URL
        let capture: QuickAudioCapture
        var input: Input?
    }

    private let directory: URL
    private let microphone: any QuickMicrophone
    private let writeAudio: QuickAudioCapture.WriteAudio
    private var recording: Recording?
    private var pendingStartID: UUID?
    private var meterTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.michalmar.voiceprompt.macos", category: "QuickRecording")

    init(
        directory: URL,
        microphone: any QuickMicrophone = SystemMicrophone(),
        writeAudio: @escaping QuickAudioCapture.WriteAudio = QuickAudioCapture.writeToFile
    ) {
        self.directory = directory
        self.microphone = microphone
        self.writeAudio = writeAudio
    }

    func start(
        meterChanged: @escaping @MainActor @Sendable (MeterReading) -> Void,
        audioCaptured: @escaping @Sendable (Data) -> Void
    ) async throws {
        guard recording == nil else { throw RecordingError.couldNotRecord }
        let startID = UUID()
        pendingStartID = startID
        let allowed = await microphone.requestAccess()
        guard pendingStartID == startID else { throw CancellationError() }
        pendingStartID = nil
        guard allowed else {
            throw RecordingError.microphoneDenied
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        let url = directory.appending(path: "\(id.uuidString).m4a")
        let capture = try QuickAudioCapture(fileURL: url, writeAudio: writeAudio, audioCaptured: audioCaptured)
        do {
            let input = try openInput(for: capture)
            recording = Recording(sessionID: id, fileURL: url, capture: capture, input: input)
        } catch {
            capture.discard()
            try? FileManager.default.removeItem(at: url)
            logger.error("Microphone engine failed to start: \(error.localizedDescription, privacy: .public)")
            throw RecordingError.couldNotRecord
        }
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let reading = await self?.meterReading() else { return }
                await meterChanged(reading)
            }
        }
    }

    func resume() throws {
        guard let capture = recording?.capture else { throw RecordingError.notRecording }
        recording?.input?.stop()
        recording?.input = nil
        capture.interrupt()
        recording?.input = try openInput(for: capture)
    }

    func stop() throws -> Result {
        meterTask?.cancel()
        meterTask = nil
        guard let recording else {
            throw RecordingError.notRecording
        }
        self.recording = nil
        recording.input?.stop()
        let (frames, writeError) = recording.capture.finish()
        if let writeError {
            logger.error("Quick recording file is incomplete: \(writeError.localizedDescription, privacy: .public)")
        }
        // A successful write to an open handle doesn't guarantee a readable file after finalization.
        let storedFrames = (try? AVAudioFile(forReading: recording.fileURL).length) ?? 0
        return Result(
            sessionID: recording.sessionID,
            fileURL: recording.fileURL,
            durationMilliseconds: max(1, Int(Double(frames) * 1_000 / QuickAudioCapture.sampleRate)),
            audioIncomplete: writeError != nil || frames == 0 || storedFrames == 0
        )
    }

    func cancel() throws {
        pendingStartID = nil
        meterTask?.cancel()
        meterTask = nil
        guard let recording else { return }
        self.recording = nil
        recording.input?.stop()
        recording.capture.discard()
        do {
            try FileManager.default.removeItem(at: recording.fileURL)
        } catch {
            throw RecordingError.cleanupFailed(fileURL: recording.fileURL, underlying: error)
        }
    }

    private func openInput(for capture: QuickAudioCapture) throws -> Input {
        let id = UUID()
        let stop = try microphone.open(
            onBuffer: { capture.process($0) },
            onConfigurationChange: { [weak self] in
                Task { await self?.resumeAfterConfigurationChange(inputID: id) }
            }
        )
        return Input(id: id, stop: stop)
    }

    private func resumeAfterConfigurationChange(inputID: UUID) {
        guard recording?.input?.id == inputID else { return }
        do {
            try resume()
        } catch {
            logger.error("Quick recording could not resume after an audio device change: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func meterReading() -> MeterReading? {
        guard let recording else { return nil }
        let reading = recording.capture.reading()
        return MeterReading(
            level: reading.level,
            duration: Double(reading.frames) / QuickAudioCapture.sampleRate,
            isInterrupted: reading.isInterrupted,
            audioIncomplete: reading.audioIncomplete
        )
    }
}

/// Converts microphone buffers to 16 kHz mono PCM16, writes them to an AAC file and forwards the
/// same samples for live transcription.
final class QuickAudioCapture: @unchecked Sendable {
    typealias WriteAudio = @Sendable (AVAudioFile, AVAudioPCMBuffer) throws -> Void
    static let writeToFile: WriteAudio = { try $0.write(from: $1) }
    static let sampleRate = 16_000.0
    static let silentLevel = 0.04

    private let lock = NSLock()
    private let format: AVAudioFormat
    private let writeAudio: WriteAudio
    private let audioCaptured: @Sendable (Data) -> Void
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var frames = 0
    private var level = silentLevel
    private var lastFrameAt: ContinuousClock.Instant? = .now
    private var writeError: (any Error)?

    init(
        fileURL: URL,
        writeAudio: @escaping WriteAudio = QuickAudioCapture.writeToFile,
        audioCaptured: @escaping @Sendable (Data) -> Void
    ) throws {
        let file = try AVAudioFile(
            forWriting: fileURL,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: Self.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 48_000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ],
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
        self.file = file
        format = file.processingFormat
        self.writeAudio = writeAudio
        self.audioCaptured = audioCaptured
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard file != nil, buffer.frameLength > 0 else { return }
            if let converter, converter.inputFormat != buffer.format {
                convert(nil)
                self.converter = nil
            }
            if converter == nil {
                converter = AVAudioConverter(from: buffer.format, to: format)
                converter?.downmix = true
            }
            convert(buffer)
        }
    }

    /// Flushes buffered samples, closes the file and returns the number of 16 kHz frames recorded.
    func finish() -> (frames: Int, writeError: (any Error)?) {
        lock.withLock {
            if file != nil { convert(nil) }
            file = nil
            converter = nil
            return (frames, writeError)
        }
    }

    func discard() {
        lock.withLock {
            file = nil
            converter = nil
        }
    }

    func interrupt() {
        lock.withLock { lastFrameAt = nil }
    }

    func reading(at now: ContinuousClock.Instant = .now) -> (
        level: Double, frames: Int, isInterrupted: Bool, audioIncomplete: Bool
    ) {
        lock.withLock {
            // Even a completely silent microphone delivers buffers. Allow for slow headset taps.
            let interrupted = lastFrameAt.map { now - $0 >= .seconds(1) } ?? true
            return (interrupted ? Self.silentLevel : level, frames, interrupted, writeError != nil)
        }
    }

    /// Converts `buffer`, or drains the converter when `buffer` is nil. Requires the lock.
    private func convert(_ buffer: AVAudioPCMBuffer?) {
        guard let converter, let file else { return }
        let inputFrames = Double(buffer?.frameLength ?? 0)
        let outputFrames = (inputFrames * format.sampleRate / converter.inputFormat.sampleRate).rounded(.up)
        guard let output = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(outputFrames) + 1_024
        ) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            guard let buffer else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0, let samples = output.int16ChannelData?[0] else { return }
        let count = Int(output.frameLength)
        var energy = 0.0
        for index in 0..<count {
            let sample = Double(samples[index])
            energy += sample * sample
        }
        let rms = (energy / Double(count)).squareRoot() / Double(Int16.max)
        // Map -60…-16 dBFS to the HUD's range without amplifying recorded or streamed audio.
        let decibels = 20 * log10(max(rms, 0.001))
        level = min(1, max(Self.silentLevel, (decibels + 60) / 44))
        frames += count
        lastFrameAt = .now
        do {
            try writeAudio(file, output)
        } catch {
            if writeError == nil { writeError = error }
        }
        audioCaptured(Data(bytes: samples, count: count * MemoryLayout<Int16>.size))
    }
}
