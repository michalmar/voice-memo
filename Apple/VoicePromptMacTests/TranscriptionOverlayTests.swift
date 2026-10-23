import AppKit
import SwiftUI
import Testing
@testable import VoicePromptMac

@MainActor
struct TranscriptionOverlayTests {
    @Test func recordingsStartMinimizedAndRememberExpansionUntilTheNextRecording() {
        let presentation = TranscriptionOverlayPresentation()
        presentation.update(captureState: .starting, hasError: false)
        #expect(!presentation.isMinimized)
        presentation.update(captureState: .listening, hasError: false)
        #expect(presentation.isMinimized)
        presentation.setMinimized(false)
        presentation.update(captureState: .listening, hasError: false)
        #expect(!presentation.isMinimized)
        presentation.setMinimized(true)
        #expect(presentation.isMinimized)
        presentation.update(captureState: .idle, hasError: false)
        #expect(!presentation.isMinimized)
        presentation.update(captureState: .listening, hasError: false)
        #expect(presentation.isMinimized)
    }

    @Test func errorsAndProcessingCannotBeHiddenByMinimizing() {
        let presentation = TranscriptionOverlayPresentation()
        presentation.update(captureState: .listening, hasError: false)
        presentation.update(captureState: .listening, hasError: true)
        #expect(!presentation.isMinimized)
        presentation.setMinimized(true)
        #expect(!presentation.isMinimized)
        presentation.update(captureState: .idle, hasError: false)
        presentation.setMinimized(true)
        #expect(!presentation.isMinimized)
    }

    @Test func recordingsCanHideToTheMenuBarAndErrorsRestoreTheHUD() {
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
        #expect(!presentation.isHidden)
        #expect(!presentation.isMinimized)

        presentation.update(captureState: .idle, hasError: false)
        presentation.setHidden(true)
        #expect(!presentation.isHidden)
    }

    @Test func resizingPreservesTopCenterAndRestoresOriginalSize() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let original = NSRect(origin: NSPoint(x: 505, y: 720), size: TranscriptionOverlayLayout.expandedSize)
        let minimized = TranscriptionOverlayLayout.frame(
            resizing: original, to: TranscriptionOverlayLayout.minimizedSize, within: screen
        )
        #expect(minimized.size == NSSize(width: 300, height: 60))
        #expect(minimized.midX == original.midX)
        #expect(minimized.maxY == original.maxY)
        #expect(TranscriptionOverlayLayout.frame(
            resizing: minimized, to: TranscriptionOverlayLayout.expandedSize, within: screen
        ) == original)
    }

    @Test func errorsUseABoundedExpandedSizeEvenWhenPreviouslyMinimized() {
        for minimized in [true, false] {
            #expect(TranscriptionOverlayLayout.size(isMinimized: minimized, hasError: true)
                == TranscriptionOverlayLayout.errorSize)
        }
        #expect(TranscriptionOverlayLayout.size(isMinimized: true, hasError: false)
            == TranscriptionOverlayLayout.minimizedSize)
        #expect(TranscriptionOverlayLayout.size(isMinimized: false, hasError: false)
            == TranscriptionOverlayLayout.expandedSize)
    }

    @Test func liveTranscriptionWidensTheHUDButErrorsTakePrecedence() {
        #expect(TranscriptionOverlayLayout.size(isMinimized: true, hasError: false, isLive: true)
            == TranscriptionOverlayLayout.liveMinimizedSize)
        #expect(TranscriptionOverlayLayout.size(isMinimized: false, hasError: false, isLive: true)
            == TranscriptionOverlayLayout.liveExpandedSize)
        for minimized in [true, false] {
            #expect(TranscriptionOverlayLayout.size(isMinimized: minimized, hasError: true, isLive: true)
                == TranscriptionOverlayLayout.errorSize)
        }
        #expect(TranscriptionOverlayLayout.liveMinimizedSize.height == TranscriptionOverlayLayout.minimizedSize.height)
        #expect(TranscriptionOverlayLayout.size(
            isMinimized: false, hasError: false, isLive: true, meetingHelperEnabled: true
        ) == TranscriptionOverlayLayout.meetingExpandedSize)
        #expect(TranscriptionOverlayLayout.size(
            isMinimized: true, hasError: false, isLive: false, meetingHelperEnabled: true
        ) == TranscriptionOverlayLayout.meetingMinimizedSize)

        let screen = NSRect(x: -1440, y: 24, width: 1440, height: 876)
        let minimizedSize = TranscriptionOverlayLayout.minimizedSize
        let pill = NSRect(
            origin: NSPoint(x: screen.maxX - minimizedSize.width, y: screen.maxY - minimizedSize.height),
            size: minimizedSize
        )
        for size in [TranscriptionOverlayLayout.liveMinimizedSize, TranscriptionOverlayLayout.liveExpandedSize] {
            #expect(screen.contains(TranscriptionOverlayLayout.frame(resizing: pill, to: size, within: screen)))
        }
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
                    ) == TranscriptionOverlayLayout.errorSize)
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
        #expect(TranscriptionOverlay.meetingHelperHelp(isOn: false, isLiveAvailable: true)
            == "Meeting helper is off.")
        let waiting = TranscriptionOverlay.meetingHelperHelp(isOn: true, isLiveAvailable: false)
        let active = TranscriptionOverlay.meetingHelperHelp(isOn: true, isLiveAvailable: true)
        #expect(waiting.contains("live transcription"))
        #expect(active.contains("decisions, actions, and open questions"))
    }

    @Test func hudShowsHoverTextWhileTheMenuBarAppIsInactive() throws {
        // The test host launches the app, which creates the HUD panel.
        let panel = try #require(NSApp.windows.first { $0.frameAutosaveName == "quick-transcription-overlay" })
        #expect(panel.allowsToolTipsWhenApplicationIsInactive)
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
        #expect(expanded.size == NSSize(width: 366, height: 220))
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

    @Test func waveformUsesMoreThinnerBarsWithBoundedAudioResponsiveHeights() {
        #expect(SoundWaveform.barCount == 17)
        #expect(SoundWaveform.barWidth == 2)
        #expect(CGFloat(SoundWaveform.barCount) * SoundWaveform.barWidth
            + CGFloat(SoundWaveform.barCount - 1) * SoundWaveform.barSpacing <= 70)
        for time in stride(from: 0.0, through: 2.0, by: 1.0 / 30) {
            for index in 0..<SoundWaveform.barCount {
                let quiet = SoundWaveform.height(for: index, level: 0.04, time: time, reduceMotion: false)
                let loud = SoundWaveform.height(for: index, level: 1, time: time, reduceMotion: false)
                #expect((3...5).contains(quiet))
                #expect((3...34).contains(loud))
                #expect(loud > quiet)
            }
        }
        let centerHeights = stride(from: 0.0, through: 1.0, by: 1.0 / 30).map {
            SoundWaveform.height(for: 8, level: 1, time: $0, reduceMotion: false)
        }
        #expect(centerHeights.max()! - centerHeights.min()! > 15)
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
