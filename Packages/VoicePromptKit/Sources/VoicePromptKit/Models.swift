import Foundation

public enum SessionStatus: String, Codable, Sendable {
    case created, recording, uploading, transcribing, refining, completed, failed
}

public struct CreateSessionRequest: Codable, Sendable {
    public let id: UUID
    public let audioFormat: String
    public let locale: String

    public init(id: UUID, audioFormat: String = "m4a", locale: String = "cs-CZ") {
        self.id = id
        self.audioFormat = audioFormat
        self.locale = locale
    }

    enum CodingKeys: String, CodingKey {
        case id, locale
        case audioFormat = "audio_format"
    }
}

public struct CompleteSessionRequest: Codable, Sendable {
    public let expectedSegmentCount: Int
    public init(expectedSegmentCount: Int) { self.expectedSegmentCount = expectedSegmentCount }

    enum CodingKeys: String, CodingKey {
        case expectedSegmentCount = "expected_segment_count"
    }
}

public struct DictationTranscriptRequest: Codable, Sendable {
    public let sessionID: UUID
    public let text: String
    public let locale: String
    public let refine: Bool
    public let refinementInstructions: String?

    public init(
        sessionID: UUID,
        text: String,
        locale: String = "cs-CZ",
        refine: Bool = false,
        refinementInstructions: String? = nil
    ) {
        self.sessionID = sessionID
        self.text = text
        self.locale = locale
        self.refine = refine
        self.refinementInstructions = refinementInstructions
    }

    enum CodingKeys: String, CodingKey {
        case text, locale, refine
        case sessionID = "session_id"
        case refinementInstructions = "refinement_instructions"
    }
}

public enum MeetingInsightKind: String, Codable, Hashable, Sendable {
    case decision
    case actionItem = "action_item"
    case openQuestion = "open_question"
}

public enum MeetingInsightStatus: String, Codable, Hashable, Sendable {
    case open
    case answered
    case done
    case superseded

    public var isResolved: Bool { self != .open }
}

/// One entry of the meeting minutes. The client owns the list; the backend only proposes operations on it.
public struct MeetingInsight: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public var kind: MeetingInsightKind
    public var status: MeetingInsightStatus
    public var text: String
    public var note: String?

    public init(
        id: String,
        kind: MeetingInsightKind,
        status: MeetingInsightStatus = .open,
        text: String,
        note: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.status = status
        self.text = text
        self.note = note
    }
}

public enum MeetingOperation: Decodable, Equatable, Sendable {
    case add(kind: MeetingInsightKind, text: String)
    case update(id: String, text: String)
    case resolve(id: String, status: MeetingInsightStatus, note: String?)

    enum CodingKeys: String, CodingKey {
        case op, kind, id, text, status, note
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .op) {
        case "add":
            self = .add(
                kind: try container.decode(MeetingInsightKind.self, forKey: .kind),
                text: try container.decode(String.self, forKey: .text)
            )
        case "update":
            self = .update(
                id: try container.decode(String.self, forKey: .id),
                text: try container.decode(String.self, forKey: .text)
            )
        case "resolve":
            self = .resolve(
                id: try container.decode(String.self, forKey: .id),
                status: try container.decode(MeetingInsightStatus.self, forKey: .status),
                note: try container.decodeIfPresent(String.self, forKey: .note)
            )
        case let op:
            throw DecodingError.dataCorruptedError(
                forKey: .op, in: container, debugDescription: "Unknown meeting operation \(op)"
            )
        }
    }
}

public struct MeetingAnalysis: Decodable, Equatable, Sendable {
    public let operations: [MeetingOperation]
    public let digest: String?

    public init(operations: [MeetingOperation], digest: String? = nil) {
        self.operations = operations
        self.digest = digest
    }
}

/// The client-held meeting state sent for one analysis round.
public struct MeetingAnalysisRequest: Encodable, Equatable, Sendable {
    public var digest: String
    public var expiredTranscript: String
    public var transcript: String
    public var newTranscript: String
    public var items: [MeetingInsight]
    public var dismissed: [String]

    public init(
        digest: String = "",
        expiredTranscript: String = "",
        transcript: String = "",
        newTranscript: String,
        items: [MeetingInsight] = [],
        dismissed: [String] = []
    ) {
        self.digest = digest
        self.expiredTranscript = expiredTranscript
        self.transcript = transcript
        self.newTranscript = newTranscript
        self.items = items
        self.dismissed = dismissed
    }

    enum CodingKeys: String, CodingKey {
        case digest, transcript, items, dismissed
        case expiredTranscript = "expired_transcript"
        case newTranscript = "new_transcript"
    }
}

public struct Session: Codable, Identifiable, Sendable {
    public let id: UUID
    public let status: SessionStatus
    public let acceptedSegments: [Int]
    public let expectedSegmentCount: Int?
    public let errorCode: String?
    public let createdAt: Date
    public let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, status
        case acceptedSegments = "accepted_segments"
        case expectedSegmentCount = "expected_segment_count"
        case errorCode = "error_code"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public struct TranscriptSummary: Codable, Identifiable, Sendable {
    public let id: UUID
    public let sessionID: UUID
    public let createdAt: Date
    public let expiresAt: Date
    public let kind: TranscriptKind?
    public let sourceTranscriptID: UUID?

    enum CodingKeys: String, CodingKey {
        case id, kind
        case sessionID = "session_id"
        case sourceTranscriptID = "source_transcript_id"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }
}

public enum TranscriptKind: String, Codable, Sendable {
    case transcript
    case meetingSummary = "meeting_summary"
}

public struct Transcript: Codable, Identifiable, Sendable {
    public let id: UUID
    public let sessionID: UUID
    public let createdAt: Date
    public let expiresAt: Date
    public let markdown: String
    public let refined: Bool?
    public let kind: TranscriptKind?
    public let sourceTranscriptID: UUID?

    public var isMeetingSummary: Bool { kind == .meetingSummary }

    enum CodingKeys: String, CodingKey {
        case id, markdown, refined, kind
        case sessionID = "session_id"
        case sourceTranscriptID = "source_transcript_id"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }
}

public struct TranscriptList: Codable, Sendable {
    public let items: [TranscriptSummary]
}

public struct EventToken: Codable, Sendable {
    public let url: URL
    public let expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case url
        case expiresAt = "expires_at"
    }
}

public struct ChunkMetadata: Codable, Identifiable, Equatable, Sendable {
    public let sessionID: UUID
    public let sequence: Int
    public let startedMilliseconds: Int
    public let durationMilliseconds: Int
    public let byteLength: Int
    public let checksum: String
    public let fileURL: URL
    public var attempts: Int

    public init(
        sessionID: UUID,
        sequence: Int,
        startedMilliseconds: Int,
        durationMilliseconds: Int,
        byteLength: Int,
        checksum: String,
        fileURL: URL,
        attempts: Int
    ) {
        self.sessionID = sessionID
        self.sequence = sequence
        self.startedMilliseconds = startedMilliseconds
        self.durationMilliseconds = durationMilliseconds
        self.byteLength = byteLength
        self.checksum = checksum
        self.fileURL = fileURL
        self.attempts = attempts
    }

    public var id: String { "\(sessionID.uuidString)-\(sequence)" }
}
