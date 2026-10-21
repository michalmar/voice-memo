import SwiftUI

struct HistoryMenuView: View {
    @ObservedObject var synchronizer: CompletionSynchronizer
    @ObservedObject var transcription: TranscriptionController
    @ObservedObject var overlayPresentation: TranscriptionOverlayPresentation
    let shortcutName: String
    let openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reservedHistoryHeight: CGFloat = 0

    private var historyHeight: CGFloat {
        max(reservedHistoryHeight, Self.historyHeight(for: synchronizer.history.count))
    }

    private static func historyHeight(for count: Int) -> CGFloat {
        count == 0 ? 36 : min(CGFloat(count) * 80, 400)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("VoicePrompt").font(.headline)
                Spacer()
                Text(synchronizer.status).foregroundStyle(.secondary)
            }
            Divider()
            Button {
                dismiss()
                Task { await transcription.startListening() }
            } label: {
                HStack {
                    Label("Start Quick Transcription", systemImage: "waveform")
                    Spacer()
                    Text(shortcutName)
                        .font(.system(.caption, design: .rounded, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(transcription.captureState != .idle)
            .padding(.vertical, 4)
            if transcription.captureState == .listening {
                Button {
                    overlayPresentation.setHidden(!overlayPresentation.isHidden)
                    dismiss()
                } label: {
                    Label(
                        overlayPresentation.isHidden ? "Show Recording HUD" : "Hide Recording HUD",
                        systemImage: overlayPresentation.isHidden ? "rectangle.on.rectangle" : "menubar.rectangle"
                    )
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .accessibilityIdentifier("toggle-recording-hud-visibility")
            }
            Divider()
            Text("Last 48 Hours").font(.subheadline).foregroundStyle(.secondary)
            ScrollView {
                if synchronizer.history.isEmpty {
                    Text(synchronizer.isSignedIn ? "No transcripts yet" : "Sign in to see your transcripts")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(synchronizer.history) { transcript in
                            TranscriptMenuItem(
                                transcript: transcript,
                                isDeleting: synchronizer.deletingTranscriptIDs.contains(transcript.id),
                                isProcessing: synchronizer.processingTranscriptIDs.contains(transcript.id),
                                copy: { synchronizer.copy(transcript) },
                                process: {
                                    Task { await synchronizer.summarize(transcript) }
                                },
                                delete: {
                                    Task { await synchronizer.delete(transcript) }
                                }
                            )
                            Divider()
                        }
                    }
                }
            }
            .frame(height: historyHeight)
            if let error = synchronizer.deletionError {
                VStack(alignment: .leading, spacing: 4) {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    Button("Dismiss") { synchronizer.dismissDeletionError() }
                }
                .accessibilityIdentifier("history-delete-error")
            }
            if let error = synchronizer.processingError {
                VStack(alignment: .leading, spacing: 4) {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    Button("Dismiss") { synchronizer.dismissProcessingError() }
                }
                .accessibilityIdentifier("history-processing-error")
            }
            if let error = synchronizer.pasteError {
                VStack(alignment: .leading, spacing: 4) {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                    Button("Dismiss") { synchronizer.dismissPasteError() }
                }
                .accessibilityIdentifier("direct-paste-error")
            }
            Divider()
            if !synchronizer.isSignedIn {
                Button("Sign in with Microsoft") { Task { await synchronizer.signIn() } }
                    .disabled(synchronizer.isSigningIn)
            }
            HStack {
                Button("Sync Now") { Task { await synchronizer.reconcile() } }
                    .disabled(synchronizer.isSyncing || synchronizer.isSigningIn)
                Button("Settings...") {
                    dismiss()
                    openSettings()
                }
                .keyboardShortcut(",")
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
            Text(AppBuildInfo.current.displayText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .accessibilityIdentifier("app-build-info")
        }
        .padding(16)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            MenuWindowRedraw()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onAppear { reservedHistoryHeight = historyHeight }
        .onChange(of: synchronizer.history.count) {
            reservedHistoryHeight = historyHeight
        }
        .onDisappear { reservedHistoryHeight = 0 }
    }
}
