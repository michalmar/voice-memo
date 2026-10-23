import AppKit
import Combine
import SwiftUI
import VoicePromptKit

@MainActor
final class TranscriptionOverlayPresentation: ObservableObject {
    @Published private(set) var isMinimized = false
    @Published private(set) var isHidden = false
    private var captureState = TranscriptionController.CaptureState.idle
    private var hasError = false

    func update(captureState: TranscriptionController.CaptureState, hasError: Bool) {
        if captureState != .listening || hasError {
            isMinimized = false
            isHidden = false
        } else if self.captureState != .listening {
            isMinimized = true
            isHidden = false
        }
        self.captureState = captureState
        self.hasError = hasError
    }

    func setMinimized(_ minimized: Bool) {
        guard captureState == .listening, !hasError else { return }
        isMinimized = minimized
    }

    func setHidden(_ hidden: Bool) {
        guard captureState == .listening, !hasError else { return }
        if hidden {
            isMinimized = true
        }
        isHidden = hidden
    }
}

enum TranscriptionOverlayLayout {
    static let expandedSize = NSSize(width: 430, height: 92)
    /// Fits the waveform, feature switches, and Stop.
    static let minimizedSize = NSSize(width: 300, height: 60)
    static let errorSize = NSSize(width: 366, height: 220)
    /// Live transcription widens the pill for a one-line caption and adds a transcript area when expanded.
    static let liveMinimizedSize = NSSize(width: 520, height: 60)
    static let liveExpandedSize = NSSize(width: 520, height: 188)
    static let meetingMinimizedSize = NSSize(width: 350, height: 60)
    static let meetingExpandedSize = NSSize(width: 520, height: 390)

    static func size(
        isMinimized: Bool,
        hasError: Bool,
        isLive: Bool = false,
        meetingHelperEnabled: Bool = false,
        preferredExpandedSize: NSSize? = nil
    ) -> NSSize {
        if hasError { return errorSize }
        let minimum = minimumSize(
            isMinimized: isMinimized, isLive: isLive, meetingHelperEnabled: meetingHelperEnabled
        )
        guard !isMinimized, let preferredExpandedSize else { return minimum }
        return NSSize(
            width: max(minimum.width, preferredExpandedSize.width),
            height: max(minimum.height, preferredExpandedSize.height)
        )
    }

    private static func minimumSize(
        isMinimized: Bool, isLive: Bool, meetingHelperEnabled: Bool
    ) -> NSSize {
        if meetingHelperEnabled {
            if isMinimized { return isLive ? liveMinimizedSize : meetingMinimizedSize }
            if isLive { return meetingExpandedSize }
        }
        if isLive {
            return isMinimized ? liveMinimizedSize : liveExpandedSize
        }
        return isMinimized ? minimizedSize : expandedSize
    }

    /// Bounds the text SwiftUI lays out on every update to `limit` characters, keeping the most recent
    /// whole words after a leading ellipsis.
    static func liveCaption(_ text: String, limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        let start = text.index(text.endIndex, offsetBy: -(limit - 1))
        let tail = text[start...]
        let words = text[text.index(before: start)].isWhitespace
            ? tail.drop { $0.isWhitespace }
            : tail.drop { !$0.isWhitespace }.drop { $0.isWhitespace }
        return "…" + (words.isEmpty ? tail : words)
    }

    static func frame(resizing frame: NSRect, to size: NSSize, within screen: NSRect) -> NSRect {
        let size = NSSize(width: min(size.width, screen.width), height: min(size.height, screen.height))
        return NSRect(
            x: min(max(frame.midX - size.width / 2, screen.minX), screen.maxX - size.width),
            y: min(max(frame.maxY - size.height, screen.minY), screen.maxY - size.height),
            width: size.width,
            height: size.height
        )
    }
}

@MainActor
final class TranscriptionOverlayController {
    private let panel: TranscriptionPanel
    private let controller: TranscriptionController
    private let presentation: TranscriptionOverlayPresentation
    private var sizeSubscription: AnyCancellable?
    private var visibilitySubscription: AnyCancellable?
    private var preferredExpandedSize: NSSize?

    init(
        controller: TranscriptionController,
        shortcut: GlobalShortcutManager,
        presentation: TranscriptionOverlayPresentation
    ) {
        self.controller = controller
        self.presentation = presentation
        panel = TranscriptionPanel(
            contentRect: NSRect(origin: .zero, size: TranscriptionOverlayLayout.expandedSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.onHandleResizeEnded = { [weak self] in
            self?.rememberExpandedSize()
        }
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        // The menu-bar app is usually inactive while the HUD is visible, which would suppress hover text.
        panel.allowsToolTipsWhenApplicationIsInactive = true
        panel.isMovable = true
        panel.isMovableByWindowBackground = true
        panel.setFrameAutosaveName("quick-transcription-overlay")
        let hostingView = NSHostingView(
            rootView: TranscriptionOverlay(
                controller: controller, shortcut: shortcut, presentation: presentation
            )
        )
        hostingView.sizingOptions = []
        panel.contentView = hostingView
        sizeSubscription = presentation.$isMinimized
            .removeDuplicates()
            // Resizing lays out SwiftUI synchronously; wait until @Published stores the new state.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.resize(minimized: self.presentation.isMinimized)
            }
        visibilitySubscription = presentation.$isHidden.dropFirst().removeDuplicates().sink { [weak self] hidden in
            // @Published emits before isHidden stores the new value.
            self?.updateVisibility(isHidden: hidden)
        }
    }

    func update() {
        presentation.update(captureState: controller.captureState, hasError: controller.lastError != nil)
        updateVisibility(isHidden: presentation.isHidden)
    }

    private func updateVisibility(isHidden: Bool) {
        guard controller.isVisible, !isHidden else {
            panel.orderOut(nil)
            return
        }
        if !panel.isVisible {
            if !panel.setFrameUsingName("quick-transcription-overlay") {
                position()
            }
        }
        resize(minimized: presentation.isMinimized)
        panel.orderFrontRegardless()
    }

    private func resize(minimized: Bool) {
        guard !panel.inLiveResize, !panel.isResizingWithHandle else { return }
        guard let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let minimum = TranscriptionOverlayLayout.size(
            isMinimized: minimized,
            hasError: controller.lastError != nil,
            isLive: controller.showsLiveText,
            meetingHelperEnabled: controller.meetingHelperEnabled
        )
        let isResizable = !minimized && controller.lastError == nil
        panel.minimumResizeSize = NSSize(
            width: min(minimum.width, screen.visibleFrame.width),
            height: min(minimum.height, screen.visibleFrame.height)
        )
        panel.allowsUserResize = isResizable
        let size = TranscriptionOverlayLayout.size(
            isMinimized: minimized,
            hasError: controller.lastError != nil,
            isLive: controller.showsLiveText,
            meetingHelperEnabled: controller.meetingHelperEnabled,
            preferredExpandedSize: preferredExpandedSize
        )
        let frame = TranscriptionOverlayLayout.frame(
            resizing: panel.frame, to: size, within: screen.visibleFrame
        )
        guard frame != panel.frame else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            panel.setFrame(frame, display: true, animate: panel.isVisible && context.duration > 0)
        }
    }

    private func rememberExpandedSize() {
        guard panel.allowsUserResize else { return }
        preferredExpandedSize = panel.frame.size
        resize(minimized: presentation.isMinimized)
    }

    private func position() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = panel.frame
        panel.setFrameOrigin(NSPoint(
            x: screen.visibleFrame.midX - frame.width / 2,
            y: screen.visibleFrame.maxY - frame.height - 56
        ))
    }
}

final class TranscriptionPanel: NSPanel {
    var allowsUserResize = false
    // NSHostingView can overwrite NSWindow.minSize during layout.
    var minimumResizeSize = NSSize.zero
    var isResizingWithHandle = false
    var onHandleResizeEnded: (() -> Void)?

    override var canBecomeKey: Bool { true }
}

struct TranscriptionOverlay: View {
    @ObservedObject var controller: TranscriptionController
    @ObservedObject var shortcut: GlobalShortcutManager
    @ObservedObject var presentation: TranscriptionOverlayPresentation
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(QuickTranscriptionDefaults.refine) private var refine = true

    private var isMinimized: Bool {
        presentation.isMinimized && controller.lastError == nil
    }

    private var size: NSSize {
        TranscriptionOverlayLayout.size(
            isMinimized: isMinimized,
            hasError: controller.lastError != nil,
            isLive: controller.showsLiveText,
            meetingHelperEnabled: controller.meetingHelperEnabled
        )
    }

    private var isResizable: Bool {
        !isMinimized && controller.lastError == nil
    }

    var body: some View {
        Group {
            if isMinimized {
                minimizedContent
            } else {
                VStack(spacing: 0) {
                    expandedContent
                        .frame(height: 72)
                    if let error = controller.lastError {
                        TranscriptionErrorDetails(message: error)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                    } else if controller.showsLiveText && controller.meetingHelperEnabled {
                        VStack(spacing: 8) {
                            LiveTranscript(text: controller.liveText)
                                .frame(height: 92)
                            MeetingInsightsView(
                                insights: controller.meetingInsights,
                                highlightedIDs: controller.highlightedMeetingInsightIDs,
                                isAnalyzing: controller.meetingHelperIsAnalyzing,
                                error: controller.meetingHelperError,
                                copyMarkdown: controller.copyMeetingInsightsAsMarkdown,
                                deleteInsight: controller.deleteMeetingInsight
                            )
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                        .padding(.top, -8)
                    } else if controller.showsLiveText {
                        LiveTranscript(text: controller.liveText)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                            // The top fade starts in the empty band below the header controls.
                            .padding(.top, -8)
                    }
                }
            }
        }
        .frame(
            minWidth: size.width - 20,
            idealWidth: size.width - 20,
            maxWidth: isResizable ? .infinity : size.width - 20,
            minHeight: size.height - 20,
            idealHeight: size.height - 20,
            maxHeight: isResizable ? .infinity : size.height - 20,
            alignment: .top
        )
        .background {
            RoundedRectangle(cornerRadius: isMinimized ? 20 : 18, style: .continuous)
                .fill(
                    reduceTransparency
                        ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                        : AnyShapeStyle(.ultraThickMaterial)
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: isMinimized ? 20 : 18, style: .continuous)
                .strokeBorder(contrast == .increased ? Color.primary : .white.opacity(0.16))
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomTrailing) {
            if isResizable {
                ZStack {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                    WindowResizeArea()
                        .contentShape(Rectangle())
                }
                .frame(width: 24, height: 24)
                .help("Drag to resize the HUD")
                .accessibilityLabel("Resize recording HUD")
            }
        }
        .padding(10)
        .onChange(of: isMinimized) {
            if !isMinimized { controller.markMeetingInsightsSeen() }
        }
        .onChange(of: controller.unreadMeetingInsights) {
            if !isMinimized && controller.unreadMeetingInsights > 0 { controller.markMeetingInsightsSeen() }
        }
    }

    private var minimizedContent: some View {
        HStack(spacing: 12) {
            PanelDragHandle()

            Button {
                presentation.setMinimized(false)
            } label: {
                SoundBars(level: controller.level)
                    .frame(width: 72, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HUDButtonStyle())
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .help("Expand recording HUD")
            .accessibilityLabel("Expand recording HUD")
            .accessibilityIdentifier("expand-recording-hud")

            if controller.showsLiveText {
                Text(
                    controller.liveText.isEmpty
                        ? "Listening…"
                        : TranscriptionOverlayLayout.liveCaption(controller.liveText, limit: 160)
                )
                .font(.callout)
                .foregroundStyle(controller.liveText.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Live transcript")
                .accessibilityValue(controller.liveText)
                .accessibilityIdentifier("live-transcript-caption")
            }

            HStack(spacing: 8) {
                refineToggle
                meetingHelperToggle
                Button {
                    presentation.setHidden(true)
                } label: {
                    Image(systemName: "menubar.rectangle")
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(HUDButtonStyle())
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .help("Hide recording HUD in the menu bar")
                .accessibilityLabel("Hide recording HUD in the menu bar")
                .accessibilityIdentifier("hide-recording-hud")
                stopButton(size: 24)
            }
        }
        .padding(.horizontal, 12)
    }

    private var expandedContent: some View {
        HStack(spacing: 10) {
            PanelDragHandle()

            if controller.captureState == .listening {
                SoundBars(level: controller.level)
                    .frame(width: 70, height: 34)
            } else if controller.refinementRequestedTranscriptions > 0 {
                RefinementProgressIndicator(
                    isRefining: controller.displayedProcessingPhase == .refining
                )
            } else if controller.lastError != nil && controller.activeTranscriptions == 0 {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .frame(width: 54)
                    .accessibilityHidden(true)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 54)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.headline)
                    if controller.captureState == .listening {
                        Text(controller.recordingTime)
                            .font(.system(.caption, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .accessibilityLabel("Recording time")
                            .accessibilityValue(controller.recordingTime)
                            .accessibilityIdentifier("recording-timer")
                    }
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if controller.captureState == .listening {
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 8) {
                        refineToggle
                        meetingHelperToggle

                        Button {
                            presentation.setMinimized(true)
                        } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.caption)
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(HUDButtonStyle())
                        .keyboardShortcut("m", modifiers: [.command, .shift])
                        .disabled(controller.lastError != nil)
                        .help("Minimize recording HUD")
                        .accessibilityLabel("Minimize recording HUD")
                        .accessibilityIdentifier("minimize-recording-hud")
                    }
                    HStack(spacing: 8) {
                        Button {
                            Task { await controller.cancelListening() }
                        } label: {
                            Image(systemName: "xmark")
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(HUDButtonStyle())
                        .keyboardShortcut(.cancelAction)
                        .help("Cancel without transcribing")
                        .accessibilityLabel("Cancel recording")

                        stopButton(size: 28)
                    }
                }
            } else if controller.lastError != nil {
                Button {
                    controller.dismissError()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Dismiss error")
            }
        }
        .padding(.horizontal, 16)
    }

    private var refineToggle: some View {
        CompactFeatureToggle(
            title: "Refine with Luna",
            systemImage: "sparkles",
            isOn: $refine,
            help: Self.refineHelp(isOn: refine),
            accessibilityIdentifier: "refine-toggle"
        )
    }

    private var meetingHelperToggle: some View {
        CompactFeatureToggle(
            title: "Meeting helper",
            systemImage: "person.2.fill",
            isOn: Binding(
                get: { controller.meetingHelperEnabled },
                set: { controller.setMeetingHelperEnabled($0) }
            ),
            help: Self.meetingHelperHelp(
                isOn: controller.meetingHelperEnabled,
                isLiveAvailable: controller.isLiveTranscriptionActive
            ),
            accessibilityIdentifier: "meeting-helper-toggle",
            badge: isMinimized ? controller.unreadMeetingInsights : 0
        )
    }

    /// Hover text for the unlabeled Refine switch, describing what Stop does with the current choice.
    static func refineHelp(isOn: Bool) -> String {
        isOn
            ? "Refine with Luna is on. Luna polishes the transcript when you stop."
            : "Refine with Luna is off. You get the verbatim transcript."
    }

    static func meetingHelperHelp(isOn: Bool, isLiveAvailable: Bool) -> String {
        if isOn && isLiveAvailable {
            return "Meeting helper is on. Luna watches for decisions, actions, and open questions."
        }
        if isOn {
            return "Meeting helper is on and will start when live transcription is available."
        }
        return "Meeting helper is off."
    }

    private func stopButton(size: CGFloat) -> some View {
        Button {
            Task { await controller.stopListening() }
        } label: {
            Image(systemName: "stop.fill")
                .font(.caption)
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Color(nsColor: .systemGreen), in: Circle())
        }
        .buttonStyle(HUDButtonStyle())
        .keyboardShortcut(.defaultAction)
        .help("Stop and transcribe")
        .accessibilityLabel("Stop and transcribe")
        .accessibilityIdentifier("stop-recording")
    }

    private struct HUDButtonStyle: ButtonStyle {
        @State private var isHovered = false

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .background(
                    Color.primary.opacity(configuration.isPressed ? 0.14 : isHovered ? 0.07 : 0),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .opacity(configuration.isPressed ? 0.7 : 1)
                .onHover { isHovered = $0 }
        }
    }

    private var title: String {
        if controller.captureState == .starting { return "Opening microphone" }
        if controller.captureState == .listening { return "Listening" }
        if controller.lastError != nil && controller.activeTranscriptions == 0 { return "Recording issue" }
        if controller.displayedProcessingPhase == .refining {
            return "Refining with Luna"
        }
        return controller.activeTranscriptions == 1
            ? "Transcribing"
            : "Transcribing \(controller.activeTranscriptions) recordings"
    }

    private var detail: String {
        if controller.captureState == .listening {
            if controller.refiningTranscriptions > 0 {
                return controller.activeTranscriptions == 1
                    ? "Luna refining an earlier recording"
                    : "Luna refining · \(controller.activeTranscriptions) earlier recordings"
            }
            return controller.activeTranscriptions > 0
                ? "\(controller.activeTranscriptions) earlier recording processing"
                : "Stop to transcribe"
        }
        if controller.lastError != nil && controller.activeTranscriptions == 0 { return retryMessage }
        if controller.refiningTranscriptions > 0 && controller.activeTranscriptions > 1 {
            let transcribing = controller.activeTranscriptions - controller.refiningTranscriptions
            return transcribing > 0
                ? "\(controller.refiningTranscriptions) refining · \(transcribing) transcribing"
                : "\(controller.refiningTranscriptions) recordings refining"
        }
        return shortcut.isEnabled
            ? "Press \(shortcut.shortcut.displayName) to record another"
            : "Use the menu to record another"
    }

    struct TranscriptionErrorDetails: View {
        let message: String

        var body: some View {
            ScrollView(.vertical) {
                Text(message)
                    .font(.caption)
                    .textSelection(.enabled)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("transcription-error-message")
            }
            .scrollIndicators(.visible)
            .help(message)
            .id(message)
            .accessibilityIdentifier("transcription-error-details")
        }
    }

    private var retryMessage: String {
        shortcut.isEnabled
            ? "Press \(shortcut.shortcut.displayName) to try again"
            : "Use the menu to try again"
    }
}

private struct CompactFeatureToggle: View {
    let title: String
    let systemImage: String
    @Binding var isOn: Bool
    let help: String
    let accessibilityIdentifier: String
    var badge = 0

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
                .font(.caption2)
                .foregroundStyle(isOn ? Color.accentColor : .secondary)
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text(badge > 9 ? "9+" : "\(badge)")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 2)
                            .frame(minWidth: 10, minHeight: 10)
                            .background(.red, in: Capsule())
                            .offset(x: 6, y: -6)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityHidden(true)
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

struct LiveTranscript: View {
    static let displayLimit = 10_000

    let text: String

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                Text(
                    text.isEmpty
                        ? "Words appear here as you speak."
                        : TranscriptionOverlayLayout.liveCaption(text, limit: Self.displayLimit)
                )
                .font(.callout)
                .foregroundStyle(text.isEmpty ? .secondary : .primary)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, Self.fadeHeight)
                .id(Self.bottom)
            }
            .scrollIndicators(.automatic)
            // Earlier words fade out under the header instead of being cut off.
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fadeHeight)
                    Rectangle()
                }
            }
            .onAppear {
                proxy.scrollTo(Self.bottom, anchor: .bottom)
            }
            .onChange(of: text) {
                proxy.scrollTo(Self.bottom, anchor: .bottom)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Live transcript")
        .accessibilityValue(text)
        .accessibilityIdentifier("live-transcript")
    }

    private static let bottom = "live-transcript-end"
    private static let fadeHeight: CGFloat = 16
}

private struct MeetingInsightsView: View {
    let insights: [MeetingInsight]
    let highlightedIDs: Set<String>
    let isAnalyzing: Bool
    let error: String?
    let copyMarkdown: () -> Void
    let deleteInsight: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill")
                    .foregroundStyle(Color.accentColor)
                Text("Meeting helper")
                    .font(.headline)
                Spacer()
                if isAnalyzing {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Analyzing meeting transcript")
                }
                Button(action: copyMarkdown) {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .disabled(insights.isEmpty)
                .help("Copy meeting insights as Markdown")
                .accessibilityLabel("Copy meeting insights as Markdown")
                .accessibilityIdentifier("copy-meeting-insights")
            }

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if insights.isEmpty {
                        Text(error ?? "Decisions, action items, and open questions will appear here.")
                            .font(.caption)
                            .foregroundStyle(error == nil ? Color.secondary : Color.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(MeetingInsightKind.displayOrder, id: \.self) { kind in
                            let items = insights.filter { $0.kind == kind }
                            if !items.isEmpty {
                                VStack(alignment: .leading, spacing: 3) {
                                    Label(kind.title, systemImage: kind.systemImage)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    ForEach(items.openFirst) { item in
                                        MeetingInsightRow(
                                            item: item,
                                            isHighlighted: highlightedIDs.contains(item.id),
                                            delete: { deleteInsight(item.id) }
                                        )
                                    }
                                }
                            }
                        }
                        if let error {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .scrollIndicators(.visible)
            .accessibilityIdentifier("meeting-insights")
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct MeetingInsightRow: View {
    let item: MeetingInsight
    let isHighlighted: Bool
    let delete: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: item.systemImage)
                .font(.caption2)
                .foregroundStyle(item.status.isResolved ? Color.secondary : Color.accentColor)
                .frame(width: 13)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.text)
                    .font(.callout)
                    .strikethrough(item.status == .superseded)
                    .foregroundStyle(item.status.isResolved ? Color.secondary : Color.primary)
                    .textSelection(.enabled)
                if let caption = item.statusCaption {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button(action: delete) {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Delete this \(item.kind.title.dropLast().lowercased())")
            .accessibilityLabel("Delete \(item.kind.title.dropLast())")
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(
            isHighlighted ? Color.accentColor.opacity(0.14) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: isHighlighted)
    }
}

private struct RefinementProgressIndicator: View {
    let isRefining: Bool

    var body: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.small)
            Image(systemName: "sparkles")
                .font(.body)
                .foregroundStyle(Color.accentColor)
        }
        .frame(width: 54)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            isRefining
                ? "Refining transcription with Luna"
                : "Transcribing with refinement enabled"
        )
    }
}

private struct PanelDragHandle: View {
    var body: some View {
        ZStack {
            Image(systemName: "circle.grid.2x2.fill")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            WindowDragArea()
        }
        .frame(width: 10, height: 34)
        .help("Drag to move the transcription panel")
        .accessibilityLabel("Move transcription panel")
    }
}

private struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = DragView()
        view.identifier = NSUserInterfaceItemIdentifier("recording-hud-drag-area")
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }
    }
}

private struct WindowResizeArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = ResizeView()
        view.identifier = NSUserInterfaceItemIdentifier("recording-hud-resize-area")
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ResizeView: NSView {
        private var startFrame: NSRect?
        private var startPoint: NSPoint?

        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let panel = window as? TranscriptionPanel, panel.allowsUserResize else { return }
            startFrame = panel.frame
            startPoint = panel.convertPoint(toScreen: event.locationInWindow)
            panel.isResizingWithHandle = true
        }

        override func mouseDragged(with event: NSEvent) {
            guard let panel = window as? TranscriptionPanel, panel.isResizingWithHandle,
                  let startFrame, let startPoint, let screen = panel.screen
            else { return }
            let point = panel.convertPoint(toScreen: event.locationInWindow)
            let visible = screen.visibleFrame
            let width = min(
                max(panel.minimumResizeSize.width, startFrame.width + point.x - startPoint.x),
                visible.maxX - startFrame.minX
            )
            let height = min(
                max(panel.minimumResizeSize.height, startFrame.height - point.y + startPoint.y),
                startFrame.maxY - visible.minY
            )
            panel.setFrame(
                NSRect(x: startFrame.minX, y: startFrame.maxY - height, width: width, height: height),
                display: true
            )
        }

        override func mouseUp(with event: NSEvent) {
            finishResize()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            finishResize()
            super.viewWillMove(toWindow: newWindow)
        }

        private func finishResize() {
            guard let panel = window as? TranscriptionPanel, panel.isResizingWithHandle else { return }
            startFrame = nil
            startPoint = nil
            panel.isResizingWithHandle = false
            panel.onHandleResizeEnded?()
        }

        override func resetCursorRects() {
            if #available(macOS 15.0, *) {
                addCursorRect(bounds, cursor: .frameResize(position: .bottomRight, directions: [.inward, .outward]))
            } else {
                addCursorRect(bounds, cursor: .resizeLeftRight)
            }
        }
    }
}

private struct SoundBars: View {
    let level: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
            HStack(alignment: .center, spacing: SoundWaveform.barSpacing) {
                ForEach(0..<SoundWaveform.barCount, id: \.self) { index in
                    Capsule()
                        .fill(Color(nsColor: .systemGreen))
                        .frame(width: SoundWaveform.barWidth, height: SoundWaveform.height(
                            for: index,
                            level: level,
                            time: timeline.date.timeIntervalSinceReferenceDate,
                            reduceMotion: reduceMotion
                        ))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: level)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .accessibilityHidden(true)
    }
}

enum SoundWaveform {
    static let barCount = 17
    static let barWidth: CGFloat = 2
    static let barSpacing: CGFloat = 2

    static func height(for index: Int, level: Double, time: TimeInterval, reduceMotion: Bool) -> CGFloat {
        let position = Double(index) / Double(barCount - 1)
        let envelope = 0.35 + 0.65 * pow(sin(position * .pi), 0.7)
        let energy = pow(min(1, max(0, (level - 0.04) * 2.6)), 0.65)
        let wave = reduceMotion ? 0.8 :
            0.25 + 0.5 * abs(sin(Double(index) * 0.68 - time * 11))
                + 0.25 * abs(sin(Double(index) * 1.17 + time * 17))
        return 3 + 31 * envelope * (0.04 + 0.96 * energy) * wave
    }
}
