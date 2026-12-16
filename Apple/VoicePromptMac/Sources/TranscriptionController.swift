import AppKit
import Combine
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
        case idle, starting, listening, stopping
    }

    enum ProcessingPhase: Equatable {
        case finishing, transcribing, refining
    }

    @Published private(set) var captureState: CaptureState = .idle
    @Published private(set) var level = 0.04
    @Published private(set) var recordingDuration: TimeInterval = 0
    @Published private(set) var lastError: String?
    @Published private(set) var deliveryMessage: String?
    @Published private(set) var liveText = ""
    @Published private(set) var confirmedText = ""
    @Published private(set) var isLiveTranscriptionActive = false
    @Published private(set) var isReconnecting = false
    @Published private(set) var isMicrophoneInterrupted = false
    @Published private(set) var audioIncomplete = false
    @Published private(set) var meetingHelperEnabled = false
    @Published private(set) var localRecordings: [LocalRecording] = []
    @Published private var processingPhases: [UUID: ProcessingPhase] = [:]
    @Published private var refinementRequests: Set<UUID> = []
    private(set) var isMicrophoneDenied = false
    private(set) var errorTitle = "Recording issue"
    let notesStore: MeetingNotesStore

    private let recorder: any QuickRecording
    private var captureID: UUID?
    private var captureGeneration = 0
    private var delivery: ImmediateDelivery?
    private var foregroundID: UUID?
    private var lastRecording: LocalRecording?
    private var deliveredID: UUID?
    private var messageTask: Task<Void, Never>?
    private let streamConnector: (any DictationStreamConnecting)?
    private var stream: DictationStreamSession?
    private var streamTasks: [Task<Void, Never>] = []
    private var meeting: MeetingSession?
    private var meetingChanges: AnyCancellable?
    private var notesChanges: AnyCancellable?
    private var finishingMeetings: [UUID: MeetingSession] = [:]
    private let now: () -> Date
    private let client: APIClient
    private let synchronizer: CompletionSynchronizer
    private let defaults: UserDefaults
    private let fileManager: FileManager
    private let recovery: RecordingRecovery
    private let logger = Logger(subsystem: "com.michalmar.voiceprompt.macos", category: "QuickTranscription")

    static var recordingDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "VoicePrompt/QuickRecordings", directoryHint: .isDirectory)
    }

    var isVisible: Bool {
        captureState != .idle || foregroundPhase != nil || lastError != nil || deliveryMessage != nil
    }

    var showsLiveText: Bool {
        captureState == .listening && (isLiveTranscriptionActive || !confirmedText.isEmpty)
    }

    var recordingTime: String {
        Duration.seconds(Int(recordingDuration))
            .formatted(.time(pattern: .minuteSecond(padMinuteToLength: 2)))
    }

    private var foregroundPhase: ProcessingPhase? { foregroundID.flatMap { processingPhases[$0] } }
    var displayedProcessingPhase: ProcessingPhase { foregroundPhase ?? .transcribing }
    var activeTranscriptions: Int { processingPhases.count }
    var refiningTranscriptions: Int { processingPhases.values.count { $0 == .refining } }
    var refinementRequestedTranscriptions: Int { refinementRequests.count }
    var meetingInsights: [MeetingInsight] { meeting?.insights ?? [] }
    var highlightedMeetingInsightIDs: Set<String> { meeting?.highlightedIDs ?? [] }
    var unreadMeetingInsights: Int { meeting?.unreadCount ?? 0 }
    var meetingHelperError: String? { meeting?.error }
    var meetingHelperIsAnalyzing: Bool { meeting?.isAnalyzing == true }
    var canUndoMeetingDeletion: Bool { meeting?.canUndoDeletion == true }
    var requiresSignIn: Bool { synchronizer.requiresSignIn || lastRecording?.needsSignIn == true }
    var hasLastRecording: Bool { lastRecording?.hasAudio == true }
    var canRetryLastFailure: Bool { lastRecording?.canRetry == true }
    var canCopyDelivery: Bool { deliveredID != nil }
    private var pasteEnabled: Bool {
        defaults.object(forKey: "pasteQuickTranscription") == nil || defaults.bool(forKey: "pasteQuickTranscription")
    }
    var targetDescription: String {
        if meetingHelperEnabled { return "Choose notes or transcript after Stop" }
        return pasteEnabled ? delivery?.targetDescription ?? "Clipboard only" : "Clipboard only"
    }

    init(
        client: APIClient,
        synchronizer: CompletionSynchronizer,
        defaults: UserDefaults = .standard,
        recorder: (any QuickRecording)? = nil,
        fileManager: FileManager = .default,
        streamConnector: (any DictationStreamConnecting)? = nil,
        now: @escaping () -> Date = Date.init,
        recoveryDirectory: URL? = nil
    ) {
        self.now = now
        self.client = client
        self.synchronizer = synchronizer
        self.defaults = defaults
        self.fileManager = fileManager
        self.recorder = recorder ?? QuickRecordingEngine(directory: Self.recordingDirectory)
        self.streamConnector = streamConnector
        self.notesStore = MeetingNotesStore(defaults: defaults, now: now)
        self.recovery = RecordingRecovery(directory: recoveryDirectory ?? Self.recordingDirectory.appending(path: "Recovery"))
        meetingHelperEnabled = QuickTranscriptionDefaults.shouldUseMeetingHelper(in: defaults)
        localRecordings = recovery.load { [weak self] error in self?.show(error) }
        notesChanges = notesStore.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        synchronizer.onRemoveTranscript = { [weak self] id in
            self?.notesStore.remove(id: id)
            if self?.deliveredID == id { self?.dismissDelivery() }
        }
        synchronizer.onSignOut = { [weak self] in
            guard let self else { return }
            self.notesStore.removeAll()
            self.dismissDelivery()
            self.stream?.cancel()
            self.meeting?.cancel()
            self.meeting = nil
            for session in self.finishingMeetings.values { session.cancel() }
            self.finishingMeetings.removeAll()
        }
    }

    func toggleRecording() async {
        switch captureState {
        case .idle: await startListening()
        case .starting: await cancelListening()
        case .listening: await stopListening()
        case .stopping: break
        }
    }

    func startListening() async {
        guard captureState == .idle else { return }
        dismissDelivery()
        dismissError()
        foregroundID = nil
        guard !synchronizer.requiresSignIn else {
            errorTitle = "Sign in to transcribe"
            lastError = "Sign in with Microsoft before starting a recording."
            return
        }
        let captureID = UUID()
        self.captureID = captureID
        captureGeneration = synchronizer.accountGeneration
        captureState = .starting
        delivery = synchronizer.prepareImmediateDelivery()
        let meeting = MeetingSession(client: client, now: now)
        meeting.setEnabled(meetingHelperEnabled)
        self.meeting = meeting
        meetingChanges = meeting.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        let stream = startStream()
        do {
            try await recorder.start(
                meterChanged: { [weak self] reading in
                    guard let self, self.captureID == captureID, self.captureState == .listening else { return }
                    self.level = reading.isInterrupted ? 0.04 : reading.level
                    self.recordingDuration = reading.duration
                    self.isMicrophoneInterrupted = reading.isInterrupted
                    self.audioIncomplete = reading.audioIncomplete
                },
                audioCaptured: { pcm in stream?.append(pcm) }
            )
            guard self.captureID == captureID else { return }
            captureState = .listening
        } catch {
            guard self.captureID == captureID else { return }
            abandonCapture()
            show(error)
        }
    }

    func resumeMicrophone() async {
        guard captureState == .listening, isMicrophoneInterrupted else { return }
        let id = captureID
        do {
            try await recorder.resume()
        } catch {
            guard captureID == id else { return }
            logger.error("Microphone recovery failed: \(error.localizedDescription, privacy: .private)")
            isMicrophoneInterrupted = true
        }
    }

    func stopListening() async {
        guard captureState == .listening, let delivery else { return }
        captureState = .stopping
        let refine = QuickTranscriptionDefaults.shouldRefine(in: defaults)
        let instructions = refine ? defaults.string(forKey: QuickTranscriptionDefaults.refinementInstructions) ?? "" : ""
        let paste = pasteEnabled
        let meeting = meetingHelperEnabled ? self.meeting : nil
        let stream = self.stream
        do {
            let result = try await recorder.stop()
            let record = LocalRecording(
                id: result.sessionID, fileURL: result.fileURL, createdAt: now(),
                durationMilliseconds: result.durationMilliseconds, refine: refine,
                instructions: instructions, audioIncomplete: result.audioIncomplete
            )
            resetCapture()
            foregroundID = record.id
            guard captureGeneration == synchronizer.accountGeneration else {
                stream?.cancel()
                synchronizer.endCapture(delivery)
                retain(record, error: EntraCredentialProvider.Error.signInRequired)
                return
            }
            if let meeting { finishingMeetings[record.id] = meeting }
            submit(record, stream: stream, delivery: delivery, paste: paste, meeting: meeting)
        } catch {
            abandonCapture()
            show(error)
        }
    }

    func cancelListening() async {
        guard captureState == .listening || captureState == .starting else { return }
        captureState = .stopping
        captureID = nil
        stream?.cancel()
        do { try await recorder.cancel() }
        catch { show(error) }
        abandonCapture()
    }

    private func abandonCapture() {
        stream?.cancel()
        meeting?.cancel()
        if let delivery { synchronizer.endCapture(delivery) }
        resetCapture()
    }

    private func resetCapture() {
        captureID = nil
        delivery = nil
        meetingChanges = nil
        meeting = nil
        stream = nil
        streamTasks.forEach { $0.cancel() }
        streamTasks.removeAll()
        liveText = ""
        confirmedText = ""
        isLiveTranscriptionActive = false
        isReconnecting = false
        isMicrophoneInterrupted = false
        audioIncomplete = false
        level = 0.04
        recordingDuration = 0
        captureState = .idle
    }

    func setMeetingHelperEnabled(_ enabled: Bool) {
        meetingHelperEnabled = enabled
        defaults.set(enabled, forKey: QuickTranscriptionDefaults.meetingHelper)
        meeting?.setEnabled(enabled)
    }

    func markMeetingInsightSeen(id: String) { meeting?.markSeen(id: id) }
    func deleteMeetingInsight(id: String) { meeting?.delete(id: id) }
    func undoMeetingDeletion() { meeting?.undoDeletion() }

    func copyMeetingInsightsAsMarkdown() {
        let markdown = MeetingInsightsMarkdown.render(meetingInsights)
        guard !markdown.isEmpty else { return }
        synchronizer.copyText(markdown)
    }

    func copyNotes(for transcript: Transcript) -> Bool {
        guard let notes = notesStore.notes(for: transcript), !notes.items.isEmpty else { return false }
        return synchronizer.copyText(notes.markdown)
    }

    func copyOriginal(_ recording: LocalRecording) -> Bool {
        guard let text = recording.confirmedText else { return false }
        return synchronizer.copyText(text)
    }

    private func startStream() -> DictationStreamSession? {
        guard let streamConnector, QuickTranscriptionDefaults.shouldTranscribeLive(in: defaults) else { return nil }
        let stream = DictationStreamSession(connector: streamConnector)
        self.stream = stream
        isLiveTranscriptionActive = true
        streamTasks = [
            Task { [weak self] in
                for await text in stream.updates {
                    guard let self, self.stream === stream else { return }
                    self.liveText = text
                }
                guard let self, self.stream === stream else { return }
                self.isLiveTranscriptionActive = false
                self.isReconnecting = false
                self.liveText = self.confirmedText
            },
            Task { [weak self] in
                for await text in stream.confirmedUpdates {
                    guard let self, self.stream === stream else { return }
                    self.confirmedText = text
                    if !self.isLiveTranscriptionActive { self.liveText = text }
                    self.meeting?.ingest(text)
                }
            },
            Task { [weak self] in
                for await reconnecting in stream.reconnecting {
                    guard let self, self.stream === stream, self.isLiveTranscriptionActive else { return }
                    self.isReconnecting = reconnecting
                }
            }
        ]
        stream.start()
        return stream
    }

    func signIn() async {
        await synchronizer.signIn()
        guard synchronizer.isSignedIn, synchronizer.lastError == nil else { return }
        dismissError()
        for index in localRecordings.indices where localRecordings[index].needsSignIn {
            localRecordings[index].needsSignIn = false
        }
    }

    func showLastRecording() {
        if let lastRecording { NSWorkspace.shared.activateFileViewerSelecting([lastRecording.fileURL]) }
    }

    func retryLastFailure() async {
        if let lastRecording { await retry(lastRecording) }
    }

    func retry(_ recording: LocalRecording) async {
        guard recording.canRetry, processingPhases[recording.id] == nil,
              localRecordings.contains(where: { $0.id == recording.id }) else { return }
        if recording.needsSignIn || synchronizer.requiresSignIn {
            await signIn()
            guard synchronizer.isSignedIn, synchronizer.lastError == nil else { return }
        }
        guard processingPhases[recording.id] == nil,
              localRecordings.contains(where: { $0.id == recording.id && $0.canRetry }) else { return }
        if captureState == .idle {
            dismissError()
            dismissDelivery()
            foregroundID = recording.id
        }
        submit(recording, stream: nil, delivery: nil, paste: false, meeting: nil)
    }

    func isProcessing(_ id: UUID) -> Bool { processingPhases[id] != nil }

    private func submit(
        _ recording: LocalRecording, stream: DictationStreamSession?, delivery: ImmediateDelivery?,
        paste: Bool, meeting: MeetingSession?
    ) {
        let generation = synchronizer.accountGeneration
        synchronizer.beginProcessing(sessionID: recording.id)
        if let meeting { notesStore.stage(meeting.insights, sessionID: recording.id) }
        if delivery != nil { checkpoint(recording) }
        processingPhases[recording.id] = stream == nil ? .transcribing : .finishing
        if recording.refine { refinementRequests.insert(recording.id) }
        Task {
            defer {
                synchronizer.finishProcessing(delivery)
                processingPhases.removeValue(forKey: recording.id)
                refinementRequests.remove(recording.id)
            }
            var job = recording
            if let stream, let text = await stream.finish(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                job.confirmedText = text
                checkpoint(job)
            }
            guard generation == synchronizer.accountGeneration else {
                retain(job, error: EntraCredentialProvider.Error.signInRequired)
                return
            }
            if let meeting {
                let text = job.confirmedText
                Task {
                    defer { finishingMeetings.removeValue(forKey: recording.id) }
                    let notes = await meeting.finish(confirmedText: text)
                    guard synchronizer.accountGeneration == generation else { return }
                    notesStore.finish(notes, sessionID: recording.id)
                }
            }
            if job.confirmedText == nil { processingPhases[job.id] = .transcribing }
            do {
                guard job.canRetry else { throw RecordingFailure.incomplete }
                let transcript = try await transcribe(job, retrying: delivery == nil)
                guard generation == synchronizer.accountGeneration else {
                    throw EntraCredentialProvider.Error.signInRequired
                }
                let message = await synchronizer.receiveImmediate(
                    transcript, delivery: meeting == nil ? delivery : nil, paste: paste
                )
                if synchronizer.accountGeneration == generation,
                   synchronizer.history.contains(where: { $0.id == transcript.id }) {
                    notesStore.attach(sessionID: job.id, to: transcript)
                    if foregroundID == job.id, let message {
                        presentDelivery(message, transcript: transcript)
                    }
                } else {
                    finishingMeetings.removeValue(forKey: job.id)?.cancel()
                    notesStore.remove(id: job.id)
                }
                cleanup(job)
            } catch {
                if synchronizer.accountGeneration == generation { synchronizer.recordAuthenticationFailure(error) }
                retain(job, error: error)
            }
        }
    }

    private func checkpoint(_ recording: LocalRecording) {
        // A full disk can break the backup and metadata, but confirmed live text is still usable.
        do { try recovery.save(recording) }
        catch { logger.error("Retry metadata unavailable: \(error.localizedDescription, privacy: .private)") }
    }

    private func transcribe(_ job: LocalRecording, retrying: Bool) async throws -> Transcript {
        let transcript: Transcript
        if retrying, let saved = try await client.recoveredTranscript(for: job.id) {
            transcript = saved
        } else {
            let monitor = job.refine ? Task { await monitorProcessingPhase(sessionID: job.id) } : nil
            defer { monitor?.cancel() }
            if let text = job.confirmedText {
                transcript = try await client.createDictationTranscript(
                    sessionID: job.id, text: text, refine: job.refine, customRefinementInstructions: job.instructions
                )
            } else {
                transcript = try await client.transcribeImmediately(
                    sessionID: job.id, audioURL: job.fileURL, durationMilliseconds: job.durationMilliseconds,
                    refine: job.refine, customRefinementInstructions: job.instructions
                )
            }
        }
        if job.refine && transcript.refined != true { throw RecordingFailure.unconfirmed }
        return transcript
    }

    private enum RecordingFailure: LocalizedError {
        case incomplete, unconfirmed
        var errorDescription: String? {
            switch self {
            case .incomplete: "The audio file is incomplete and live dictation could not confirm the full text."
            case .unconfirmed: "The backend did not confirm the requested refinement."
            }
        }
    }

    private func monitorProcessingPhase(sessionID: UUID) async {
        while !Task.isCancelled {
            do {
                let session = try await client.recordingSession(id: sessionID)
                guard !Task.isCancelled else { return }
                if session.status == .refining {
                    processingPhases[sessionID] = .refining
                    return
                } else if session.status == .completed || session.status == .failed {
                    return
                }
            } catch APIClient.Error.server(status: 404, detail: _) {
                // The immediate request may not have created its session yet.
            } catch is CancellationError {
                return
            } catch {
                logger.debug("Phase update unavailable: \(error.localizedDescription, privacy: .private)")
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    func removeLocalRecording(_ recording: LocalRecording) {
        guard !isProcessing(recording.id), localRecordings.contains(where: { $0.id == recording.id }) else { return }
        if lastRecording?.id == recording.id { dismissError() }
        do {
            if recording.hasAudio { try fileManager.trashItem(at: recording.fileURL, resultingItemURL: nil) }
            try recovery.remove(recording.id)
            finishingMeetings.removeValue(forKey: recording.id)?.cancel()
            notesStore.remove(id: recording.id)
            localRecordings.removeAll { $0.id == recording.id }
        } catch {
            retain(recording, error: error)
        }
    }

    private func cleanup(_ recording: LocalRecording) {
        do {
            if fileManager.fileExists(atPath: recording.fileURL.path) {
                try fileManager.removeItem(at: recording.fileURL)
            }
            try recovery.remove(recording.id)
            localRecordings.removeAll { $0.id == recording.id }
        } catch {
            var job = recording
            job.cleanupOnly = true
            job.confirmedText = nil
            retain(job, error: QuickRecordingEngine.RecordingError.cleanupFailed(fileURL: job.fileURL, underlying: error))
        }
    }

    private func retain(_ recording: LocalRecording, error: Error) {
        var job = recording
        job.needsSignIn = false
        if case EntraCredentialProvider.Error.signInRequired = error { job.needsSignIn = true }
        if case APIClient.Error.server(status: 401, detail: _) = error { job.needsSignIn = true }
        job.failure = error.localizedDescription
        do { try recovery.save(job) }
        catch { job.failure = "\(job.failure ?? "")\nCould not save retry details: \(error.localizedDescription)" }
        localRecordings.removeAll { $0.id == job.id }
        localRecordings.insert(job, at: 0)
        logger.error("Recording needs attention: \(job.failure ?? "", privacy: .private)")
        guard foregroundID == job.id, captureState == .idle else { return }
        dismissDelivery()
        lastRecording = job
        errorTitle = job.title
        let location = job.cleanupOnly || !job.hasAudio
            ? "" : "\n\(job.audioIncomplete ? "Partial audio" : "Audio saved at"): \(job.fileURL.path)"
        lastError = (job.failure ?? job.title) + location
    }

    func show(_ error: Error) {
        if case QuickRecordingEngine.RecordingError.microphoneDenied = error {
            isMicrophoneDenied = true
            errorTitle = "Microphone access required"
        }
        lastError = error.localizedDescription
        logger.error("Recording failed: \(error.localizedDescription, privacy: .private)")
    }

    func dismissError() {
        lastRecording = nil
        isMicrophoneDenied = false
        errorTitle = "Recording issue"
        lastError = nil
    }

    private func presentDelivery(_ message: DeliveryFeedback, transcript: Transcript) {
        dismissDelivery()
        deliveredID = message == .history ? transcript.id : nil
        deliveryMessage = message.rawValue
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.dismissDelivery() }
        }
    }

    func copyDelivery() {
        guard let transcript = synchronizer.history.first(where: { $0.id == deliveredID }) else { return }
        if synchronizer.copy(transcript) { dismissDelivery() }
    }

    func dismissDelivery() {
        messageTask?.cancel()
        deliveredID = nil
        deliveryMessage = nil
    }
}
