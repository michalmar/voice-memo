import AppKit
import Carbon
import Foundation
import SwiftUI
import Testing
import VoicePromptKit
@testable import VoicePromptMac

private actor MacCredentials: CredentialProvider {
    var signedIn = true
    private var pauseNextAccess = false
    private var accessContinuation: CheckedContinuation<Void, Never>?
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []

    func setSignedIn(_ value: Bool) { signedIn = value }
    func pauseAccess() { pauseNextAccess = true }
    func waitForPausedAccess() async {
        if accessContinuation != nil { return }
        await withCheckedContinuation { pauseWaiters.append($0) }
    }
    func resumeAccess() {
        accessContinuation?.resume()
        accessContinuation = nil
    }

    func accessToken() async throws -> String {
        guard signedIn else { throw EntraCredentialProvider.Error.signInRequired }
        if pauseNextAccess {
            pauseNextAccess = false
            await withCheckedContinuation { continuation in
                accessContinuation = continuation
                for waiter in pauseWaiters { waiter.resume() }
                pauseWaiters = []
            }
        }
        return "test-token"
    }
}

@MainActor
private final class MemoryClipboard: ClipboardWriting {
    var values: [String] = []
    func copy(_ text: String) { values.append(text) }
}

@MainActor
private final class MemoryTextPaster: TextPasting {
    var captureCount = 0
    var pasteCount = 0
    var result = TextPasteResult.pasted
    func captureTarget() { captureCount += 1 }
    func pasteFromClipboard() async -> TextPasteResult {
        pasteCount += 1
        return result
    }
}

@MainActor
private final class MemoryNotifications: NotificationSending {
    var count = 0
    func completed() async { count += 1 }
}

private actor TestEvents: CompletionEventStreaming {
    private var onConnected: (@Sendable () async -> Void)?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var disconnectCount = 0

    func connect(
        onConnected: @escaping @Sendable () async -> Void,
        onCompletion: @escaping @Sendable (UUID) async -> Void,
        onFailure: @escaping @Sendable (String) async -> Void
    ) async {
        self.onConnected = onConnected
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    func waitForConnection() async {
        if onConnected != nil { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func reconnect() async { await onConnected?() }
    func disconnect() { disconnectCount += 1; onConnected = nil }
}

private actor TestQuickRecorder: QuickRecording {
    private var callbacks: [@MainActor @Sendable (QuickRecordingEngine.MeterReading) -> Void] = []
    private var audioCallbacks: [@Sendable (Data) -> Void] = []
    private let failsToStart: Bool
    private let failsToStop: Bool
    private let cancellationError: (any Error)?
    private(set) var cancelCount = 0
    private(set) var recordings: [QuickRecordingEngine.Result] = []

    init(failsToStart: Bool = false, failsToStop: Bool = true, cancellationError: (any Error)? = nil) {
        self.failsToStart = failsToStart
        self.failsToStop = failsToStop
        self.cancellationError = cancellationError
    }

    func start(
        meterChanged: @escaping @MainActor @Sendable (QuickRecordingEngine.MeterReading) -> Void,
        audioCaptured: @escaping @Sendable (Data) -> Void
    ) async throws {
        if failsToStart { throw QuickRecordingEngine.RecordingError.microphoneDenied }
        callbacks.append(meterChanged)
        audioCallbacks.append(audioCaptured)
    }

    func emit(duration: TimeInterval, session: Int = 0) async {
        await callbacks[session](.init(level: 0.5, duration: duration))
    }

    /// Delivers 16 kHz mono PCM16 as if the microphone had just captured it.
    func capture(seconds: Double, session: Int = 0) {
        let samples = Int(seconds * 16_000)
        var pcm = Data(capacity: samples * 2)
        for index in 0..<samples {
            let value: Int16 = index.isMultiple(of: 2) ? 4_000 : -4_000
            withUnsafeBytes(of: value.littleEndian) { pcm.append(contentsOf: $0) }
        }
        audioCallbacks[session](pcm)
    }

    func stop() throws -> QuickRecordingEngine.Result {
        if failsToStop { throw QuickRecordingEngine.RecordingError.notRecording }
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "build/QuickRecordingTests", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "\(UUID()).m4a")
        try Data("test-audio".utf8).write(to: url)
        let recording = QuickRecordingEngine.Result(
            sessionID: UUID(), fileURL: url, durationMilliseconds: 65_000
        )
        recordings.append(recording)
        return recording
    }

    func cancel() throws {
        cancelCount += 1
        if let cancellationError { throw cancellationError }
    }
}

/// Mimics the backend dictation relay: reports `hypothesis` while audio arrives and confirms all of it
/// as `transcript` when the client commits or finishes.
private final class TestDictationRelay: DictationStreamConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private let rejection: DictationStreamError?
    private let hypothesis: String
    private let transcript: String
    private var transports: [TestDictationTransport] = []
    private var languages: [String] = []

    init(rejection: DictationStreamError? = nil, hypothesis: String = "hello wor", transcript: String = "Hello world") {
        self.rejection = rejection
        self.hypothesis = hypothesis
        self.transcript = transcript
    }

    var connectionCount: Int { lock.withLock { languages.count } }
    var requestedLanguages: [String] { lock.withLock { languages } }
    var receivedBytes: Int { lock.withLock { transports }.reduce(0) { $0 + $1.receivedBytes } }
    var allConnectionsClosed: Bool { lock.withLock { transports }.allSatisfy(\.isClosed) }

    func connect(language: String, startByte: Int) async throws -> any DictationStreamTransport {
        try lock.withLock {
            languages.append(language)
            if let rejection { throw rejection }
            let transport = TestDictationTransport(start: startByte, hypothesis: hypothesis, transcript: transcript)
            transports.append(transport)
            return transport
        }
    }
}

private final class TestDictationTransport: DictationStreamTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let hypothesis: String
    private let transcript: String
    private let start: Int
    private var cursor: Int
    private var committed: Int
    private var events: [DictationStreamEvent] = []
    private var closed = false

    init(start: Int, hypothesis: String, transcript: String) {
        self.start = start
        self.hypothesis = hypothesis
        self.transcript = transcript
        cursor = start
        committed = start
    }

    var receivedBytes: Int { lock.withLock { cursor - start } }
    var isClosed: Bool { lock.withLock { closed } }

    func send(audio: Data) async throws {
        try lock.withLock {
            guard !closed else { throw DictationStreamError.connectionClosed }
            cursor += audio.count
            events.append(.intermediate(itemID: "item-\(committed)", text: hypothesis))
        }
    }

    func send(control: DictationStreamControl) async throws {
        try lock.withLock {
            guard !closed else { throw DictationStreamError.connectionClosed }
            if cursor > committed {
                events.append(.confirmed(itemID: "item-\(committed)", byteEnd: cursor, text: transcript))
                committed = cursor
            }
            if control == .finish { events.append(.done(byteEnd: cursor)) }
        }
    }

    func receive() async throws -> DictationStreamEvent? {
        while true {
            let event = try lock.withLock { () throws -> DictationStreamEvent? in
                guard !closed else { throw DictationStreamError.connectionClosed }
                return events.isEmpty ? nil : events.removeFirst()
            }
            if let event { return event }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func close() {
        lock.withLock { closed = true }
    }
}

private final class TestClock {
    var now = Date(timeIntervalSinceReferenceDate: 1_000)
}

private final class FailingRecordingCleanup: FileManager, @unchecked Sendable {
    override func removeItem(at URL: URL) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}

@Suite(.serialized)
@MainActor
struct CompletionSynchronizerTests {
    private struct Harness {
        let sync: CompletionSynchronizer
        let credentials: MacCredentials
        let events: TestEvents
        let clipboard: MemoryClipboard
        let textPaster: MemoryTextPaster
        let notifications: MemoryNotifications
        let defaults: UserDefaults
        let suite: String
    }

    private func harness(signInFails: Bool = false, pollInterval: Duration = .seconds(60)) -> Harness {
        let suite = "voiceprompt-mac-tests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let credentials = MacCredentials()
        let events = TestEvents()
        let clipboard = MemoryClipboard()
        let textPaster = MemoryTextPaster()
        let notifications = MemoryNotifications()
        let client = APIClient(
            baseURL: URL(string: "https://voiceprompt.test/")!, credentials: credentials, session: HTTPStub.session()
        )
        let sync = CompletionSynchronizer(
            client: client, credentials: credentials, clipboard: clipboard,
            textPaster: textPaster, notifications: notifications,
            defaults: defaults, events: events, pollInterval: pollInterval,
            signIn: {
                if signInFails {
                    throw EntraCredentialProvider.Error.authorization(code: "invalid_client", description: "Check configuration.")
                }
                await credentials.setSignedIn(true)
            },
            signOut: { await credentials.setSignedIn(false) }
        )
        return Harness(sync: sync, credentials: credentials, events: events, clipboard: clipboard,
                       textPaster: textPaster,
                       notifications: notifications, defaults: defaults, suite: suite)
    }

    private func transcript(
        id: UUID = UUID(), markdown: String = "A cloud transcript", refined: Bool? = nil,
        kind: String? = nil, sourceID: UUID? = nil
    ) -> String {
        let formatter = ISO8601DateFormatter()
        return """
        {"id":"\(id)","session_id":"\(UUID())",
        "created_at":"\(formatter.string(from: Date()))",
        "expires_at":"\(formatter.string(from: Date().addingTimeInterval(48 * 60 * 60)))",
        "markdown":"\(markdown)"\(refined.map { ",\"refined\":\($0)" } ?? "")
        \(kind.map { ",\"kind\":\"\($0)\"" } ?? "")
        \(sourceID.map { ",\"source_transcript_id\":\"\($0)\"" } ?? "")}
        """
    }

    private func decodedTranscript(markdown: String) throws -> Transcript {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            Transcript.self,
            from: Data(transcript(markdown: markdown).utf8)
        )
    }

    @Test func placeholderBackendMigratesButCustomBackendIsPreserved() {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let cloud = "https://api.example.com/"
        h.defaults.set("https://voiceprompt.invalid/", forKey: "backendURL")
        #expect(BackendConfiguration.resolve(bundledURL: cloud, defaults: h.defaults) == cloud)
        #expect(h.defaults.string(forKey: "backendURL") == nil)
        h.defaults.set("http://localhost:8000/", forKey: "backendURL")
        #expect(BackendConfiguration.resolve(bundledURL: cloud, defaults: h.defaults) == "http://localhost:8000/")
    }

    @Test func missingMicrosoftLoginIsNotReportedAsGenericOffline() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        await h.credentials.setSignedIn(false)
        HTTPStub.shared.configure([])
        await h.sync.start()
        #expect(h.sync.status == "Sign in required")
        #expect(h.sync.lastError?.contains("on this Mac") == true)
        #expect(HTTPStub.shared.recordedRequests.isEmpty)
    }

    @Test func loginFailureIsVisible() async {
        let h = harness(signInFails: true)
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        await h.credentials.setSignedIn(false)
        await h.sync.signIn()
        #expect(!h.sync.isSignedIn)
        #expect(!h.sync.isSigningIn)
        #expect(h.sync.lastError?.contains("invalid_client") == true)
    }

    @Test func signInFetchesHistoryAndSignOutClearsItAndStopsEvents() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        await h.credentials.setSignedIn(false)
        let item = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
        await h.sync.signIn()
        await h.events.waitForConnection()
        #expect(h.sync.connected)
        #expect(h.sync.isSignedIn)
        #expect(h.sync.history.count == 1)
        #expect(h.clipboard.values == ["A cloud transcript"])
        await h.sync.signOut()
        #expect(h.sync.history.isEmpty)
        #expect(!h.sync.connected)
        #expect(!h.sync.isSignedIn)
        #expect(await h.events.disconnectCount > 0)
    }

    @Test func repeatedReconciliationDoesNotCopyTwice() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let item = transcript()
        HTTPStub.shared.configure([
            (200, "{\"items\":[\(item)]}"), (200, item),
            (200, "{\"items\":[\(item)]}"), (200, item),
        ])
        await h.sync.reconcile()
        await h.sync.reconcile()
        #expect(h.sync.connected)
        #expect(h.clipboard.values.count == 1)
        #expect(h.notifications.count == 1)
        #expect(h.defaults.stringArray(forKey: "copiedTranscriptIDs")?.count == 1)
    }

    @Test func manuallyCopyingAnOlderRecordCopiesItsFullTextEveryTime() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let olderID = UUID()
        let newerID = UUID()
        let older = transcript(
            id: olderID,
            markdown: "# Older record\\n\\nFirst line\\nSecond line\\nThird line\\nFourth line"
        )
        let newer = transcript(id: newerID, markdown: "Newer record")
        HTTPStub.shared.configure([
            (200, "{\"items\":[\(newer),\(older)]}"), (200, newer), (200, older),
        ])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let olderRecord = try #require(h.sync.history.first { $0.id == olderID })
        let newerRecord = try #require(h.sync.history.first { $0.id == newerID })
        h.sync.copy(newerRecord)
        h.sync.copy(olderRecord)
        h.sync.copy(olderRecord)
        let fullText = "# Older record\n\nFirst line\nSecond line\nThird line\nFourth line"
        #expect(h.clipboard.values == ["Newer record", fullText, fullText])

        HTTPStub.shared.configure([
            (200, "{\"items\":[\(newer),\(older)]}"), (200, newer), (200, older),
        ])
        await h.sync.reconcile()
        #expect(h.clipboard.values == ["Newer record", fullText, fullText])
    }

    @Test func systemClipboardWritesTheCompleteMarkdownToThePasteboard() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("voiceprompt-test-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("previous content", forType: .html)
        let text = "# Transcript\n\n- First point\n- Second point\n\nMore than three lines."
        SystemClipboard(pasteboard: pasteboard).copy(text)
        #expect(pasteboard.string(forType: .string) == text)
        #expect(pasteboard.string(forType: .html) == nil)
    }

    @Test func immediateTranscriptPastesByDefault() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let record = try decodedTranscript(markdown: "Paste this text")

        h.sync.prepareImmediateDelivery()
        await h.sync.receiveImmediate(record)

        #expect(h.textPaster.captureCount == 1)
        #expect(h.textPaster.pasteCount == 1)
        #expect(h.clipboard.values == ["Paste this text"])
    }

    @Test func immediateTranscriptCanDisableDirectPaste() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: "pasteQuickTranscription")
        let record = try decodedTranscript(markdown: "Copy only")

        h.sync.prepareImmediateDelivery()
        await h.sync.receiveImmediate(record)

        #expect(h.textPaster.captureCount == 1)
        #expect(h.textPaster.pasteCount == 0)
        #expect(h.clipboard.values == ["Copy only"])
    }

    @Test func immediateTranscriptReportsDirectPasteFailure() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.textPaster.result = .activationFailed
        let record = try decodedTranscript(markdown: "Copied after paste failure")

        h.sync.prepareImmediateDelivery()
        await h.sync.receiveImmediate(record)

        #expect(h.clipboard.values == ["Copied after paste failure"])
        #expect(h.textPaster.pasteCount == 1)
        #expect(h.sync.pasteError == TextPasteResult.activationFailed.failureMessage)

        h.sync.dismissPasteError()
        #expect(h.sync.pasteError == nil)
    }

    @Test func cloudDeletionRemovesOnlySelectedRecordWithoutChangingClipboard() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let selectedID = UUID()
        let selected = transcript(id: selectedID)
        let other = transcript()
        HTTPStub.shared.configure([
            (200, "{\"items\":[\(selected),\(other)]}"), (200, selected), (200, other),
        ])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let record = try #require(h.sync.history.first { $0.id == selectedID })
        h.sync.copy(record)
        HTTPStub.shared.configure([(204, "")])
        await h.sync.delete(record)
        #expect(h.sync.history.count == 1)
        #expect(h.sync.history.first?.id != selectedID)
        #expect(h.sync.deletionError == nil)
        #expect(h.sync.deletingTranscriptIDs.isEmpty)
        #expect(h.clipboard.values == ["A cloud transcript"])
        #expect(h.defaults.stringArray(forKey: "copiedTranscriptIDs") == [])
        #expect(HTTPStub.shared.recordedRequests.first?.httpMethod == "DELETE")
        #expect(HTTPStub.shared.recordedRequests.first?.url?.lastPathComponent == selectedID.uuidString)
    }

    @Test func failedDeletionPreservesTheRecordAndCanBeRetried() async throws {
        for status in [0, 401, 403, 503] {
            let h = harness()
            defer { h.defaults.removePersistentDomain(forName: h.suite) }
            let item = transcript()
            HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
            await h.sync.reconcile(automaticallyCopyNewest: false)
            let record = try #require(h.sync.history.first)
            HTTPStub.shared.configure([(status, "{\"detail\":\"Deletion unavailable\"}")])
            await h.sync.delete(record)
            #expect(h.sync.history.count == 1)
            #expect(h.sync.deletionError?.contains("Could not delete") == true)
            #expect(h.sync.deletingTranscriptIDs.isEmpty)
            #expect(h.clipboard.values.isEmpty)
            if status == 401 { #expect(!h.sync.isSignedIn) }
            HTTPStub.shared.configure([(204, "")])
            await h.sync.delete(record)
            #expect(h.sync.history.isEmpty)
            #expect(h.sync.deletionError == nil)
        }
    }

    @Test func processingCreatesSummaryRowWithoutCopyingOrReplacingOriginal() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let sourceID = UUID()
        let source = transcript(id: sourceID)
        HTTPStub.shared.configure([(200, "{\"items\":[\(source)]}"), (200, source)])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let record = try #require(h.sync.history.first)
        let summaryID = UUID()
        let summary = transcript(
            id: summaryID, markdown: "## Topics\\n- Planning",
            kind: "meeting_summary", sourceID: sourceID
        )
        HTTPStub.shared.configure([(201, summary)])
        await h.sync.summarize(record)
        #expect(h.sync.history.count == 2)
        #expect(h.sync.history.contains { $0.id == sourceID })
        #expect(h.sync.history.contains { $0.id == summaryID && $0.isMeetingSummary })
        #expect(h.sync.processingTranscriptIDs.isEmpty)
        #expect(h.sync.processingError == nil)
        #expect(h.clipboard.values.isEmpty)
        #expect(h.notifications.count == 0)
        let request = try #require(HTTPStub.shared.recordedRequests.first)
        #expect(request.url?.path == "/v1/transcripts/\(sourceID)/summarize")
        h.sync.copy(try #require(h.sync.history.first { $0.id == summaryID }))
        #expect(h.clipboard.values == ["## Topics\n- Planning"])
        HTTPStub.shared.configure([])
        await h.sync.summarize(try #require(h.sync.history.first { $0.id == summaryID }))
        #expect(HTTPStub.shared.recordedRequests.isEmpty)
    }

    @Test func processingFailureKeepsOriginalAndAllowsRetry() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let source = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(source)]}"), (200, source)])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let record = try #require(h.sync.history.first)
        HTTPStub.shared.configure([(502, "{\"detail\":\"Meeting summary generation failed\"}")])
        await h.sync.summarize(record)
        #expect(h.sync.history.count == 1)
        #expect(h.sync.processingError?.contains("Meeting summary generation failed") == true)
        #expect(h.sync.processingTranscriptIDs.isEmpty)
        h.sync.dismissProcessingError()
        #expect(h.sync.processingError == nil)
        HTTPStub.shared.configure([(201, transcript(kind: "meeting_summary", sourceID: record.id))])
        await h.sync.summarize(record)
        #expect(h.sync.history.count == 2)
        #expect(h.sync.processingError == nil)
    }

    @Test func processingDisablesDuplicateRequestsAndSignOutDiscardsLateResponses() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let source = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(source)]}"), (200, source)])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let record = try #require(h.sync.history.first)
        await h.credentials.pauseAccess()
        let processing = Task { await h.sync.summarize(record) }
        await h.credentials.waitForPausedAccess()
        #expect(h.sync.processingTranscriptIDs.contains(record.id))
        await h.sync.summarize(record)
        HTTPStub.shared.configure([(201, transcript(kind: "meeting_summary", sourceID: record.id))])
        await h.sync.signOut()
        await h.credentials.resumeAccess()
        await processing.value
        #expect(h.sync.history.isEmpty)
        #expect(h.sync.processingTranscriptIDs.isEmpty)
        #expect(h.sync.processingError == nil)
    }

    @Test func inFlightRefreshDoesNotDiscardNewlyProcessedSummary() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let source = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(source)]}"), (200, source)])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let record = try #require(h.sync.history.first)
        await h.credentials.pauseAccess()
        let refreshing = Task { await h.sync.reconcile(automaticallyCopyNewest: false) }
        await h.credentials.waitForPausedAccess()
        let summaryID = UUID()
        HTTPStub.shared.configure([(201, transcript(
            id: summaryID, kind: "meeting_summary", sourceID: record.id
        ))])
        await h.sync.summarize(record)
        HTTPStub.shared.configure([(200, "{\"items\":[\(source)]}"), (200, source)])
        await h.credentials.resumeAccess()
        await refreshing.value
        #expect(h.sync.history.count == 2)
        #expect(h.sync.history.contains { $0.id == summaryID && $0.isMeetingSummary })
    }

    @Test func reconciliationAndCompletionNeverAutoCopyMeetingSummaries() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let source = transcript(markdown: "Original")
        let summary = transcript(markdown: "## Topics\\n- Summary", kind: "meeting_summary")
        HTTPStub.shared.configure([
            (200, "{\"items\":[\(summary),\(source)]}"), (200, summary), (200, source),
        ])
        await h.sync.reconcile()
        #expect(h.clipboard.values == ["Original"])
        #expect(h.notifications.count == 1)
        let newSummary = transcript(markdown: "## Tasks\\n- Follow up", kind: "meeting_summary")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(Transcript.self, from: Data(newSummary.utf8))
        HTTPStub.shared.configure([(200, newSummary)])
        await h.sync.receiveCompletion(id: record.id)
        #expect(h.sync.history.count == 3)
        #expect(h.clipboard.values == ["Original"])
        #expect(h.notifications.count == 1)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func historyMenuKeepsItsSizeWhileDeletingRows(colorScheme: ColorScheme) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        HTTPStub.shared.configure([(200, "{\"items\":[]}")])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let records = try (0..<3).map { try decodedTranscript(markdown: "Transcript \($0)") }
        for record in records {
            await h.sync.receiveImmediate(record)
        }
        let controller = transcriptionController(h, recorder: TestQuickRecorder())
        let overlayPresentation = TranscriptionOverlayPresentation()
        let hostingView = NSHostingView(rootView: HistoryMenuView(
            synchronizer: h.sync,
            transcription: controller,
            overlayPresentation: overlayPresentation,
            shortcutName: "Menu only",
            openSettings: {}
        ).environment(\.colorScheme, colorScheme))
        hostingView.appearance = NSAppearance(named: colorScheme == .light ? .aqua : .darkAqua)
        let window = NSPanel(
            contentRect: NSRect(x: 100, y: 100, width: 480, height: 700),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        window.contentView = hostingView
        window.orderFront(nil)
        hostingView.layoutSubtreeIfNeeded()
        window.setContentSize(hostingView.fittingSize)
        let initialHeight = window.frame.height

        for record in records {
            HTTPStub.shared.configure([(204, "")])
            await h.sync.delete(record)
            try await Task.sleep(for: .milliseconds(50))
            hostingView.layoutSubtreeIfNeeded()
            window.setContentSize(hostingView.fittingSize)
            window.layoutIfNeeded()
            #expect(abs(window.frame.height - initialHeight) < 1)
            #expect(abs(window.contentLayoutRect.height - hostingView.fittingSize.height) < 1)
            #expect(hostingView.frame.width == 480)
        }
        #expect(h.sync.history.isEmpty)
        let bitmap = try #require(hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds))
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        Attachment.record(data, named: "empty-history-\(colorScheme == .light ? "light" : "dark").png")

        await h.sync.receiveImmediate(try decodedTranscript(markdown: "New transcript after clearing history"))
        try await Task.sleep(for: .milliseconds(50))
        hostingView.layoutSubtreeIfNeeded()
        window.setContentSize(hostingView.fittingSize)
        window.layoutIfNeeded()
        #expect(abs(window.frame.height - initialHeight) < 1)
        #expect(abs(window.contentLayoutRect.height - hostingView.fittingSize.height) < 1)

        window.contentView = NSView()
        let reopened = NSHostingView(rootView: HistoryMenuView(
            synchronizer: h.sync,
            transcription: controller,
            overlayPresentation: overlayPresentation,
            shortcutName: "Menu only",
            openSettings: {}
        ).environment(\.colorScheme, colorScheme))
        reopened.appearance = hostingView.appearance
        window.contentView = reopened
        reopened.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()
        #expect(window.frame.height < initialHeight)
        #expect(abs(window.contentLayoutRect.height - reopened.fittingSize.height) < 1)
        window.orderOut(nil)
    }

    @Test func alreadyDeletedCloudRecordIsRemovedLocally() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let item = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let record = try #require(h.sync.history.first)
        HTTPStub.shared.configure([(404, "{\"detail\":\"Transcript not found\"}")])
        await h.sync.delete(record)
        #expect(h.sync.history.isEmpty)
        #expect(h.sync.deletionError == nil)
    }

    @Test func deletionWaitsForAcknowledgmentAndRejectsDuplicateRequests() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let item = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let record = try #require(h.sync.history.first)
        HTTPStub.shared.configure([(204, "")])
        await h.credentials.pauseAccess()
        let deleting = Task { await h.sync.delete(record) }
        await h.credentials.waitForPausedAccess()
        #expect(h.sync.history.count == 1)
        #expect(h.sync.deletingTranscriptIDs.contains(record.id))
        await h.sync.delete(record)
        #expect(HTTPStub.shared.recordedRequests.isEmpty)
        await h.credentials.resumeAccess()
        await deleting.value
        #expect(h.sync.history.isEmpty)
        #expect(HTTPStub.shared.recordedRequests.count == 1)
    }

    @Test func staleRefreshCannotRestoreADeletedRecord() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let item = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let record = try #require(h.sync.history.first)
        await h.credentials.pauseAccess()
        let refreshing = Task { await h.sync.reconcile() }
        await h.credentials.waitForPausedAccess()
        HTTPStub.shared.configure([(204, "")])
        await h.sync.delete(record)
        HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
        await h.credentials.resumeAccess()
        await refreshing.value
        #expect(h.sync.history.isEmpty)
        #expect(h.clipboard.values.isEmpty)
        #expect(h.sync.connected)
        let requests = HTTPStub.shared.recordedRequests.count
        await h.sync.receiveCompletion(id: record.id)
        #expect(HTTPStub.shared.recordedRequests.count == requests)
    }

    @Test func inFlightCompletionCannotRestoreADeletedRecord() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let item = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let record = try #require(h.sync.history.first)
        await h.credentials.pauseAccess()
        let completion = Task { await h.sync.receiveCompletion(id: record.id) }
        await h.credentials.waitForPausedAccess()
        HTTPStub.shared.configure([(204, "")])
        await h.sync.delete(record)
        HTTPStub.shared.configure([(200, item)])
        await h.credentials.resumeAccess()
        await completion.value
        #expect(h.sync.history.isEmpty)
        #expect(h.clipboard.values.isEmpty)
        #expect(h.notifications.count == 0)
    }

    @Test func deletionFinishingAfterSignOutDoesNotChangeNewAccountState() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let item = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
        await h.sync.reconcile(automaticallyCopyNewest: false)
        let record = try #require(h.sync.history.first)
        await h.credentials.pauseAccess()
        let deleting = Task { await h.sync.delete(record) }
        await h.credentials.waitForPausedAccess()
        await h.sync.signOut()
        HTTPStub.shared.configure([(503, "{\"detail\":\"Deletion unavailable\"}")])
        await h.credentials.resumeAccess()
        await deleting.value
        #expect(!h.sync.isSignedIn)
        #expect(h.sync.history.isEmpty)
        #expect(h.sync.deletingTranscriptIDs.isEmpty)
        #expect(h.sync.deletionError == nil)
    }

    @Test func remotelyDeletedRecordsDoNotBreakRefreshOrCompletionHandling() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let item = transcript()
        HTTPStub.shared.configure([
            (200, "{\"items\":[\(item)]}"), (404, "{\"detail\":\"Transcript not found\"}"),
        ])
        await h.sync.reconcile()
        #expect(h.sync.history.isEmpty)
        #expect(h.sync.connected)
        #expect(h.sync.lastError == nil)
        HTTPStub.shared.configure([(404, "{\"detail\":\"Transcript not found\"}")])
        await h.sync.receiveCompletion(id: UUID())
        #expect(h.sync.connected)
        #expect(h.sync.lastError == nil)
        #expect(h.clipboard.values.isEmpty)
    }

    @Test func menuPreviewIsSingleLineAndBoundedWithoutChangingTheTranscript() {
        #expect(TranscriptMenuItem.preview("# Heading\n\nFirst\tsecond") == "# Heading First second")
        #expect(TranscriptMenuItem.preview(" \n\t") == "Empty transcript")
        let longText = String(repeating: "a", count: 100)
        #expect(TranscriptMenuItem.preview(longText) == String(repeating: "a", count: 80) + "...")
        #expect(TranscriptMenuItem.preview(String(repeating: "b", count: 80)).count == 80)
    }

    @Test func settingsReopensTheSameFocusableWindow() throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let controller = SettingsWindowController()
        h.defaults.set(false, forKey: "quickTranscriptionShortcutEnabled")
        let shortcut = GlobalShortcutManager(defaults: h.defaults) {}
        controller.show(synchronizer: h.sync, shortcut: shortcut)
        let window = try #require(controller.window)
        defer { window.close() }
        #expect(window.isVisible)
        #expect(window.canBecomeKey)
        #expect(window.title == "VoicePrompt Settings")
        window.close()
        #expect(!window.isVisible)
        controller.show(synchronizer: h.sync, shortcut: shortcut)
        #expect(controller.window === window)
        #expect(window.isVisible)
        #expect(window.canBecomeKey)
    }

    @Test func disabledGlobalShortcutConfigurationPersists() {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: "quickTranscriptionShortcutEnabled")
        let manager = GlobalShortcutManager(defaults: h.defaults) {}
        let configured = GlobalShortcutManager.Shortcut(
            keyCode: UInt32(kVK_ANSI_R),
            modifiers: UInt32(cmdKey | optionKey),
            displayName: "⌥⌘R"
        )

        manager.updateShortcut(configured)

        let restored = GlobalShortcutManager(defaults: h.defaults) {}
        #expect(!restored.isEnabled)
        #expect(restored.shortcut == configured)
    }

    @Test func quickTranscriptionRefinementDefaultsOnAndPersistsOff() throws {
        let suite = "quick-refinement-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(QuickTranscriptionDefaults.shouldRefine(in: defaults))
        defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        #expect(!QuickTranscriptionDefaults.shouldRefine(in: defaults))
    }

    private func transcriptionController(
        _ h: Harness, recorder: TestQuickRecorder, fileManager: FileManager = .default,
        streamConnector: (any DictationStreamConnecting)? = nil, clock: TestClock? = nil
    ) -> TranscriptionController {
        TranscriptionController(
            client: APIClient(
                baseURL: URL(string: "https://voiceprompt.test/")!,
                credentials: h.credentials, session: HTTPStub.session()
            ),
            synchronizer: h.sync, clipboard: h.clipboard, defaults: h.defaults,
            recorder: recorder, fileManager: fileManager,
            streamConnector: streamConnector,
            now: { clock?.now ?? Date() }
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while !condition(), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    private func waitForTranscription(_ controller: TranscriptionController) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while controller.activeTranscriptions > 0, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(controller.activeTranscriptions == 0)
        #expect(controller.refiningTranscriptions == 0)
        #expect(controller.refinementRequestedTranscriptions == 0)
    }

    @Test func quickRecordingsUseDurableApplicationSupport() {
        let expected = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "VoicePrompt/QuickRecordings", directoryHint: .isDirectory)
        #expect(TranscriptionController.recordingDirectory == expected)
    }

    @Test(arguments: [500, 0])
    func failedTranscriptionKeepsAudioAfterDismissalAnotherRecordingAndRestart(status: Int) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let response = (status, "{\"detail\":\"PropertyValueTooLarge\"}")
        HTTPStub.shared.configure([response, response])
        let recorder = TestQuickRecorder(failsToStop: false)
        var controller: TranscriptionController? = transcriptionController(h, recorder: recorder)
        await controller?.startListening()
        await controller?.stopListening()
        let recording = try #require(await recorder.recordings.first)
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        try await waitForTranscription(try #require(controller))

        #expect(try Data(contentsOf: recording.fileURL) == Data("test-audio".utf8))
        #expect(controller?.lastError?.contains("Audio saved at: \(recording.fileURL.path)") == true)
        if status == 500 {
            #expect(controller?.lastError?.contains("PropertyValueTooLarge") == true)
        }
        #expect(h.sync.history.isEmpty)
        #expect(h.clipboard.values.isEmpty)
        #expect(h.textPaster.pasteCount == 0)
        #expect(h.notifications.count == 0)

        controller?.dismissError()
        #expect(controller?.lastError == nil)
        #expect(FileManager.default.fileExists(atPath: recording.fileURL.path))
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        HTTPStub.shared.configure([(201, transcript(markdown: "The next recording"))])
        await controller?.startListening()
        #expect(controller?.captureState == .listening)
        await controller?.stopListening()
        try await waitForTranscription(try #require(controller))
        let nextRecording = try #require(await recorder.recordings.last)
        #expect(nextRecording.fileURL != recording.fileURL)
        #expect(!FileManager.default.fileExists(atPath: nextRecording.fileURL.path))
        #expect(h.clipboard.values == ["The next recording"])
        #expect(controller?.lastError == nil)

        controller = nil
        let restarted = transcriptionController(h, recorder: TestQuickRecorder())
        await restarted.startListening()
        await restarted.cancelListening()
        #expect(try Data(contentsOf: recording.fileURL) == Data("test-audio".utf8))
    }

    @Test(arguments: [false, true])
    func successfulTranscriptionDeletesOnlyItsOwnAudio(refine: Bool) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(refine, forKey: QuickTranscriptionDefaults.refine)
        let response = (201, transcript(markdown: "Completed recording", refined: refine ? true : nil))
        HTTPStub.shared.configure([response, response])
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder)
        await controller.startListening()
        await controller.stopListening()
        let recording = try #require(await recorder.recordings.first)
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        try await waitForTranscription(controller)

        #expect(!FileManager.default.fileExists(atPath: recording.fileURL.path))
        #expect(controller.lastError == nil)
        #expect(controller.captureState == .idle)
        #expect(h.clipboard.values == ["Completed recording"])
        #expect(h.textPaster.pasteCount == 1)
        #expect(h.notifications.count == 1)
    }

    @Test(arguments: [Bool?.none, Bool?.some(false)])
    func missingRefinementConfirmationRetainsAudioWithoutDeliveringSuccess(refined: Bool?) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let response = (201, transcript(refined: refined))
        HTTPStub.shared.configure([response, response])
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder)
        await controller.startListening()
        await controller.stopListening()
        let recording = try #require(await recorder.recordings.first)
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        try await waitForTranscription(controller)

        #expect(try Data(contentsOf: recording.fileURL) == Data("test-audio".utf8))
        #expect(controller.lastError?.contains("did not confirm the requested refinement") == true)
        #expect(controller.lastError?.contains("Audio saved at: \(recording.fileURL.path)") == true)
        #expect(h.sync.history.isEmpty)
        #expect(h.clipboard.values.isEmpty)
        #expect(h.textPaster.pasteCount == 0)
        #expect(h.notifications.count == 0)
    }

    @Test func cleanupFailureSurfacesTheSavedAudioPathAfterSuccessfulDelivery() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let response = (201, transcript(refined: true))
        HTTPStub.shared.configure([response, response])
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder, fileManager: FailingRecordingCleanup())
        await controller.startListening()
        await controller.stopListening()
        let recording = try #require(await recorder.recordings.first)
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        try await waitForTranscription(controller)

        #expect(FileManager.default.fileExists(atPath: recording.fileURL.path))
        #expect(controller.lastError?.contains("could not be deleted") == true)
        #expect(controller.lastError?.contains("Audio saved at: \(recording.fileURL.path)") == true)
        #expect(h.clipboard.values == ["A cloud transcript"])
        #expect(h.notifications.count == 1)
        controller.dismissError()
        await controller.startListening()
        await controller.cancelListening()
        #expect(FileManager.default.fileExists(atPath: recording.fileURL.path))
    }

    @Test func earlierTranscriptionFailureDoesNotInterruptANewCapture() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        HTTPStub.shared.configure([(500, "{\"detail\":\"PropertyValueTooLarge\"}")])
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder)
        await h.credentials.pauseAccess()
        await controller.startListening()
        await controller.stopListening()
        let recording = try #require(await recorder.recordings.first)
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        await h.credentials.waitForPausedAccess()
        await controller.startListening()
        await recorder.emit(duration: 12, session: 1)
        #expect(controller.activeTranscriptions == 1)
        #expect(controller.captureState == .listening)
        await h.credentials.resumeAccess()
        try await waitForTranscription(controller)

        #expect(controller.captureState == .listening)
        #expect(controller.recordingTime == "00:12")
        #expect(controller.lastError?.contains(recording.fileURL.path) == true)
        await controller.cancelListening()
        #expect(controller.captureState == .idle)
        #expect(controller.recordingTime == "00:00")
        #expect(FileManager.default.fileExists(atPath: recording.fileURL.path))
    }

    @Test func cancellationCleanupFailureIsVisibleAndDoesNotBlockAnotherCapture() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let fileURL = TranscriptionController.recordingDirectory.appending(path: "\(UUID()).m4a")
        let recorder = TestQuickRecorder(cancellationError: QuickRecordingEngine.RecordingError.cleanupFailed(
            fileURL: fileURL, underlying: CocoaError(.fileWriteNoPermission)
        ))
        let controller = transcriptionController(h, recorder: recorder)
        await controller.startListening()
        await recorder.emit(duration: 12)
        await controller.cancelListening()

        #expect(controller.captureState == .idle)
        #expect(controller.recordingTime == "00:00")
        #expect(controller.lastError?.contains("could not be deleted") == true)
        #expect(controller.lastError?.contains("Audio saved at: \(fileURL.path)") == true)
        await controller.startListening()
        #expect(controller.captureState == .listening)
        await controller.cancelListening()
    }

    @Test func recordingTimerUsesAudioDurationAndDoesNotResetWhenResizing() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let recorder = TestQuickRecorder()
        let controller = transcriptionController(h, recorder: recorder)
        let presentation = TranscriptionOverlayPresentation()
        #expect(controller.recordingTime == "00:00")
        await controller.startListening()
        presentation.update(captureState: controller.captureState, hasError: false)
        for (duration, expected) in [
            (0.0, "00:00"), (0.99, "00:00"), (1.0, "00:01"), (59.99, "00:59"),
            (60.0, "01:00"), (65.0, "01:05"), (3599.0, "59:59"), (3600.0, "60:00"),
            (6000.0, "100:00"),
        ] {
            await recorder.emit(duration: duration)
            presentation.setMinimized(false)
            #expect(controller.recordingTime == expected)
            presentation.setMinimized(true)
            #expect(controller.recordingDuration == duration)
            #expect(controller.recordingTime == expected)
        }
        await controller.cancelListening()
        #expect(controller.recordingTime == "00:00")
        #expect(controller.captureState == .idle)
    }

    @Test func cancelledAndPreviousRecordingsCannotUpdateTheNewTimer() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let recorder = TestQuickRecorder()
        let controller = transcriptionController(h, recorder: recorder)
        await controller.startListening()
        await recorder.emit(duration: 10)
        await controller.cancelListening()
        await recorder.emit(duration: 20)
        #expect(controller.recordingTime == "00:00")
        await controller.startListening()
        await recorder.emit(duration: 30, session: 0)
        #expect(controller.recordingTime == "00:00")
        await recorder.emit(duration: 2, session: 1)
        #expect(controller.recordingTime == "00:02")
        await controller.cancelListening()
        #expect(await recorder.cancelCount == 2)
    }

    @Test func recordingFailuresLeaveNoRunningTimer() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let denied = transcriptionController(h, recorder: TestQuickRecorder(failsToStart: true))
        await denied.startListening()
        #expect(denied.captureState == .idle)
        #expect(denied.recordingTime == "00:00")
        #expect(denied.lastError != nil)

        let recorder = TestQuickRecorder()
        let controller = transcriptionController(h, recorder: recorder)
        await controller.startListening()
        await recorder.emit(duration: 65)
        await controller.stopListening()
        await recorder.emit(duration: 66)
        #expect(controller.captureState == .idle)
        #expect(controller.recordingTime == "00:00")
        #expect(controller.lastError != nil)
    }

    @Test func stopResetsTimerAndStillDeliversTheTranscription() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        HTTPStub.shared.configure([(201, transcript(markdown: "Recorded from the HUD"))])
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder)
        await controller.startListening()
        await recorder.emit(duration: 65)
        await controller.stopListening()
        #expect(controller.recordingTime == "00:00")
        #expect(controller.captureState == .idle)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while controller.activeTranscriptions > 0, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(controller.activeTranscriptions == 0)
        #expect(controller.lastError == nil)
        #expect(h.clipboard.values == ["Recorded from the HUD"])
        await recorder.emit(duration: 66)
        #expect(controller.recordingTime == "00:00")
    }

    @Test func liveTranscriptionDefaultsOnAndPersistsOff() throws {
        let suite = "quick-live-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(QuickTranscriptionDefaults.shouldTranscribeLive(in: defaults))
        defaults.set(false, forKey: QuickTranscriptionDefaults.liveTranscription)
        #expect(!QuickTranscriptionDefaults.shouldTranscribeLive(in: defaults))
    }

    @Test(arguments: [false, true])
    func liveDictationSavesTheStreamedTextWithoutUploadingTheAudio(refine: Bool) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(refine, forKey: QuickTranscriptionDefaults.refine)
        h.defaults.set("  Use bullet points.  ", forKey: QuickTranscriptionDefaults.refinementInstructions)
        // With refinement the phase monitor also polls the session, so both requests need a response.
        let response = (201, transcript(markdown: "Hello world", refined: refine ? true : nil))
        HTTPStub.shared.configure([response, response])
        let relay = TestDictationRelay()
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder, streamConnector: relay)
        await controller.startListening()
        #expect(controller.showsLiveText)
        #expect(controller.liveText.isEmpty)
        await recorder.capture(seconds: 0.25)
        try await waitUntil { controller.liveText == "hello wor" }
        await controller.stopListening()
        #expect(!controller.showsLiveText)
        #expect(controller.liveText.isEmpty)
        let recording = try #require(await recorder.recordings.first)
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        try await waitForTranscription(controller)

        #expect(controller.lastError == nil)
        #expect(h.clipboard.values == ["Hello world"])
        #expect(h.textPaster.pasteCount == 1)
        #expect(!FileManager.default.fileExists(atPath: recording.fileURL.path))
        #expect(relay.requestedLanguages == ["auto"])
        #expect(relay.receivedBytes == 8_000)
        #expect(relay.allConnectionsClosed)
        let requests = HTTPStub.shared.recordedRequests
        #expect(!requests.contains { $0.url?.path == "/v1/transcriptions" })
        let index = try #require(requests.firstIndex { $0.url?.path == "/v1/dictation/transcripts" })
        #expect(requests[index].httpMethod == "POST")
        #expect(requests[index].value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(
            JSONSerialization.jsonObject(with: HTTPStub.shared.recordedRequestBodies[index]) as? [String: Any]
        )
        #expect(body["session_id"] as? String == recording.sessionID.uuidString)
        #expect(body["text"] as? String == "Hello world")
        #expect(body["refine"] as? Bool == refine)
        #expect(body["refinement_instructions"] as? String == (refine ? "Use bullet points." : nil))
    }

    @Test func meetingHelperKeepsMinutesWithContextWithoutInterruptingLiveDictation() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        h.defaults.set(true, forKey: QuickTranscriptionDefaults.meetingHelper)
        HTTPStub.shared.configure([
            (200, """
            {"operations":[
              {"op":"add","kind":"decision","text":"Ship Friday."},
              {"op":"add","kind":"action_item","text":"Prepare release notes."},
              {"op":"add","kind":"open_question","text":"Who monitors rollout?"}
            ]}
            """),
            (200, """
            {"operations":[
              {"op":"update","id":"D1","text":"Ship Friday after QA."},
              {"op":"resolve","id":"A1","status":"done","note":"Notes drafted"},
              {"op":"resolve","id":"Q1","status":"answered","note":"Deleted items stay deleted"}
            ]}
            """),
            (201, transcript(markdown: "We decided to ship Friday.")),
        ])
        let relay = TestDictationRelay(transcript: "We decided to ship Friday.")
        let recorder = TestQuickRecorder(failsToStop: false)
        let clock = TestClock()
        let controller = transcriptionController(h, recorder: recorder, streamConnector: relay, clock: clock)

        await controller.startListening()
        await recorder.capture(seconds: 31)
        try await waitUntil { controller.meetingInsights.count == 3 && !controller.meetingHelperIsAnalyzing }

        #expect(controller.captureState == .listening)
        #expect(controller.meetingInsights.map(\.id) == ["D1", "A1", "Q1"])
        #expect(controller.unreadMeetingInsights == 3)
        #expect(controller.highlightedMeetingInsightIDs == ["D1", "A1", "Q1"])
        #expect(controller.meetingHelperError == nil)
        controller.copyMeetingInsightsAsMarkdown()
        #expect(h.clipboard.values == [
            """
            ## Decisions
            - Ship Friday.

            ## Action items
            - [ ] Prepare release notes.

            ## Open questions
            - Who monitors rollout?
            """
        ])
        controller.deleteMeetingInsight(id: "Q1")
        controller.markMeetingInsightsSeen()
        #expect(controller.meetingInsights.map(\.id) == ["D1", "A1"])

        clock.now += 30
        await recorder.capture(seconds: 31)
        try await waitUntil { controller.meetingInsights.first?.text == "Ship Friday after QA." }

        #expect(controller.meetingInsights == [
            MeetingInsight(id: "D1", kind: .decision, text: "Ship Friday after QA."),
            MeetingInsight(
                id: "A1", kind: .actionItem, status: .done, text: "Prepare release notes.", note: "Notes drafted"
            ),
        ])
        #expect(controller.unreadMeetingInsights == 2)
        await controller.stopListening()
        try await waitForTranscription(controller)

        let requests = HTTPStub.shared.recordedRequests
        #expect(requests.map { $0.url?.path } == [
            "/v1/meeting/analyze", "/v1/meeting/analyze", "/v1/dictation/transcripts",
        ])
        let first = try #require(
            JSONSerialization.jsonObject(with: HTTPStub.shared.recordedRequestBodies[0]) as? [String: Any]
        )
        #expect(first["transcript"] as? String == "")
        #expect(first["new_transcript"] as? String == "We decided to ship Friday.")
        #expect((first["items"] as? [Any])?.isEmpty == true)
        let second = try #require(
            JSONSerialization.jsonObject(with: HTTPStub.shared.recordedRequestBodies[1]) as? [String: Any]
        )
        #expect(second["digest"] as? String == "")
        #expect(second["expired_transcript"] as? String == "")
        #expect(second["transcript"] as? String == "We decided to ship Friday.")
        #expect(second["new_transcript"] as? String == "We decided to ship Friday.")
        #expect(second["dismissed"] as? [String] == ["Who monitors rollout?"])
        let items = try #require(second["items"] as? [[String: String]])
        #expect(items == [
            ["id": "D1", "kind": "decision", "status": "open", "text": "Ship Friday."],
            ["id": "A1", "kind": "action_item", "status": "open", "text": "Prepare release notes."],
        ])
        #expect(h.clipboard.values.last == "We decided to ship Friday.")
    }

    @Test(arguments: [true, false])
    func unusableLiveDictationFallsBackToUploadingTheRecording(rejected: Bool) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        HTTPStub.shared.configure([(201, transcript(markdown: "Uploaded recording"))])
        // A backend without live dictation refuses the stream; a silent stream confirms only blank text.
        let relay = rejected
            ? TestDictationRelay(rejection: .rejected(code: "forbidden"))
            : TestDictationRelay(transcript: "  ")
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder, streamConnector: relay)
        await controller.startListening()
        await recorder.capture(seconds: 0.25)
        if rejected {
            // A refused stream cannot recover, so the HUD drops its live layout while still recording.
            try await waitUntil { !controller.isLiveTranscriptionActive }
            #expect(controller.captureState == .listening)
        } else {
            #expect(controller.showsLiveText)
        }
        await controller.stopListening()
        let recording = try #require(await recorder.recordings.first)
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        try await waitForTranscription(controller)

        #expect(controller.lastError == nil)
        #expect(h.clipboard.values == ["Uploaded recording"])
        #expect(HTTPStub.shared.recordedRequests.map { $0.url?.path } == ["/v1/transcriptions"])
        #expect(relay.connectionCount == 1)
        #expect(!FileManager.default.fileExists(atPath: recording.fileURL.path))
    }

    @Test func disabledLiveTranscriptionUploadsTheRecordingWithoutStreaming() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.liveTranscription)
        HTTPStub.shared.configure([(201, transcript(markdown: "Uploaded recording"))])
        let relay = TestDictationRelay()
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder, streamConnector: relay)
        await controller.startListening()
        #expect(controller.captureState == .listening)
        #expect(!controller.isLiveTranscriptionActive)
        #expect(!controller.showsLiveText)
        await recorder.capture(seconds: 0.25)
        await controller.stopListening()
        let recording = try #require(await recorder.recordings.first)
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        try await waitForTranscription(controller)

        #expect(relay.connectionCount == 0)
        #expect(HTTPStub.shared.recordedRequests.map { $0.url?.path } == ["/v1/transcriptions"])
        #expect(h.clipboard.values == ["Uploaded recording"])
    }

    @Test func failedLiveDictationSaveKeepsTheRecordingWithoutUploadingIt() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        HTTPStub.shared.configure([(503, "{\"detail\":\"Transcript storage unavailable\"}")])
        let relay = TestDictationRelay()
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder, streamConnector: relay)
        await controller.startListening()
        await recorder.capture(seconds: 0.25)
        await controller.stopListening()
        let recording = try #require(await recorder.recordings.first)
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        try await waitForTranscription(controller)

        #expect(try Data(contentsOf: recording.fileURL) == Data("test-audio".utf8))
        #expect(controller.lastError?.contains("Transcript storage unavailable") == true)
        #expect(controller.lastError?.contains("Audio saved at: \(recording.fileURL.path)") == true)
        #expect(HTTPStub.shared.recordedRequests.map { $0.url?.path } == ["/v1/dictation/transcripts"])
        #expect(h.sync.history.isEmpty)
        #expect(h.clipboard.values.isEmpty)
    }

    @Test func cancellingOrFailingToStartARecordingEndsLiveDictation() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        HTTPStub.shared.configure([])
        let relay = TestDictationRelay()
        let recorder = TestQuickRecorder()
        let controller = transcriptionController(h, recorder: recorder, streamConnector: relay)
        await controller.startListening()
        await recorder.capture(seconds: 0.25)
        try await waitUntil { controller.liveText == "hello wor" }
        await controller.cancelListening()
        #expect(controller.captureState == .idle)
        #expect(!controller.isLiveTranscriptionActive)
        #expect(controller.liveText.isEmpty)
        #expect(await recorder.cancelCount == 1)
        try await waitUntil { relay.allConnectionsClosed }

        let denied = transcriptionController(
            h, recorder: TestQuickRecorder(failsToStart: true), streamConnector: relay
        )
        await denied.startListening()
        #expect(denied.captureState == .idle)
        #expect(!denied.isLiveTranscriptionActive)
        #expect(denied.lastError != nil)
        try await waitUntil { relay.allConnectionsClosed }
        #expect(HTTPStub.shared.recordedRequests.isEmpty)
    }

    @Test(arguments: [false, true])
    func hudVisibilityChangesImmediatelyWithoutAnotherControllerUpdate(expanded: Bool) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: "quickTranscriptionShortcutEnabled")
        let controller = transcriptionController(h, recorder: TestQuickRecorder())
        let shortcut = GlobalShortcutManager(defaults: h.defaults) {}
        let presentation = TranscriptionOverlayPresentation()
        let existingWindows = NSApp.windows
        let overlay = TranscriptionOverlayController(
            controller: controller, shortcut: shortcut, presentation: presentation
        )
        await controller.startListening()
        overlay.update()
        let panel = try #require(NSApp.windows.first { window in
            window is NSPanel && !existingWindows.contains { $0 === window }
        })
        defer { panel.orderOut(nil) }
        #expect(panel.isVisible)

        if expanded { presentation.setMinimized(false) }
        for _ in 0..<3 {
            presentation.setHidden(true)
            #expect(presentation.isHidden)
            #expect(!panel.isVisible)
            presentation.setHidden(false)
            #expect(!presentation.isHidden)
            #expect(panel.isVisible)
        }

        presentation.setHidden(true)
        controller.show(NSError(domain: "HUDVisibilityTests", code: 1))
        overlay.update()
        #expect(panel.isVisible)
        #expect(!presentation.isHidden)
        #expect(!presentation.isMinimized)

        controller.dismissError()
        overlay.update()
        presentation.setHidden(true)
        #expect(!panel.isVisible)
        await controller.cancelListening()
        overlay.update()
        #expect(!panel.isVisible)
        #expect(!presentation.isHidden)
    }

    @Test(arguments: [0, 1, 2])
    func expandedHUDResizesAndKeepsItsSizeAcrossUpdatesAndMinimizing(mode: Int) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: "quickTranscriptionShortcutEnabled")
        h.defaults.set(mode == 2, forKey: QuickTranscriptionDefaults.meetingHelper)
        if mode == 2 {
            HTTPStub.shared.configure([(200, """
            {"operations":[
              {"op":"add","kind":"decision","text":"Ship Friday after QA signs off."},
              {"op":"add","kind":"action_item","text":"Prepare release notes and the rollout checklist."},
              {"op":"add","kind":"open_question","text":"Who monitors the rollout and handles rollback?"}
            ]}
            """)])
        }
        let recorder = TestQuickRecorder()
        let words = String(repeating: "Meeting transcript with enough words to scroll. ", count: 100)
        let controller = transcriptionController(
            h, recorder: recorder,
            streamConnector: mode > 0 ? TestDictationRelay(hypothesis: words, transcript: words) : nil
        )
        let shortcut = GlobalShortcutManager(defaults: h.defaults) {}
        let presentation = TranscriptionOverlayPresentation()
        let existingWindows = NSApp.windows
        let overlay = TranscriptionOverlayController(
            controller: controller, shortcut: shortcut, presentation: presentation
        )
        await controller.startListening()
        if mode > 0 {
            await recorder.capture(seconds: mode == 2 ? 31 : 0.1)
            try await waitUntil { controller.liveText.hasSuffix(words.trimmingCharacters(in: .whitespaces)) }
            if mode == 2 {
                try await waitUntil { controller.meetingInsights.count == 3 && !controller.meetingHelperIsAnalyzing }
            }
        }
        overlay.update()
        let panel = try #require(NSApp.windows.first { window in
            window is NSPanel && !existingWindows.contains { $0 === window }
        })
        defer { panel.orderOut(nil) }
        panel.orderOut(nil)
        let resizingPanel = try #require(panel as? TranscriptionPanel)
        #expect(!resizingPanel.allowsUserResize)
        presentation.setMinimized(false)
        try await waitUntil { resizingPanel.allowsUserResize }
        panel.orderFrontRegardless()
        #expect(resizingPanel.allowsUserResize)

        let minimum = TranscriptionOverlayLayout.size(
            isMinimized: false, hasError: false, isLive: mode > 0, meetingHelperEnabled: mode == 2
        )
        #expect(resizingPanel.minimumResizeSize == minimum)
        let screen = try #require(panel.screen).visibleFrame
        panel.setFrameOrigin(NSPoint(x: screen.minX + 40, y: screen.maxY - minimum.height - 40))
        func scrollViews(in view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap { scrollViews(in: $0) }
        }
        let content = try #require(panel.contentView)
        try await Task.sleep(for: .milliseconds(50))
        content.layoutSubtreeIfNeeded()
        let originalScrollHeights = scrollViews(in: content).map(\.frame.height)
        #expect(originalScrollHeights.count == mode)

        let enlarged = NSSize(width: minimum.width + 160, height: minimum.height + 180)
        func resizeArea(in view: NSView) -> NSView? {
            if view.identifier?.rawValue == "recording-hud-resize-area" { return view }
            return view.subviews.lazy.compactMap { resizeArea(in: $0) }.first
        }
        let handle = try #require(resizeArea(in: content))
        let handlePoint = handle.convert(NSPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        let contentParent = try #require(content.superview)
        #expect(content.hitTest(contentParent.convert(handlePoint, from: nil)) === handle)
        #expect(handle.acceptsFirstMouse(for: nil))
        let start = panel.convertPoint(toScreen: handlePoint)
        let originalFrame = panel.frame
        #expect(resizingPanel.minimumResizeSize == minimum)
        func sendMouse(_ type: NSEvent.EventType, at screenPoint: NSPoint) throws {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: panel.convertPoint(fromScreen: screenPoint),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
            ))
            panel.sendEvent(event)
        }
        try sendMouse(.leftMouseDown, at: start)
        #expect(resizingPanel.isResizingWithHandle)
        try sendMouse(.leftMouseDragged, at: NSPoint(x: start.x - 100, y: start.y + 100))
        #expect(panel.frame.size == minimum)
        try sendMouse(.leftMouseDragged, at: NSPoint(x: screen.maxX + 500, y: screen.minY - 500))
        #expect(panel.frame.maxX == screen.maxX)
        #expect(panel.frame.minY == screen.minY)
        #expect(panel.frame.minX == originalFrame.minX)
        #expect(panel.frame.maxY == originalFrame.maxY)
        let end = NSPoint(x: start.x + 160, y: start.y - 180)
        try sendMouse(.leftMouseDragged, at: end)
        #expect(panel.frame.size == enlarged)
        #expect(panel.frame.minX == originalFrame.minX)
        #expect(panel.frame.maxY == originalFrame.maxY)
        overlay.update()
        #expect(panel.frame.size == enlarged)
        try sendMouse(.leftMouseUp, at: end)
        #expect(!resizingPanel.isResizingWithHandle)
        try await Task.sleep(for: .milliseconds(50))
        content.layoutSubtreeIfNeeded()
        #expect(content.frame.size == enlarged)
        let enlargedScrollHeights = scrollViews(in: content).map(\.frame.height)
        if mode > 0 {
            #expect(zip(originalScrollHeights, enlargedScrollHeights).contains { $1 > $0 + 150 },
                    "Scroll heights: \(originalScrollHeights) -> \(enlargedScrollHeights)")
        }

        for _ in 0..<3 {
            overlay.update()
            #expect(panel.frame.size == enlarged)
        }
        panel.orderOut(nil)
        presentation.setMinimized(true)
        try await waitUntil { !resizingPanel.allowsUserResize }
        #expect(!resizingPanel.allowsUserResize)
        #expect(panel.frame.size == TranscriptionOverlayLayout.size(
            isMinimized: true, hasError: false, isLive: mode > 0, meetingHelperEnabled: mode == 2
        ))
        try await Task.sleep(for: .milliseconds(50))
        content.layoutSubtreeIfNeeded()
        #expect(resizeArea(in: content) == nil)
        func hasDragArea(in view: NSView) -> Bool {
            view.identifier?.rawValue == "recording-hud-drag-area"
                || view.subviews.contains { hasDragArea(in: $0) }
        }
        #expect(hasDragArea(in: content))
        presentation.setMinimized(false)
        try await waitUntil { resizingPanel.allowsUserResize }
        #expect(panel.frame.size == enlarged)
        controller.show(NSError(domain: "HUDResizeTests", code: 1))
        overlay.update()
        #expect(!resizingPanel.allowsUserResize)
        #expect(panel.frame.size == TranscriptionOverlayLayout.errorSize)
        panel.orderOut(nil)
        controller.dismissError()
        overlay.update()
        #expect(panel.frame.size == enlarged)
        await controller.cancelListening()
    }

    @Test func hudRendersAtItsCompactAndOriginalExpandedSizes() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: "quickTranscriptionShortcutEnabled")
        let recorder = TestQuickRecorder()
        let controller = transcriptionController(h, recorder: recorder)
        let shortcut = GlobalShortcutManager(defaults: h.defaults) {}
        let presentation = TranscriptionOverlayPresentation()
        await controller.startListening()
        await recorder.emit(duration: 65)
        presentation.update(captureState: controller.captureState, hasError: false)
        for minimized in [true, false] {
            presentation.setMinimized(minimized)
            for colorScheme in [ColorScheme.light, .dark] {
                let view = TranscriptionOverlay(
                    controller: controller, shortcut: shortcut, presentation: presentation
                )
                .environment(\.colorScheme, colorScheme)
                let expected = minimized
                    ? TranscriptionOverlayLayout.minimizedSize : TranscriptionOverlayLayout.expandedSize
                let hostingView = NSHostingView(rootView: view)
                hostingView.appearance = NSAppearance(named: colorScheme == .light ? .aqua : .darkAqua)
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: expected),
                    styleMask: [.borderless], backing: .buffered, defer: false
                )
                window.contentView = hostingView
                hostingView.layoutSubtreeIfNeeded()
                #expect(hostingView.fittingSize == expected)
                let bitmap = try #require(hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds))
                hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                Attachment.record(
                    data,
                    named: "hud-\(minimized ? "minimized" : "expanded")-\(colorScheme == .light ? "light" : "dark").png"
                )
            }
        }
        await controller.cancelListening()
    }

    @Test func liveHUDShowsTheLatestWordsAtItsWiderSizes() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: "quickTranscriptionShortcutEnabled")
        let words = (1...300).map { "slovo\($0)" }.joined(separator: " ")
        let relay = TestDictationRelay(hypothesis: "Dobrý den, tohle je živý přepis diktátu. \(words) konec")
        let recorder = TestQuickRecorder()
        let controller = transcriptionController(h, recorder: recorder, streamConnector: relay)
        let shortcut = GlobalShortcutManager(defaults: h.defaults) {}
        let presentation = TranscriptionOverlayPresentation()
        await controller.startListening()
        await recorder.emit(duration: 65)
        presentation.update(captureState: controller.captureState, hasError: false)

        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        for spoken in [false, true] {
            if spoken {
                await recorder.capture(seconds: 0.1)
                try await waitUntil { controller.liveText.hasSuffix("konec") }
            }
            for minimized in [true, false] {
                presentation.setMinimized(minimized)
                for colorScheme in [ColorScheme.light, .dark] {
                    let view = TranscriptionOverlay(
                        controller: controller, shortcut: shortcut, presentation: presentation
                    )
                    .environment(\.colorScheme, colorScheme)
                    let expected = minimized
                        ? TranscriptionOverlayLayout.liveMinimizedSize : TranscriptionOverlayLayout.liveExpandedSize
                    let hostingView = NSHostingView(rootView: view)
                    hostingView.appearance = NSAppearance(named: colorScheme == .light ? .aqua : .darkAqua)
                    let window = NSWindow(
                        contentRect: NSRect(origin: .zero, size: expected),
                        styleMask: [.borderless], backing: .buffered, defer: false
                    )
                    window.contentView = hostingView
                    hostingView.layoutSubtreeIfNeeded()
                    #expect(hostingView.fittingSize == expected)
                    if spoken && !minimized {
                        // Expanding during a long dictation shows its latest words.
                        try await Task.sleep(for: .milliseconds(100))
                        hostingView.layoutSubtreeIfNeeded()
                        let scroll = try #require(scrollView(in: hostingView))
                        let document = try #require(scroll.documentView)
                        #expect(document.frame.height > scroll.contentSize.height)
                        #expect(scroll.contentView.bounds.maxY >= document.bounds.maxY - 1)
                    }
                    let bitmap = try #require(hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds))
                    hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
                    let data = try #require(bitmap.representation(using: .png, properties: [:]))
                    Attachment.record(
                        data,
                        named: "hud-live-\(spoken ? "words" : "waiting")-\(minimized ? "minimized" : "expanded")"
                            + "-\(colorScheme == .light ? "light" : "dark").png"
                    )
                }
            }
        }
        await controller.cancelListening()
    }

    @Test func recoveryErrorHUDKeepsCaptureControlsAndRestoresItsOriginalSizeAfterDismissal() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: "quickTranscriptionShortcutEnabled")
        let recorder = TestQuickRecorder()
        let controller = transcriptionController(h, recorder: recorder)
        let shortcut = GlobalShortcutManager(defaults: h.defaults) {}
        let presentation = TranscriptionOverlayPresentation()
        let path = TranscriptionController.recordingDirectory.appending(path: "\(UUID()).m4a")
        let error = QuickRecordingEngine.RecordingError.cleanupFailed(
            fileURL: path, underlying: CocoaError(.fileWriteNoPermission)
        )
        for recording in [false, true] {
            if recording {
                await controller.startListening()
                await recorder.emit(duration: 65)
                presentation.update(captureState: controller.captureState, hasError: false)
                #expect(presentation.isMinimized)
            }
            controller.show(error)
            presentation.update(captureState: controller.captureState, hasError: true)
            #expect(!presentation.isMinimized)
            for colorScheme in [ColorScheme.light, .dark] {
                let view = TranscriptionOverlay(
                    controller: controller, shortcut: shortcut, presentation: presentation
                )
                .environment(\.colorScheme, colorScheme)
                let hostingView = NSHostingView(rootView: view)
                hostingView.appearance = NSAppearance(named: colorScheme == .light ? .aqua : .darkAqua)
                let window = NSWindow(
                    contentRect: NSRect(origin: .zero, size: TranscriptionOverlayLayout.errorSize),
                    styleMask: [.borderless], backing: .buffered, defer: false
                )
                window.contentView = hostingView
                hostingView.layoutSubtreeIfNeeded()
                #expect(hostingView.fittingSize == TranscriptionOverlayLayout.errorSize)
                let bitmap = try #require(hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds))
                hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
                let data = try #require(bitmap.representation(using: .png, properties: [:]))
                Attachment.record(data, named: "hud-error-\(recording ? "listening" : "idle")-\(colorScheme).png")

                controller.dismissError()
                presentation.update(captureState: controller.captureState, hasError: false)
                window.setContentSize(TranscriptionOverlayLayout.expandedSize)
                hostingView.layoutSubtreeIfNeeded()
                #expect(hostingView.fittingSize == TranscriptionOverlayLayout.expandedSize)
                controller.show(error)
                presentation.update(captureState: controller.captureState, hasError: true)
            }
            if recording {
                #expect(controller.captureState == .listening)
                #expect(controller.recordingTime == "01:05")
                await controller.cancelListening()
            }
            controller.dismissError()
        }
    }

    @Test func failedTranscriptDownloadPreservesHistoryAndSurfacesFailure() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let item = transcript()
        HTTPStub.shared.configure([
            (200, "{\"items\":[\(item)]}"), (200, item),
            (200, "{\"items\":[\(item)]}"), (503, "{\"detail\":\"Storage temporarily unavailable\"}"),
        ])
        await h.sync.reconcile()
        await h.sync.reconcile()
        #expect(!h.sync.connected)
        #expect(h.sync.isSignedIn)
        #expect(h.sync.history.count == 1)
        #expect(h.sync.lastError?.contains("Storage temporarily unavailable") == true)
    }

    @Test func reconnectFetchesTranscriptsMissedWhileDisconnected() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        HTTPStub.shared.configure([(200, "{\"items\":[]}")])
        await h.sync.start()
        await h.events.waitForConnection()
        let item = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
        await h.events.reconnect()
        #expect(h.sync.liveConnected)
        #expect(h.sync.history.count == 1)
        #expect(h.clipboard.values.count == 1)
        await h.sync.stopMonitoring()
    }

    @Test func pollingRetrievesTranscriptsWithoutAnEvent() async throws {
        let h = harness(pollInterval: .milliseconds(10))
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let item = transcript()
        HTTPStub.shared.configure([
            (200, "{\"items\":[]}"), (200, "{\"items\":[\(item)]}"), (200, item),
        ])
        await h.sync.start()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while h.sync.history.isEmpty, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await h.sync.stopMonitoring()
        #expect(h.sync.history.count == 1)
        #expect(h.clipboard.values.count == 1)
    }

    @Test func simultaneousCompletionEventsCopyOnlyOnce() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        HTTPStub.shared.configure([(200, "{\"items\":[]}")])
        await h.sync.reconcile()
        let id = UUID()
        let item = transcript(id: id)
        HTTPStub.shared.configure([(200, item), (200, item)])
        async let first: Void = h.sync.receiveCompletion(id: id)
        async let second: Void = h.sync.receiveCompletion(id: id)
        _ = await (first, second)
        #expect(h.clipboard.values.count == 1)
        #expect(h.notifications.count == 1)
    }
}
