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
}
