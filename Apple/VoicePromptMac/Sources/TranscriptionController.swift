import Foundation
import OSLog
import VoicePromptKit

enum QuickTranscriptionDefaults {
    static let refine = "refineQuickTranscription"
    static let refinementInstructions = "quickTranscriptionRefinementInstructions"
    static let liveTranscription = "liveQuickTranscription"
    static let meetingHelper = "meetingHelperQuickTranscription"
    static let maximumRefinementInstructionLength = 4_000

    static func shouldRefine(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: refine) == nil || defaults.bool(forKey: refine)
    }

    static func shouldTranscribeLive(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: liveTranscription) == nil || defaults.bool(forKey: liveTranscription)
    }

    static func shouldUseMeetingHelper(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: meetingHelper)
    }
}

@MainActor
final class TranscriptionController: ObservableObject {
    enum CaptureState: Equatable {
        case idle
        case listening
        case starting
    }

    enum ProcessingPhase: Equatable {
        case transcribing
        case refining
    }

    @Published private(set) var captureState: CaptureState = .idle
    @Published private(set) var level = 0.04
    @Published private(set) var recordingDuration: TimeInterval = 0
    @Published private(set) var activeTranscriptions = 0
    @Published private(set) var lastError: String?
    /// Live dictation text for the current recording: confirmed words followed by provisional ones.
    @Published private(set) var liveText = ""
    /// Whether the current recording is being transcribed live, even before the first words arrive.
    @Published private(set) var isLiveTranscriptionActive = false
    @Published private(set) var meetingHelperEnabled = false
    @Published private(set) var meetingInsights: [MeetingInsight] = []
    @Published private(set) var unreadMeetingInsights = 0
    @Published private(set) var meetingHelperError: String?
    @Published private(set) var meetingHelperIsAnalyzing = false
    /// Items the latest analysis added or changed, highlighted briefly in the HUD.
    @Published private(set) var highlightedMeetingInsightIDs: Set<String> = []
    @Published private var processingPhases: [UUID: ProcessingPhase] = [:]
    @Published private var refinementRequests: Set<UUID> = []

    private let recorder: any QuickRecording
    private var captureID: UUID?
    private let streamConnector: (any DictationStreamConnecting)?
    private var stream: DictationStreamSession?
    private var liveTextTask: Task<Void, Never>?
    private var confirmedTextTask: Task<Void, Never>?
    private var meetingWindow = MeetingTranscriptWindow()
    private var meetingLedger = MeetingLedger()
    /// At most one analysis runs at a time so each one sees the minutes the previous one produced.
    private var meetingAnalysisTask: Task<Void, Never>?
    private var meetingDueTask: Task<Void, Never>?
    private var meetingHighlightTask: Task<Void, Never>?
    private var meetingAnalysisGeneration = UUID()
    private var meetingFlushRequested = false
    private let now: () -> Date
    private let client: APIClient
    private let synchronizer: CompletionSynchronizer
    private let clipboard: any ClipboardWriting
    private let defaults: UserDefaults
    private let fileManager: FileManager
    private let logger = Logger(subsystem: "com.michalmar.voiceprompt.macos", category: "QuickTranscription")

    static var recordingDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "VoicePrompt/QuickRecordings", directoryHint: .isDirectory)
    }

    var isVisible: Bool {
        captureState != .idle || activeTranscriptions > 0 || lastError != nil
    }

    var showsLiveText: Bool {
        captureState == .listening && isLiveTranscriptionActive
    }

    var recordingTime: String {
        Duration.seconds(Int(recordingDuration))
            .formatted(.time(pattern: .minuteSecond(padMinuteToLength: 2)))
    }

    var displayedProcessingPhase: ProcessingPhase {
        refiningTranscriptions > 0 ? .refining : .transcribing
    }

    var refiningTranscriptions: Int {
        processingPhases.values.count { $0 == .refining }
    }

    var refinementRequestedTranscriptions: Int {
        refinementRequests.count
    }

    init(
        client: APIClient,
        synchronizer: CompletionSynchronizer,
        clipboard: (any ClipboardWriting)? = nil,
        defaults: UserDefaults = .standard,
        recorder: (any QuickRecording)? = nil,
        fileManager: FileManager = .default,
        streamConnector: (any DictationStreamConnecting)? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.now = now
        self.client = client
        self.synchronizer = synchronizer
        self.clipboard = clipboard ?? SystemClipboard()
        self.defaults = defaults
        self.fileManager = fileManager
        self.recorder = recorder ?? QuickRecordingEngine(directory: Self.recordingDirectory)
        self.streamConnector = streamConnector
        meetingHelperEnabled = QuickTranscriptionDefaults.shouldUseMeetingHelper(in: defaults)
    }

    func startListening() async {
        guard captureState == .idle else { return }
        synchronizer.prepareImmediateDelivery()
        let captureID = UUID()
        self.captureID = captureID
        recordingDuration = 0
        level = 0.04
        resetMeetingHelper()
        captureState = .starting
        lastError = nil
        let stream = startStream()
        do {
            try await recorder.start(
                meterChanged: { [weak self] reading in
                    guard let self, self.captureID == captureID, self.captureState == .listening else { return }
                    self.level = reading.level
                    self.recordingDuration = reading.duration
                },
                audioCaptured: { pcm in stream?.append(pcm) }
            )
            guard self.captureID == captureID else {
                stream?.cancel()
                return
            }
            captureState = .listening
        } catch {
            stream?.cancel()
            guard self.captureID == captureID else { return }
            self.captureID = nil
            endLiveText()
            captureState = .idle
            report(error)
        }
    }

    func stopListening() async {
        guard captureState == .listening else { return }
        let stream = self.stream
        do {
            let recording = try await recorder.stop()
            captureID = nil
            submitMeetingAnalysis(force: true)
            endLiveText()
            captureState = .idle
            level = 0.04
            recordingDuration = 0
            let refine = QuickTranscriptionDefaults.shouldRefine(in: defaults)
            let refinementInstructions = refine
                ? defaults.string(forKey: QuickTranscriptionDefaults.refinementInstructions) ?? ""
                : ""
            activeTranscriptions += 1
            processingPhases[recording.sessionID] = .transcribing
            if refine {
                refinementRequests.insert(recording.sessionID)
            }
            Task { [weak self] in
                guard let self else {
                    stream?.cancel()
                    return
                }
                await self.transcribe(
                    recording,
                    stream: stream,
                    refine: refine,
                    refinementInstructions: refinementInstructions
                )
            }
        } catch {
            stream?.cancel()
            captureID = nil
            endLiveText()
            captureState = .idle
            level = 0.04
            recordingDuration = 0
            report(error)
        }
    }

    func cancelListening() async {
        guard captureState != .idle else { return }
        captureID = nil
        stream?.cancel()
        cancelMeetingAnalysis()
        endLiveText()
        do {
            try await recorder.cancel()
        } catch {
            report(error)
        }
        captureState = .idle
        level = 0.04
        recordingDuration = 0
    }

    func dismissError() {
        lastError = nil
    }

    func show(_ error: any Error) {
        report(error)
    }

    func setMeetingHelperEnabled(_ enabled: Bool) {
        meetingHelperEnabled = enabled
        defaults.set(enabled, forKey: QuickTranscriptionDefaults.meetingHelper)
        if enabled {
            submitMeetingAnalysis(force: false)
        } else {
            cancelMeetingAnalysis(clearInsights: false)
        }
    }

    func markMeetingInsightsSeen() {
        unreadMeetingInsights = 0
    }

    func copyMeetingInsightsAsMarkdown() {
        let markdown = MeetingInsightsMarkdown.render(meetingInsights)
        guard !markdown.isEmpty else { return }
        clipboard.copy(markdown)
    }

    func deleteMeetingInsight(id: String) {
        meetingLedger.delete(id: id)
        meetingInsights = meetingLedger.items
        highlightedMeetingInsightIDs.remove(id)
        unreadMeetingInsights = min(unreadMeetingInsights, meetingInsights.count)
    }

    /// Starts live dictation for a new recording when it is enabled and available.
    private func startStream() -> DictationStreamSession? {
        guard let streamConnector, QuickTranscriptionDefaults.shouldTranscribeLive(in: defaults) else {
            return nil
        }
        let stream = DictationStreamSession(connector: streamConnector)
        self.stream = stream
        isLiveTranscriptionActive = true
        liveTextTask = Task { [weak self] in
            for await text in stream.updates {
                guard let self, self.stream === stream else { return }
                self.liveText = text
            }
            // Updates end mid-recording only when live dictation failed for good; stopping then uploads
            // the audio, so the HUD returns to its recording-only layout.
            guard let self, self.stream === stream else { return }
            self.liveText = ""
            self.isLiveTranscriptionActive = false
        }
        confirmedTextTask = Task { [weak self] in
            for await text in stream.confirmedUpdates {
                guard let self, self.stream === stream else { return }
                // Collected even while the helper is off, so turning it on mid-meeting has context.
                self.meetingWindow.ingest(confirmedText: text, now: self.now())
                self.submitMeetingAnalysis(force: false)
            }
        }
        stream.start()
        return stream
    }

    private func endLiveText() {
        stream = nil
        liveTextTask?.cancel()
        liveTextTask = nil
        confirmedTextTask?.cancel()
        confirmedTextTask = nil
        liveText = ""
        isLiveTranscriptionActive = false
    }

    private func resetMeetingHelper() {
        cancelMeetingAnalysis()
        meetingWindow = MeetingTranscriptWindow()
    }

    /// Stops pending analysis work. Uncommitted text stays pending, so it is analyzed again if the helper resumes.
    private func cancelMeetingAnalysis(clearInsights: Bool = true) {
        meetingAnalysisGeneration = UUID()
        meetingAnalysisTask?.cancel()
        meetingAnalysisTask = nil
        meetingDueTask?.cancel()
        meetingDueTask = nil
        meetingFlushRequested = false
        meetingHelperIsAnalyzing = false
        meetingHelperError = nil
        if clearInsights {
            meetingLedger = MeetingLedger()
            meetingInsights = []
            unreadMeetingInsights = 0
            meetingHighlightTask?.cancel()
            highlightedMeetingInsightIDs = []
        }
    }

    /// Sends the next analysis when one is due. A forced flush, requested when recording stops, analyzes the
    /// remaining text as soon as any running analysis finishes.
    private func submitMeetingAnalysis(force: Bool) {
        if force { meetingFlushRequested = true }
        guard meetingAnalysisTask == nil,
              meetingHelperEnabled,
              isLiveTranscriptionActive || meetingFlushRequested
        else { return }
        let flush = meetingFlushRequested
        meetingFlushRequested = false
        meetingDueTask?.cancel()
        meetingDueTask = nil
        guard let snapshot = meetingWindow.nextSnapshot(now: now(), force: flush) else {
            scheduleMeetingAnalysisWhenDue()
            return
        }
        let request = MeetingAnalysisRequest(
            digest: snapshot.digest,
            expiredTranscript: snapshot.expiredTranscript,
            transcript: snapshot.transcript,
            newTranscript: snapshot.newTranscript,
            items: meetingLedger.requestItems,
            dismissed: meetingLedger.dismissed
        )
        let generation = meetingAnalysisGeneration
        meetingHelperIsAnalyzing = true
        meetingAnalysisTask = Task { [weak self] in
            guard let self else { return }
            let analysis: MeetingAnalysis
            do {
                analysis = try await client.analyzeMeeting(request)
            } catch {
                guard !Task.isCancelled, generation == meetingAnalysisGeneration else { return }
                meetingAnalysisTask = nil
                meetingHelperIsAnalyzing = false
                meetingHelperError = error.localizedDescription
                logger.error("Meeting helper analysis failed: \(error.localizedDescription, privacy: .private)")
                return
            }
            guard !Task.isCancelled, generation == meetingAnalysisGeneration else { return }
            meetingAnalysisTask = nil
            meetingHelperIsAnalyzing = false
            meetingHelperError = nil
            meetingWindow.commit(snapshot, digest: analysis.digest)
            applyMeetingOperations(analysis.operations)
            submitMeetingAnalysis(force: false)
        }
    }

    /// Re-checks pending text once it is due by time, so speech followed by silence is still analyzed.
    private func scheduleMeetingAnalysisWhenDue() {
        guard isLiveTranscriptionActive, let delay = meetingWindow.secondsUntilDue(now: now()) else { return }
        meetingDueTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(delay, 1)))
            guard !Task.isCancelled, let self else { return }
            meetingDueTask = nil
            submitMeetingAnalysis(force: false)
        }
    }

    private func applyMeetingOperations(_ operations: [MeetingOperation]) {
        let changed = meetingLedger.apply(operations)
        guard !changed.isEmpty else { return }
        meetingInsights = meetingLedger.items
        unreadMeetingInsights += changed.count
        highlightedMeetingInsightIDs.formUnion(changed)
        meetingHighlightTask?.cancel()
        meetingHighlightTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.highlightedMeetingInsightIDs = []
        }
    }

    private func transcribe(
        _ recording: QuickRecordingEngine.Result,
        stream: DictationStreamSession?,
        refine: Bool,
        refinementInstructions: String
    ) async {
        let phaseMonitor = refine
            ? Task { [weak self] in
                await self?.monitorProcessingPhase(sessionID: recording.sessionID)
            }
            : nil
        defer {
            phaseMonitor?.cancel()
            activeTranscriptions -= 1
            processingPhases.removeValue(forKey: recording.sessionID)
            refinementRequests.remove(recording.sessionID)
        }
        do {
            let transcript: Transcript
            // Streamed text skips the audio upload; anything else falls back to batch transcription.
            if let text = await stream?.finish(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                transcript = try await client.createDictationTranscript(
                    sessionID: recording.sessionID,
                    text: text,
                    refine: refine,
                    customRefinementInstructions: refinementInstructions
                )
            } else {
                transcript = try await client.transcribeImmediately(
                    sessionID: recording.sessionID,
                    audioURL: recording.fileURL,
                    durationMilliseconds: recording.durationMilliseconds,
                    refine: refine,
                    customRefinementInstructions: refinementInstructions
                )
            }
            if refine && transcript.refined != true {
                throw RefinementConfirmationError()
            }
            await synchronizer.receiveImmediate(transcript)
            do {
                try fileManager.removeItem(at: recording.fileURL)
            } catch {
                report(QuickRecordingEngine.RecordingError.cleanupFailed(
                    fileURL: recording.fileURL, underlying: error
                ))
            }
        } catch {
            report(error, retainedAudioURL: recording.fileURL)
        }
    }

    private struct RefinementConfirmationError: LocalizedError {
        var errorDescription: String? {
            "The backend did not confirm the requested refinement."
        }
    }

    private func monitorProcessingPhase(sessionID: UUID) async {
        while !Task.isCancelled {
            do {
                let session = try await client.recordingSession(id: sessionID)
                if session.status == .refining {
                    guard processingPhases[sessionID] != nil else { return }
                    processingPhases[sessionID] = .refining
                } else if session.status == .completed || session.status == .failed {
                    return
                }
            } catch APIClient.Error.server(status: 404, detail: _) {
                // The immediate request may not have created its session yet.
            } catch is CancellationError {
                return
            } catch {
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
        }
    }

    private func report(_ error: any Error, retainedAudioURL: URL? = nil) {
        let message = error.localizedDescription
            + (retainedAudioURL.map { "\nAudio saved at: \($0.path)" } ?? "")
        lastError = message
        logger.error("Quick transcription failed: \(message, privacy: .private)")
    }
}
