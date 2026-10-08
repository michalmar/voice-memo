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
    func stop() async throws -> QuickRecordingEngine.Result
    func cancel() async throws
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
    }

    struct MeterReading: Sendable {
        let level: Double
        let duration: TimeInterval
    }

    private struct Recording {
        let sessionID: UUID
        let fileURL: URL
        let engine: AVAudioEngine
        let capture: QuickAudioCapture
        let configurationObserver: any NSObjectProtocol
    }

    private let directory: URL
    private var recording: Recording?
    private var pendingStartID: UUID?
    private var meterTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.michalmar.voiceprompt.macos", category: "QuickRecording")

    init(directory: URL) {
        self.directory = directory
    }

    func start(
        meterChanged: @escaping @MainActor @Sendable (MeterReading) -> Void,
        audioCaptured: @escaping @Sendable (Data) -> Void
    ) async throws {
        let startID = UUID()
        pendingStartID = startID
        let allowed = await AVCaptureDevice.requestAccess(for: .audio)
        guard pendingStartID == startID else { throw CancellationError() }
        pendingStartID = nil
        guard allowed else {
            throw RecordingError.microphoneDenied
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        let url = directory.appending(path: "\(id.uuidString).m4a")
        let capture = try QuickAudioCapture(fileURL: url, audioCaptured: audioCaptured)
        let engine = AVAudioEngine()
        guard Self.installTap(on: engine.inputNode, capture: capture) else {
            capture.discard()
            try? FileManager.default.removeItem(at: url)
            throw RecordingError.couldNotRecord
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            capture.discard()
            try? FileManager.default.removeItem(at: url)
            logger.error("Microphone engine failed to start: \(error.localizedDescription, privacy: .public)")
            throw RecordingError.couldNotRecord
        }
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            Task { await self?.resumeAfterConfigurationChange(sessionID: id) }
        }
        recording = Recording(
            sessionID: id, fileURL: url, engine: engine, capture: capture, configurationObserver: observer
        )
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let reading = await self?.meterReading() else { return }
                await meterChanged(reading)
            }
        }
    }

    func stop() throws -> Result {
        meterTask?.cancel()
        meterTask = nil
        guard let recording else {
            throw RecordingError.notRecording
        }
        self.recording = nil
        halt(recording)
        let (frames, writeError) = recording.capture.finish()
        if let writeError {
            logger.error("Quick recording file is incomplete: \(writeError.localizedDescription, privacy: .public)")
        }
        return Result(
            sessionID: recording.sessionID,
            fileURL: recording.fileURL,
            durationMilliseconds: max(1, Int(Double(frames) * 1_000 / QuickAudioCapture.sampleRate))
        )
    }

    func cancel() throws {
        pendingStartID = nil
        meterTask?.cancel()
        meterTask = nil
        guard let recording else { return }
        self.recording = nil
        halt(recording)
        recording.capture.discard()
        do {
            try FileManager.default.removeItem(at: recording.fileURL)
        } catch {
            throw RecordingError.cleanupFailed(fileURL: recording.fileURL, underlying: error)
        }
    }

    private func halt(_ recording: Recording) {
        NotificationCenter.default.removeObserver(recording.configurationObserver)
        recording.engine.inputNode.removeTap(onBus: 0)
        recording.engine.stop()
    }

    /// The engine stops itself when the input device or its format changes (for example when a
    /// headset connects), so reinstall the tap for the new format and keep recording.
    private func resumeAfterConfigurationChange(sessionID: UUID) {
        guard let recording, recording.sessionID == sessionID else { return }
        let input = recording.engine.inputNode
        input.removeTap(onBus: 0)
        guard Self.installTap(on: input, capture: recording.capture) else {
            logger.error("The microphone became unavailable during quick recording.")
            return
        }
        recording.engine.prepare()
        do {
            try recording.engine.start()
        } catch {
            logger.error("Quick recording could not resume after an audio device change: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Nonisolated so the tap block, which runs on an audio thread, is not isolated to this actor.
    private nonisolated static func installTap(on input: AVAudioInputNode, capture: QuickAudioCapture) -> Bool {
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return false }
        input.installTap(onBus: 0, bufferSize: 4_096, format: format) { buffer, _ in
            capture.process(buffer)
        }
        return true
    }

    private func meterReading() -> MeterReading? {
        guard let recording else { return nil }
        let (level, frames) = recording.capture.reading()
        return MeterReading(level: level, duration: Double(frames) / QuickAudioCapture.sampleRate)
    }
}

/// Converts microphone buffers to 16 kHz mono PCM16, writes them to an AAC file and forwards the
/// same samples for live transcription.
final class QuickAudioCapture: @unchecked Sendable {
    static let sampleRate = 16_000.0
    static let silentLevel = 0.04

    private let lock = NSLock()
    private let format: AVAudioFormat
    private let audioCaptured: @Sendable (Data) -> Void
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var frames = 0
    private var level = silentLevel
    private var writeError: (any Error)?

    init(fileURL: URL, audioCaptured: @escaping @Sendable (Data) -> Void) throws {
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

    func reading() -> (level: Double, frames: Int) {
        lock.withLock { (level, frames) }
    }

    /// Converts `buffer`, or drains the converter when `buffer` is nil. Requires the lock.
    private func convert(_ buffer: AVAudioPCMBuffer?) {
        guard let converter else { return }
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
        // Same curve as the previous AVAudioRecorder meter: 10^(dBFS / 24).
        level = min(1, max(Self.silentLevel, pow(rms, 20.0 / 24.0)))
        frames += count
        do {
            try file?.write(from: output)
        } catch {
            if writeError == nil { writeError = error }
        }
        audioCaptured(Data(bytes: samples, count: count * MemoryLayout<Int16>.size))
    }
}
