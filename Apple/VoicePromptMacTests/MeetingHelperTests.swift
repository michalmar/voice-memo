import Foundation
import Testing
import VoicePromptKit
@testable import VoicePromptMac

struct MeetingHelperTests {
    @Test func meetingHelperDefaultsOffAndPersistsOn() throws {
        let suite = "meeting-helper-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(!QuickTranscriptionDefaults.shouldUseMeetingHelper(in: defaults))
        defaults.set(true, forKey: QuickTranscriptionDefaults.meetingHelper)
        #expect(QuickTranscriptionDefaults.shouldUseMeetingHelper(in: defaults))
    }

    @Test func chunkerUsesSentenceBoundariesAndOverlappingContext() throws {
        var chunker = MeetingAnalysisChunker()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        let firstText = "We reviewed the launch plan and decided to ship Friday."
        let firstResult = chunker.nextChunk(confirmedText: firstText, now: start)
        let first = try #require(firstResult)
        #expect(first.context.isEmpty)
        #expect(first.text == firstText)

        let secondText = firstText + " Marta will prepare release notes before Thursday."
        #expect(chunker.nextChunk(
            confirmedText: secondText, now: start.addingTimeInterval(4)
        ) == nil)
        let secondResult = chunker.nextChunk(
            confirmedText: secondText, now: start.addingTimeInterval(5)
        )
        let second = try #require(secondResult)
        #expect(second.context == firstText)
        #expect(second.text == "Marta will prepare release notes before Thursday.")
    }

    @Test func chunkerFlushesUnpunctuatedTextAfterFifteenSecondsAndBoundsOverlap() throws {
        var chunker = MeetingAnalysisChunker()
        let start = Date(timeIntervalSinceReferenceDate: 2_000)
        let prefix = String(repeating: "context ", count: 80) + "Decision one."
        let firstResult = chunker.nextChunk(confirmedText: prefix, now: start)
        _ = try #require(firstResult)
        let full = prefix + " this remains a long unpunctuated follow up"

        #expect(chunker.nextChunk(confirmedText: full, now: start) == nil)
        #expect(chunker.nextChunk(
            confirmedText: full, now: start.addingTimeInterval(14)
        ) == nil)
        let chunkResult = chunker.nextChunk(
            confirmedText: full, now: start.addingTimeInterval(15)
        )
        let chunk = try #require(chunkResult)
        #expect(chunk.text == "this remains a long unpunctuated follow up")
        #expect(chunk.context.count <= MeetingAnalysisChunker.overlapLimit)
        #expect(prefix.hasSuffix(chunk.context))
    }

    @Test func forceFlushesShortTailWhenRecordingStops() throws {
        var chunker = MeetingAnalysisChunker()
        let text = "Short tail"
        #expect(chunker.nextChunk(confirmedText: text, now: Date()) == nil)
        let chunkResult = chunker.nextChunk(confirmedText: text, force: true)
        let chunk = try #require(chunkResult)
        #expect(chunk.text == text)
    }

    @Test func markdownExportGroupsKindsAndOmitsEmptySections() {
        let insights = [
            MeetingInsight(kind: .actionItem, text: "Prepare release notes."),
            MeetingInsight(kind: .decision, text: "Ship Friday."),
            MeetingInsight(kind: .actionItem, text: "Monitor the rollout."),
        ]

        #expect(MeetingInsightsMarkdown.render(insights) == """
        ## Decisions
        - Ship Friday.

        ## Action items
        - Prepare release notes.
        - Monitor the rollout.
        """)
        #expect(MeetingInsightsMarkdown.render([]).isEmpty)
    }
}
