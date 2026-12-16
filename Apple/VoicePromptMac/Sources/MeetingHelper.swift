import Foundation
import VoicePromptKit

/// What one meeting analysis sends, plus the bookkeeping needed to commit it once Luna answers.
struct MeetingTranscriptSnapshot: Equatable {
    let digest: String
    let expiredTranscript: String
    let transcript: String
    let newTranscript: String
    fileprivate let pendingCount: Int
    fileprivate let expiredCount: Int
}

/// Rolling transcript context for the meeting helper.
///
/// Confirmed live text arrives as segments stamped with their arrival time. Segments wait in `pending` until an
/// analysis is due, then join the analyzed window. Once older than `windowDuration`, or when the window grows too
/// large, they move to `expired` until Luna folds them into `digest`, a running summary of the earlier meeting.
/// The window is trimmed in steps so consecutive requests share a stable prefix.
struct MeetingTranscriptWindow {
    static let windowDuration: TimeInterval = 15 * 60
    static let trimStep: TimeInterval = 2 * 60
    static let maximumWindowCharacters = 24_000
    static let trimStepCharacters = 4_000
    static let maximumNewCharacters = 12_000
    static let maximumExpiredCharacters = 24_000
    static let minimumNewCharacters = 20
    static let minimumInterval: TimeInterval = 10
    static let maximumCadence: TimeInterval = 20

    private struct Segment {
        var text: String
        let time: Date
    }

    private(set) var digest = ""
    private var ingestedBytes = 0
    private var analyzed: [Segment] = []
    private var pending: [Segment] = []
    private var expired: [Segment] = []
    private var lastSubmissionAt: Date?

    /// Records the part of the cumulative confirmed text that arrived since the previous call.
    mutating func ingest(confirmedText: String, now: Date) {
        let total = confirmedText.utf8.count
        if total < ingestedBytes { self = MeetingTranscriptWindow() }
        guard total > ingestedBytes else { return }
        pending.append(Segment(
            text: String(decoding: confirmedText.utf8.dropFirst(ingestedBytes), as: UTF8.self),
            time: now
        ))
        ingestedBytes = total
    }

    /// Seconds until pending text becomes due by time alone, or nil when nothing is pending.
    func secondsUntilDue(now: Date) -> TimeInterval? {
        guard let oldest = pending.first, !Self.joined(pending).isEmpty else { return nil }
        let cadence = oldest.time.addingTimeInterval(Self.maximumCadence).timeIntervalSince(now)
        let interval = lastSubmissionAt.map {
            $0.addingTimeInterval(Self.minimumInterval).timeIntervalSince(now)
        } ?? 0
        return max(cadence, interval, 0)
    }

    /// Returns the next analysis request when one is due: after a finished sentence or once the oldest pending
    /// text has waited `maximumCadence`, but never sooner than `minimumInterval` after the previous one.
    mutating func nextSnapshot(now: Date, force: Bool = false) -> MeetingTranscriptSnapshot? {
        let newText = Self.joined(pending)
        guard !newText.isEmpty else { return nil }
        if !force {
            if let lastSubmissionAt, now.timeIntervalSince(lastSubmissionAt) < Self.minimumInterval { return nil }
            let sentenceEnded = newText.last.map { ".!?…。！？".contains($0) } == true
            let waited = now.timeIntervalSince(pending[0].time) >= Self.maximumCadence
            guard waited || (sentenceEnded && newText.count >= Self.minimumNewCharacters) else { return nil }
        }
        limitPending()
        trimWindow(now: now)
        lastSubmissionAt = now
        return MeetingTranscriptSnapshot(
            digest: digest,
            expiredTranscript: Self.joined(expired),
            transcript: Self.joined(analyzed),
            newTranscript: Self.joined(pending),
            pendingCount: pending.count,
            expiredCount: expired.count
        )
    }

    /// Unlike live catch-up, Stop must analyze the whole remaining tail, oldest batch first.
    mutating func nextFinalSnapshot(now: Date) -> MeetingTranscriptSnapshot? {
        guard let first = pending.first else { return nil }
        let text = Self.joined(pending)
        let batch = text.prefix(Self.maximumNewCharacters)
        guard batch.endIndex < text.endIndex else { return nextSnapshot(now: now, force: true) }
        let split = batch.lastIndex(of: " ") ?? batch.endIndex
        let remainder = Segment(text: String(text[split...]), time: pending.last?.time ?? now)
        pending = [Segment(text: String(text[..<split]), time: first.time)]
        defer { pending.append(remainder) }
        return nextSnapshot(now: now, force: true)
    }

    /// Marks the snapshot's new text as analyzed and, when Luna returned a digest, drops the folded-in text.
    mutating func commit(_ snapshot: MeetingTranscriptSnapshot, digest newDigest: String?) {
        let count = min(snapshot.pendingCount, pending.count)
        analyzed.append(contentsOf: pending.prefix(count))
        pending.removeFirst(count)
        let newDigest = newDigest?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if snapshot.expiredCount > 0, !newDigest.isEmpty {
            digest = newDigest
            expired.removeFirst(min(snapshot.expiredCount, expired.count))
        }
    }

    /// Text that piled up while analyses failed or the helper was off becomes context instead of new text.
    private mutating func limitPending() {
        var characters = pending.reduce(0) { $0 + $1.text.count }
        while pending.count > 1, characters > Self.maximumNewCharacters {
            let segment = pending.removeFirst()
            characters -= segment.text.count
            analyzed.append(segment)
        }
        if pending.count == 1, characters > Self.maximumNewCharacters {
            let text = pending[0].text
            let split = text.index(text.endIndex, offsetBy: -Self.maximumNewCharacters)
            analyzed.append(Segment(text: String(text[..<split]), time: pending[0].time))
            pending[0].text = String(text[split...])
        }
    }

    private mutating func trimWindow(now: Date) {
        var count = 0
        if let oldest = analyzed.first, now.timeIntervalSince(oldest.time) > Self.windowDuration {
            let cutoff = now.addingTimeInterval(Self.trimStep - Self.windowDuration)
            count = analyzed.prefix { $0.time < cutoff }.count
        }
        var characters = analyzed.dropFirst(count).reduce(0) { $0 + $1.text.count }
        if characters > Self.maximumWindowCharacters {
            while count < analyzed.count, characters > Self.maximumWindowCharacters - Self.trimStepCharacters {
                characters -= analyzed[count].text.count
                count += 1
            }
        }
        guard count > 0 else { return }
        expired.append(contentsOf: analyzed.prefix(count))
        analyzed.removeFirst(count)
        var expiredCharacters = expired.reduce(0) { $0 + $1.text.count }
        while expired.count > 1, expiredCharacters > Self.maximumExpiredCharacters {
            expiredCharacters -= expired.removeFirst().text.count
        }
    }

    private static func joined(_ segments: [Segment]) -> String {
        segments.map(\.text).joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The meeting minutes. Items have stable per-kind ids (D1, A1, Q1) that Luna's operations refer to.
struct MeetingLedger {
    static let maximumRequestItems = 120
    static let maximumDismissed = 40

    private(set) var items: [MeetingInsight] = []
    private var deleted: [(index: Int, item: MeetingInsight)] = []
    private var issuedIDs: [MeetingInsightKind: Int] = [:]

    /// Bound the prompt, not the record of what the user removed during this meeting.
    var dismissed: [String] { deleted.suffix(Self.maximumDismissed).map(\.item.text) }
    var canUndoDeletion: Bool { !deleted.isEmpty }

    /// The items sent with a request: all of them, or every open item plus the most recent resolved ones.
    var requestItems: [MeetingInsight] {
        guard items.count > Self.maximumRequestItems else { return items }
        let open = items.filter { !$0.status.isResolved }.suffix(Self.maximumRequestItems)
        let resolved = items.filter(\.status.isResolved).suffix(Self.maximumRequestItems - open.count)
        let kept = Set((open + resolved).map(\.id))
        return items.filter { kept.contains($0.id) }
    }

    /// Applies Luna's operations and returns the ids of the items they changed.
    mutating func apply(_ operations: [MeetingOperation]) -> Set<String> {
        var changed = Set<String>()
        for operation in operations {
            switch operation {
            case let .add(kind, text):
                let text = Self.normalized(text)
                let key = Self.key(text)
                guard !text.isEmpty,
                      !items.contains(where: { Self.key($0.text) == key }),
                      !deleted.contains(where: { Self.key($0.item.text) == key })
                else { continue }
                let number = (issuedIDs[kind] ?? 0) + 1
                issuedIDs[kind] = number
                let id = "\(kind.idPrefix)\(number)"
                items.append(MeetingInsight(id: id, kind: kind, text: text))
                changed.insert(id)
            case let .update(id, text):
                let text = Self.normalized(text)
                let key = Self.key(text)
                guard !text.isEmpty,
                      let index = items.firstIndex(where: { $0.id == id }),
                      items[index].text != text,
                      !deleted.contains(where: { Self.key($0.item.text) == key })
                else { continue }
                items[index].text = text
                changed.insert(id)
            case let .resolve(id, status, note):
                let note = note.map(Self.normalized).flatMap { $0.isEmpty ? nil : $0 }
                guard status.isResolved,
                      let index = items.firstIndex(where: { $0.id == id }),
                      items[index].status != status || items[index].note != note
                else { continue }
                items[index].status = status
                items[index].note = note
                changed.insert(id)
            }
        }
        return changed
    }

    mutating func delete(id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        deleted.append((index, items.remove(at: index)))
    }

    mutating func undoDeletion() {
        guard let deletion = deleted.popLast() else { return }
        items.insert(deletion.item, at: deletion.index)
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func key(_ text: String) -> String {
        normalized(text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil))
    }
}

extension MeetingInsightKind {
    static let displayOrder: [MeetingInsightKind] = [.decision, .actionItem, .openQuestion]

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

    fileprivate var idPrefix: String {
        switch self {
        case .decision: "D"
        case .actionItem: "A"
        case .openQuestion: "Q"
        }
    }
}

extension MeetingInsight {
    var systemImage: String {
        switch status {
        case .open: kind.systemImage
        case .answered, .done: "checkmark.circle.fill"
        case .superseded: "arrow.triangle.2.circlepath"
        }
    }

    /// For example "Answered: Petr monitors the rollout"; nil while the item is open.
    var statusCaption: String? {
        let title: String
        switch status {
        case .open: return nil
        case .answered: title = "Answered"
        case .done: title = "Done"
        case .superseded: title = "Superseded"
        }
        return note.map { "\(title): \($0)" } ?? title
    }
}

extension Array where Element == MeetingInsight {
    /// Open items first, each group in the order the items were found.
    var openFirst: [MeetingInsight] {
        filter { !$0.status.isResolved } + filter(\.status.isResolved)
    }
}

enum MeetingInsightsMarkdown {
    static func render(_ insights: [MeetingInsight]) -> String {
        let sections: [String] = MeetingInsightKind.displayOrder.compactMap { kind -> String? in
            let items = insights.filter { $0.kind == kind }
            guard !items.isEmpty else { return nil }
            return "## \(kind.title)\n" + items.openFirst.map(line).joined(separator: "\n")
        }
        return sections.joined(separator: "\n\n")
    }

    private static func line(_ item: MeetingInsight) -> String {
        let note = item.note.map { ": \($0)" } ?? ""
        switch (item.kind, item.status) {
        case (.actionItem, .open): return "- [ ] \(item.text)"
        case (.actionItem, .done): return "- [x] \(item.text)" + (item.note.map { " — \($0)" } ?? "")
        case (_, .open): return "- \(item.text)"
        case (_, .answered): return "- \(item.text) — **Answered**\(note)"
        case (_, .done): return "- \(item.text) — **Done**\(note)"
        case (_, .superseded): return "- ~~\(item.text)~~ — Superseded\(note)"
        }
    }
}
