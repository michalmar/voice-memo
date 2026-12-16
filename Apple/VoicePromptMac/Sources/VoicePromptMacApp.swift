import SwiftUI
import VoicePromptKit

@main
enum VoicePromptMain {
    @MainActor
    static func main() {
        // Hosted tests construct their own dependencies. Do not start account sync, register
        // the user's shortcut or open local recording storage in the test process.
        let environment = ProcessInfo.processInfo.environment
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil {
            TestHost.main()
        } else {
            VoicePromptMacApp.main()
        }
    }

    private struct TestHost: App {
        var body: some Scene { Settings { EmptyView() } }
    }
}

struct VoicePromptMacApp: App {
    @StateObject private var synchronizer: CompletionSynchronizer
    @StateObject private var transcription: TranscriptionController
    @StateObject private var shortcut: GlobalShortcutManager
    @StateObject private var overlayPresentation: TranscriptionOverlayPresentation
    @StateObject private var settingsWindow = SettingsWindowController()
    private let overlay: TranscriptionOverlayController

    init() {
        let baseURL = URL(string: BackendConfiguration.resolve(
            bundledURL: Bundle.main.object(forInfoDictionaryKey: "BACKEND_URL") as? String
                ?? "https://voiceprompt.invalid/"
        ))!
        let configuration = EntraConfiguration(
            tenantID: Bundle.main.object(forInfoDictionaryKey: "ENTRA_TENANT_ID") as? String ?? "",
            clientID: Bundle.main.object(forInfoDictionaryKey: "ENTRA_CLIENT_ID") as? String ?? "",
            redirectURI: "msauth.com.michalmar.voiceprompt.macos://auth",
            apiScope: Bundle.main.object(forInfoDictionaryKey: "ENTRA_API_SCOPE") as? String ?? ""
        )
        let credentials = EntraCredentialProvider(
            configuration: configuration,
            store: KeychainCredentialStore(service: "com.michalmar.voiceprompt.macos")
        )
        let authorization = EntraAuthorizationCoordinator(configuration: configuration)
        let client = APIClient(baseURL: baseURL, credentials: credentials)
        let clipboard = SystemClipboard()
        let sync = CompletionSynchronizer(
            client: client, credentials: credentials,
            clipboard: clipboard, textPaster: SystemTextPaster(),
            notifications: SystemNotifications(),
            signIn: { try await authorization.signIn(using: credentials) },
            signOut: { await credentials.signOut() }
        )
        let transcription = TranscriptionController(
            client: client,
            synchronizer: sync,
            streamConnector: URLSessionDictationStreamConnector(baseURL: baseURL, credentials: credentials)
        )
        let shortcut = GlobalShortcutManager {
            Task { await transcription.toggleRecording() }
        }
        _synchronizer = StateObject(wrappedValue: sync)
        _transcription = StateObject(wrappedValue: transcription)
        _shortcut = StateObject(wrappedValue: shortcut)
        let overlayPresentation = TranscriptionOverlayPresentation()
        _overlayPresentation = StateObject(wrappedValue: overlayPresentation)
        let overlay = TranscriptionOverlayController(
            controller: transcription,
            shortcut: shortcut,
            presentation: overlayPresentation
        )
        self.overlay = overlay
        Task { await sync.start() }
    }

    var body: some Scene {
        MenuBarExtra {
            HistoryMenuView(
                synchronizer: synchronizer,
                transcription: transcription,
                overlayPresentation: overlayPresentation,
                shortcutName: shortcut.registeredShortcut ?? "Menu only"
            ) {
                settingsWindow.show(
                    synchronizer: synchronizer,
                    shortcut: shortcut
                )
            }
        } label: {
            if transcription.captureState == .listening {
                Label("VoicePrompt recording", systemImage: "record.circle.fill")
            } else {
                Label("VoicePrompt", image: "MenuBarIcon")
            }
        }
        .menuBarExtraStyle(.window)
        .onChange(of: transcription.captureState) {
            overlay.update()
        }
        .onChange(of: transcription.activeTranscriptions) {
            overlay.update()
        }
        .onChange(of: transcription.lastError) {
            overlay.update()
        }
        .onChange(of: transcription.deliveryMessage) {
            overlay.update()
        }
        .onChange(of: transcription.isMicrophoneInterrupted) {
            overlay.update()
        }
        .onChange(of: transcription.isLiveTranscriptionActive) {
            overlay.update()
        }
        .onChange(of: transcription.meetingHelperEnabled) {
            overlay.update()
        }
        .onChange(of: transcription.meetingInsights) {
            overlay.update()
        }
    }
}
