import SwiftUI
import VoicePromptKit

struct TranscriptMenuItem: View {
    let transcript: Transcript
    let isDeleting: Bool
    let isProcessing: Bool
    let copy: () -> Void
    let process: () -> Void
    let delete: () -> Void
    @State private var copied = false
    @State private var isHovered = false

    private var isHighlighted: Bool { isHovered && !isDeleting }
    private var highlightedText: Color { Color(nsColor: .selectedMenuItemTextColor) }

    static func preview(_ markdown: String) -> String {
        let text = markdown.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return "Empty transcript" }
        return text.count > 80 ? String(text.prefix(80)) + "..." : text
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                copy()
                copied = true
            } label: {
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
                        if copied {
                            Label("Copied", systemImage: "checkmark")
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
                                ? "Meeting summary: \(transcript.markdown)"
                                : transcript.markdown)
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

            if isDeleting {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Deleting cloud transcript")
                    .frame(width: 28)
            } else {
                Button(role: .destructive, action: delete) {
                    Image(systemName: "trash")
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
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
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            copied = false
        }
    }
}
