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

struct QuickAudioCaptureTests {
    private func temporaryRecording() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "QuickAudioCaptureTests-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: "recording.m4a")
    }

    /// A 440 Hz tone in a microphone's native format, split into tap-sized buffers.
    private func tone(seconds: Double, sampleRate: Double, channels: AVAudioChannelCount) throws -> [AVAudioPCMBuffer] {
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
                    channelData[channel][index] = Float(0.5 * sin(2 * .pi * 440 * Double(offset + index) / sampleRate))
                }
            }
            buffers.append(buffer)
            offset += count
        }
        return buffers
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
