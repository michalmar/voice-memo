import Combine
import Foundation
import Testing
import VoicePromptKit
@testable import VoicePromptMac

struct MeetingHelperTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    @Test func meetingHelperDefaultsOffAndPersistsOn() throws {
        let suite = "meeting-helper-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!QuickTranscriptionDefaults.shouldUseMeetingHelper(in: defaults))
        defaults.set(true, forKey: QuickTranscriptionDefaults.meetingHelper)
        #expect(QuickTranscriptionDefaults.shouldUseMeetingHelper(in: defaults))
    }

    @Test func windowSendsFinishedSentencesWithEarlierAnalyzedTextAsContext() throws {
        var window = MeetingTranscriptWindow()
        let firstText = "We reviewed the launch plan and decided to ship Friday."
        window.ingest(confirmedText: firstText, now: start)
        let firstResult = window.nextSnapshot(now: start)
        let first = try #require(firstResult)
        #expect(first.transcript.isEmpty)
        #expect(first.newTranscript == firstText)
        window.commit(first, digest: nil)

        let secondText = firstText + " Marta will prepare release notes before Thursday."
        window.ingest(confirmedText: secondText, now: start.addingTimeInterval(4))
        #expect(window.nextSnapshot(now: start.addingTimeInterval(9)) == nil)
        let secondResult = window.nextSnapshot(now: start.addingTimeInterval(10))
        let second = try #require(secondResult)
        #expect(second.transcript == firstText)
        #expect(second.newTranscript == "Marta will prepare release notes before Thursday.")
    }

    @Test func windowResendsTextWhoseAnalysisWasNotCommitted() throws {
        var window = MeetingTranscriptWindow()
        window.ingest(confirmedText: "We decided to ship on Friday.", now: start)
        let abandonedResult = window.nextSnapshot(now: start)
        _ = try #require(abandonedResult)
        let retryResult = window.nextSnapshot(now: start.addingTimeInterval(10))
        let retry = try #require(retryResult)
        #expect(retry.newTranscript == "We decided to ship on Friday.")
        #expect(retry.transcript.isEmpty)
    }

    @Test func windowSendsUnpunctuatedTextOnceItWaitedLongEnough() throws {
        var window = MeetingTranscriptWindow()
        window.ingest(confirmedText: "this remains a long unpunctuated follow up", now: start)

        #expect(window.secondsUntilDue(now: start) == MeetingTranscriptWindow.maximumCadence)
        #expect(window.nextSnapshot(now: start.addingTimeInterval(19)) == nil)
        let snapshotResult = window.nextSnapshot(now: start.addingTimeInterval(20))
        let snapshot = try #require(snapshotResult)
        #expect(snapshot.newTranscript == "this remains a long unpunctuated follow up")
        #expect(window.secondsUntilDue(now: start.addingTimeInterval(20)) == MeetingTranscriptWindow.minimumInterval)
    }

    @Test func forceFlushesShortTailWhenRecordingStops() throws {
        var window = MeetingTranscriptWindow()
        window.ingest(confirmedText: "Short tail", now: start)
        #expect(window.nextSnapshot(now: start) == nil)
        let snapshotResult = window.nextSnapshot(now: start, force: true)
        let snapshot = try #require(snapshotResult)
        #expect(snapshot.newTranscript == "Short tail")
        #expect(window.nextSnapshot(now: start, force: true) != nil)
        window.commit(snapshot, digest: nil)
        #expect(window.nextSnapshot(now: start, force: true) == nil)
    }

    @MainActor @Test func stopWaitsForLiveMinutesAndAnalyzesOnlyTheRemainingConfirmedWords() async {
        let opening = "We are shipping the app on Friday."
        let decision = MeetingInsight(id: "D1", kind: .decision, text: "Ship Friday.")
        var requests: [MeetingAnalysisRequest] = []
        let session = MeetingSession(now: { start }) { request in
            requests.append(request)
            if request.newTranscript == opening {
                return MeetingAnalysis(operations: [.add(kind: .decision, text: decision.text)])
            }
            return MeetingAnalysis(operations: [.add(kind: .actionItem, text: "Notify Eva.")])
        }
        session.ingest(opening)
        #expect(!session.isAnalyzing)
        session.setEnabled(true)
        #expect(session.isAnalyzing)
        session.ingest(opening + " Notify")
        let notes = await session.finish(confirmedText: opening + " Notify Eva.")

        #expect(requests == [
            MeetingAnalysisRequest(newTranscript: opening),
            MeetingAnalysisRequest(transcript: opening, newTranscript: "Notify Eva.", items: [decision]),
        ])
        #expect(notes.state == .ready)
        #expect(notes.markdown == "## Decisions\n- Ship Friday.\n\n## Action items\n- [ ] Notify Eva.")
        #expect(!session.isAnalyzing)
    }

    @MainActor @Test func aLongFinalConfirmationDoesNotSkipEarlyTasksToFitOneRequest() async {
        let text = "Call Eva. " + String(repeating: "We discussed the budget. ", count: 600) + "Invite Jan."
        var analyzed: [String] = []
        let session = MeetingSession(now: { start }) { request in
            #expect(request.newTranscript.count <= MeetingTranscriptWindow.maximumNewCharacters)
            analyzed.append(request.newTranscript)
            return MeetingAnalysis(operations: [])
        }
        session.setEnabled(true)
        let result = await session.finish(confirmedText: text)
        #expect(result.state == .ready)
        #expect(analyzed.joined(separator: " ") == text)
    }

    @MainActor @Test func unreadCountsDistinctVisibleRowsAndDeletedItemsStayDeletedAtStop() async throws {
        let opening = "We need to settle the launch date."
        let session = MeetingSession(now: { start }) { request in
            if request.items.isEmpty {
                return MeetingAnalysis(operations: [
                    .add(kind: .decision, text: "Ship Thursday."),
                    .add(kind: .actionItem, text: "Call Eva."),
                    .add(kind: .openQuestion, text: "Order pizza?"),
                ])
            }
            #expect(request.dismissed == ["Order pizza?"])
            return MeetingAnalysis(operations: [
                .update(id: "D1", text: "Ship Friday."),
                .add(kind: .openQuestion, text: "Order pizza?"),
            ])
        }
        session.setEnabled(true)
        session.ingest(opening)
        try await waitForAnalysis(session)
        #expect(session.unreadCount == 3)
        session.markSeen(id: "A1")
        session.delete(id: "Q1")
        #expect(session.unreadCount == 1)
        session.undoDeletion()
        #expect(!session.canUndoDeletion)
        #expect(session.unreadCount == 2)
        session.delete(id: "Q1")
        let notes = await session.finish(confirmedText: opening + " Actually, Friday.")
        #expect(notes.items.map(\.text) == ["Ship Friday.", "Call Eva."])
        #expect(session.unreadCount == 1)
        #expect(!session.highlightedIDs.contains("Q1"))
        session.markSeen(id: "D1")
        #expect(session.unreadCount == 0)
    }

    @MainActor private func waitForAnalysis(_ session: MeetingSession) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while session.isAnalyzing, ContinuousClock.now < deadline { await Task.yield() }
        try #require(!session.isAnalyzing)
    }

    @MainActor @Test(arguments: [true, false])
    func partialNotesExplainMissingStreamOrFailedAnalysisAndKeepPriorItems(streamLost: Bool) async throws {
        let opening = "We decided to launch on Friday."
        let session = MeetingSession(now: { start }) { request in
            if request.newTranscript == opening {
                return MeetingAnalysis(operations: [.add(kind: .decision, text: "Ship Friday.")])
            }
            guard streamLost else { throw URLError(.timedOut) }
            return MeetingAnalysis(operations: [.add(kind: .actionItem, text: "Ask Eva.")])
        }
        session.setEnabled(true)
        session.ingest(opening)
        try await waitForAnalysis(session)
        let recovery = session.snapshot
        #expect(recovery.state == .partial)
        #expect(recovery.items.map(\.text) == ["Ship Friday."])
        let text = opening + " Ask Eva."
        session.ingest(text)
        let notes = await session.finish(confirmedText: streamLost ? nil : text)
        #expect(notes.state == .partial)
        #expect(notes.error?.isEmpty == false)
        #expect(notes.items.map(\.text) == (streamLost ? ["Ship Friday.", "Ask Eva."] : ["Ship Friday."]))
        #expect(!session.isAnalyzing)
    }

    @MainActor @Test(arguments: [true, false])
    func cancelledFinalizationIgnoresALateReply(cancelCaller: Bool) async throws {
        let (responses, reply) = AsyncStream<Void>.makeStream()
        let session = MeetingSession(now: { start }) { _ in
            for await _ in responses { break }
            return MeetingAnalysis(operations: [.add(kind: .decision, text: "Stale result")])
        }
        session.setEnabled(true)
        let task = Task { await session.finish(confirmedText: "Send invites.") }
        let deadline = ContinuousClock.now + .seconds(2)
        while !session.isAnalyzing, ContinuousClock.now < deadline { await Task.yield() }
        try #require(session.isAnalyzing)
        if cancelCaller { task.cancel() } else { session.cancel() }
        reply.finish()
        let result = await task.value
        #expect(result.state == .partial)
        #expect(result.items.isEmpty)
        #expect(session.insights.isEmpty)
        #expect(!session.isAnalyzing)
    }

    @Test func windowExpiresOldSpeechUntilLunaFoldsItIntoTheDigest() throws {
        var window = MeetingTranscriptWindow()
        var text = "The opening topic was the budget."
        window.ingest(confirmedText: text, now: start)
        let firstResult = window.nextSnapshot(now: start)
        window.commit(try #require(firstResult), digest: "Ignored without expired text.")
        #expect(window.digest.isEmpty)

        let later = start.addingTimeInterval(16 * 60)
        text += " Later we chose Friday."
        window.ingest(confirmedText: text, now: later)
        let secondResult = window.nextSnapshot(now: later)
        let second = try #require(secondResult)
        #expect(second.expiredTranscript == "The opening topic was the budget.")
        #expect(second.transcript.isEmpty)
        #expect(second.newTranscript == "Later we chose Friday.")
        window.commit(second, digest: nil)

        text += " Petr owns quality assurance."
        window.ingest(confirmedText: text, now: later.addingTimeInterval(30))
        let thirdResult = window.nextSnapshot(now: later.addingTimeInterval(30))
        let third = try #require(thirdResult)
        #expect(third.expiredTranscript == "The opening topic was the budget.")
        #expect(third.transcript == "Later we chose Friday.")
        window.commit(third, digest: " The meeting opened with the budget. ")
        #expect(window.digest == "The meeting opened with the budget.")

        text += " Release notes are due Thursday."
        window.ingest(confirmedText: text, now: later.addingTimeInterval(60))
        let fourthResult = window.nextSnapshot(now: later.addingTimeInterval(60))
        let fourth = try #require(fourthResult)
        #expect(fourth.digest == "The meeting opened with the budget.")
        #expect(fourth.expiredTranscript.isEmpty)
        #expect(fourth.transcript == "Later we chose Friday. Petr owns quality assurance.")
    }

    @Test func windowBoundsTranscriptAndNewTextSizes() throws {
        var window = MeetingTranscriptWindow()
        var text = ""
        func append(_ index: Int) {
            let segment = String(repeating: "s\(index) ", count: 1_700) + "end."
            text = text.isEmpty ? segment : text + " " + segment
        }
        for index in 0..<3 {
            append(index)
            window.ingest(confirmedText: text, now: start)
        }
        let overflowResult = window.nextSnapshot(now: start, force: true)
        let overflow = try #require(overflowResult)
        #expect(overflow.newTranscript.count <= MeetingTranscriptWindow.maximumNewCharacters)
        #expect(overflow.newTranscript.hasPrefix("s1 "))
        #expect(overflow.transcript.hasPrefix("s0 ") && !overflow.transcript.contains("s1 "))
        window.commit(overflow, digest: nil)

        for index in 3..<6 {
            append(index)
            window.ingest(confirmedText: text, now: start)
            let result = window.nextSnapshot(now: start, force: true)
            window.commit(try #require(result), digest: nil)
        }
        append(6)
        window.ingest(confirmedText: text, now: start)
        let trimmedResult = window.nextSnapshot(now: start, force: true)
        let trimmed = try #require(trimmedResult)
        #expect(trimmed.transcript.count <= MeetingTranscriptWindow.maximumWindowCharacters)
        #expect(trimmed.transcript.hasPrefix("s2 "))
        #expect(trimmed.expiredTranscript.hasPrefix("s0 ") && trimmed.expiredTranscript.contains("s1 "))
    }

    @Test func ledgerAddsUpdatesAndResolvesItemsByStableID() {
        var ledger = MeetingLedger()
        let added = ledger.apply([
            .add(kind: .decision, text: "Ship  Friday."),
            .add(kind: .actionItem, text: "Prepare release notes."),
            .add(kind: .openQuestion, text: "Who monitors rollout?"),
            .add(kind: .decision, text: "ship FRIDAY."),
            .update(id: "X9", text: "Unknown item."),
            .resolve(id: "Q1", status: .open, note: nil),
        ])
        #expect(added == ["D1", "A1", "Q1"])
        #expect(ledger.items.map(\.text) == ["Ship Friday.", "Prepare release notes.", "Who monitors rollout?"])

        let changed = ledger.apply([
            .update(id: "A1", text: "Marta prepares release notes by Thursday."),
            .resolve(id: "Q1", status: .answered, note: " Petr  monitors it. "),
            .update(id: "D1", text: "Ship Friday."),
        ])
        #expect(changed == ["A1", "Q1"])
        #expect(ledger.items[1].text == "Marta prepares release notes by Thursday.")
        #expect(ledger.items[2] == MeetingInsight(
            id: "Q1", kind: .openQuestion, status: .answered, text: "Who monitors rollout?",
            note: "Petr monitors it."
        ))
        #expect(ledger.items[2].statusCaption == "Answered: Petr monitors it.")
        #expect(ledger.items[0].statusCaption == nil)
    }

    @Test func deletedItemsAreDismissedAndTheirIDsNeverReused() {
        var ledger = MeetingLedger()
        _ = ledger.apply([
            .add(kind: .openQuestion, text: "Order pizza?"),
            .add(kind: .openQuestion, text: "Who hosts the demo?"),
        ])
        ledger.delete(id: "Q1")
        #expect(ledger.dismissed == ["Order pizza?"])

        let changed = ledger.apply([
            .add(kind: .openQuestion, text: "order PIZZA?"),
            .update(id: "Q1", text: "Revived."),
            .update(id: "Q2", text: "order PIZZA?"),
            .add(kind: .openQuestion, text: "Which room?"),
        ])
        #expect(changed == ["Q3"])
        #expect(ledger.items.map(\.id) == ["Q2", "Q3"])

        for index in 0..<45 {
            _ = ledger.apply([.add(kind: .decision, text: "Decision \(index)")])
            ledger.delete(id: "D\(index + 1)")
        }
        #expect(ledger.dismissed.count == MeetingLedger.maximumDismissed)
        #expect(ledger.dismissed.last == "Decision 44")
        let revived = ledger.apply([.add(kind: .openQuestion, text: "Order pizza?")])
        #expect(revived.isEmpty)
    }

    @Test func undoRestoresTheOriginalRowWithoutRevertingLaterChanges() {
        var ledger = MeetingLedger()
        _ = ledger.apply([
            .add(kind: .openQuestion, text: "Who hosts?"),
            .resolve(id: "Q1", status: .answered, note: "Eva"),
            .add(kind: .decision, text: "Ship Thursday."),
            .add(kind: .decision, text: "Order pizza."),
        ])
        ledger.delete(id: "D2")
        ledger.delete(id: "Q1")
        _ = ledger.apply([.update(id: "D1", text: "Ship Friday.")])
        ledger.undoDeletion()
        #expect(ledger.items == [
            MeetingInsight(id: "Q1", kind: .openQuestion, status: .answered, text: "Who hosts?", note: "Eva"),
            MeetingInsight(id: "D1", kind: .decision, text: "Ship Friday."),
        ])
        #expect(ledger.dismissed == ["Order pizza."])
    }

    @Test func requestKeepsOpenItemsAndRecentResolvedOnesWhenMinutesGrowLarge() {
        var ledger = MeetingLedger()
        _ = ledger.apply((1...125).map { MeetingOperation.add(kind: .actionItem, text: "Task \($0)") })
        _ = ledger.apply((1...10).map { MeetingOperation.resolve(id: "A\($0)", status: .done, note: nil) })

        let request = ledger.requestItems
        #expect(request.count == MeetingLedger.maximumRequestItems)
        #expect(request.first?.id == "A6")
        #expect(request.last?.id == "A125")
    }

    @Test func markdownExportShowsStatusesWithOpenItemsFirst() {
        let insights = [
            MeetingInsight(id: "A1", kind: .actionItem, status: .done, text: "Book room.", note: "Booked by Eva"),
            MeetingInsight(id: "D1", kind: .decision, text: "Ship Friday."),
            MeetingInsight(id: "A2", kind: .actionItem, text: "Prepare release notes."),
            MeetingInsight(id: "Q1", kind: .openQuestion, status: .answered, text: "Who monitors?", note: "Petr"),
            MeetingInsight(
                id: "D2", kind: .decision, status: .superseded, text: "Ship Thursday.", note: "Moved to Friday"
            ),
            MeetingInsight(id: "Q2", kind: .openQuestion, text: "Budget?"),
        ]

        #expect(MeetingInsightsMarkdown.render(insights) == """
        ## Decisions
        - Ship Friday.
        - ~~Ship Thursday.~~ — Superseded: Moved to Friday

        ## Action items
        - [ ] Prepare release notes.
        - [x] Book room. — Booked by Eva

        ## Open questions
        - Budget?
        - Who monitors? — **Answered**: Petr
        """)
        #expect(MeetingInsightsMarkdown.render([]).isEmpty)
    }

    private func transcript(sessionID: UUID = UUID(), lifetime: TimeInterval = 72 * 3600) throws -> Transcript {
        let data = Data("""
        {"id":"\(UUID())","session_id":"\(sessionID)","markdown":"Full transcript",
         "created_at":\(start.timeIntervalSinceReferenceDate),
         "expires_at":\(start.addingTimeInterval(lifetime).timeIntervalSinceReferenceDate)}
        """.utf8)
        return try JSONDecoder().decode(Transcript.self, from: data)
    }

    @MainActor @Test func notesSurviveRestartByTranscriptAndInterruptedFinishingBecomesPartial() throws {
        let suite = "meeting-notes-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try transcript()
        let second = try transcript(sessionID: first.sessionID)
        let ready = MeetingNotes(items: [
            MeetingInsight(id: "A1", kind: .actionItem, status: .done, text: "Invite Eva.", note: "Sent")
        ], state: .ready, error: nil)
        let finishing = MeetingNotes(items: [
            MeetingInsight(id: "D1", kind: .decision, text: "Ship Friday.")
        ], state: .finishing, error: nil)
        let store = MeetingNotesStore(defaults: defaults, now: { start })
        store.save(ready, for: first)
        #expect(store.notes(for: second) == nil)
        store.save(finishing, for: second)
        #expect(store.notes(for: second) == finishing)

        let restored = MeetingNotesStore(defaults: defaults, now: { start })
        #expect(restored.notes(for: first) == ready)
        let interrupted = try #require(restored.notes(for: second))
        #expect(interrupted.state == .partial)
        #expect(interrupted.items == finishing.items)
        #expect(interrupted.error?.isEmpty == false)
        restored.remove(id: first.id)
        let afterDeletion = MeetingNotesStore(defaults: defaults, now: { start })
        #expect(afterDeletion.notes(for: first) == nil)
        #expect(afterDeletion.notes(for: second) == interrupted)
        afterDeletion.removeAll()
        #expect(MeetingNotesStore(defaults: defaults, now: { start }).notes(for: second) == nil)
    }

    @MainActor @Test(arguments: [0.0, -3600.0])
    func notesExpireWithTheirTranscriptOrAfter48HoursEvenWhenUpdatedLater(clockOffset: TimeInterval) throws {
        let suite = "meeting-expiry-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let savedAt = start.addingTimeInterval(clockOffset)
        var time = savedAt
        let store = MeetingNotesStore(defaults: defaults, now: { time })
        let short = try transcript(lifetime: 60)
        let long = try transcript()
        let notes = MeetingNotes(items: [], state: .ready, error: nil)
        store.save(notes, for: short)
        store.save(notes, for: long)
        time = start.addingTimeInterval(60)
        #expect(store.notes(for: short) == nil)
        #expect(store.notes(for: long) == notes)
        time = savedAt.addingTimeInterval(48 * 3600 - 1)
        store.save(notes, for: long)
        #expect(store.notes(for: long) == notes)
        time += 1
        let restarted = MeetingNotesStore(defaults: defaults, now: { time })
        #expect(restarted.notes(for: long) == nil)
        restarted.save(notes, for: short)
        let earlierClock = MeetingNotesStore(defaults: defaults, now: { start })
        #expect(earlierClock.notes(for: long) == nil)
        #expect(earlierClock.notes(for: short) == nil)
    }

    @MainActor @Test func expiryNotifiesHistoryAndPurgesNotesEvenWhileIdle() async throws {
        let suite = "meeting-idle-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let record = try transcript(lifetime: 0.05)
        var time = start
        let store = MeetingNotesStore(defaults: defaults, now: { time })
        store.save(MeetingNotes(items: [], state: .ready, error: nil), for: record)
        var changed = false
        let observation = store.objectWillChange.sink { changed = true }
        defer { observation.cancel() }
        time += 1
        let deadline = ContinuousClock.now + .seconds(2)
        while !changed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(changed)
        #expect(MeetingNotesStore(defaults: defaults, now: { start }).notes(for: record) == nil)
    }
}
