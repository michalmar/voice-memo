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
    var acceptsWrites = true
    var changeCount: Int { values.count }
    var string: String? { values.last }
    func copy(_ text: String) {
        if acceptsWrites { values.append(text) }
    }
}

@MainActor
private final class MemoryTextPaster: TextPasting {
    var field = "Notes.body"
    var selection = 0
    var confirmsInsertion = true
    var hasPermission = true
    private(set) var inserted: [String: String] = [:]
    var pasteCount: Int { inserted.count }

    func captureTarget() -> TextPasteTarget {
        guard hasPermission else { return .permissionRequired }
        guard !field.isEmpty else { return .noTarget }
        let original = field
        let cursor = selection
        return .field(name: String(field.prefix { $0 != "." }), isCurrent: {
            self.field == original && self.selection == cursor
        }, insert: { text in
            self.inserted[original, default: ""] += text
            return self.confirmsInsertion
        })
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

    func resume() async throws {}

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
        let id = UUID()
        let url = FileManager.default.temporaryDirectory.appending(path: "\(id).m4a")
        try Data("test-audio".utf8).write(to: url)
        let recording = QuickRecordingEngine.Result(
            sessionID: id, fileURL: url, durationMilliseconds: 65_000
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

    private func harness(
        signInFails: Bool = false, pollInterval: Duration = .seconds(60),
        suite: String = "voiceprompt-mac-tests-\(UUID())"
    ) -> Harness {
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
        kind: String? = nil, sourceID: UUID? = nil, sessionID: UUID = UUID(), createdAt: Date = Date()
    ) -> String {
        let formatter = ISO8601DateFormatter()
        return """
        {"id":"\(id)","session_id":"\(sessionID)",
        "created_at":"\(formatter.string(from: createdAt))",
        "expires_at":"\(formatter.string(from: createdAt.addingTimeInterval(48 * 60 * 60)))",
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
        #expect(!h.sync.requiresSignIn)
        await h.credentials.setSignedIn(false)
        HTTPStub.shared.configure([])
        await h.sync.start()
        #expect(h.sync.requiresSignIn)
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
        var signedOut = false
        h.sync.onSignOut = { signedOut = true }
        await h.credentials.setSignedIn(false)
        let item = transcript()
        HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
        await h.sync.signIn()
        await h.events.waitForConnection()
        #expect(h.sync.connected)
        #expect(h.sync.isSignedIn)
        #expect(!h.sync.requiresSignIn)
        #expect(h.sync.history.count == 1)
        #expect(h.clipboard.values == ["A cloud transcript"])
        let generation = h.sync.accountGeneration
        await h.sync.signOut()
        #expect(signedOut)
        #expect(h.sync.accountGeneration != generation)
        #expect(h.sync.requiresSignIn)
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

    @Test func deletingNewestDoesNotTurnAnAlreadySeenTranscriptIntoANewDelivery() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let a = transcript(markdown: "A")
        let b = transcript(markdown: "B")
        HTTPStub.shared.configure([(200, "{\"items\":[\(a),\(b)]}"), (200, a), (200, b)])
        await h.sync.reconcile()
        let newest = try #require(h.sync.history.first)
        let remaining = newest.markdown == "A" ? b : a
        HTTPStub.shared.configure([(204, ""), (200, "{\"items\":[\(remaining)]}"), (200, remaining)])
        await h.sync.delete(newest)
        h.clipboard.copy("User's new selection")
        await h.sync.reconcile()
        #expect(h.clipboard.values.last == "User's new selection")
        #expect(h.notifications.count == 1)
    }

    @Test func outOfOrderPhoneDeliveryCannotReplaceANewerResult() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let newest = UUID()
        let older = UUID()
        HTTPStub.shared.configure([
            (200, "{\"items\":[]}"),
            (200, transcript(id: newest, markdown: "Newest")),
            (200, transcript(id: older, markdown: "Older", createdAt: Date().addingTimeInterval(-120)))
        ])
        await h.sync.reconcile()
        await h.sync.receiveCompletion(id: newest)
        await h.sync.receiveCompletion(id: older)
        #expect(h.sync.history.map(\.id) == [newest, older])
        #expect(h.clipboard.values == ["Newest"])
        #expect(h.notifications.count == 1)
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

        let delivery = h.sync.prepareImmediateDelivery()
        let message = await h.sync.receiveImmediate(record, delivery: delivery)

        #expect(delivery.targetDescription == "Paste into Notes")
        #expect(message == nil)
        #expect(h.textPaster.inserted == ["Notes.body": "Paste this text"])
        #expect(h.clipboard.values == ["Paste this text"])
        #expect(h.notifications.count == 0)
    }

    @Test func immediateTranscriptCanDisableDirectPaste() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: "pasteQuickTranscription")
        let record = try decodedTranscript(markdown: "Copy only")

        let delivery = h.sync.prepareImmediateDelivery()
        let message = await h.sync.receiveImmediate(record, delivery: delivery, paste: false)

        #expect(message == .clipboard)
        #expect(h.textPaster.pasteCount == 0)
        #expect(h.clipboard.values == ["Copy only"])
    }

    @Test func immediateTranscriptReportsDirectPasteFailure() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.textPaster.confirmsInsertion = false
        let record = try decodedTranscript(markdown: "Copied after paste failure")

        let delivery = h.sync.prepareImmediateDelivery()
        let message = await h.sync.receiveImmediate(record, delivery: delivery)

        #expect(h.clipboard.values == ["Copied after paste failure"])
        #expect(h.textPaster.pasteCount == 1)
        #expect(message == .history)
        #expect(h.sync.pasteError != nil)

        h.sync.dismissPasteError()
        #expect(h.sync.pasteError == nil)
    }

    @Test(arguments: ["Notes.title", "Mail.subject"], [true, false])
    func onlyTheNewestCaptureCanDeliver(to destination: String, newestFirst: Bool) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let first = try decodedTranscript(markdown: "A")
        let second = try decodedTranscript(markdown: "B")
        let a = h.sync.prepareImmediateDelivery()
        h.textPaster.field = destination
        let b = h.sync.prepareImmediateDelivery()

        if newestFirst {
            #expect(await h.sync.receiveImmediate(second, delivery: b) == nil)
        }
        h.textPaster.field = "Notes.body"
        #expect(await h.sync.receiveImmediate(first, delivery: a) == .history)
        if !newestFirst {
            h.textPaster.field = destination
            #expect(await h.sync.receiveImmediate(second, delivery: b) == nil)
        }
        #expect(h.textPaster.inserted == [destination: "B"])
        #expect(h.clipboard.values == ["B"])
        #expect(Set(h.sync.history.map(\.id)) == [first.id, second.id])
    }

    @Test(arguments: ["manual copy", "selection", "field", "closed", "missing", "write failure"])
    func unsafeDeliveryStaysInHistory(_ conflict: String) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let record = try decodedTranscript(markdown: "Dictation")
        if conflict == "missing" { h.textPaster.field = "" }
        let delivery = h.sync.prepareImmediateDelivery()
        switch conflict {
        case "manual copy": h.sync.copy(try decodedTranscript(markdown: "Manual"))
        case "selection": h.textPaster.selection = 4
        case "field": h.textPaster.field = "Notes.title"
        case "closed": h.textPaster.field = ""
        case "write failure": h.clipboard.acceptsWrites = false
        default: break
        }

        let message = await h.sync.receiveImmediate(record, delivery: delivery)

        #expect(message == .history)
        #expect(h.clipboard.values == (conflict == "manual copy" ? ["Manual"] : []))
        #expect(h.textPaster.inserted.isEmpty)
        #expect(h.sync.history.first?.id == record.id)
        #expect(h.notifications.count == 0)
    }

    @Test func missingAccessibilityStillProvidesAVerifiedCopy() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.textPaster.hasPermission = false
        let record = try decodedTranscript(markdown: "Dictation")
        let delivery = h.sync.prepareImmediateDelivery()
        let message = await h.sync.receiveImmediate(record, delivery: delivery)
        #expect(delivery.targetDescription == "Clipboard only")
        #expect(message == .clipboard)
        #expect(h.sync.pasteError?.contains("Accessibility") == true)
        #expect(h.clipboard.values == ["Dictation"])
        #expect(h.textPaster.inserted.isEmpty)
    }

    @Test(arguments: [true, false])
    func anUnfinishedLocalRequestIsHistoryOnlyAfterRestart(viaPush: Bool) async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let id = UUID()
        let sessionID = UUID()
        let item = transcript(id: id, markdown: "Meeting or retry", sessionID: sessionID)
        h.sync.beginProcessing(sessionID: sessionID)

        let restarted = harness(suite: h.suite)
        if viaPush {
            HTTPStub.shared.configure([(200, "{\"items\":[]}"), (200, item)])
            await restarted.sync.reconcile()
            await restarted.sync.receiveCompletion(id: id)
        } else {
            HTTPStub.shared.configure([(200, "{\"items\":[\(item)]}"), (200, item)])
            await restarted.sync.reconcile()
        }
        #expect(restarted.sync.history.map(\.id) == [id])
        #expect(restarted.clipboard.values.isEmpty)
        #expect(restarted.notifications.count == 0)
    }

    @Test(arguments: [true, false])
    func phoneDeliveryDuringLocalProcessingDoesNotStealTheClipboard(viaPush: Bool) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        HTTPStub.shared.configure([(200, "{\"items\":[]}")])
        await h.sync.reconcile()
        let local = try decodedTranscript(markdown: "Mac")
        let phoneID = UUID()
        let phone = transcript(id: phoneID, markdown: "Phone")
        let delivery = h.sync.prepareImmediateDelivery()
        h.sync.beginProcessing(sessionID: local.sessionID)
        if viaPush {
            HTTPStub.shared.configure([(200, phone)])
            await h.sync.receiveCompletion(id: phoneID)
        } else {
            HTTPStub.shared.configure([(200, "{\"items\":[\(phone)]}"), (200, phone)])
            await h.sync.reconcile()
        }
        #expect(h.sync.history.map(\.id) == [phoneID])
        #expect(await h.sync.receiveImmediate(local, delivery: delivery) == nil)
        h.sync.finishProcessing(delivery)
        HTTPStub.shared.configure([(200, "{\"items\":[\(phone)]}"), (200, phone)])
        await h.sync.reconcile()
        #expect(h.textPaster.inserted == ["Notes.body": "Mac"])
        #expect(h.clipboard.values == ["Mac"])
        #expect(h.notifications.count == 0)

        let nextID = UUID()
        HTTPStub.shared.configure([(200, transcript(id: nextID, markdown: "New phone recording"))])
        await h.sync.receiveCompletion(id: nextID)
        #expect(h.clipboard.values == ["Mac", "New phone recording"])
        #expect(h.notifications.count == 1)
    }

    @Test func phoneRequestInFlightCannotUndoANewerManualCopy() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let phoneID = UUID()
        let phone = transcript(id: phoneID, markdown: "Phone")
        HTTPStub.shared.configure([(200, "{\"items\":[]}"), (200, phone)])
        await h.sync.reconcile()
        await h.credentials.pauseAccess()
        let push = Task { await h.sync.receiveCompletion(id: phoneID) }
        await h.credentials.waitForPausedAccess()
        h.sync.copy(try decodedTranscript(markdown: "Manual"))
        await h.credentials.resumeAccess()
        await push.value
        #expect(h.sync.history.map(\.id) == [phoneID])
        #expect(h.clipboard.values == ["Manual"])
        #expect(h.notifications.count == 0)
    }

    @Test(arguments: [true, false])
    func lateLocalResponseCannotRestoreADeletedPush(remoteDeletion: Bool) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let id = UUID()
        let sessionID = UUID()
        let item = transcript(id: id, sessionID: sessionID)
        HTTPStub.shared.configure([(200, "{\"items\":[]}"), (200, item)])
        await h.sync.reconcile()
        let delivery = h.sync.prepareImmediateDelivery()
        h.sync.beginProcessing(sessionID: sessionID)
        await h.sync.receiveCompletion(id: id)
        let record = try #require(h.sync.history.first)
        if remoteDeletion {
            HTTPStub.shared.configure([(200, "{\"items\":[]}")])
            await h.sync.reconcile()
        } else {
            HTTPStub.shared.configure([(204, "")])
            await h.sync.delete(record)
        }
        await h.sync.receiveImmediate(record, delivery: delivery)
        h.sync.finishProcessing(delivery)
        #expect(h.sync.history.isEmpty)
        #expect(h.clipboard.values.isEmpty)
        #expect(h.textPaster.inserted.isEmpty)
        #expect(h.notifications.count == 0)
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
            var removed: [UUID] = []
            h.sync.onRemoveTranscript = { removed.append($0) }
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
            #expect(removed.isEmpty)
            if status == 401 { #expect(!h.sync.isSignedIn) }
            HTTPStub.shared.configure([(204, "")])
            await h.sync.delete(record)
            #expect(h.sync.history.isEmpty)
            #expect(removed == [record.id])
            #expect(h.sync.deletionError == nil)
        }
    }

    @Test(arguments: [true, false])
    func successfulReconciliationForgetsRemotelyRemovedMeetings(afterRestart: Bool) async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let record = try decodedTranscript(markdown: "Meeting")
        #expect(await h.sync.receiveImmediate(record) == .history)
        #expect(h.clipboard.values.isEmpty)
        let sync = afterRestart ? harness(suite: h.suite).sync : h.sync
        var removed: [UUID] = []
        sync.onRemoveTranscript = { removed.append($0) }
        HTTPStub.shared.configure([(503, "{}"), (200, "{\"items\":[]}")])
        await sync.reconcile()
        #expect(removed.isEmpty)
        await sync.reconcile()
        #expect(removed == [record.id])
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
        streamConnector: (any DictationStreamConnecting)? = nil, clock: TestClock? = nil,
        recoveryDirectory: URL? = nil
    ) -> TranscriptionController {
        TranscriptionController(
            client: APIClient(
                baseURL: URL(string: "https://voiceprompt.test/")!,
                credentials: h.credentials, session: HTTPStub.session()
            ),
            synchronizer: h.sync, defaults: h.defaults,
            recorder: recorder, fileManager: fileManager,
            streamConnector: streamConnector,
            now: { clock?.now ?? Date() },
            recoveryDirectory: recoveryDirectory ?? FileManager.default.temporaryDirectory.appending(path: h.suite)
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

    @Test func sameShortcutStopsOnceAndAllowsANewCaptureBeforeDelivery() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        HTTPStub.shared.configure([(201, transcript(markdown: "Earlier dictation"))])
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder)
        await h.credentials.pauseAccess()
        await controller.toggleRecording()
        #expect(controller.captureState == .listening)
        await controller.toggleRecording()
        #expect(controller.captureState == .idle)
        await h.credentials.waitForPausedAccess()
        await controller.toggleRecording()
        #expect(controller.captureState == .listening)
        await h.credentials.resumeAccess()
        try await waitForTranscription(controller)
        #expect(h.sync.history.map(\.markdown) == ["Earlier dictation"])
        #expect(h.clipboard.values.isEmpty)
        #expect(h.textPaster.pasteCount == 0)
        #expect(h.notifications.count == 0)
        #expect(await recorder.recordings.count == 1)
        await controller.cancelListening()
    }

    @Test func retryAfterRestartUsesTheSameAudioAndDoesNotPasteIntoTheCurrentWindow() async throws {
        let h = harness()
        let recovery = FileManager.default.temporaryDirectory.appending(path: h.suite)
        defer {
            h.defaults.removePersistentDomain(forName: h.suite)
            try? FileManager.default.removeItem(at: recovery)
        }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        HTTPStub.shared.configure([(503, "{\"detail\":\"Unavailable\"}")])
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder)
        await controller.startListening()
        await controller.stopListening()
        try await waitForTranscription(controller)
        let recording = try #require(await recorder.recordings.first)
        defer { try? FileManager.default.removeItem(at: recording.fileURL) }
        h.defaults.set(true, forKey: QuickTranscriptionDefaults.refine)
        let restarted = transcriptionController(h, recorder: TestQuickRecorder())
        let pending = try #require(restarted.localRecordings.first)
        #expect(pending.id == recording.sessionID)
        HTTPStub.shared.configure([
            (200, "{\"items\":[]}"),
            (200, HTTPStub.recording(id: recording.sessionID, status: "failed")),
            (201, transcript(markdown: "Recovered"))
        ])
        await restarted.retry(pending)
        try await waitForTranscription(restarted)
        #expect(restarted.localRecordings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: recording.fileURL.path))
        let request = try #require(HTTPStub.shared.recordedRequests.last)
        #expect(request.value(forHTTPHeaderField: "X-Session-ID") == recording.sessionID.uuidString)
        #expect(request.value(forHTTPHeaderField: "X-Refine") == "false")
        #expect(HTTPStub.shared.recordedRequestBodies.last == Data("test-audio".utf8))
        #expect(h.sync.history.map(\.markdown) == ["Recovered"])
        #expect(h.clipboard.values.isEmpty)
        #expect(h.textPaster.pasteCount == 0)
    }

    @Test func retryReusesTheSavedResultAfterAResponseWasLost() async throws {
        let h = harness()
        let recovery = FileManager.default.temporaryDirectory.appending(path: h.suite)
        defer {
            h.defaults.removePersistentDomain(forName: h.suite)
            try? FileManager.default.removeItem(at: recovery)
        }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        HTTPStub.shared.configure([(0, "")])
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(h, recorder: recorder)
        await controller.startListening()
        await controller.stopListening()
        try await waitForTranscription(controller)
        let pending = try #require(controller.localRecordings.first)
        defer { try? FileManager.default.removeItem(at: pending.fileURL) }
        let resultID = UUID()
        let saved = transcript(id: resultID, markdown: "Already saved", sessionID: pending.id)
        HTTPStub.shared.configure([(200, "{\"items\":[\(saved)]}"), (200, saved)])
        await controller.retry(pending)
        await controller.retry(pending)
        try await waitForTranscription(controller)
        #expect(HTTPStub.shared.recordedRequests.map(\.httpMethod) == ["GET", "GET"])
        #expect(h.sync.history.map(\.id) == [resultID])
        #expect(controller.localRecordings.isEmpty)
        #expect(h.clipboard.values.isEmpty)
    }

    @Test func signedOutShortcutExplainsSignInBeforeOpeningTheMicrophone() async {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        let controller = transcriptionController(h, recorder: TestQuickRecorder())
        await h.sync.signOut()
        await controller.toggleRecording()
        #expect(controller.captureState == .idle)
        #expect(controller.requiresSignIn)
        #expect(controller.lastError?.contains("Sign in") == true)
    }

    @Test func failedMeetingCanRecoverNotesAfterSignInAndRestart() async throws {
        let h = harness()
        let recovery = FileManager.default.temporaryDirectory.appending(path: h.suite)
        defer {
            h.defaults.removePersistentDomain(forName: h.suite)
            try? FileManager.default.removeItem(at: recovery)
        }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        h.defaults.set(true, forKey: QuickTranscriptionDefaults.meetingHelper)
        HTTPStub.shared.configure([], byPath: [
            "/v1/dictation/transcripts": [(401, "{}")],
            "/v1/meeting/analyze": [(200, """
            {"operations":[{"op":"add","kind":"action_item","text":"Review quote."}]}
            """)]
        ])
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(
            h, recorder: recorder, streamConnector: TestDictationRelay(transcript: "Review quote.")
        )
        await controller.startListening()
        await recorder.capture(seconds: 0.2)
        await controller.stopListening()
        try await waitForTranscription(controller)
        let job = try #require(controller.localRecordings.first)
        defer { try? FileManager.default.removeItem(at: job.fileURL) }
        await controller.toggleRecording()
        #expect(controller.captureState == .idle)
        #expect(h.sync.requiresSignIn)
        try await waitUntil { controller.notesStore.pending(for: job.id)?.state == .ready }

        let restored = transcriptionController(h, recorder: TestQuickRecorder())
        HTTPStub.shared.configure([], byPath: [
            "/v1/transcripts": Array(repeating: (200, "{\"items\":[]}"), count: 3),
            "/v1/sessions/\(job.id)": [(200, HTTPStub.recording(id: job.id, status: "failed"))],
            "/v1/dictation/transcripts": [(201, transcript(markdown: "Review quote."))]
        ])
        await restored.retry(job)
        try await waitForTranscription(restored)
        let saved = try #require(h.sync.history.first)
        #expect(restored.notesStore.notes(for: saved)?.items.map(\.text) == ["Review quote."])
        #expect(h.clipboard.values.isEmpty)
        await h.sync.stopMonitoring()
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
        #expect(h.notifications.count == 0)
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
        #expect(h.notifications.count == 0)
        #expect(controller.localRecordings.first?.canRetry == false)
        #expect(controller.localRecordings.first?.cleanupOnly == true)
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
        #expect(controller.lastError == nil)
        #expect(controller.localRecordings.first?.fileURL == recording.fileURL)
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
            (200, "{\"operations\":[]}"),
        ], byPath: ["/v1/dictation/transcripts": [(201, transcript(markdown: "We decided to ship Friday."))]])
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
        controller.markMeetingInsightSeen(id: "D1")
        controller.markMeetingInsightSeen(id: "A1")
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
        let saved = try #require(h.sync.history.first)
        try await waitUntil { controller.notesStore.notes(for: saved)?.state == .ready }

        let requests = HTTPStub.shared.recordedRequests
        #expect(requests.filter { $0.url?.path == "/v1/meeting/analyze" }.count == 3)
        #expect(requests.filter { $0.url?.path == "/v1/dictation/transcripts" }.count == 1)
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
        #expect(controller.notesStore.notes(for: saved)?.items.map(\.id) == ["D1", "A1"])
        #expect(h.clipboard.values.count == 1)
        #expect(h.textPaster.pasteCount == 0)
    }

    @Test func lastConfirmedSentenceBelongsToStoppedMeetingEvenDuringNewCapture() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        h.defaults.set(true, forKey: QuickTranscriptionDefaults.meetingHelper)
        HTTPStub.shared.configure([], byPath: [
            "/v1/dictation/transcripts": [(201, transcript(markdown: "Send the budget."))],
            "/v1/meeting/analyze": [(200, """
            {"operations":[{"op":"add","kind":"action_item","text":"Send the budget."}]}
            """)]
        ])
        let recorder = TestQuickRecorder(failsToStop: false)
        let controller = transcriptionController(
            h, recorder: recorder, streamConnector: TestDictationRelay(transcript: "Send the budget.")
        )
        await controller.startListening()
        await recorder.capture(seconds: 0.25)
        await controller.stopListening()
        await controller.startListening()
        try await waitForTranscription(controller)
        let transcript = try #require(h.sync.history.first)
        try await waitUntil { controller.notesStore.notes(for: transcript)?.state == .ready }
        #expect(controller.notesStore.notes(for: transcript)?.items.map(\.text) == ["Send the budget."])
        #expect(controller.meetingInsights.isEmpty)
        #expect(controller.captureState == .listening)
        #expect(h.clipboard.values.isEmpty)
        await controller.cancelListening()
        await h.sync.signOut()
        #expect(controller.notesStore.notes(for: transcript) == nil)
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
        #expect(panel.allowsToolTipsWhenApplicationIsInactive)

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
        #expect(!panel.isVisible)
        #expect(presentation.isHidden)

        controller.dismissError()
        overlay.update()
        await controller.cancelListening()
        overlay.update()
        #expect(!panel.isVisible)
        await controller.startListening()
        overlay.update()
        #expect(!presentation.isHidden)
        #expect(panel.isVisible)
        #expect(panel.frame.size == NSSize(width: 440, height: 60))
        await controller.cancelListening()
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
        #expect(resizingPanel.allowsUserResize)
        #expect(panel.frame.size == enlarged)
        panel.orderOut(nil)
        controller.dismissError()
        overlay.update()
        #expect(panel.frame.size == enlarged)
        await controller.cancelListening()
    }

    @Test func meetingHUDMarksOnlyVisibleChangesAsRead() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: "quickTranscriptionShortcutEnabled")
        h.defaults.set(true, forKey: QuickTranscriptionDefaults.meetingHelper)
        let items = (1...14).map {
            #"{"op":"add","kind":"action_item","text":"Check release step \#($0) with the team."}"#
        }
        HTTPStub.shared.configure([(200, "{\"operations\":[\(items.joined(separator: ","))]}")])
        let recorder = TestQuickRecorder()
        let words = "Let's review every step in the release checklist."
        let controller = transcriptionController(
            h, recorder: recorder, streamConnector: TestDictationRelay(hypothesis: words, transcript: words)
        )
        let shortcut = GlobalShortcutManager(defaults: h.defaults) {}
        let presentation = TranscriptionOverlayPresentation()
        let existing = NSApp.windows
        let overlay = TranscriptionOverlayController(controller: controller, shortcut: shortcut, presentation: presentation)
        await controller.startListening()
        await recorder.capture(seconds: 31)
        try await waitUntil { controller.unreadMeetingInsights == items.count }
        overlay.update()
        let panel = try #require(NSApp.windows.first { window in
            window is TranscriptionPanel && !existing.contains { $0 === window }
        })
        defer { panel.orderOut(nil) }
        #expect(panel.frame.size == NSSize(width: 440, height: 60))
        #expect(controller.unreadMeetingInsights == items.count)
        presentation.setMinimized(false)
        try await waitUntil { controller.unreadMeetingInsights < items.count }
        let remaining = controller.unreadMeetingInsights
        #expect(remaining > 0)
        for appearance in [ColorScheme.light, .dark] {
            let view = TranscriptionOverlay(controller: controller, shortcut: shortcut, presentation: presentation)
            try recordHUD(view, size: TranscriptionOverlayLayout.meetingExpandedSize,
                          appearance: appearance, name: "meeting")
        }
        func scrollViews(in view: NSView) -> [NSScrollView] {
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap { scrollViews(in: $0) }
        }
        let content = try #require(panel.contentView)
        let notes = try #require(scrollViews(in: content).max { $0.frame.height < $1.frame.height })
        let document = try #require(notes.documentView)
        document.scrollToVisible(NSRect(x: 0, y: document.bounds.maxY - 1, width: 1, height: 1))
        try await waitUntil { controller.unreadMeetingInsights < remaining }
        await controller.cancelListening()
    }

    @Test func hudRendersAtItsCompactAndExpandedSizesAndCollapsesForProcessing() async throws {
        let h = harness()
        defer { h.defaults.removePersistentDomain(forName: h.suite) }
        h.defaults.set(false, forKey: "quickTranscriptionShortcutEnabled")
        h.defaults.set(false, forKey: QuickTranscriptionDefaults.refine)
        HTTPStub.shared.configure([(201, transcript(markdown: "After Stop"))])
        let recorder = TestQuickRecorder(failsToStop: false)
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
                try recordHUD(
                    view, size: minimized ? NSSize(width: 440, height: 60) : TranscriptionOverlayLayout.expandedSize,
                    appearance: colorScheme, name: minimized ? "minimized" : "expanded"
                )
            }
        }
        await controller.stopListening()
        presentation.update(captureState: controller.captureState, hasError: false)
        #expect(controller.activeTranscriptions == 1)
        for appearance in [ColorScheme.light, .dark] {
            let view = TranscriptionOverlay(controller: controller, shortcut: shortcut, presentation: presentation)
            try recordHUD(view, size: NSSize(width: 440, height: 60), appearance: appearance, name: "processing")
        }
        try await waitUntil { controller.activeTranscriptions == 0 }
    }

    @Test func liveHUDShowsTheLatestWordsWithoutWideningTheCompactBar() async throws {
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
                        ? NSSize(width: 440, height: 60) : TranscriptionOverlayLayout.liveExpandedSize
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

    private func recordHUD(_ view: TranscriptionOverlay, size: NSSize, appearance: ColorScheme, name: String) throws {
        let hostingView = NSHostingView(rootView: view.environment(\.colorScheme, appearance))
        hostingView.appearance = NSAppearance(named: appearance == .light ? .aqua : .darkAqua)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        #expect(hostingView.fittingSize == size)
        let bitmap = try #require(hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds))
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        Attachment.record(data, named: "hud-\(name)-\(appearance).png")
    }

    @Test func recoveryErrorHUDLeavesNewDictationCompactAndShowsTechnicalDetailsOnlyOnRequest() async throws {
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
            #expect(presentation.isMinimized)
            for colorScheme in [ColorScheme.light, .dark] {
                let view = TranscriptionOverlay(
                    controller: controller, shortcut: shortcut, presentation: presentation
                )
                try recordHUD(
                    view, size: recording ? NSSize(width: 440, height: 60) : TranscriptionOverlayLayout.errorSize,
                    appearance: colorScheme, name: recording ? "error-listening" : "error-idle"
                )
                if !recording {
                    presentation.setMinimized(false)
                    try recordHUD(view, size: TranscriptionOverlayLayout.errorDetailsSize,
                                  appearance: colorScheme, name: "error-details")
                    presentation.setMinimized(true)
                }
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
