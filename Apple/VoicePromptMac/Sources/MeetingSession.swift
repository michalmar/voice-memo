import Combine
import Foundation
import OSLog
import VoicePromptKit

struct MeetingNotes: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case finishing, ready, partial
    }

    let items: [MeetingInsight]
    let state: State
    let error: String?

    var markdown: String { MeetingInsightsMarkdown.render(items) }
}

/// One capture owns its rolling context, minutes and outstanding work, even after Stop.
@MainActor
final class MeetingSession: ObservableObject {
    private let now: () -> Date
    private let analyze: @MainActor (MeetingAnalysisRequest) async throws -> MeetingAnalysis
    private var window = MeetingTranscriptWindow()
    private var enabled = false
    private var finishing = false
    private var dueTask: Task<Void, Never>?
    private var highlightTask: Task<Void, Never>?
    @Published private var analysisTask: Task<Void, Never>?
    @Published private var ledger = MeetingLedger()
    @Published private var unreadIDs: Set<String> = []
    @Published private(set) var highlightedIDs: Set<String> = []
    @Published private(set) var error: String?

    var insights: [MeetingInsight] { ledger.items }
    var unreadCount: Int { insights.count { unreadIDs.contains($0.id) } }
    var canUndoDeletion: Bool { ledger.canUndoDeletion }
    var isAnalyzing: Bool { analysisTask != nil }
    var snapshot: MeetingNotes {
        MeetingNotes(items: insights, state: .partial, error: error ?? "Meeting analysis was interrupted.")
    }

    convenience init(client: APIClient, now: @escaping () -> Date) {
        self.init(now: now) { try await client.analyzeMeeting($0) }
    }

    init(
        now: @escaping () -> Date,
        analyze: @escaping @MainActor (MeetingAnalysisRequest) async throws -> MeetingAnalysis
    ) {
        self.now = now
        self.analyze = analyze
    }

    func setEnabled(_ enabled: Bool) {
        guard !finishing else { return }
        self.enabled = enabled
        if enabled {
            scheduleAnalysis()
        } else {
            stopAnalysis()
            error = nil
        }
    }

    func cancel() {
        finishing = true
        enabled = false
        stopAnalysis()
        highlightTask?.cancel()
        highlightedIDs = []
    }

    private func stopAnalysis() {
        dueTask?.cancel()
        analysisTask?.cancel()
        analysisTask = nil
    }

    func ingest(_ confirmedText: String) {
        guard !finishing else { return }
        window.ingest(confirmedText: confirmedText, now: now())
        scheduleAnalysis()
    }

    func markSeen(id: String) {
        guard unreadIDs.contains(id) else { return }
        unreadIDs.remove(id)
    }

    func delete(id: String) {
        ledger.delete(id: id)
        highlightedIDs.remove(id)
    }

    func undoDeletion() {
        ledger.undoDeletion()
    }

    func finish(confirmedText: String?) async -> MeetingNotes {
        finishing = true
        dueTask?.cancel()
        guard enabled else { return snapshot }
        let hasFinalText = confirmedText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if hasFinalText, let confirmedText {
            window.ingest(confirmedText: confirmedText, now: now())
        }
        // Commit the current request before taking the final snapshot: pending still includes its text.
        await waitForAnalysis()
        while enabled, let tail = window.nextFinalSnapshot(now: now()) {
            submit(tail)
            await waitForAnalysis()
            if error != nil { break }
        }
        if !hasFinalText, error == nil {
            error = "Live transcription ended before all speech could be confirmed."
        }
        guard enabled, error == nil else { return snapshot }
        return MeetingNotes(items: insights, state: .ready, error: nil)
    }

    private func waitForAnalysis() async {
        if let analysisTask {
            await withTaskCancellationHandler {
                await analysisTask.value
            } onCancel: {
                analysisTask.cancel()
            }
        }
        if Task.isCancelled { cancel() }
    }

    private func scheduleAnalysis() {
        guard enabled, !finishing, !isAnalyzing else { return }
        dueTask?.cancel()
        let time = now()
        if let snapshot = window.nextSnapshot(now: time) {
            submit(snapshot)
        } else if let delay = window.secondsUntilDue(now: time) {
            dueTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(delay, 1)))
                guard !Task.isCancelled else { return }
                self?.scheduleAnalysis()
            }
        }
    }

    private func submit(_ snapshot: MeetingTranscriptSnapshot) {
        let request = MeetingAnalysisRequest(
            digest: snapshot.digest,
            expiredTranscript: snapshot.expiredTranscript,
            transcript: snapshot.transcript,
            newTranscript: snapshot.newTranscript,
            items: ledger.requestItems,
            dismissed: ledger.dismissed
        )
        analysisTask = Task { [weak self, analyze] in
            guard !Task.isCancelled else { return }
            do {
                let analysis = try await analyze(request)
                guard let self, !Task.isCancelled else { return }
                window.commit(snapshot, digest: analysis.digest)
                let changed = ledger.apply(analysis.operations)
                if !changed.isEmpty {
                    unreadIDs.formUnion(changed)
                    highlight(changed)
                }
                error = nil
                analysisTask = nil
                scheduleAnalysis()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.error = error.localizedDescription
                analysisTask = nil
            }
        }
    }

    private func highlight(_ changed: Set<String>) {
        highlightedIDs.formUnion(changed)
        highlightTask?.cancel()
        highlightTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.highlightedIDs = []
        }
    }
}

/// Only the minutes and their deadline are local; transcript text stays out of this store.
@MainActor
final class MeetingNotesStore: ObservableObject {
    private struct Entry: Codable {
        var notes: MeetingNotes
        let expiresAt: Date
        var sessionID: UUID?
    }

    private static let key = "meetingNotesByTranscript"
    private static let retention: TimeInterval = 48 * 3600
    private let logger = Logger(subsystem: "com.michalmar.voiceprompt.macos", category: "MeetingNotes")
    private let defaults: UserDefaults
    private let now: () -> Date
    private var expiryTask: Task<Void, Never>?
    @Published private var entries: [UUID: Entry] = [:]

    init(defaults: UserDefaults, now: @escaping () -> Date) {
        self.defaults = defaults
        self.now = now
        guard let data = defaults.data(forKey: Self.key) else { return }
        do {
            let saved = try JSONDecoder().decode([UUID: Entry].self, from: data)
            entries = saved.mapValues { entry in
                guard entry.notes.state == .finishing else { return entry }
                let partial = MeetingNotes(
                    items: entry.notes.items, state: .partial, error: "The app closed before meeting analysis finished."
                )
                return Entry(notes: partial, expiresAt: entry.expiresAt, sessionID: entry.sessionID)
            }
            persist()
        } catch {
            logger.error("Unable to read meeting notes: \(error.localizedDescription, privacy: .private)")
        }
    }

    deinit { expiryTask?.cancel() }

    func save(_ notes: MeetingNotes, for transcript: Transcript) {
        let start = min(now(), transcript.createdAt)
        let deadline = min(transcript.expiresAt, start.addingTimeInterval(Self.retention))
        let expiry = min(entries[transcript.id]?.expiresAt ?? deadline, deadline)
        entries[transcript.id] = Entry(notes: notes, expiresAt: expiry)
        persist()
    }

    // The transcript ID does not exist yet at Stop. An upload failure must not discard the minutes.
    func stage(_ items: [MeetingInsight], sessionID: UUID) {
        entries[sessionID] = Entry(
            notes: MeetingNotes(items: items, state: .finishing, error: nil),
            expiresAt: now().addingTimeInterval(Self.retention), sessionID: sessionID
        )
        persist()
    }

    func pending(for sessionID: UUID) -> MeetingNotes? {
        guard let entry = entries[sessionID], entry.sessionID == sessionID, entry.expiresAt > now() else { return nil }
        return entry.notes
    }

    func finish(_ notes: MeetingNotes, sessionID: UUID) {
        guard let key = entries.first(where: { $0.value.sessionID == sessionID })?.key else { return }
        entries[key]?.notes = notes
        persist()
    }

    func attach(sessionID: UUID, to transcript: Transcript) {
        guard pending(for: sessionID) != nil, let entry = entries.removeValue(forKey: sessionID) else { return }
        entries[transcript.id] = Entry(
            notes: entry.notes, expiresAt: min(entry.expiresAt, transcript.expiresAt), sessionID: sessionID
        )
        persist()
    }

    func notes(for transcript: Transcript) -> MeetingNotes? {
        guard let entry = entries[transcript.id], now() < min(entry.expiresAt, transcript.expiresAt) else {
            return nil
        }
        return entry.notes
    }

    func remove(id: UUID) {
        guard entries.removeValue(forKey: id) != nil else { return }
        persist()
    }

    func removeAll() {
        entries.removeAll()
        persist()
    }

    private func persist() {
        expiryTask?.cancel()
        let time = now()
        if entries.values.contains(where: { $0.expiresAt <= time }) {
            entries = entries.filter { $0.value.expiresAt > time }
        }
        guard let next = entries.values.map(\.expiresAt).min() else {
            defaults.removeObject(forKey: Self.key)
            return
        }
        do {
            let data = try JSONEncoder().encode(entries)
            defaults.set(data, forKey: Self.key)
        } catch {
            logger.error("Unable to save meeting notes: \(error.localizedDescription, privacy: .private)")
        }
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(next.timeIntervalSince(time)))
            guard !Task.isCancelled else { return }
            self?.persist()
        }
    }
}
