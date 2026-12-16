import AVFoundation
import Foundation
import Testing
@testable import VoicePromptMac

private final class CapturedAudio: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ pcm: Data) { lock.withLock { data.append(pcm) } }
    var pcm: Data { lock.withLock { data } }

    var rms: Double {
        let pcm = self.pcm
        let count = pcm.count / 2
        guard count > 0 else { return 0 }
        let energy = pcm.withUnsafeBytes { bytes in
            (0..<count).reduce(0.0) { sum, index in
                let sample = Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)))
                return sum + sample * sample
            }
        }
        return (energy / Double(count)).squareRoot() / Double(Int16.max)
    }
}

private final class TestMicrophone: QuickMicrophone, @unchecked Sendable {
    struct Disconnected: Error {}

    private let lock = NSLock()
    private var connected = true
    private var receive: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var configurationChanged: (@Sendable () -> Void)?

    func requestAccess() async -> Bool { true }

    func open(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onConfigurationChange: @escaping @Sendable () -> Void
    ) throws -> () -> Void {
        try lock.withLock {
            guard connected else { throw Disconnected() }
            receive = onBuffer
            configurationChanged = onConfigurationChange
        }
        return {
            self.lock.withLock {
                self.receive = nil
                self.configurationChanged = nil
            }
        }
    }

    func send(_ buffers: [AVAudioPCMBuffer]) {
        if let receive = lock.withLock({ receive }) { buffers.forEach(receive) }
    }

    func disconnect() {
        let notify = lock.withLock {
            connected = false
            return configurationChanged
        }
        notify?()
    }

    func reconnect() { lock.withLock { connected = true } }
}

@MainActor
private final class Meter {
    var latest: QuickRecordingEngine.MeterReading?

    func reading(where matches: (QuickRecordingEngine.MeterReading) -> Bool) async throws -> QuickRecordingEngine.MeterReading {
        let deadline = ContinuousClock.now + .seconds(2)
        while latest.map(matches) != true && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try #require(latest.flatMap { matches($0) ? $0 : nil })
    }
}

struct QuickAudioCaptureTests {
    private func temporaryRecording() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "QuickAudioCaptureTests-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: "recording.m4a")
    }

    /// A 440 Hz tone in a microphone's native format, split into tap-sized buffers.
    private func tone(
        seconds: Double, sampleRate: Double, channels: AVAudioChannelCount, amplitude: Double = 0.5
    ) throws -> [AVAudioPCMBuffer] {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels))
        let total = Int(seconds * sampleRate)
        var buffers: [AVAudioPCMBuffer] = []
        var offset = 0
        while offset < total {
            let count = min(4_096, total - offset)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            let channelData = try #require(buffer.floatChannelData)
            for channel in 0..<Int(channels) {
                for index in 0..<count {
                    channelData[channel][index] = Float(amplitude * sin(2 * .pi * 440 * Double(offset + index) / sampleRate))
                }
            }
            buffers.append(buffer)
            offset += count
        }
        return buffers
    }

    @Test func stalledInputStopsTheMeterButFreshSilentFramesRestoreCapture() throws {
        let url = try temporaryRecording()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let capture = try QuickAudioCapture(fileURL: url) { _ in }
        for buffer in try tone(seconds: 0.2, sampleRate: 48_000, channels: 1) {
            capture.process(buffer)
        }
        let active = capture.reading()
        #expect(active.level > QuickAudioCapture.silentLevel)
        let stalled = capture.reading(at: .now + .seconds(3))
        #expect(stalled.isInterrupted)
        #expect(stalled.level == QuickAudioCapture.silentLevel)
        #expect(stalled.frames == active.frames)

        for buffer in try tone(seconds: 0.3, sampleRate: 48_000, channels: 1, amplitude: 0) {
            capture.process(buffer)
        }
        let silent = capture.reading()
        #expect(!silent.isInterrupted)
        #expect(silent.level == QuickAudioCapture.silentLevel)
        #expect(silent.frames > active.frames)
        #expect(abs(capture.finish().frames - 8_000) <= 16)
    }

    @MainActor @Test func failedDeviceSwitchCanBeRetriedWithoutLosingAudio() async throws {
        let directory = try temporaryRecording().deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let microphone = TestMicrophone()
        let recorder = QuickRecordingEngine(directory: directory, microphone: microphone)
        let meter = Meter()
        let audio = CapturedAudio()
        try await recorder.start(meterChanged: { meter.latest = $0 }, audioCaptured: { audio.append($0) })
        microphone.send(try tone(seconds: 0.5, sampleRate: 48_000, channels: 2))
        let active = try await meter.reading { $0.duration > 0 }
        microphone.disconnect()
        let interrupted = try await meter.reading { $0.isInterrupted }
        #expect(interrupted.level == QuickAudioCapture.silentLevel)
        #expect(interrupted.duration == active.duration)
        await #expect(throws: TestMicrophone.Disconnected.self) { try await recorder.resume() }

        microphone.reconnect()
        try await recorder.resume()
        microphone.send(try tone(seconds: 0.5, sampleRate: 24_000, channels: 1))
        let resumed = try await meter.reading { !$0.isInterrupted && $0.duration > active.duration }
        #expect(resumed.level > QuickAudioCapture.silentLevel)
        let result = try await recorder.stop()
        #expect(abs(result.durationMilliseconds - 1_000) <= 2)
        #expect(abs(audio.pcm.count - 32_000) <= 64)
        let file = try AVAudioFile(forReading: result.fileURL)
        #expect(abs(file.length - 16_000) <= 4_096)
    }

    @MainActor @Test func writeFailureWarnsDuringRecordingAndOnStopWithoutInterruptingLiveAudio() async throws {
        let directory = try temporaryRecording().deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let microphone = TestMicrophone()
        let recorder = QuickRecordingEngine(directory: directory, microphone: microphone, writeAudio: { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        })
        let audio = CapturedAudio()
        let meter = Meter()
        try await recorder.start(meterChanged: { meter.latest = $0 }, audioCaptured: { audio.append($0) })
        microphone.send(try tone(seconds: 0.5, sampleRate: 48_000, channels: 1))
        let reading = try await meter.reading { $0.duration > 0 }
        #expect(reading.audioIncomplete)
        #expect(!reading.isInterrupted)
        let result = try await recorder.stop()
        #expect(result.audioIncomplete)
        #expect(abs(audio.pcm.count - 16_000) <= 32)
    }

    @MainActor @Test(arguments: [false, true])
    func stoppingWhileDisconnectedPreservesTheRecordedPortionUnlessTheFileWasLost(fileLost: Bool) async throws {
        let directory = try temporaryRecording().deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        let microphone = TestMicrophone()
        let recorder = QuickRecordingEngine(directory: directory, microphone: microphone)
        let meter = Meter()
        try await recorder.start(meterChanged: { meter.latest = $0 }, audioCaptured: { _ in })
        microphone.send(try tone(seconds: 0.5, sampleRate: 48_000, channels: 1))
        microphone.disconnect()
        _ = try await meter.reading { $0.isInterrupted }
        if fileLost {
            try FileManager.default.removeItem(at: directory)
        }

        let result = try await recorder.stop()
        #expect(result.audioIncomplete == fileLost)
        #expect(abs(result.durationMilliseconds - 500) <= 1)
        if !fileLost {
            let file = try AVAudioFile(forReading: result.fileURL)
            #expect(abs(file.length - 8_000) <= 4_096)
        }
    }

    @Test func waveformDistinguishesSoftSpeechFromSilenceAndLouderSpeech() throws {
        let url = try temporaryRecording()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let capture = try QuickAudioCapture(fileURL: url) { _ in }
        defer { capture.discard() }

        func peakHeight(amplitude: Double) throws -> CGFloat {
            for buffer in try tone(seconds: 0.3, sampleRate: 48_000, channels: 1, amplitude: amplitude) {
                capture.process(buffer)
            }
            let level = capture.reading().level
            return stride(from: 0.0, through: 1.0, by: 1.0 / 30).map {
                SoundWaveform.height(for: SoundWaveform.barCount / 2, level: level, time: $0, reduceMotion: false)
            }.max()!
        }

        let silence = try peakHeight(amplitude: 0)
        let soft = try peakHeight(amplitude: 0.01)
        let normal = try peakHeight(amplitude: 0.05)
        let loud = try peakHeight(amplitude: 0.2)
        #expect(silence <= 4)
        #expect(soft >= silence + 6)
        #expect(normal >= soft + 5)
        #expect(loud >= normal + 4)
        #expect(loud <= 26)
    }

    @Test func convertsMicrophoneAudioToLivePCMAndAPlayableRecording() throws {
        let url = try temporaryRecording()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let captured = CapturedAudio()
        let capture = try QuickAudioCapture(fileURL: url) { captured.append($0) }
        #expect(capture.reading().level == QuickAudioCapture.silentLevel)

        for buffer in try tone(seconds: 1, sampleRate: 48_000, channels: 2) {
            capture.process(buffer)
        }
        let reading = capture.reading()
        #expect(reading.level > 0.3)
        let result = capture.finish()

        #expect(result.writeError == nil)
        // Finishing flushes the samples the converter still holds.
        #expect(result.frames > reading.frames)
        #expect(abs(result.frames - 16_000) <= 16)
        #expect(captured.pcm.count == result.frames * 2)
        #expect((0.25...0.75).contains(captured.rms))

        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 16_000)
        #expect(file.fileFormat.channelCount == 1)
        #expect(abs(Int(file.length) - result.frames) <= 4_096)

        let streamed = captured.pcm.count
        for buffer in try tone(seconds: 0.1, sampleRate: 48_000, channels: 2) {
            capture.process(buffer)
        }
        #expect(captured.pcm.count == streamed)
    }

    @Test func keepsRecordingWhenTheMicrophoneFormatChanges() throws {
        let url = try temporaryRecording()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let captured = CapturedAudio()
        let capture = try QuickAudioCapture(fileURL: url) { captured.append($0) }

        // For example, switching from the built-in microphone to a Bluetooth headset.
        for buffer in try tone(seconds: 0.5, sampleRate: 48_000, channels: 2) {
            capture.process(buffer)
        }
        for buffer in try tone(seconds: 0.5, sampleRate: 24_000, channels: 1) {
            capture.process(buffer)
        }
        let result = capture.finish()

        #expect(result.writeError == nil)
        #expect(abs(result.frames - 16_000) <= 32)
        #expect(captured.pcm.count == result.frames * 2)
        let file = try AVAudioFile(forReading: url)
        #expect(abs(Int(file.length) - result.frames) <= 4_096)
    }

    @Test func discardedCaptureStopsForwardingAudio() throws {
        let url = try temporaryRecording()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let captured = CapturedAudio()
        let capture = try QuickAudioCapture(fileURL: url) { captured.append($0) }
        for buffer in try tone(seconds: 0.2, sampleRate: 48_000, channels: 1) {
            capture.process(buffer)
        }
        let streamed = captured.pcm.count
        #expect(streamed > 0)

        capture.discard()
        for buffer in try tone(seconds: 0.2, sampleRate: 48_000, channels: 1) {
            capture.process(buffer)
        }
        #expect(captured.pcm.count == streamed)
    }
}
