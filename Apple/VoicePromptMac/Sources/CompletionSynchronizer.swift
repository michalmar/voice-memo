import AppKit
import AuthenticationServices
import Foundation
import OSLog
import UserNotifications
import VoicePromptKit

@MainActor protocol ClipboardWriting {
    var changeCount: Int { get }
    var string: String? { get }
    func copy(_ text: String)
}
@MainActor protocol NotificationSending { func completed() async }

enum DeliveryFeedback: String {
    case clipboard = "Copied · ⌘V"
    case history = "Ready in history · Copy"
}

@MainActor
struct ImmediateDelivery {
    fileprivate let order: Int
    fileprivate let generation: Int
    fileprivate let clipboardVersion: Int
    fileprivate let target: TextPasteTarget
    var targetDescription: String {
        switch target {
        case .noTarget: return "History only"
        case .permissionRequired: return "Clipboard only"
        case let .field(name, _, _): return "Paste into \(name)"
        }
    }
}

struct SystemClipboard: ClipboardWriting {
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }
    var string: String? { pasteboard.string(forType: .string) }

    func copy(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

struct SystemNotifications: NotificationSending {
    func completed() async {
        let center = UNUserNotificationCenter.current()
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        let content = UNMutableNotificationContent()
        content.title = "VoicePrompt"
        content.body = "A transcription is ready and has been copied."
        content.sound = .default
        try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

@MainActor
final class CompletionSynchronizer: ObservableObject {
    @Published private(set) var history: [Transcript] = []
    @Published private(set) var connected = false
    @Published private(set) var isSignedIn = false
    @Published private(set) var requiresSignIn = false
    @Published private(set) var isSigningIn = false
    @Published private(set) var isSyncing = false
    @Published private(set) var lastError: String?
    @Published private(set) var liveConnected = false
    @Published private(set) var liveError: String?
    @Published private(set) var deletingTranscriptIDs: Set<UUID> = []
    @Published private(set) var deletionError: String?
    @Published private(set) var processingTranscriptIDs: Set<UUID> = []
    @Published private(set) var processingError: String?
    @Published private(set) var pasteError: String?
    var onRemoveTranscript: ((UUID) -> Void)?
    var onSignOut: (() -> Void)?
    var accountGeneration: Int { generation }

    private let client: APIClient
    private let credentials: any CredentialProvider
    private let events: any CompletionEventStreaming
    private let clipboard: any ClipboardWriting
    private let textPaster: any TextPasting
    private let notifications: any NotificationSending
    private let defaults: UserDefaults
    private let signInAction: @MainActor () async throws -> Void
    private let signOutAction: @MainActor () async -> Void
    private let pollInterval: Duration
    private let logger = Logger(subsystem: "com.michalmar.voiceprompt.macos", category: "Sync")
    // The existing copy ledger also remembers history-only deliveries across launches.
    private var handled: Set<UUID> {
        didSet {
            if handled != oldValue {
                defaults.set(handled.map(\.uuidString), forKey: "copiedTranscriptIDs")
            }
        }
    }
    private var localSessions: [String: Date]
    private var captureOrder = 0
    private var currentCapture: Int?
    private var localRequests = 0
    // Ignore stale reads and completion events that were in flight during deletion.
    private var deletedTranscriptIDs: Set<UUID> = []
    private var generation = 0
    private var starting = false
    private var pollTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?

    var status: String {
        if isSigningIn { return "Signing in with Microsoft" }
        if isSyncing { return "Syncing" }
        if connected { return "Connected" }
        return isSignedIn ? "Offline" : "Sign in required"
    }

    init(
        client: APIClient, credentials: any CredentialProvider,
        clipboard: any ClipboardWriting, textPaster: any TextPasting,
        notifications: any NotificationSending,
        defaults: UserDefaults = .standard, events: (any CompletionEventStreaming)? = nil,
        pollInterval: Duration = .seconds(60),
        signIn: @escaping @MainActor () async throws -> Void,
        signOut: @escaping @MainActor () async -> Void
    ) {
        self.client = client
        self.credentials = credentials
        self.events = events ?? EventClient(api: client)
        self.clipboard = clipboard
        self.textPaster = textPaster
        self.notifications = notifications
        self.defaults = defaults
        self.pollInterval = pollInterval
        signInAction = signIn
        signOutAction = signOut
        handled = Set(defaults.stringArray(forKey: "copiedTranscriptIDs")?.compactMap(UUID.init) ?? [])
        let saved = defaults.dictionary(forKey: "localSessionExpiries") as? [String: Date] ?? [:]
        localSessions = saved.filter { $0.value > Date() }
        if saved.count != localSessions.count { defaults.set(localSessions, forKey: "localSessionExpiries") }
    }

    deinit {
        pollTask?.cancel()
        eventTask?.cancel()
    }

    func start() async {
        guard !starting, pollTask == nil else { return }
        starting = true
        defer { starting = false }
        let current = generation
        await reconcile()
        guard generation == current, isSignedIn else { return }
        let pollInterval = pollInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: pollInterval) }
                catch { return }
                guard let self, self.isSignedIn else { return }
                await self.reconcile()
            }
        }
        let events = events
        eventTask = Task { [weak self] in
            await events.connect(
                onConnected: { [weak self] in
                    await self?.eventConnected(generation: current)
                },
                onCompletion: { [weak self] id in
                    await self?.eventCompleted(id: id, generation: current)
                },
                onFailure: { [weak self] message in
                    await self?.eventFailed(message, generation: current)
                }
            )
        }
    }

    func signIn() async {
        guard !isSigningIn else { return }
        isSigningIn = true
        lastError = nil
        do {
            try await signInAction()
            await stopMonitoring()
            isSigningIn = false
            await start()
        } catch {
            isSigningIn = false
            if let failure = error as? ASWebAuthenticationSessionError, failure.code == .canceledLogin {
                lastError = "Microsoft sign-in was canceled."
            } else {
                report(error)
            }
        }
    }

    func signOut() async {
        generation += 1
        requiresSignIn = true
        isSignedIn = false
        currentCapture = nil
        onSignOut?()
        await stopMonitoring()
        await signOutAction()
        history = []
        deletingTranscriptIDs = []
        deletedTranscriptIDs = []
        deletionError = nil
        processingTranscriptIDs = []
        processingError = nil
        connected = false
        lastError = nil
    }

    func stopMonitoring() async {
        pollTask?.cancel()
        eventTask?.cancel()
        pollTask = nil
        eventTask = nil
        await events.disconnect()
        liveConnected = false
        liveError = nil
    }

    func reconcile(automaticallyCopyNewest: Bool = true) async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        let current = generation
        let initialIDs = Set(history.map(\.id))
        let intent = remoteCopyIntent
        do {
            _ = try await credentials.accessToken()
            guard generation == current else { return }
            isSignedIn = true
            requiresSignIn = false
            let summaries = try await client.transcripts()
            let cutoff = Date().addingTimeInterval(-48 * 60 * 60)
            let fetched: [Transcript] = try await withThrowingTaskGroup(of: Transcript?.self) { group in
                for item in summaries where item.createdAt >= cutoff && item.expiresAt > Date() {
                    group.addTask {
                        do { return try await self.client.transcript(id: item.id) }
                        catch APIClient.Error.server(status: 404, detail: _) {
                            // Another device can delete a transcript after it was listed.
                            return nil
                        }
                    }
                }
                return try await group.reduce(into: [Transcript]()) { result, item in
                    if let item { result.append(item) }
                }
            }
            guard generation == current, !Task.isCancelled else { return }
            let knownIDs = Set(history.map(\.id)).union(handled)
            let receivedDuringSync = history.filter { !initialIDs.contains($0.id) }
            let fetchedIDs = Set(fetched.map(\.id))
            let now = Date()
            history = (fetched + receivedDuringSync.filter { !fetchedIDs.contains($0.id) })
                .filter { !deletedTranscriptIDs.contains($0.id) && $0.expiresAt > now }
                .sorted { $0.createdAt > $1.createdAt }
            let remainingIDs = Set(history.map(\.id))
            handled.formIntersection(remainingIDs)
            for id in knownIDs.subtracting(remainingIDs) {
                deletedTranscriptIDs.insert(id)
                onRemoveTranscript?(id)
            }
            connected = true
            lastError = nil
            if automaticallyCopyNewest, let newest = history.first(where: { !$0.isMeetingSummary }) {
                // Older rows seen in this batch must never become "new" when the newest one is removed.
                handled.formUnion(remainingIDs.subtracting([newest.id]))
                await deliverRemote(newest, intent: intent)
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == current, !Task.isCancelled else { return }
            report(error)
        }
    }

    @discardableResult
    func copy(_ transcript: Transcript) -> Bool {
        guard copyText(transcript.markdown) else { return false }
        handled.insert(transcript.id)
        return true
    }

    @discardableResult
    func copyText(_ text: String) -> Bool {
        guard verifiedCopy(text, ifUnchanged: clipboard.changeCount) != nil else {
            pasteError = "Could not verify the clipboard copy. Try copying again."
            return false
        }
        pasteError = nil
        return true
    }

    private struct RemoteCopyIntent: Equatable {
        let captureOrder: Int
        let clipboardVersion: Int
    }

    private var remoteCopyIntent: RemoteCopyIntent? {
        guard currentCapture == nil, localRequests == 0 else { return nil }
        return RemoteCopyIntent(captureOrder: captureOrder, clipboardVersion: clipboard.changeCount)
    }

    private func deliverRemote(_ transcript: Transcript, intent: RemoteCopyIntent?) async {
        guard !transcript.isMeetingSummary, !deletingTranscriptIDs.contains(transcript.id),
              handled.insert(transcript.id).inserted else { return }
        // A conflict is final; the next poll must not perform a delayed clipboard write.
        guard localSessions[transcript.sessionID.uuidString] == nil,
              !history.contains(where: { !$0.isMeetingSummary && $0.createdAt > transcript.createdAt }),
              let intent, intent == remoteCopyIntent,
              verifiedCopy(transcript.markdown, ifUnchanged: intent.clipboardVersion) != nil else { return }
        await notifications.completed()
    }

    private func verifiedCopy(_ text: String, ifUnchanged version: Int) -> Int? {
        guard clipboard.changeCount == version else { return nil }
        clipboard.copy(text)
        let written = clipboard.changeCount
        guard written != version, clipboard.string?.utf16.elementsEqual(text.utf16) == true,
              clipboard.changeCount == written else { return nil }
        return written
    }

    func prepareImmediateDelivery() -> ImmediateDelivery {
        captureOrder += 1
        currentCapture = captureOrder
        return ImmediateDelivery(
            order: captureOrder,
            generation: generation,
            clipboardVersion: clipboard.changeCount,
            target: textPaster.captureTarget()
        )
    }

    func endCapture(_ delivery: ImmediateDelivery) {
        if currentCapture == delivery.order { currentCapture = nil }
    }

    func beginProcessing(sessionID: UUID) {
        localRequests += 1
        // Register before the network request: a push can arrive first, even after a restart.
        let now = Date()
        localSessions = localSessions.filter { $0.value > now }
        localSessions[sessionID.uuidString] = now.addingTimeInterval(72 * 60 * 60)
        defaults.set(localSessions, forKey: "localSessionExpiries")
    }

    func finishProcessing(_ delivery: ImmediateDelivery?) {
        localRequests -= 1
        if let delivery { endCapture(delivery) }
    }

    @discardableResult
    func receiveImmediate(
        _ transcript: Transcript, delivery: ImmediateDelivery? = nil, paste: Bool = true
    ) async -> DeliveryFeedback? {
        if let delivery, delivery.generation != generation { return nil }
        // A push may have exposed this item for deletion before the local response arrived.
        guard !deletedTranscriptIDs.contains(transcript.id) else {
            if delivery == nil { onRemoveTranscript?(transcript.id) }
            return nil
        }
        handled.insert(transcript.id)
        history.removeAll { $0.id == transcript.id }
        history.append(transcript)
        history.sort { $0.createdAt > $1.createdAt }
        guard let delivery, currentCapture == delivery.order,
              !deletingTranscriptIDs.contains(transcript.id) else { return .history }
        endCapture(delivery)
        pasteError = nil
        if paste {
            switch delivery.target {
            case .permissionRequired:
                pasteError = "Direct paste requires Accessibility access in VoicePrompt Settings."
            case .noTarget:
                pasteError = "VoicePrompt could not identify an editable field when recording started."
                return .history
            case let .field(_, isCurrent, _):
                guard isCurrent() else { return .history }
            }
        }
        guard let written = verifiedCopy(transcript.markdown, ifUnchanged: delivery.clipboardVersion)
        else { return .history }
        guard paste, case let .field(_, isCurrent, insert) = delivery.target else { return .clipboard }
        guard isCurrent(), clipboard.changeCount == written else { return .history }
        guard insert(transcript.markdown) else {
            pasteError = "VoicePrompt could not confirm insertion. Check the destination before copying again."
            return .history
        }
        return nil
    }

    func dismissPasteError() {
        pasteError = nil
    }

    func recordAuthenticationFailure(_ error: Error) {
        if case APIClient.Error.server(status: 401, detail: _) = error {
            report(error)
        } else if case EntraCredentialProvider.Error.signInRequired = error {
            report(error)
        }
    }

    func delete(_ transcript: Transcript) async {
        guard !deletingTranscriptIDs.contains(transcript.id) else { return }
        let current = generation
        deletingTranscriptIDs.insert(transcript.id)
        deletionError = nil
        defer {
            if generation == current { deletingTranscriptIDs.remove(transcript.id) }
        }
        do {
            do { try await client.deleteTranscript(id: transcript.id) }
            catch APIClient.Error.server(status: 404, detail: _) {
                // Already deleted (or expired) is the same requested end state.
            }
            guard generation == current else { return }
            deletedTranscriptIDs.insert(transcript.id)
            history.removeAll { $0.id == transcript.id }
            handled.remove(transcript.id)
            onRemoveTranscript?(transcript.id)
        } catch {
            guard generation == current else { return }
            deletionError = "Could not delete the cloud transcript: \(error.localizedDescription) Retry using its trash button."
            report(error)
        }
    }

    func dismissDeletionError() {
        deletionError = nil
    }

    func summarize(_ transcript: Transcript) async {
        guard !transcript.isMeetingSummary,
              !processingTranscriptIDs.contains(transcript.id),
              !deletingTranscriptIDs.contains(transcript.id) else { return }
        let current = generation
        processingTranscriptIDs.insert(transcript.id)
        processingError = nil
        defer {
            if generation == current { processingTranscriptIDs.remove(transcript.id) }
        }
        do {
            let summary = try await client.summarizeTranscript(id: transcript.id)
            guard generation == current else { return }
            history.removeAll { $0.id == summary.id }
            history.append(summary)
            history.sort { $0.createdAt > $1.createdAt }
        } catch {
            guard generation == current else { return }
            processingError = "Could not summarize the transcript: \(error.localizedDescription) Retry using its processing button."
            if case APIClient.Error.server(status: 401, detail: _) = error {
                report(error)
            } else if case EntraCredentialProvider.Error.signInRequired = error {
                report(error)
            } else {
                logger.error("Meeting summary failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    func dismissProcessingError() {
        processingError = nil
    }

    func receiveCompletion(id: UUID) async {
        guard isSignedIn, !handled.contains(id),
              !deletedTranscriptIDs.contains(id), !deletingTranscriptIDs.contains(id) else { return }
        let current = generation
        let intent = remoteCopyIntent
        do {
            let transcript = try await client.transcript(id: id)
            guard generation == current, !handled.contains(id), !Task.isCancelled,
                  !deletedTranscriptIDs.contains(id), !deletingTranscriptIDs.contains(id) else { return }
            history.removeAll { $0.id == id }
            history.append(transcript)
            history.sort { $0.createdAt > $1.createdAt }
            connected = true
            lastError = nil
            await deliverRemote(transcript, intent: intent)
        } catch is CancellationError {
            return
        } catch APIClient.Error.server(status: 404, detail: _) {
            // Completion notifications can arrive after cloud deletion or expiry.
            return
        } catch {
            guard generation == current, !Task.isCancelled else { return }
            report(error)
        }
    }

    private func eventConnected(generation: Int) async {
        guard self.generation == generation else { return }
        liveConnected = true
        liveError = nil
        // A reconnect cannot recover messages missed by a plain WebSocket.
        await reconcile()
    }

    private func eventCompleted(id: UUID, generation: Int) async {
        guard self.generation == generation else { return }
        await receiveCompletion(id: id)
    }

    private func eventFailed(_ message: String, generation: Int) {
        guard self.generation == generation else { return }
        liveConnected = false
        liveError = message
        logger.error("Live updates unavailable: \(message, privacy: .private)")
    }

    private func report(_ error: any Error) {
        connected = false
        if case EntraCredentialProvider.Error.signInRequired = error {
            isSignedIn = false
            requiresSignIn = true
            lastError = "Sign in with Microsoft on this Mac to retrieve your cloud transcripts."
        } else if case APIClient.Error.server(status: 401, detail: _) = error {
            isSignedIn = false
            requiresSignIn = true
            lastError = error.localizedDescription
        } else {
            lastError = error.localizedDescription
        }
        logger.error("Transcript sync failed: \(error.localizedDescription, privacy: .private)")
    }
}
