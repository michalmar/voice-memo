import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Client controls defined by the backend's `/v1/dictation/stream` protocol (version 1).
public enum DictationStreamControl: String, Sendable {
    case commit
    case finish
}

public enum DictationStreamEvent: Equatable, Sendable {
    case ready(startByte: Int, protocolVersion: Int)
    case delta(itemID: String, text: String)
    case intermediate(itemID: String, text: String)
    case confirmed(itemID: String, byteEnd: Int, text: String)
    case done(byteEnd: Int)
    case error(code: String)

    /// Decodes one server message; returns `nil` for message types this client does not know.
    public static func decode(_ data: Data) throws -> DictationStreamEvent? {
        let wire: WireEvent
        do {
            wire = try JSONDecoder().decode(WireEvent.self, from: data)
        } catch {
            throw DictationStreamError.unexpectedMessage
        }
        switch wire.type {
        case "ready":
            guard let start = wire.startByte, let version = wire.protocolVersion else { break }
            return .ready(startByte: start, protocolVersion: version)
        case "delta":
            guard let item = wire.itemID, let text = wire.text else { break }
            return .delta(itemID: item, text: text)
        case "intermediate":
            guard let item = wire.itemID, let text = wire.text else { break }
            return .intermediate(itemID: item, text: text)
        case "confirmed":
            guard let item = wire.itemID, let end = wire.byteEnd, let text = wire.text else { break }
            return .confirmed(itemID: item, byteEnd: end, text: text)
        case "done":
            guard let end = wire.byteEnd else { break }
            return .done(byteEnd: end)
        case "error":
            return .error(code: wire.code ?? "stream_failed")
        default:
            return nil
        }
        throw DictationStreamError.unexpectedMessage
    }

    private struct WireEvent: Decodable {
        let type: String
        let itemID: String?
        let text: String?
        let byteEnd: Int?
        let startByte: Int?
        let protocolVersion: Int?
        let code: String?

        enum CodingKeys: String, CodingKey {
            case type, text, code
            case itemID = "item_id"
            case byteEnd = "byte_end"
            case startByte = "start_byte"
            case protocolVersion = "protocol"
        }
    }
}

public enum DictationStreamError: Error, Equatable, Sendable {
    /// The backend refused the stream; `code` is the protocol error code (for example `unauthorized`).
    case rejected(code: String)
    case unexpectedMessage
    case protocolMismatch
    case insecureEndpoint
    case connectionClosed
    case timedOut
    case bufferLimitExceeded
    case cancelled

    /// Permanent failures end live streaming for the recording; the caller falls back to batch transcription.
    public var isPermanent: Bool {
        switch self {
        case .rejected(let code):
            return ["unauthorized", "forbidden", "unavailable", "invalid_request"].contains(code)
        case .protocolMismatch, .insecureEndpoint, .bufferLimitExceeded, .cancelled:
            return true
        case .unexpectedMessage, .connectionClosed, .timedOut:
            return false
        }
    }
}

public protocol DictationStreamTransport: Sendable {
    func send(audio: Data) async throws
    func send(control: DictationStreamControl) async throws
    /// Returns the next server event, or `nil` for an unknown message type.
    func receive() async throws -> DictationStreamEvent?
    /// Closes the connection and fails pending sends and receives.
    func close()
}

public protocol DictationStreamConnecting: Sendable {
    /// Opens a stream whose audio starts at `startByte` of the recording; returns after the server is ready.
    func connect(language: String, startByte: Int) async throws -> any DictationStreamTransport
}

/// Combines confirmed segments with the provisional hypotheses of segments still being transcribed.
public struct DictationTranscriptAssembler: Equatable, Sendable {
    public static let maximumHypotheses = 32
    public static let maximumTextLength = 1_048_576

    private struct Hypothesis: Equatable, Sendable {
        var delta = ""
        var intermediate = ""
    }

    public private(set) var confirmedText = ""
    private var order: [String] = []
    private var hypotheses: [String: Hypothesis] = [:]

    public init() {}

    public var preview: String {
        let provisional = order.compactMap { hypotheses[$0] }
            .map { $0.delta + $0.intermediate }
            .joined(separator: " ")
        return Self.appendingWords(provisional, to: confirmedText)
    }

    public mutating func applyDelta(itemID: String, text: String) throws {
        try update(itemID) { hypothesis in
            hypothesis.delta += text
            hypothesis.intermediate = ""
        }
    }

    public mutating func applyIntermediate(itemID: String, text: String) throws {
        try update(itemID) { $0.intermediate = text }
    }

    public mutating func confirm(itemID: String, text: String) {
        confirmedText = Self.appendingWords(text, to: confirmedText)
        hypotheses.removeValue(forKey: itemID)
        order.removeAll { $0 == itemID }
    }

    public mutating func discardHypotheses() {
        hypotheses.removeAll()
        order.removeAll()
    }

    /// Appends `incoming` words to `text`, normalizing whitespace to single spaces.
    public static func appendingWords(_ incoming: String, to text: String) -> String {
        let words = incoming.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return text }
        let suffix = words.joined(separator: " ")
        return text.isEmpty ? suffix : text + " " + suffix
    }

    private mutating func update(_ itemID: String, _ change: (inout Hypothesis) -> Void) throws {
        if hypotheses[itemID] == nil {
            guard order.count < Self.maximumHypotheses else { throw DictationStreamError.unexpectedMessage }
            order.append(itemID)
        }
        var hypothesis = hypotheses[itemID] ?? Hypothesis()
        change(&hypothesis)
        guard hypothesis.delta.utf16.count + hypothesis.intermediate.utf16.count <= Self.maximumTextLength else {
            throw DictationStreamError.unexpectedMessage
        }
        hypotheses[itemID] = hypothesis
    }
}

public struct URLSessionDictationStreamConnector: DictationStreamConnecting {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    public let baseURL: URL
    private let credentials: any CredentialProvider
    private let readyTimeout: Duration

    public init(baseURL: URL, credentials: any CredentialProvider, readyTimeout: Duration = .seconds(20)) {
        self.baseURL = baseURL
        self.credentials = credentials
        self.readyTimeout = readyTimeout
    }

    /// Builds the stream URL; plain `ws` is only allowed for loopback development backends.
    public static func streamURL(baseURL: URL, language: String, startByte: Int) throws -> URL {
        guard var components = URLComponents(
            url: baseURL.appending(path: "v1/dictation/stream"),
            resolvingAgainstBaseURL: false
        ) else {
            throw DictationStreamError.insecureEndpoint
        }
        switch components.scheme?.lowercased() {
        case "https":
            components.scheme = "wss"
        case "http" where ["localhost", "127.0.0.1", "::1", "[::1]"].contains(components.host?.lowercased() ?? ""):
            components.scheme = "ws"
        default:
            throw DictationStreamError.insecureEndpoint
        }
        components.queryItems = [
            URLQueryItem(name: "language", value: language),
            URLQueryItem(name: "start_byte", value: String(startByte)),
        ]
        guard let url = components.url else { throw DictationStreamError.insecureEndpoint }
        return url
    }

    public func connect(language: String, startByte: Int) async throws -> any DictationStreamTransport {
        let url = try Self.streamURL(baseURL: baseURL, language: language, startByte: startByte)
        let token: String
        do {
            token = try await credentials.accessToken()
        } catch {
            try Task.checkCancellation()
            throw DictationStreamError.rejected(code: "unauthorized")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Correlation-ID")
        let task = Self.session.webSocketTask(with: request)
        task.maximumMessageSize = 4 * 1024 * 1024
        let transport = URLSessionDictationStreamTransport(task: task)
        task.resume()
        let clock = ContinuousClock()
        let started = clock.now
        let readyTimeout = readyTimeout
        let watchdog = Task {
            try await Task.sleep(for: readyTimeout)
            transport.close()
        }
        defer { watchdog.cancel() }
        let event: DictationStreamEvent
        do {
            event = try await transport.firstEvent()
        } catch {
            transport.close()
            try Task.checkCancellation()
            switch (task.response as? HTTPURLResponse)?.statusCode {
            case 401: throw DictationStreamError.rejected(code: "unauthorized")
            case 403: throw DictationStreamError.rejected(code: "forbidden")
            case 404: throw DictationStreamError.rejected(code: "unavailable")
            default: break
            }
            if clock.now - started >= readyTimeout { throw DictationStreamError.timedOut }
            throw error
        }
        switch event {
        case .ready(let accepted, let version) where version == 1 && accepted == startByte:
            transport.startKeepAlive()
            return transport
        case .error(let code):
            transport.close()
            throw DictationStreamError.rejected(code: code)
        default:
            transport.close()
            throw DictationStreamError.protocolMismatch
        }
    }
}

/// WebSocket transport; cancelling a pending send or receive closes the socket, and unanswered pings close it too.
final class URLSessionDictationStreamTransport: DictationStreamTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var keepAlive: Task<Void, Never>?

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func send(audio: Data) async throws {
        try await withTaskCancellationHandler {
            try await task.send(.data(audio))
        } onCancel: {
            self.close()
        }
    }

    func send(control: DictationStreamControl) async throws {
        try await withTaskCancellationHandler {
            try await task.send(.string("{\"type\":\"\(control.rawValue)\"}"))
        } onCancel: {
            self.close()
        }
    }

    func receive() async throws -> DictationStreamEvent? {
        let message = try await withTaskCancellationHandler {
            try await task.receive()
        } onCancel: {
            self.close()
        }
        switch message {
        case .string(let text):
            return try DictationStreamEvent.decode(Data(text.utf8))
        case .data(let data):
            return try DictationStreamEvent.decode(data)
        @unknown default:
            return nil
        }
    }

    func firstEvent() async throws -> DictationStreamEvent {
        while true {
            if let event = try await receive() { return event }
        }
    }

    func startKeepAlive(interval: Duration = .seconds(10), timeout: Duration = .seconds(15)) {
        let pinger = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                if await !self.ping(timeout: timeout) {
                    self.close()
                    return
                }
            }
        }
        lock.withLock {
            keepAlive?.cancel()
            keepAlive = pinger
        }
    }

    func close() {
        lock.withLock {
            keepAlive?.cancel()
            keepAlive = nil
        }
        task.cancel(with: .normalClosure, reason: nil)
    }

    private func ping(timeout: Duration) async -> Bool {
        let gate = PongGate()
        return await withCheckedContinuation { continuation in
            gate.arm(continuation)
            task.sendPing { error in gate.resume(error == nil) }
            Task {
                try? await Task.sleep(for: timeout)
                gate.resume(false)
            }
        }
    }
}

private final class PongGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    func arm(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume(_ value: Bool) {
        let continuation = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: value)
    }
}
