import AppKit
import SwiftUI
import Testing
@testable import VoicePromptMac

@MainActor
struct TranscriptionOverlayTests {
    @Test func recordingsStartMinimizedAndRememberExpansionUntilTheNextRecording() {
        let presentation = TranscriptionOverlayPresentation()
        presentation.update(captureState: .starting, hasError: false)
        #expect(presentation.isMinimized)
        presentation.update(captureState: .listening, hasError: false)
        #expect(presentation.isMinimized)
        presentation.setMinimized(false)
        presentation.update(captureState: .listening, hasError: false)
        #expect(!presentation.isMinimized)
        presentation.update(captureState: .stopping, hasError: false)
        #expect(presentation.isMinimized)
        presentation.update(captureState: .idle, hasError: false)
        #expect(presentation.isMinimized)
        presentation.update(captureState: .listening, hasError: false)
        #expect(presentation.isMinimized)
    }

    @Test func unrelatedErrorsDoNotExpandOrPreventCollapsingTheCurrentRecording() {
        let presentation = TranscriptionOverlayPresentation()
        presentation.update(captureState: .listening, hasError: false)
        presentation.update(captureState: .listening, hasError: true)
        #expect(presentation.isMinimized)
        presentation.setMinimized(false)
        #expect(!presentation.isMinimized)
        presentation.setMinimized(true)
        #expect(presentation.isMinimized)
    }

    @Test func hidingAppliesToTheWholeRecordingIncludingProcessingButNotTheNextStart() {
        let presentation = TranscriptionOverlayPresentation()
        presentation.update(captureState: .listening, hasError: false)
        presentation.setHidden(true)
        #expect(presentation.isHidden)
        #expect(presentation.isMinimized)

        presentation.setHidden(false)
        #expect(!presentation.isHidden)
        #expect(presentation.isMinimized)

        presentation.setHidden(true)
        presentation.update(captureState: .listening, hasError: true)
        #expect(presentation.isHidden)
        presentation.update(captureState: .stopping, hasError: false)
        #expect(presentation.isHidden)
        presentation.update(captureState: .idle, hasError: false)
        #expect(presentation.isHidden)
        presentation.update(captureState: .idle, hasError: true)
        #expect(presentation.isHidden)
        presentation.update(captureState: .starting, hasError: false)
        #expect(!presentation.isHidden)
    }

    @Test func resizingPreservesTopCenterAndRestoresOriginalSize() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let original = NSRect(origin: NSPoint(x: 505, y: 720), size: TranscriptionOverlayLayout.expandedSize)
        let minimized = TranscriptionOverlayLayout.frame(
            resizing: original, to: TranscriptionOverlayLayout.minimizedSize, within: screen
        )
        #expect(minimized.size == NSSize(width: 440, height: 60))
        #expect(minimized.midX == original.midX)
        #expect(minimized.maxY == original.maxY)
        #expect(TranscriptionOverlayLayout.frame(
            resizing: minimized, to: TranscriptionOverlayLayout.expandedSize, within: screen
        ) == original)
    }

    @Test func technicalDetailsOpenOnlyOnRequestAndDoNotCarryOverToAnotherRecording() {
        let presentation = TranscriptionOverlayPresentation()
        presentation.update(captureState: .idle, hasError: true)
        let summary = TranscriptionOverlayLayout.size(isMinimized: presentation.isMinimized, hasError: true)
        presentation.setMinimized(false)
        let details = TranscriptionOverlayLayout.size(isMinimized: presentation.isMinimized, hasError: true)
        #expect(details.height > summary.height)
        #expect(details.width == summary.width)
        presentation.update(captureState: .starting, hasError: false)
        #expect(presentation.isMinimized)
    }

    @Test func switchingLiveAndMeetingModesKeepsTheCompactHUDInPlace() {
        let screen = NSRect(x: -1440, y: 24, width: 1440, height: 876)
        let pill = NSRect(x: -440, y: 840, width: 440, height: 60)
        for live in [true, false] {
            for meeting in [true, false] {
                let size = TranscriptionOverlayLayout.size(
                    isMinimized: true, hasError: false, isLive: live, meetingHelperEnabled: meeting,
                    preferredExpandedSize: NSSize(width: 800, height: 700)
                )
                #expect(TranscriptionOverlayLayout.frame(resizing: pill, to: size, within: screen) == pill)
            }
        }
        #expect(TranscriptionOverlayLayout.size(isMinimized: false, hasError: false, isLive: true)
            == TranscriptionOverlayLayout.liveExpandedSize)
        #expect(TranscriptionOverlayLayout.size(
            isMinimized: false, hasError: false, isLive: true, meetingHelperEnabled: true
        ) == TranscriptionOverlayLayout.meetingExpandedSize)
        #expect(TranscriptionOverlayLayout.size(
            isMinimized: false, hasError: false, isLive: false, meetingHelperEnabled: true
        ) == TranscriptionOverlayLayout.meetingExpandedSize)
    }

    @Test func refineHoverTextNamesLunaAndWhatStopWillDo() {
        let on = TranscriptionOverlay.refineHelp(isOn: true)
        let off = TranscriptionOverlay.refineHelp(isOn: false)
        #expect(on.hasPrefix("Refine with Luna is on."))
        #expect(off.hasPrefix("Refine with Luna is off."))
        // Help tags stay short enough to read at a glance.
        #expect(on.count <= 75 && off.count <= 75)
    }

    @Test func expandedSizeHonorsTheUserPreferenceWithoutChangingCompactOrErrorSizes() {
        let preferred = NSSize(width: 800, height: 700)
        for live in [false, true] {
            for meeting in [false, true] {
                #expect(TranscriptionOverlayLayout.size(
                    isMinimized: false, hasError: false, isLive: live,
                    meetingHelperEnabled: meeting, preferredExpandedSize: preferred
                ) == preferred)
                for minimized in [false, true] {
                    #expect(TranscriptionOverlayLayout.size(
                        isMinimized: minimized, hasError: true, isLive: live,
                        meetingHelperEnabled: meeting, preferredExpandedSize: preferred
                    ) == TranscriptionOverlayLayout.size(isMinimized: minimized, hasError: true))
                }
                #expect(TranscriptionOverlayLayout.size(
                    isMinimized: true, hasError: false, isLive: live,
                    meetingHelperEnabled: meeting, preferredExpandedSize: preferred
                ) == TranscriptionOverlayLayout.size(
                    isMinimized: true, hasError: false, isLive: live, meetingHelperEnabled: meeting
                ))
            }
        }
        #expect(TranscriptionOverlayLayout.size(
            isMinimized: false, hasError: false, isLive: true, meetingHelperEnabled: true,
            preferredExpandedSize: NSSize(width: 200, height: 100)
        ) == TranscriptionOverlayLayout.meetingExpandedSize)
    }

    @Test func oversizedExpandedHUDIsConstrainedToTheCurrentDisplay() {
        let screen = NSRect(x: -1024, y: 24, width: 1024, height: 744)
        let frame = TranscriptionOverlayLayout.frame(
            resizing: NSRect(x: -800, y: 600, width: 300, height: 60),
            to: NSSize(width: 1600, height: 1000), within: screen
        )
        #expect(frame == screen)
    }

    @Test func meetingHelperHoverTextExplainsAvailabilityAndPurpose() {
        let before = TranscriptionOverlay.meetingHelperHelp(isOn: false, isLiveAvailable: true)
        #expect(before.contains("manually instead of pasting"))
        let waiting = TranscriptionOverlay.meetingHelperHelp(isOn: true, isLiveAvailable: false)
        let active = TranscriptionOverlay.meetingHelperHelp(isOn: true, isLiveAvailable: true)
        #expect(waiting.contains("live transcription"))
        #expect(waiting.contains("paused"))
        #expect(active.contains("decisions, actions, and open questions"))
    }

    @Test func liveCaptionKeepsTheLatestWholeWordsWithinItsLimit() {
        #expect(TranscriptionOverlayLayout.liveCaption("", limit: 10) == "")
        #expect(TranscriptionOverlayLayout.liveCaption("short text", limit: 10) == "short text")
        // A word that starts exactly at the cut is kept; a word cut in half is dropped.
        #expect(TranscriptionOverlayLayout.liveCaption("alpha beta gamma delta", limit: 12) == "…gamma delta")
        #expect(TranscriptionOverlayLayout.liveCaption("alpha beta gamma delta", limit: 10) == "…delta")
        #expect(TranscriptionOverlayLayout.liveCaption("alpha beta gamma", limit: 7) == "…gamma")
        // A single long word is shown truncated rather than dropped.
        #expect(TranscriptionOverlayLayout.liveCaption("supercalifragilistic", limit: 8) == "…ilistic")

        let text = "Dobrý den, tohle je živý přepis a velmi dlouhá věta"
        for limit in 1..<text.count {
            let caption = TranscriptionOverlayLayout.liveCaption(text, limit: limit)
            #expect(caption.count <= limit)
            #expect(caption.hasPrefix("…"))
            let shown = caption.dropFirst()
            #expect(text.hasSuffix(shown))
            #expect(shown.first?.isWhitespace != true)
            let start = text.index(text.endIndex, offsetBy: -shown.count)
            if start > text.startIndex, !text[text.index(before: start)].isWhitespace {
                #expect(!shown.contains { $0.isWhitespace })
            }
        }
    }

    @Test func errorExpansionPreservesTopCenterAndRestoresTheOriginalSize() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let original = NSRect(origin: NSPoint(x: 505, y: 720), size: TranscriptionOverlayLayout.expandedSize)
        let expanded = TranscriptionOverlayLayout.frame(
            resizing: original, to: TranscriptionOverlayLayout.errorSize, within: screen
        )
        #expect(expanded.midX == original.midX)
        #expect(expanded.maxY == original.maxY)
        #expect(expanded.size == TranscriptionOverlayLayout.errorSize)
        #expect(TranscriptionOverlayLayout.frame(
            resizing: expanded, to: TranscriptionOverlayLayout.expandedSize, within: screen
        ) == original)
    }

    @Test func expandingAtDisplayEdgesStaysOnScreen() {
        // A display to the left of the primary screen also has negative coordinates.
        let screen = NSRect(x: -1440, y: 24, width: 1440, height: 876)
        let minimizedSize = TranscriptionOverlayLayout.minimizedSize
        for origin in [
            NSPoint(x: screen.minX, y: screen.minY),
            NSPoint(x: screen.maxX - minimizedSize.width, y: screen.minY),
            NSPoint(x: screen.minX, y: screen.maxY - minimizedSize.height),
            NSPoint(x: screen.maxX - minimizedSize.width, y: screen.maxY - minimizedSize.height),
        ] {
            for size in [TranscriptionOverlayLayout.expandedSize, TranscriptionOverlayLayout.errorSize] {
                let frame = TranscriptionOverlayLayout.frame(
                    resizing: NSRect(origin: origin, size: minimizedSize),
                    to: size,
                    within: screen
                )
                #expect(screen.contains(frame))
            }
        }
    }

    @Test func readingEarlierWordsSurvivesUpdatesAndReturningToTheEndResumesFollowing() async throws {
        let words = String(repeating: "This is a confirmed sentence. ", count: 100)
        let host = NSHostingView(rootView: LiveTranscript(text: words).frame(width: 320, height: 100))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = host
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let scroll = try #require(scrollView(in: host))
        let document = try #require(scroll.documentView)
        #expect(scroll.contentView.bounds.maxY >= document.bounds.maxY - 1)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 60))
        try await Task.sleep(for: .milliseconds(100))
        let position = scroll.contentView.bounds.minY
        #expect(position < document.bounds.maxY - scroll.contentSize.height)
        host.rootView = LiveTranscript(text: words + words).frame(width: 320, height: 100)
        try await Task.sleep(for: .milliseconds(100))
        #expect(scroll.contentView.bounds.minY == position)
        document.scrollToVisible(NSRect(x: 0, y: document.bounds.maxY - 1, width: 1, height: 1))
        try await Task.sleep(for: .milliseconds(100))
        host.rootView = LiveTranscript(text: words + words + words).frame(width: 320, height: 100)
        try await Task.sleep(for: .milliseconds(100))
        #expect(scroll.contentView.bounds.maxY >= document.bounds.maxY - 1)
    }

    @Test func longRecoveryErrorsAreScrollableAndExposeTheCompletePath() throws {
        let path = "/Users/Recording User/Library/Application Support/VoicePrompt/QuickRecordings/\(UUID()).m4a"
        let message = String(repeating: "The server could not save the transcript. ", count: 40)
            + "\nAudio saved at: \(path)"
        let hostingView = NSHostingView(rootView:
            TranscriptionOverlay.TranscriptionErrorDetails(message: message).frame(width: 314, height: 116)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 314, height: 116),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        #expect(hostingView.fittingSize == NSSize(width: 314, height: 116))

        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        let scroll = try #require(scrollView(in: hostingView))
        let document = try #require(scroll.documentView)
        #expect(document.frame.height > scroll.contentSize.height)
        document.scrollToVisible(NSRect(
            x: 0, y: document.bounds.maxY - 1, width: 1, height: 1
        ))
        #expect(scroll.contentView.bounds.maxY >= document.bounds.maxY - 1)

        hostingView.layoutSubtreeIfNeeded()
        let bitmap = try #require(hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds))
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        Attachment.record(data, named: "recovery-error-scrolled-to-complete-path.png")
    }

    @Test func waveformFitsTheCompactDragHandleAndRespondsToAudio() {
        #expect(CGFloat(SoundWaveform.barCount) * SoundWaveform.barWidth
            + CGFloat(SoundWaveform.barCount - 1) * SoundWaveform.barSpacing <= 28)
        for time in stride(from: 0.0, through: 2.0, by: 1.0 / 30) {
            for index in 0..<SoundWaveform.barCount {
                let quiet = SoundWaveform.height(for: index, level: 0.04, time: time, reduceMotion: false)
                let loud = SoundWaveform.height(for: index, level: 1, time: time, reduceMotion: false)
                #expect((3...5).contains(quiet))
                #expect((3...26).contains(loud))
                #expect(loud > quiet)
            }
        }
        let centerHeights = stride(from: 0.0, through: 1.0, by: 1.0 / 30).map {
            SoundWaveform.height(for: SoundWaveform.barCount / 2, level: 1, time: $0, reduceMotion: false)
        }
        #expect(centerHeights.max()! - centerHeights.min()! > 10)
    }

    @Test func reducedMotionRemovesTheDecorativeWaveButRetainsAudioFeedback() {
        for index in 0..<SoundWaveform.barCount {
            let first = SoundWaveform.height(for: index, level: 0.5, time: 0, reduceMotion: true)
            let later = SoundWaveform.height(for: index, level: 0.5, time: 20, reduceMotion: true)
            #expect(first == later)
            #expect(first > SoundWaveform.height(for: index, level: 0.04, time: 0, reduceMotion: true))
        }
    }
}
