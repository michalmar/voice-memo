import Foundation
import VoicePromptKit

/// Retry the same request, including the original text-only route for live dictation.
struct LocalRecording: Codable, Identifiable {
    let id: UUID
    let fileURL: URL
    let createdAt: Date
    let durationMilliseconds: Int
    let refine: Bool
    let instructions: String
    let audioIncomplete: Bool
    var confirmedText: String?
    var cleanupOnly = false
    var failure: String?
    var needsSignIn = false

    var hasAudio: Bool { FileManager.default.fileExists(atPath: fileURL.path) }
    var canRetry: Bool { !cleanupOnly && (confirmedText != nil || (!audioIncomplete && hasAudio)) }

    var title: String {
        if cleanupOnly { return "Audio not deleted" }
        if needsSignIn { return "Sign in to transcribe" }
        if !hasAudio { return confirmedText == nil ? "Audio unavailable" : "Confirmed text saved on this Mac" }
        if audioIncomplete { return "Incomplete audio" }
        return "Audio saved on this Mac"
    }
}

struct RecordingRecovery {
    let directory: URL

    private func url(for id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).json")
    }

    func save(_ recording: LocalRecording) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try JSONEncoder().encode(recording).write(to: url(for: recording.id), options: .atomic)
    }

    func remove(_ id: UUID) throws {
        let url = url(for: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func load(onError: (Error) -> Void) -> [LocalRecording] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            return files.filter { $0.pathExtension == "json" }.compactMap { file in
                do {
                    let record = try JSONDecoder().decode(LocalRecording.self, from: Data(contentsOf: file))
                    let expectedAudio = directory.deletingLastPathComponent()
                        .appending(path: "\(record.id.uuidString).m4a")
                    guard file.lastPathComponent == url(for: record.id).lastPathComponent,
                          record.fileURL.isFileURL,
                          record.fileURL.standardizedFileURL.path == expectedAudio.standardizedFileURL.path else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    if !FileManager.default.fileExists(atPath: record.fileURL.path), record.confirmedText == nil {
                        try remove(record.id)
                        return nil
                    }
                    return record
                } catch {
                    onError(error)
                    return nil
                }
            }.sorted { $0.createdAt > $1.createdAt }
        } catch {
            onError(error)
            return []
        }
    }
}

extension APIClient {
    /// A timed-out POST may have completed remotely. Never resubmit a running or already saved session.
    func recoveredTranscript(for id: UUID) async throws -> Transcript? {
        if let result = try await transcripts().first(where: { $0.sessionID == id && $0.kind != .meetingSummary }) {
            return try await transcript(id: result.id)
        }
        do {
            let session = try await recordingSession(id: id)
            guard session.status == .failed || session.status == .created else {
                throw RecordingStillProcessing()
            }
        } catch APIClient.Error.server(status: 404, detail: _) {
            // The request never reached the service.
        }
        return nil
    }
}

private struct RecordingStillProcessing: LocalizedError {
    var errorDescription: String? {
        "The service already accepted this recording. Refresh history before retrying."
    }
}
