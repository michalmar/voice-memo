import SwiftUI
import VoicePromptKit

struct TranscriptMenuItem: View {
    let transcript: Transcript
    let notes: MeetingNotes?
    let isDeleting: Bool
    let isProcessing: Bool
    let copy: () -> Bool
    let copyNotes: () -> Bool
    let process: () -> Void
    let delete: () -> Void
    @State private var copied: String?
    @State private var isHovered = false
    @State private var confirmingDelete = false
    @State private var showingNotes = false

    private func notesTitle(_ notes: MeetingNotes) -> String {
        switch notes.state {
        case .finishing: "Finishing notes…"
        case .ready: "Ready"
        case .partial: "Partial notes"
        }
    }

    private var isHighlighted: Bool { isHovered && !isDeleting }
    private var highlightedText: Color { Color(nsColor: .selectedMenuItemTextColor) }

    static func preview(_ markdown: String) -> String {
        let text = markdown.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return "Empty transcript" }
        return text.count > 80 ? String(text.prefix(80)) + "..." : text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            transcriptRow
            if let notes {
                HStack {
                    Button(notesTitle(notes)) { showingNotes.toggle() }
                        .popover(isPresented: $showingNotes) {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(notesTitle(notes)).font(.headline)
                                    if let error = notes.error { Text(error).foregroundStyle(.secondary) }
                                    Text(notes.markdown.isEmpty ? "No meeting items yet." : notes.markdown)
                                        .textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(width: 360, height: 220).padding()
                        }
                        .accessibilityLabel("View meeting notes: \(notesTitle(notes))")
                    Spacer()
                    Button("Copy notes") { copied = copyNotes() ? "Notes copied" : nil }
                        .disabled(notes.state == .finishing || notes.items.isEmpty)
                    Button("Copy transcript", action: copyTranscript)
                }
                .controlSize(.small)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
                .disabled(isDeleting)
            }
        }
        .confirmationDialog("Delete from cloud history?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive, action: delete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(notes == nil ? "This cannot be undone." : "This also deletes the meeting notes on this Mac. This cannot be undone.")
        }
    }

    private func copyTranscript() {
        copied = copy() ? "Copied" : nil
    }

    private var transcriptRow: some View {
        HStack(spacing: 8) {
            Button(action: copyTranscript) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: Self.preview(transcript.markdown))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(isHighlighted ? highlightedText : .primary)
                    HStack {
                        if transcript.isMeetingSummary {
                            Label("Meeting summary", systemImage: "list.bullet.rectangle")
                                .foregroundStyle(isHighlighted ? highlightedText : Color.accentColor)
                        }
                        Text(transcript.createdAt.formatted(date: .abbreviated, time: .shortened))
                        if transcript.refined == true {
                            Image(systemName: "sparkles")
                                .foregroundStyle(isHighlighted ? highlightedText : Color.accentColor)
                                .help("Refined")
                                .accessibilityLabel("Refined")
                        }
                        if let copied {
                            Label(copied, systemImage: "checkmark")
                                .foregroundStyle(isHighlighted ? highlightedText : .green)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(isHighlighted ? highlightedText : .secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isDeleting)
            .help(transcript.isMeetingSummary
                  ? "Copy the meeting summary to the clipboard"
                  : "Copy the full transcript to the clipboard")
            .accessibilityLabel(transcript.isMeetingSummary
                                ? "Meeting summary: \(Self.preview(transcript.markdown))"
                                : Self.preview(transcript.markdown))
            .accessibilityHint(transcript.isMeetingSummary
                               ? "Copy this meeting summary to the clipboard"
                               : "Copy this transcript to the clipboard")
            .accessibilityIdentifier("history-copy-\(transcript.id)")

            if !transcript.isMeetingSummary {
                if isProcessing {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Summarizing meeting transcript")
                        .frame(width: 28)
                } else {
                    Button(action: process) {
                        Image(systemName: "wand.and.stars")
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(isDeleting)
                    .foregroundStyle(isHighlighted ? highlightedText : Color.accentColor)
                    .accessibilityLabel("Summarize meeting transcript")
                    .accessibilityIdentifier("history-process-\(transcript.id)")
                    .help("Summarize topics, unanswered questions, and tasks")
                }
            }

            Divider().frame(height: 20)
            if isDeleting {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Deleting cloud transcript")
                    .frame(width: 28)
            } else {
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Image(systemName: "trash")
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(isProcessing)
                .foregroundStyle(isHighlighted ? highlightedText : .red)
                .accessibilityLabel(transcript.isMeetingSummary
                                    ? "Delete cloud meeting summary"
                                    : "Delete cloud transcript")
                .accessibilityIdentifier("history-delete-\(transcript.id)")
                .help(transcript.isMeetingSummary
                      ? "Delete this meeting summary from cloud history"
                      : "Delete this transcript from cloud history")
            }
        }
        .padding(.horizontal, 8)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(isHighlighted ? Color(nsColor: .selectedContentBackgroundColor) : .clear)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onDisappear { isHovered = false }
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            copied = nil
        }
    }
}
