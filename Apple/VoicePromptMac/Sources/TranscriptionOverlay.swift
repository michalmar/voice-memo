import AppKit
import Combine
import SwiftUI
import VoicePromptKit

@MainActor
final class TranscriptionOverlayPresentation: ObservableObject {
    @Published private(set) var isMinimized = true
    @Published private(set) var isHidden = false
    @Published fileprivate var panelIsVisible = false
    private var captureState = TranscriptionController.CaptureState.idle
    private var hasError = false

    func update(captureState: TranscriptionController.CaptureState, hasError: Bool) {
        let idleError = captureState == .idle && hasError
        if self.captureState != captureState || self.hasError != idleError {
            isMinimized = true
            if captureState == .starting || (captureState == .listening && self.captureState != .starting) {
                isHidden = false
            }
        }
        self.captureState = captureState
        self.hasError = idleError
    }

    func setMinimized(_ minimized: Bool) {
        guard captureState == .listening || hasError else { return }
        isMinimized = minimized
    }

    func setHidden(_ hidden: Bool) {
        if hidden {
            isMinimized = true
        }
        isHidden = hidden
    }
}

enum TranscriptionOverlayLayout {
    static let minimizedSize = NSSize(width: 440, height: 60)
    static let expandedSize = NSSize(width: 520, height: 164)
    static let errorSize = NSSize(width: 440, height: 108)
    static let errorDetailsSize = NSSize(width: 440, height: 224)
    static let liveExpandedSize = NSSize(width: 520, height: 240)
    static let meetingExpandedSize = NSSize(width: 520, height: 440)

    static func size(
        isMinimized: Bool,
        hasError: Bool,
        isLive: Bool = false,
        meetingHelperEnabled: Bool = false,
        preferredExpandedSize: NSSize? = nil
    ) -> NSSize {
        if hasError { return isMinimized ? errorSize : errorDetailsSize }
        if isMinimized { return minimizedSize }
        let minimum = meetingHelperEnabled ? meetingExpandedSize : (isLive ? liveExpandedSize : expandedSize)
        guard let preferredExpandedSize else { return minimum }
        return NSSize(
            width: max(minimum.width, preferredExpandedSize.width),
            height: max(minimum.height, preferredExpandedSize.height)
        )
    }

    /// Bounds the text SwiftUI lays out on every update to `limit` characters, keeping the most recent
    /// whole words after a leading ellipsis.
    static func liveCaption(_ text: String, limit: Int) -> String {
        guard limit > 0, let cut = text.index(text.endIndex, offsetBy: -limit, limitedBy: text.startIndex),
              cut != text.startIndex else { return text }
        let start = text.index(after: cut)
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
    private var occlusionSubscription: AnyCancellable?
    private var preferredExpandedSize: NSSize?

    init(
        controller: TranscriptionController,
        shortcut: GlobalShortcutManager,
        presentation: TranscriptionOverlayPresentation
    ) {
        self.controller = controller
        self.presentation = presentation
        panel = TranscriptionPanel(
            contentRect: NSRect(origin: .zero, size: TranscriptionOverlayLayout.minimizedSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.onHandleResizeEnded = { [weak self] in
            self?.rememberExpandedSize()
        }
        occlusionSubscription = NotificationCenter.default
            .publisher(for: NSWindow.didChangeOcclusionStateNotification, object: panel)
            .sink { [weak self] _ in
                guard let self else { return }
                self.presentation.panelIsVisible = self.panel.occlusionState.contains(.visible)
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
        let hostingView = HUDHostingView(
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
        let hasError = controller.captureState == .idle && controller.lastError != nil
        let minimum = TranscriptionOverlayLayout.size(
            isMinimized: minimized,
            hasError: hasError,
            isLive: controller.showsLiveText,
            meetingHelperEnabled: controller.meetingHelperEnabled
        )
        let isResizable = !minimized && controller.captureState == .listening
        panel.minimumResizeSize = NSSize(
            width: min(minimum.width, screen.visibleFrame.width),
            height: min(minimum.height, screen.visibleFrame.height)
        )
        panel.allowsUserResize = isResizable
        let size = TranscriptionOverlayLayout.size(
            isMinimized: minimized,
            hasError: hasError,
            isLive: controller.showsLiveText,
            meetingHelperEnabled: controller.meetingHelperEnabled,
            preferredExpandedSize: preferredExpandedSize
        )
        let frame = TranscriptionOverlayLayout.frame(
            resizing: panel.frame, to: size, within: screen.visibleFrame
        )
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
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

private final class HUDHostingView: NSHostingView<TranscriptionOverlay> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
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
    @State private var confirmingDiscard = false
    @State private var showingMeetingNotice = false

    private var hasError: Bool {
        controller.captureState == .idle && controller.lastError != nil
    }

    private var isMinimized: Bool {
        presentation.isMinimized || (!hasError && controller.captureState != .listening)
    }

    private var size: NSSize {
        TranscriptionOverlayLayout.size(
            isMinimized: isMinimized,
            hasError: hasError,
            isLive: controller.showsLiveText,
            meetingHelperEnabled: controller.meetingHelperEnabled
        )
    }

    private var isResizable: Bool {
        !isMinimized && controller.captureState == .listening
    }

    var body: some View {
        Group {
            if hasError, let error = controller.lastError {
                recovery(message: error)
            } else if controller.captureState == .listening {
                VStack(spacing: 0) {
                    recordingBar
                    if !isMinimized { recordingDetails }
                }
            } else {
                statusBar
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
            RoundedRectangle(cornerRadius: isMinimized && !hasError ? 20 : 18, style: .continuous)
                .fill(
                    reduceTransparency
                        ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                        : AnyShapeStyle(.ultraThickMaterial)
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: isMinimized && !hasError ? 20 : 18, style: .continuous)
                .strokeBorder(contrast == .increased ? Color.primary : Color(nsColor: .separatorColor))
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
        .onExitCommand {
            if confirmingDiscard { confirmingDiscard = false }
            else if controller.captureState == .starting {
                Task {
                    guard controller.captureState == .starting else { return }
                    await controller.cancelListening()
                }
            }
            else if !isMinimized { presentation.setMinimized(true) }
            else if hasError { controller.dismissError() }
            else if controller.captureState == .idle { controller.dismissDelivery() }
        }
        .onChange(of: isMinimized) { confirmingDiscard = false }
        .onChange(of: controller.captureState) { confirmingDiscard = false }
        .task(id: controller.meetingHelperEnabled && controller.captureState == .listening && !presentation.isHidden) {
            showingMeetingNotice = controller.meetingHelperEnabled && controller.captureState == .listening
                && !presentation.isHidden
            guard showingMeetingNotice else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { showingMeetingNotice = false }
        }
    }

    private var recordingBar: some View {
        HStack(spacing: 5) {
            ZStack {
                if controller.isMicrophoneInterrupted {
                    Image(systemName: "mic.slash.fill")
                } else {
                    SoundBars(level: controller.level)
                }
                WindowDragArea { presentation.setMinimized(!isMinimized) }
            }
            .frame(width: 28, height: 32)
            .help("Click to toggle details or drag to move the HUD")
            .accessibilityHidden(true)

            Text(controller.recordingTime)
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .fixedSize()
                .accessibilityLabel("Captured audio")
                .accessibilityValue(controller.recordingTime)
                .accessibilityIdentifier("recording-timer")

            caption
                .font(.callout)
                .lineLimit(1)
                .padding(.leading, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("live-transcript-caption")

            if controller.isMicrophoneInterrupted {
                Button("Resume") { Task { await controller.resumeMicrophone() } }
                    .accessibilityLabel("Resume microphone")
                    .fixedSize()
            } else if isMinimized {
                featureButtons
            }
            Button {
                presentation.setMinimized(!isMinimized)
            } label: {
                Image(systemName: isMinimized ? "chevron.down" : "chevron.up")
                    .font(.callout.weight(.semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(HUDButtonStyle())
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .help(isMinimized ? "Expand recording HUD" : "Collapse recording HUD")
            .accessibilityLabel(isMinimized ? "Expand recording HUD" : "Collapse recording HUD")
            .accessibilityIdentifier(isMinimized ? "expand-recording-hud" : "minimize-recording-hud")

            Button {
                Task { await controller.stopListening() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "stop.fill").font(.caption)
                    Text(controller.isMicrophoneInterrupted ? "Finish" : "Stop")
                }
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 9)
                .frame(minWidth: 62, minHeight: 28)
                .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                .background(Color.primary, in: Capsule())
                .fixedSize()
            }
            .buttonStyle(HUDButtonStyle())
            .help("Stop and transcribe")
            .accessibilityLabel(controller.isMicrophoneInterrupted ? "Finish recording" : "Stop and transcribe")
            .accessibilityIdentifier("stop-recording")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 40)
    }

    @ViewBuilder private var caption: some View {
        if controller.isMicrophoneInterrupted {
            Text("Microphone interrupted")
        } else if controller.audioIncomplete {
            Text("Audio incomplete")
        } else if controller.recordingDuration == 0 && controller.liveText.isEmpty {
            Text("Starting…")
        } else if controller.isReconnecting {
            Text("Recording · reconnecting…")
        } else if !controller.isLiveTranscriptionActive {
            VStack(alignment: .leading, spacing: 0) {
                Text("Recording · text after Stop")
                if controller.meetingHelperEnabled {
                    Text("Notes paused · manual copy").font(.caption)
                }
            }
        } else if showingMeetingNotice && isMinimized && controller.meetingHelperEnabled {
            VStack(alignment: .leading, spacing: 0) {
                Text("Manual copy after Stop").fontWeight(.medium)
                Text("Notes or transcript · no paste").font(.caption)
            }
            .accessibilityElement(children: .combine)
        } else if !isMinimized || controller.liveText.isEmpty {
            Text("Listening…")
        } else {
            let latest = TranscriptionOverlayLayout.liveCaption(controller.liveText, limit: 120)
            Text(latest)
                .truncationMode(.head)
                .accessibilityLabel("Recording, latest words")
                .accessibilityValue(latest)
        }
    }

    @ViewBuilder private var featureButtons: some View {
        FeatureButton(
            title: "Refine with Luna", systemImage: "sparkles",
            detail: isMinimized ? nil : (refine ? "Luna · Polished" : "Luna · Verbatim"),
            isOn: refine, help: Self.refineHelp(isOn: refine)
        ) { refine.toggle() }
        .accessibilityIdentifier("refine-toggle")

        let paused = controller.meetingHelperEnabled && !controller.isLiveTranscriptionActive
        FeatureButton(
            title: "Meeting helper", systemImage: paused ? "pause.circle" : "person.2.fill",
            detail: isMinimized ? nil : (paused ? "Notes paused" : "Meeting helper"),
            isOn: controller.meetingHelperEnabled,
            help: Self.meetingHelperHelp(isOn: controller.meetingHelperEnabled,
                                         isLiveAvailable: controller.isLiveTranscriptionActive),
            badge: controller.unreadMeetingInsights, paused: paused
        ) { controller.setMeetingHelperEnabled(!controller.meetingHelperEnabled) }
        .accessibilityIdentifier("meeting-helper-toggle")
    }

    private var recordingDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                featureButtons
                Spacer(minLength: 0)
                Label(controller.meetingHelperEnabled ? "Manual copy" : controller.targetDescription,
                      systemImage: "doc.on.clipboard")
                    .font(.callout)
                    .lineLimit(1)
            }
            if controller.meetingHelperEnabled {
                Text("After Stop, choose Copy notes or Copy transcript in History. No automatic paste.")
                    .font(.caption)
            }
            if controller.showsLiveText {
                LiveTranscript(
                    text: controller.liveText, confirmedText: controller.confirmedText,
                    isFallback: !controller.isLiveTranscriptionActive && !controller.audioIncomplete
                )
                    .frame(height: controller.meetingHelperEnabled ? 86 : nil)
            } else {
                Text(controller.isMicrophoneInterrupted ? "Resume the input or finish with the audio captured so far."
                     : "VoicePrompt sends the audio for transcription after Stop.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if !controller.meetingHelperEnabled { Spacer(minLength: 0) }
            }
            if controller.meetingHelperEnabled {
                MeetingInsightsView(controller: controller, presentation: presentation)
            }
            HStack {
                Button("Hide HUD") { presentation.setHidden(true) }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                    .help("Hide the HUD without stopping recording")
                    .accessibilityIdentifier("hide-recording-hud")
                Spacer()
                Button("Discard recording…") { confirmingDiscard = true }
                    .confirmationDialog("Discard recording?", isPresented: $confirmingDiscard) {
                        Button("Discard recording", role: .destructive) {
                            Task { await controller.cancelListening() }
                        }
                        Button("Keep recording", role: .cancel) {}
                    } message: {
                        Text("This deletes the local recording. Audio already sent cannot be recalled.")
                    }
            }
            .padding(.trailing, 12)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    static func refineHelp(isOn: Bool) -> String {
        isOn
            ? "Refine with Luna is on. Luna polishes the transcript when you stop."
            : "Refine with Luna is off. You get the verbatim transcript."
    }

    static func meetingHelperHelp(isOn: Bool, isLiveAvailable: Bool) -> String {
        if isOn && isLiveAvailable {
            return "Luna watches for decisions, actions, and open questions. Copy notes or the transcript after Stop."
        }
        if isOn {
            return "Meeting helper paused. Notes require live transcription. Copy manually after Stop."
        }
        return "Meeting helper is off. Turn on to copy notes or the transcript manually instead of pasting."
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if controller.captureState == .idle, let message = controller.deliveryMessage {
                Image(systemName: controller.canCopyDelivery ? "clock" : "doc.on.clipboard")
                    .accessibilityHidden(true)
                if controller.canCopyDelivery {
                    Button(message) { controller.copyDelivery() }
                        .buttonStyle(.link)
                } else {
                    Text(message)
                }
                Spacer()
                dismissButton("Dismiss delivery message", action: controller.dismissDelivery)
            } else {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(processingTitle).font(.headline).fixedSize()
                Spacer()
                if controller.captureState == .starting {
                    Button("Cancel") {
                        Task {
                            guard controller.captureState == .starting else { return }
                            await controller.toggleRecording()
                        }
                    }
                    .accessibilityLabel("Cancel opening microphone")
                } else if controller.captureState == .idle, let name = shortcut.registeredShortcut {
                    Text("\(name) to record another")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private var processingTitle: String {
        if controller.captureState == .starting { return "Starting…" }
        if controller.captureState == .stopping { return "Stopping…" }
        switch controller.displayedProcessingPhase {
        case .finishing: return "Finishing transcript…"
        case .transcribing: return "Transcribing audio…"
        case .refining: return "Refining with Luna…"
        }
    }

    private func dismissButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .frame(width: 24, height: 24)
        }
        .buttonStyle(HUDButtonStyle())
        .help(title)
        .accessibilityLabel(title)
    }

    private func recovery(message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(controller.errorTitle, systemImage: "exclamationmark.triangle")
                    .font(.headline)
                    .lineLimit(2)
                Spacer()
                dismissButton("Dismiss recording issue", action: controller.dismissError)
            }
            HStack(spacing: 8) {
                if controller.isMicrophoneDenied {
                    Button("Microphone Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                } else if controller.canRetryLastFailure {
                    Button(controller.requiresSignIn ? "Sign in to retry" : "Retry transcription") {
                        Task { await controller.retryLastFailure() }
                    }
                } else if controller.requiresSignIn {
                    Button("Sign in…") { Task { await controller.signIn() } }
                }
                if controller.hasLastRecording {
                    Button("Show in Finder", action: controller.showLastRecording)
                }
                Spacer(minLength: 0)
                Button {
                    presentation.setMinimized(!isMinimized)
                } label: {
                    Label("Details", systemImage: isMinimized ? "chevron.right" : "chevron.down")
                }
                .buttonStyle(.borderless)
                .accessibilityValue(isMinimized ? "Collapsed" : "Expanded")
            }
            .lineLimit(1)
            if !isMinimized {
                TranscriptionErrorDetails(message: message)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    fileprivate struct HUDButtonStyle: ButtonStyle {
        @State private var isHovered = false

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .background(
                    Color.primary.opacity(configuration.isPressed ? 0.14 : isHovered ? 0.07 : 0),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .opacity(configuration.isPressed ? 0.7 : isHovered ? 0.85 : 1)
                .onHover { isHovered = $0 }
        }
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
}

private struct FeatureButton: View {
    let title: String
    let systemImage: String
    let detail: String?
    let isOn: Bool
    let help: String
    var badge = 0
    var paused = false
    let action: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        let tint = contrast == .increased ? Color.primary : Color.accentColor
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .foregroundStyle(isOn ? tint : .primary)
                if let detail { Text(detail).font(.callout) }
            }
            .padding(.horizontal, detail == nil ? 0 : 8)
            .frame(minWidth: 28, minHeight: 28)
            .fixedSize()
            .background(isOn ? tint.opacity(0.12) : Color.clear, in: shape)
            .overlay { if isOn { shape.strokeBorder(tint, lineWidth: contrast == .increased ? 2 : 1) } }
            .contentShape(Rectangle())
            .overlay(alignment: .topTrailing) {
                if badge > 0 {
                    Text(badge > 9 ? "9+" : "\(badge)")
                        .font(.caption2.bold())
                        .padding(.horizontal, 3)
                        .frame(minWidth: 14, minHeight: 14)
                        .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                        .background(Color.primary, in: Capsule())
                        .offset(x: 4, y: -4)
                        .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(TranscriptionOverlay.HUDButtonStyle())
        .help(help)
        .accessibilityLabel(title)
        .accessibilityValue((paused ? "Paused" : isOn ? "On" : "Off") + (badge > 0 ? ", \(badge) changed items" : ""))
        .accessibilityHint(help)
    }
}

struct LiveTranscript: View {
    static let displayLimit = 10_000

    let text: String
    var confirmedText: String = ""
    var isFallback = false
    @State private var reading: Preview?
    @State private var previousFrame = CGRect.zero

    private struct Preview {
        let words: AttributedString
        let truncated: Bool
        let provisional: Bool

        init(text: String, confirmed: String) {
            let caption = TranscriptionOverlayLayout.liveCaption(text, limit: LiveTranscript.displayLimit)
            truncated = caption != text
            var words = AttributedString(caption)
            let provisionalCount = max(0, text.utf8.count - confirmed.utf8.count)
            provisional = provisionalCount > 0
            if provisional {
                let suffix = String(decoding: caption.utf8.suffix(provisionalCount), as: UTF8.self)
                if let range = words.range(of: suffix, options: .backwards) {
                    words[range].inlinePresentationIntent = .emphasized
                    words[range].foregroundColor = .secondary
                }
            }
            self.words = words
        }
    }

    var body: some View {
        let preview = reading ?? Preview(text: text, confirmed: confirmedText)
        ScrollViewReader { proxy in
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    if isFallback {
                        Text("Confirmed · audio sent after Stop")
                    } else if preview.words.characters.isEmpty {
                        Text("Live transcript")
                    } else {
                        Text(preview.provisional ? "Italics are provisional" : "Confirmed text")
                    }
                    if preview.truncated { Text("· Preview shortened") }
                    Spacer()
                    if reading != nil {
                        Button("Jump to live") {
                            reading = nil
                            proxy.scrollTo(Self.bottom, anchor: .bottom)
                        }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("jump-to-live")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(height: 18)
                GeometryReader { viewport in
                    ScrollView(.vertical) {
                        Text(preview.words.characters.isEmpty ? AttributedString("Words appear here as you speak.") : preview.words)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(Self.bottom)
                            .onGeometryChange(for: CGRect.self) { geometry in
                                geometry.frame(in: .named(Self.bottom))
                            } action: { frame in
                                defer { previousFrame = frame }
                                if frame.maxY <= viewport.size.height + 1 {
                                    reading = nil
                                } else if frame.height == previousFrame.height && frame.minY > previousFrame.minY + 0.5 {
                                    // Freeze the preview as well as its offset: even trimming old words must not move it.
                                    reading = preview
                                } else if reading == nil && frame.height != previousFrame.height {
                                    proxy.scrollTo(Self.bottom, anchor: .bottom)
                                }
                            }
                    }
                    .coordinateSpace(name: Self.bottom)
                    .accessibilityLabel("Live transcript")
                    .accessibilityIdentifier("live-transcript")
                }
            }
        }
    }

    private static let bottom = "live-transcript-end"
}

private struct MeetingInsightsView: View {
    @ObservedObject var controller: TranscriptionController
    @ObservedObject var presentation: TranscriptionOverlayPresentation

    var body: some View {
        let insights = controller.meetingInsights
        let error = controller.meetingHelperError
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill")
                    .foregroundStyle(Color.accentColor)
                Text(controller.isLiveTranscriptionActive ? "Meeting notes" : "Meeting notes · paused")
                    .font(.headline)
                Spacer()
                if controller.meetingHelperIsAnalyzing {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Analyzing meeting transcript")
                }
                if controller.canUndoMeetingDeletion {
                    Button("Undo", action: controller.undoMeetingDeletion)
                        .keyboardShortcut("z", modifiers: .command)
                        .accessibilityLabel("Undo deletion of meeting item")
                }
                Button("Copy notes", action: controller.copyMeetingInsightsAsMarkdown)
                    .buttonStyle(.borderless)
                    .disabled(insights.isEmpty)
                    .help("Copy meeting insights as Markdown")
                    .accessibilityLabel("Copy meeting insights as Markdown")
                    .accessibilityIdentifier("copy-meeting-insights")
            }

            GeometryReader { viewport in
                let height = viewport.size.height
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if insights.isEmpty && error == nil {
                            Text("Decisions, action items, and open questions will appear here.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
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
                                            isHighlighted: controller.highlightedMeetingInsightIDs.contains(item.id),
                                            viewportHeight: height,
                                            panelVisible: presentation.panelIsVisible && !presentation.isHidden,
                                            seen: { controller.markMeetingInsightSeen(id: item.id) },
                                            delete: { controller.deleteMeetingInsight(id: item.id) }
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
                .coordinateSpace(name: "meeting-viewport")
                .scrollIndicators(.visible)
                .accessibilityIdentifier("meeting-insights")
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct MeetingInsightRow: View {
    let item: MeetingInsight
    let isHighlighted: Bool
    let viewportHeight: CGFloat
    let panelVisible: Bool
    let seen: () -> Void
    let delete: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var inViewport = false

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
        .onGeometryChange(for: Bool.self) { geometry in
            let frame = geometry.frame(in: .named("meeting-viewport"))
            let visibleHeight = min(viewportHeight, frame.maxY) - max(0, frame.minY)
            return visibleHeight > 0 && visibleHeight >= min(frame.height, viewportHeight) / 2
        } action: { inViewport = $0 }
        .task(id: panelVisible && inViewport ? item : nil) {
            if panelVisible && inViewport && !Task.isCancelled { seen() }
        }
    }
}

private struct WindowDragArea: NSViewRepresentable {
    let clicked: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = DragView()
        view.identifier = NSUserInterfaceItemIdentifier("recording-hud-drag-area")
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? DragView)?.clicked = clicked
    }

    private final class DragView: NSView {
        var clicked: (() -> Void)?
        private var start: NSPoint?
        private var origin = NSPoint.zero
        private var moved = false

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            start = window.convertPoint(toScreen: event.locationInWindow)
            origin = window.frame.origin
            moved = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let start else { return }
            let point = window.convertPoint(toScreen: event.locationInWindow)
            let dx = point.x - start.x
            let dy = point.y - start.y
            guard moved || hypot(dx, dy) >= 3 else { return }
            moved = true
            window.setFrameOrigin(NSPoint(x: origin.x + dx, y: origin.y + dy))
        }

        override func mouseUp(with event: NSEvent) {
            guard start != nil, let window else { return }
            start = nil
            if moved, let screen = window.screen ?? NSScreen.main {
                window.setFrame(TranscriptionOverlayLayout.frame(
                    resizing: window.frame, to: window.frame.size, within: screen.visibleFrame
                ), display: true)
            } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
                clicked?()
            }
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
    static let barCount = 7
    static let barWidth: CGFloat = 2
    static let barSpacing: CGFloat = 2

    static func height(for index: Int, level: Double, time: TimeInterval, reduceMotion: Bool) -> CGFloat {
        let position = Double(index) / Double(barCount - 1)
        let envelope = 0.35 + 0.65 * pow(sin(position * .pi), 0.7)
        let energy = min(1, max(0, level))
        let wave = reduceMotion ? 0.8 :
            0.25 + 0.5 * abs(sin(Double(index) * 0.68 - time * 11))
                + 0.25 * abs(sin(Double(index) * 1.17 + time * 17))
        return 3 + 23 * envelope * energy * wave
    }
}
