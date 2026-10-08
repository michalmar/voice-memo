import Foundation

/// Streams one recording's PCM to the backend dictation relay while capture runs and assembles live text.
///
/// Audio stays buffered until the server confirms it, so a dropped connection resumes from the last
/// confirmed byte and replays the rest. Commits are sent at quiet moments, the way the Windows client
/// does it, plus a forced commit after a long stretch without a pause. `append(_:)` is safe to call from
/// the audio capture thread. Always end a started session with `finish` or `cancel`.
public final class DictationStreamSession: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var language = "auto"
        public var packetBytes = 640
        public var quietRMS = 120.0
        public var quietBytes = 12_800
        public var minimumCommitBytes = 64_000
        public var maximumCommitBytes = 960_000
        public var maximumBufferedBytes = 28_800_000
        public var maximumConnectionBytes = 96_000_000
        public var maximumConnectionAge: Duration = .seconds(50 * 60)
        public var reconnectDelay: Duration = .seconds(2)
        public var pollInterval: Duration = .milliseconds(25)
        public var drainTimeout: Duration = .seconds(35)

        public init() {}
    }

    /// 16 kHz mono 16-bit PCM.
    public static let bytesPerSecond = 32_000

    private enum Outcome {
        case completed(String)
        case failed(DictationStreamError)
    }

    private enum SendStep {
        case audio(Data)
        case finish
        case idle
        case stop(DictationStreamError)
    }

    /// Latest live text (confirmed text followed by provisional hypotheses); finishes when the session ends.
    public let updates: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    /// Stable text confirmed by the streaming service; excludes provisional hypotheses.
    public let confirmedUpdates: AsyncStream<String>
    private let confirmedContinuation: AsyncStream<String>.Continuation
    private let connector: any DictationStreamConnecting
    private let configuration: Configuration
    private let lock = NSLock()
    private var pending: [UInt8] = []
    private var confirmedBytes = 0
    private var capturedBytes = 0
    private var sentBytes = 0
    private var finishSent = false
    private var captureComplete = false
    private var overflowed = false
    private var assembler = DictationTranscriptAssembler()
    private var lastPublished = ""
    private var lastConfirmedPublished = ""
    private var outcome: Outcome?
    private var runner: Task<Void, Never>?

    public init(connector: any DictationStreamConnecting, configuration: Configuration = Configuration()) {
        (updates, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(1))
        (confirmedUpdates, confirmedContinuation) = AsyncStream.makeStream(
            of: String.self, bufferingPolicy: .bufferingNewest(1)
        )
        self.connector = connector
        self.configuration = configuration
    }

    public func start() {
        lock.withLock {
            guard runner == nil, outcome == nil else { return }
            runner = Task { await self.run() }
        }
    }

    /// Appends little-endian 16-bit mono 16 kHz PCM captured after everything appended before.
    public func append(_ pcm: Data) {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { return }
        lock.withLock {
            guard !captureComplete, !overflowed, outcome == nil else { return }
            guard pending.count + pcm.count <= configuration.maximumBufferedBytes else {
                overflowed = true
                return
            }
            pending.append(contentsOf: pcm)
            capturedBytes += pcm.count
        }
    }

    /// Ends capture and waits for the server to confirm all audio.
    ///
    /// Returns the confirmed transcript, or `nil` when streaming failed, made no progress for
    /// `idleTimeout`, or did not finish within `maximumWait`; the caller then falls back to batch.
    public func finish(
        idleTimeout: Duration = .seconds(10),
        maximumWait: Duration = .seconds(90)
    ) async -> String? {
        let started = lock.withLock { () -> Bool in
            captureComplete = true
            return runner != nil
        }
        guard started else {
            cancel()
            return nil
        }
        let clock = ContinuousClock()
        let begin = clock.now
        var progressAt = begin
        var progress = -1
        while true {
            let (result, confirmed) = lock.withLock { (outcome, confirmedBytes) }
            switch result {
            case .completed(let text): return text
            case .failed: return nil
            case nil: break
            }
            let now = clock.now
            if confirmed != progress {
                progress = confirmed
                progressAt = now
            }
            if Task.isCancelled || now - progressAt >= idleTimeout || now - begin >= maximumWait {
                cancel()
                return nil
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Stops streaming immediately and discards buffered audio.
    public func cancel() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            if outcome == nil { outcome = .failed(.cancelled) }
            captureComplete = true
            return runner
        }
        task?.cancel()
        continuation.finish()
        confirmedContinuation.finish()
    }

    private func run() async {
        while !Task.isCancelled {
            let settled = lock.withLock { () -> Outcome? in
                if let outcome { return outcome }
                if overflowed { return .failed(.bufferLimitExceeded) }
                if captureComplete && confirmedBytes == capturedBytes {
                    return .completed(assembler.confirmedText)
                }
                return nil
            }
            if let settled {
                settle(settled)
                return
            }
            do {
                try await stream()
            } catch {
                lock.withLock { assembler.discardHypotheses() }
                publish()
                if Task.isCancelled { break }
                let failure = error as? DictationStreamError ?? .connectionClosed
                if failure.isPermanent {
                    settle(.failed(failure))
                    return
                }
                try? await Task.sleep(for: configuration.reconnectDelay)
            }
        }
        settle(.failed(.cancelled))
    }

    private func settle(_ result: Outcome) {
        lock.withLock {
            if outcome == nil { outcome = result }
            pending = []
        }
        publish()
        continuation.finish()
        confirmedContinuation.finish()
    }

    private func publish() {
        let (preview, confirmed) = lock.withLock { () -> (String?, String?) in
            let preview = assembler.preview
            let confirmed = assembler.confirmedText
            let newPreview = preview == lastPublished ? nil : preview
            let newConfirmed = confirmed == lastConfirmedPublished ? nil : confirmed
            if newPreview != nil { lastPublished = preview }
            if newConfirmed != nil { lastConfirmedPublished = confirmed }
            return (newPreview, newConfirmed)
        }
        if let preview { continuation.yield(preview) }
        if let confirmed { confirmedContinuation.yield(confirmed) }
    }

    private func stream() async throws {
        let start = lock.withLock { () -> Int in
            assembler.discardHypotheses()
            sentBytes = confirmedBytes
            finishSent = false
            return confirmedBytes
        }
        publish()
        let transport = try await connector.connect(language: configuration.language, startByte: start)
        defer { transport.close() }
        let drainTimeout = configuration.drainTimeout
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.pumpAudio(to: transport, from: start) }
            group.addTask { try await self.collectEvents(from: transport) }
            try await group.next()
            group.addTask {
                try await Task.sleep(for: drainTimeout)
                throw DictationStreamError.timedOut
            }
            try await group.next()
            group.cancelAll()
        }
    }

    private func pumpAudio(to transport: any DictationStreamTransport, from start: Int) async throws {
        let clock = ContinuousClock()
        let opened = clock.now
        var position = start
        var committed = start
        var quiet = 0
        while true {
            try Task.checkCancellation()
            let rollover = position - start >= configuration.maximumConnectionBytes
                || clock.now - opened >= configuration.maximumConnectionAge
            let step = lock.withLock { () -> SendStep in
                if case .failed(let failure)? = outcome { return .stop(failure) }
                if overflowed { return .stop(.bufferLimitExceeded) }
                if rollover { return .finish }
                let available = capturedBytes - position
                guard available > 0 else { return captureComplete ? .finish : .idle }
                let offset = position - confirmedBytes
                let count = min(configuration.packetBytes, available)
                guard offset >= 0, offset + count <= pending.count else { return .stop(.unexpectedMessage) }
                return .audio(Data(pending[offset ..< offset + count]))
            }
            switch step {
            case .stop(let failure):
                throw failure
            case .idle:
                try await Task.sleep(for: configuration.pollInterval)
            case .finish:
                lock.withLock { finishSent = true }
                try await transport.send(control: .finish)
                return
            case .audio(let packet):
                quiet = Self.rms(packet) < configuration.quietRMS ? quiet + packet.count : 0
                try await transport.send(audio: packet)
                position += packet.count
                lock.withLock { sentBytes = position }
                let uncommitted = position - committed
                if (quiet >= configuration.quietBytes && uncommitted >= configuration.minimumCommitBytes)
                    || uncommitted >= configuration.maximumCommitBytes {
                    try await transport.send(control: .commit)
                    committed = position
                    quiet = 0
                }
            }
        }
    }

    private func collectEvents(from transport: any DictationStreamTransport) async throws {
        while true {
            guard let event = try await transport.receive() else { continue }
            switch event {
            case .delta(let item, let text):
                try lock.withLock { try assembler.applyDelta(itemID: item, text: text) }
            case .intermediate(let item, let text):
                try lock.withLock { try assembler.applyIntermediate(itemID: item, text: text) }
            case .confirmed(let item, let end, let text):
                try lock.withLock {
                    guard end > confirmedBytes, end <= sentBytes else { throw DictationStreamError.unexpectedMessage }
                    pending.removeFirst(min(end - confirmedBytes, pending.count))
                    confirmedBytes = end
                    assembler.confirm(itemID: item, text: text)
                }
            case .done(let end):
                try lock.withLock {
                    guard finishSent, end == sentBytes, end == confirmedBytes else {
                        throw DictationStreamError.unexpectedMessage
                    }
                }
                publish()
                return
            case .error(let code):
                throw DictationStreamError.rejected(code: code)
            case .ready:
                throw DictationStreamError.unexpectedMessage
            }
            publish()
        }
    }

    static func rms(_ packet: Data) -> Double {
        let samples = packet.count / 2
        guard samples > 0 else { return 0 }
        var energy = 0.0
        var index = packet.startIndex
        for _ in 0 ..< samples {
            let value = Double(Int16(bitPattern: UInt16(packet[index]) | UInt16(packet[index + 1]) << 8))
            energy += value * value
            index += 2
        }
        return (energy / Double(samples)).squareRoot()
    }
}
