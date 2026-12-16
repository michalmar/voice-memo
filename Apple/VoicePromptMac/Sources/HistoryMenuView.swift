import SwiftUI

struct HistoryMenuView: View {
    @ObservedObject var synchronizer: CompletionSynchronizer
    @ObservedObject var transcription: TranscriptionController
    @ObservedObject var overlayPresentation: TranscriptionOverlayPresentation
    let shortcutName: String
    let openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reservedHistoryHeight: CGFloat = 0
    @State private var confirmingDiscard = false

    private var historyHeight: CGFloat {
        let noteRows = synchronizer.history.prefix(5).count { transcription.notesStore.notes(for: $0) != nil }
        return max(reservedHistoryHeight, min(400, Self.historyHeight(for: synchronizer.history.count) + CGFloat(noteRows) * 34))
    }

    private static func historyHeight(for count: Int) -> CGFloat {
        count == 0 ? 36 : min(CGFloat(count) * 80, 400)
    }

    private var recordingAction: String {
        switch transcription.captureState {
        case .idle: "Start Quick Transcription"
        case .starting: "Cancel microphone startup"
        case .listening: "Stop recording · \(transcription.recordingTime)"
        case .stopping: "Stopping…"
        }
    }

    @ViewBuilder
    private var recordingControls: some View {
        if synchronizer.requiresSignIn && transcription.captureState == .idle {
            Button("Sign in with Microsoft to transcribe") { Task { await transcription.signIn() } }
                .disabled(synchronizer.isSigningIn)
        } else {
            Button {
                dismiss()
                Task { await transcription.toggleRecording() }
            } label: {
                HStack {
                    Label(recordingAction, systemImage: transcription.captureState == .listening ? "stop.fill" : "waveform")
                        .monospacedDigit()
                    Spacer()
                    Text(shortcutName).font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(transcription.captureState == .stopping)
            .padding(.vertical, 4)
        }
        if transcription.captureState == .listening {
            HStack {
                Button {
                    overlayPresentation.setHidden(!overlayPresentation.isHidden)
                    dismiss()
                } label: {
                    Label(overlayPresentation.isHidden ? "Show HUD" : "Hide HUD",
                          systemImage: overlayPresentation.isHidden ? "rectangle.on.rectangle" : "menubar.rectangle")
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .accessibilityIdentifier("toggle-recording-hud-visibility")
                if transcription.isMicrophoneInterrupted {
                    Button("Reconnect microphone") { Task { await transcription.resumeMicrophone() } }
                }
                Spacer()
                Button("Discard recording…", role: .destructive) { confirmingDiscard = true }
                    .confirmationDialog("Discard recording?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                        Button("Discard recording", role: .destructive) {
                            Task { await transcription.cancelListening() }
                        }
                        Button("Keep recording", role: .cancel) {}
                    } message: {
                        Text("This deletes local audio. It cannot recall audio already streamed.")
                    }
            }
            if transcription.meetingHelperEnabled {
                Text("Meeting helper · Choose Copy notes or Copy transcript after Stop. No automatic paste.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var localRecordings: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("On This Mac · Needs Attention").font(.subheadline).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(transcription.localRecordings) { recording in
                        LocalRecordingRow(recording: recording, transcription: transcription)
                    }
                }
            }
            .frame(height: transcription.localRecordings.count == 1 ? 88 : 150)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("VoicePrompt").font(.headline)
                Spacer()
                Text(synchronizer.status).foregroundStyle(.secondary)
            }
            Divider()
            recordingControls
            if !transcription.localRecordings.isEmpty {
                Divider()
                localRecordings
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
                                notes: transcription.notesStore.notes(for: transcript),
                                isDeleting: synchronizer.deletingTranscriptIDs.contains(transcript.id),
                                isProcessing: synchronizer.processingTranscriptIDs.contains(transcript.id),
                                copy: { synchronizer.copy(transcript) },
                                copyNotes: { transcription.copyNotes(for: transcript) },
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
            .frame(height: min(historyHeight, transcription.localRecordings.isEmpty ? 400 : 220))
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
            if !synchronizer.isSignedIn, let error = synchronizer.lastError {
                Text(error).font(.caption).foregroundStyle(.secondary)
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
        .onChange(of: transcription.captureState) { confirmingDiscard = false }
        .onDisappear {
            reservedHistoryHeight = 0
            confirmingDiscard = false
        }
    }
}

private struct LocalRecordingRow: View {
    let recording: LocalRecording
    @ObservedObject var transcription: TranscriptionController
    @State private var showDetails = false
    @State private var confirmingDelete = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(recording.title).fontWeight(.medium)
                Spacer()
                Text(recording.createdAt.formatted(date: .abbreviated, time: .standard))
                    .foregroundStyle(.secondary)
            }
            HStack {
                if recording.canRetry {
                    Button(recording.needsSignIn ? "Sign in to retry" : "Retry transcription") {
                        Task { await transcription.retry(recording) }
                    }
                }
                if recording.confirmedText != nil {
                    Button(copied ? "Copied" : "Copy original") { copied = transcription.copyOriginal(recording) }
                        .task(id: copied) {
                            guard copied else { return }
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                }
                if recording.hasAudio {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([recording.fileURL])
                    }
                }
                Button("Details") { showDetails.toggle() }
                    .popover(isPresented: $showDetails) {
                        ScrollView {
                            Text([recording.failure, recording.fileURL.path].compactMap { $0 }.joined(separator: "\n"))
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding().frame(width: 360, height: 160)
                    }
                if transcription.isProcessing(recording.id) { ProgressView().controlSize(.small) }
                Spacer()
                Button("Delete local recording", systemImage: "trash", role: .destructive) {
                    confirmingDelete = true
                }
                .labelStyle(.iconOnly)
                .help("Move local audio to Trash and remove retry data")
                .confirmationDialog("Remove local recording?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                    Button("Remove", role: .destructive) { transcription.removeLocalRecording(recording) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Audio moves to Trash. Retry data and any pending notes are permanently removed. Cloud history is unchanged.")
                }
            }
            .controlSize(.small)
            .disabled(transcription.isProcessing(recording.id))
        }
        .padding(.vertical, 4)
    }
}
