import Foundation
import Testing
@testable import VoicePromptKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private struct TestCredentials: CredentialProvider {
    func accessToken() async throws -> String { "test-token" }
}

private struct FailingCredentials: CredentialProvider {
    struct SignedOut: Error {}
    func accessToken() async throws -> String { throw SignedOut() }
}

/// Mimics the backend relay: confirms each commit with text naming its `byte_end` and answers `finish` with `done`.
private final class FakeRelay: DictationStreamConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var rejections: [DictationStreamError?]
    private var dropAfterConfirmations: [Int?]
    private var starts: [Int] = []
    private var controls: [DictationStreamControl] = []
    private var audio: [Int: UInt8] = [:]
    let answersFinish: Bool
    let emitsHypotheses: Bool

    init(
        rejections: [DictationStreamError?] = [],
        dropAfterConfirmations: [Int?] = [],
        answersFinish: Bool = true,
        emitsHypotheses: Bool = false
    ) {
        self.rejections = rejections
        self.dropAfterConfirmations = dropAfterConfirmations
        self.answersFinish = answersFinish
        self.emitsHypotheses = emitsHypotheses
    }

    var startBytes: [Int] { lock.withLock { starts } }
    var recordedControls: [DictationStreamControl] { lock.withLock { controls } }

    /// Latest bytes received for absolute offsets `0..<length`, combining replays after reconnects.
    func receivedAudio(length: Int) -> [UInt8] {
        lock.withLock { (0 ..< length).map { audio[$0] ?? 0xFF } }
    }

    func connect(language: String, startByte: Int) async throws -> any DictationStreamTransport {
        try lock.withLock {
            starts.append(startByte)
            if !rejections.isEmpty, let error = rejections.removeFirst() { throw error }
            let drop = dropAfterConfirmations.isEmpty ? nil : dropAfterConfirmations.removeFirst()
            return FakeTransport(relay: self, start: startByte, dropAfterConfirmations: drop)
        }
    }

    fileprivate func record(_ bytes: Data, at offset: Int) {
        lock.withLock {
            for (index, byte) in bytes.enumerated() { audio[offset + index] = byte }
        }
    }

    fileprivate func record(_ control: DictationStreamControl) {
        lock.withLock { controls.append(control) }
    }
}

private final class FakeTransport: DictationStreamTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let relay: FakeRelay
    private var remainingConfirmations: Int?
    private var cursor: Int
    private var committedThrough: Int
    private var events: [DictationStreamEvent] = []
    private var closed = false

    init(relay: FakeRelay, start: Int, dropAfterConfirmations: Int?) {
        self.relay = relay
        remainingConfirmations = dropAfterConfirmations
        cursor = start
        committedThrough = start
    }

    func send(audio: Data) async throws {
        try lock.withLock {
            guard !closed else { throw DictationStreamError.connectionClosed }
            relay.record(audio, at: cursor)
            cursor += audio.count
            if relay.emitsHypotheses {
                events.append(.intermediate(itemID: "item-\(committedThrough)", text: "hearing \(cursor)"))
            }
        }
    }

    func send(control: DictationStreamControl) async throws {
        try lock.withLock {
            guard !closed else { throw DictationStreamError.connectionClosed }
            relay.record(control)
            guard control == .commit || relay.answersFinish else { return }
            if cursor > committedThrough {
                events.append(.confirmed(itemID: "item-\(committedThrough)", byteEnd: cursor, text: "to\(cursor)"))
                committedThrough = cursor
            }
            if control == .finish { events.append(.done(byteEnd: cursor)) }
        }
    }

    /// After delivering the configured number of confirmations the connection drops.
    func receive() async throws -> DictationStreamEvent? {
        while true {
            let next = lock.withLock { () -> Result<DictationStreamEvent, DictationStreamError>? in
                guard !closed else { return .failure(.connectionClosed) }
                guard !events.isEmpty else { return nil }
                let event = events.removeFirst()
                if case .confirmed = event, let remaining = remainingConfirmations {
                    remainingConfirmations = remaining - 1
                    if remaining <= 1 { closed = true }
                }
                return .success(event)
            }
            if let next { return try next.get() }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func close() {
        lock.withLock { closed = true }
    }
}

private func pcm(seconds: Double, amplitude: Int16) -> Data {
    let samples = Int(seconds * 16_000)
    var data = Data(capacity: samples * 2)
    for index in 0 ..< samples {
        let value = index.isMultiple(of: 2) ? amplitude : -amplitude
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    return data
}

private func fastConfiguration() -> DictationStreamSession.Configuration {
    var configuration = DictationStreamSession.Configuration()
    configuration.reconnectDelay = .milliseconds(10)
    configuration.pollInterval = .milliseconds(2)
    configuration.drainTimeout = .seconds(2)
    return configuration
}

private func waitUntil(_ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(5)
    while !condition() {
        guard clock.now < deadline else {
            Issue.record("Timed out waiting for condition")
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Suite struct DictationStreamProtocolTests {
    @Test func decodesEveryServerEvent() throws {
        func decode(_ json: String) throws -> DictationStreamEvent? {
            try DictationStreamEvent.decode(Data(json.utf8))
        }
        #expect(try decode(#"{"type":"ready","start_byte":64,"protocol":1}"#) == .ready(startByte: 64, protocolVersion: 1))
        #expect(try decode(#"{"type":"delta","item_id":"a","text":"Hel"}"#) == .delta(itemID: "a", text: "Hel"))
        #expect(try decode(#"{"type":"intermediate","item_id":"a","text":"Hello"}"#) == .intermediate(itemID: "a", text: "Hello"))
        #expect(
            try decode(#"{"type":"confirmed","item_id":"a","byte_end":3200,"text":"Hello."}"#)
                == .confirmed(itemID: "a", byteEnd: 3200, text: "Hello.")
        )
        #expect(try decode(#"{"type":"done","byte_end":3200}"#) == .done(byteEnd: 3200))
        #expect(try decode(#"{"type":"error","code":"unauthorized"}"#) == .error(code: "unauthorized"))
        #expect(try decode(#"{"type":"error"}"#) == .error(code: "stream_failed"))
        #expect(try decode(#"{"type":"future_event","value":1}"#) == nil)
        #expect(throws: DictationStreamError.unexpectedMessage) { try decode(#"{"type":"confirmed","item_id":"a"}"#) }
        #expect(throws: DictationStreamError.unexpectedMessage) { try decode("not json") }
    }

    @Test func streamURLUpgradesSchemeAndRejectsInsecureRemoteHosts() throws {
        let remote = try URLSessionDictationStreamConnector.streamURL(
            baseURL: URL(string: "https://api.example.test/")!, language: "auto", startByte: 6400
        )
        #expect(remote.absoluteString == "wss://api.example.test/v1/dictation/stream?language=auto&start_byte=6400")
        let local = try URLSessionDictationStreamConnector.streamURL(
            baseURL: URL(string: "http://127.0.0.1:8000")!, language: "cs", startByte: 0
        )
        #expect(local.absoluteString == "ws://127.0.0.1:8000/v1/dictation/stream?language=cs&start_byte=0")
        #expect(throws: DictationStreamError.insecureEndpoint) {
            try URLSessionDictationStreamConnector.streamURL(
                baseURL: URL(string: "http://api.example.test")!, language: "auto", startByte: 0
            )
        }
    }

    @Test func signInFailureIsAPermanentRejection() async throws {
        let connector = URLSessionDictationStreamConnector(
            baseURL: URL(string: "https://api.example.test")!, credentials: FailingCredentials()
        )
        await #expect(throws: DictationStreamError.rejected(code: "unauthorized")) {
            _ = try await connector.connect(language: "auto", startByte: 0)
        }
        #expect(DictationStreamError.rejected(code: "unauthorized").isPermanent)
        #expect(DictationStreamError.rejected(code: "unavailable").isPermanent)
        #expect(!DictationStreamError.rejected(code: "too_many_requests").isPermanent)
        #expect(!DictationStreamError.rejected(code: "stream_failed").isPermanent)
        #expect(!DictationStreamError.connectionClosed.isPermanent)
    }

    @Test func assemblerAppendsDeltasReplacesIntermediatesAndJoinsConfirmedWords() throws {
        var assembler = DictationTranscriptAssembler()
        try assembler.applyDelta(itemID: "a", text: "Hello")
        try assembler.applyDelta(itemID: "a", text: " wor")
        try assembler.applyIntermediate(itemID: "a", text: "ld")
        #expect(assembler.preview == "Hello world")
        try assembler.applyIntermediate(itemID: "a", text: "ld!")
        #expect(assembler.preview == "Hello world!")
        try assembler.applyDelta(itemID: "a", text: "ld")
        #expect(assembler.preview == "Hello world")
        try assembler.applyIntermediate(itemID: "b", text: "  next  ")
        #expect(assembler.preview == "Hello world next")
        assembler.confirm(itemID: "a", text: "  Hello   world. ")
        #expect(assembler.confirmedText == "Hello world.")
        #expect(assembler.preview == "Hello world. next")
        assembler.confirm(itemID: "b", text: "")
        assembler.confirm(itemID: "c", text: "Next\nline")
        #expect(assembler.confirmedText == "Hello world. Next line")
        assembler.discardHypotheses()
        #expect(assembler.preview == "Hello world. Next line")
    }

    @Test func assemblerBoundsHypotheses() throws {
        var assembler = DictationTranscriptAssembler()
        for index in 0 ..< DictationTranscriptAssembler.maximumHypotheses {
            try assembler.applyIntermediate(itemID: "\(index)", text: "x")
        }
        #expect(throws: DictationStreamError.unexpectedMessage) {
            try assembler.applyIntermediate(itemID: "overflow", text: "x")
        }
        #expect(throws: DictationStreamError.unexpectedMessage) {
            try assembler.applyDelta(
                itemID: "0", text: String(repeating: "x", count: DictationTranscriptAssembler.maximumTextLength + 1)
            )
        }
    }
}

@Suite struct DictationStreamSessionTests {
    @Test func commitsAtQuietMomentsAndReturnsConfirmedTextOnFinish() async throws {
        let relay = FakeRelay()
        let session = DictationStreamSession(connector: relay, configuration: fastConfiguration())
        session.start()
        let audio = pcm(seconds: 3, amplitude: 2_000) + pcm(seconds: 0.5, amplitude: 0) + pcm(seconds: 1, amplitude: 2_000)
        session.append(audio)
        try await waitUntil { relay.recordedControls.contains(.commit) }

        let text = await session.finish()

        #expect(text == "to108800 to144000")
        #expect(relay.recordedControls == [.commit, .finish])
        #expect(relay.startBytes == [0])
        #expect(relay.receivedAudio(length: audio.count) == [UInt8](audio))
    }

    @Test func forcesACommitAfterALongStretchWithoutAPause() async throws {
        let relay = FakeRelay()
        var configuration = fastConfiguration()
        configuration.maximumCommitBytes = DictationStreamSession.bytesPerSecond
        let session = DictationStreamSession(connector: relay, configuration: configuration)
        session.start()
        session.append(pcm(seconds: 2.5, amplitude: 2_000))
        try await waitUntil { relay.recordedControls.count == 2 }

        #expect(await session.finish() == "to32000 to64000 to80000")
        #expect(relay.recordedControls == [.commit, .commit, .finish])
    }

    @Test func publishesProvisionalTextWhileStreaming() async throws {
        let relay = FakeRelay(emitsHypotheses: true)
        let session = DictationStreamSession(connector: relay, configuration: fastConfiguration())
        session.start()
        session.append(pcm(seconds: 0.5, amplitude: 2_000))
        let sawHypothesis = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await text in session.updates where text.hasPrefix("hearing ") { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        #expect(sawHypothesis)
        #expect(await session.finish() == "to16000")
    }

    @Test func publishesConfirmedTextSeparatelyFromProvisionalHypotheses() async throws {
        let relay = FakeRelay(emitsHypotheses: true)
        var configuration = fastConfiguration()
        configuration.maximumCommitBytes = DictationStreamSession.bytesPerSecond
        let session = DictationStreamSession(connector: relay, configuration: configuration)
        session.start()
        session.append(pcm(seconds: 1.25, amplitude: 2_000))

        let confirmed = await withTaskGroup(of: String?.self) { group in
            group.addTask { await session.confirmedUpdates.first(where: { !$0.isEmpty }) }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        #expect(confirmed == "to32000")
        #expect(await session.finish() == "to32000 to40000")
    }

    @Test func reconnectsFromTheConfirmedByteAndReplaysUnconfirmedAudio() async throws {
        let relay = FakeRelay(dropAfterConfirmations: [1, nil])
        let session = DictationStreamSession(connector: relay, configuration: fastConfiguration())
        session.start()
        let audio = pcm(seconds: 3, amplitude: 2_000) + pcm(seconds: 0.5, amplitude: 0) + pcm(seconds: 2, amplitude: 2_000)
        session.append(audio)

        let text = await session.finish()

        #expect(text == "to108800 to176000")
        #expect(relay.startBytes == [0, 108_800])
        #expect(relay.receivedAudio(length: audio.count) == [UInt8](audio))
    }

    @Test func finalConfirmationSurvivesADisconnectBeforeDone() async {
        let relay = FakeRelay(dropAfterConfirmations: [1])
        var configuration = fastConfiguration()
        configuration.reconnectDelay = .seconds(10)
        let session = DictationStreamSession(connector: relay, configuration: configuration)
        session.start()
        session.append(pcm(seconds: 0.5, amplitude: 2_000))

        #expect(await session.finish(idleTimeout: .seconds(1)) == "to16000")
        let confirmed = await session.confirmedUpdates.first { _ in true }
        #expect(confirmed == "to16000")
        #expect(await session.reconnecting.first { _ in true } == nil)
    }

    @Test func retriesTransientRejections() async throws {
        let relay = FakeRelay(rejections: [.rejected(code: "too_many_requests"), .rejected(code: "stream_failed")])
        let session = DictationStreamSession(connector: relay, configuration: fastConfiguration())
        session.start()
        session.append(pcm(seconds: 1, amplitude: 2_000))

        #expect(await session.finish() == "to32000")
        let transitions = await session.reconnecting.reduce(into: [Bool]()) { $0.append($1) }
        #expect(transitions == [true, false])
        #expect(relay.startBytes == [0, 0, 0])
    }

    @Test func permanentRejectionEndsStreamingWithoutWaitingForTheIdleTimeout() async throws {
        let relay = FakeRelay(rejections: [.rejected(code: "unavailable")])
        let session = DictationStreamSession(connector: relay, configuration: fastConfiguration())
        session.start()
        session.append(pcm(seconds: 1, amplitude: 2_000))
        let clock = ContinuousClock()
        let started = clock.now

        #expect(await session.finish(idleTimeout: .seconds(30)) == nil)
        #expect(clock.now - started < .seconds(5))
        #expect(relay.startBytes == [0])
    }

    @Test(arguments: [false, true])
    func permanentFailurePreservesOnlyACompleteTranscript(moreAudio: Bool) async {
        let relay = FakeRelay(rejections: [nil, .rejected(code: "unavailable")], dropAfterConfirmations: [1])
        var configuration = fastConfiguration()
        configuration.maximumCommitBytes = DictationStreamSession.bytesPerSecond
        let session = DictationStreamSession(connector: relay, configuration: configuration)
        session.start()
        session.append(pcm(seconds: 1, amplitude: 2_000))
        let transitions = await session.reconnecting.reduce(into: [Bool]()) { $0.append($1) }
        #expect(transitions == [true])
        if moreAudio { session.append(pcm(seconds: 0.1, amplitude: 2_000)) }

        let transcript = await session.finish()
        #expect(transcript == (moreAudio ? nil : "to32000"))
    }

    @Test func unansweredFinishGivesUpAfterTheIdleTimeout() async throws {
        let relay = FakeRelay(answersFinish: false)
        let session = DictationStreamSession(connector: relay, configuration: fastConfiguration())
        session.start()
        session.append(pcm(seconds: 0.5, amplitude: 2_000))

        #expect(await session.finish(idleTimeout: .milliseconds(200)) == nil)
        #expect(relay.recordedControls == [.finish])
    }

    @Test func unansweredFinishKeepsTextOnlyWhenAllCapturedAudioWasConfirmed() async throws {
        let relay = FakeRelay(answersFinish: false)
        var configuration = fastConfiguration()
        configuration.maximumCommitBytes = DictationStreamSession.bytesPerSecond
        let session = DictationStreamSession(connector: relay, configuration: configuration)
        session.start()
        session.append(pcm(seconds: 1, amplitude: 2_000))
        try await waitUntil { relay.recordedControls.contains(.commit) }

        #expect(await session.finish(idleTimeout: .milliseconds(200)) == "to32000")
    }

    @Test func bufferLimitFailsTheSession() async throws {
        let relay = FakeRelay(rejections: Array(repeating: .connectionClosed, count: 1_000))
        var configuration = fastConfiguration()
        configuration.maximumBufferedBytes = 5_000
        let session = DictationStreamSession(connector: relay, configuration: configuration)
        session.start()
        session.append(pcm(seconds: 0.1, amplitude: 2_000))
        session.append(pcm(seconds: 0.1, amplitude: 2_000))

        #expect(await session.finish(idleTimeout: .seconds(30)) == nil)
    }

    @Test func sessionThatNeverStartedReturnsNil() async {
        let session = DictationStreamSession(connector: FakeRelay(), configuration: fastConfiguration())
        session.append(pcm(seconds: 0.1, amplitude: 2_000))
        #expect(await session.finish() == nil)
    }

    @Test func emptyRecordingCompletesWithEmptyText() async {
        let relay = FakeRelay()
        let session = DictationStreamSession(connector: relay, configuration: fastConfiguration())
        session.start()
        #expect(await session.finish() == "")
    }

    @Test func rmsMatchesSampleEnergy() {
        #expect(DictationStreamSession.rms(pcm(seconds: 0.02, amplitude: 0)) == 0)
        #expect(DictationStreamSession.rms(pcm(seconds: 0.02, amplitude: 1_000)) == 1_000)
        #expect(DictationStreamSession.rms(Data()) == 0)
    }
}

// Shares the serialized suite that owns `HTTPStub.shared`.
extension UploadTests {
    private func dictationClient() -> APIClient {
        APIClient(baseURL: URL(string: "https://voiceprompt.test/")!, credentials: TestCredentials(), session: HTTPStub.session())
    }

    private func transcriptJSON(sessionID: UUID, refined: Bool) -> String {
        """
        {"id":"\(UUID())","session_id":"\(sessionID)",
        "created_at":"2026-09-06T18:30:00Z","expires_at":"2026-09-08T18:30:00Z",
        "kind":"transcript","source_transcript_id":null,
        "markdown":"Hello world.","refined":\(refined)}
        """
    }

    @Test func dictationPostsStreamedTextAsJSON() async throws {
        let sessionID = UUID()
        HTTPStub.shared.configure([(201, transcriptJSON(sessionID: sessionID, refined: false))])

        let transcript = try await dictationClient().createDictationTranscript(sessionID: sessionID, text: "Hello world.")

        #expect(transcript.sessionID == sessionID)
        #expect(transcript.markdown == "Hello world.")
        let request = try #require(HTTPStub.shared.recordedRequests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/v1/dictation/transcripts")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.timeoutInterval == 60)
        let body = try #require(
            JSONSerialization.jsonObject(with: HTTPStub.shared.recordedRequestBodies[0]) as? [String: Any]
        )
        #expect(body["session_id"] as? String == sessionID.uuidString)
        #expect(body["text"] as? String == "Hello world.")
        #expect(body["locale"] as? String == "cs-CZ")
        #expect(body["refine"] as? Bool == false)
        #expect(body["refinement_instructions"] == nil)
    }

    @Test func dictationRefinementSendsTrimmedInstructionsWithLongTimeout() async throws {
        let sessionID = UUID()
        HTTPStub.shared.configure([(201, transcriptJSON(sessionID: sessionID, refined: true))])

        let transcript = try await dictationClient().createDictationTranscript(
            sessionID: sessionID, text: "hello", refine: true, customRefinementInstructions: "  Use bullets.\n"
        )

        #expect(transcript.refined == true)
        let request = try #require(HTTPStub.shared.recordedRequests.first)
        #expect(request.timeoutInterval == 360)
        let body = try #require(
            JSONSerialization.jsonObject(with: HTTPStub.shared.recordedRequestBodies[0]) as? [String: Any]
        )
        #expect(body["refine"] as? Bool == true)
        #expect(body["refinement_instructions"] as? String == "Use bullets.")
    }

    @Test func dictationRejectsLongInstructionsAndSurfacesServerErrors() async throws {
        await #expect(throws: APIClient.Error.self) {
            _ = try await dictationClient().createDictationTranscript(
                sessionID: UUID(), text: "hello", refine: true,
                customRefinementInstructions: String(repeating: "x", count: 4_001)
            )
        }
        HTTPStub.shared.configure([(502, "{\"detail\":\"Transcript refinement failed\"}")])
        do {
            _ = try await dictationClient().createDictationTranscript(sessionID: UUID(), text: "hello", refine: true)
            Issue.record("Expected refinement failure")
        } catch APIClient.Error.server(let status, let detail) {
            #expect(status == 502)
            #expect(detail == "Transcript refinement failed")
        }
    }
}
