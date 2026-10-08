import Foundation
import VoicePromptKit

struct MeetingAnalysisChunk: Equatable {
    let context: String
    let text: String
}

struct MeetingAnalysisChunker {
    static let overlapLimit = 320
    static let minimumNewCharacters = 20
    static let sentenceCadence: TimeInterval = 5
    static let maximumCadence: TimeInterval = 15

    private(set) var processedCharacters = 0
    private var pendingSince: Date?
    private var lastSubmissionAt: Date?

    mutating func nextChunk(
        confirmedText: String,
        now: Date = Date(),
        force: Bool = false
    ) -> MeetingAnalysisChunk? {
        let total = confirmedText.count
        if total < processedCharacters {
            reset()
        }
        guard total > processedCharacters else { return nil }
        if pendingSince == nil { pendingSince = now }

        let newStart = confirmedText.index(confirmedText.startIndex, offsetBy: processedCharacters)
        let newText = String(confirmedText[newStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newText.isEmpty else { return nil }

        let sentenceEnded = newText.last.map { ".!?…".contains($0) } == true
        let enoughForSentence = newText.count >= Self.minimumNewCharacters
            && sentenceEnded
            && lastSubmissionAt.map { now.timeIntervalSince($0) >= Self.sentenceCadence } != false
        let waitedLongEnough = pendingSince.map { now.timeIntervalSince($0) >= Self.maximumCadence } == true
        guard force || enoughForSentence || waitedLongEnough else { return nil }

        let contextStartOffset = max(0, processedCharacters - Self.overlapLimit)
        let contextStart = confirmedText.index(confirmedText.startIndex, offsetBy: contextStartOffset)
        let context = String(confirmedText[contextStart..<newStart])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        processedCharacters = total
        pendingSince = nil
        lastSubmissionAt = now
        return MeetingAnalysisChunk(context: context, text: newText)
    }

    mutating func reset() {
        processedCharacters = 0
        pendingSince = nil
        lastSubmissionAt = nil
    }
}

extension MeetingInsightKind {
    var title: String {
        switch self {
        case .decision: "Decisions"
        case .actionItem: "Action items"
        case .openQuestion: "Open questions"
        }
    }

    var systemImage: String {
        switch self {
        case .decision: "checkmark.seal.fill"
        case .actionItem: "checklist"
        case .openQuestion: "questionmark.bubble.fill"
        }
    }
}

enum MeetingInsightsMarkdown {
    static func render(_ insights: [MeetingInsight]) -> String {
        let sections: [String] = [
            MeetingInsightKind.decision, .actionItem, .openQuestion,
        ].compactMap { kind -> String? in
            let items = insights.filter { $0.kind == kind }
            guard !items.isEmpty else { return nil }
            return "## \(kind.title)\n" + items.map { "- \($0.text)" }.joined(separator: "\n")
        }
        return sections.joined(separator: "\n\n")
    }
}
