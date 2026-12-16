import Carbon
import Foundation

@MainActor
final class GlobalHotKey {
    enum HotKeyError: LocalizedError {
        case registrationFailed(String, OSStatus)

        var errorDescription: String? {
            switch self {
            case .registrationFailed(let shortcut, let status):
                return "Cannot register \(shortcut) (error \(status)). Choose another shortcut."
            }
        }
    }

    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var isDown = false
    private let action: @MainActor () -> Void

    init(
        keyCode: UInt32,
        modifiers: UInt32,
        displayName: String,
        action: @escaping @MainActor () -> Void
    ) throws {
        self.action = action
        var types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                guard GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id
                ) == noErr, id.signature == GlobalHotKey.signature, id.id == 1 else {
                    return OSStatus(eventNotHandledErr)
                }
                let instance = Unmanaged<GlobalHotKey>.fromOpaque(context).takeUnretainedValue()
                let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
                MainActor.assumeIsolated {
                    guard instance.isDown != pressed else { return }
                    instance.isDown = pressed
                    if pressed { instance.action() }
                }
                return noErr
            },
            types.count,
            &types,
            Unmanaged.passUnretained(self).toOpaque(),
            &handler
        )
        guard status == noErr else { throw HotKeyError.registrationFailed(displayName, status) }

        let identifier = EventHotKeyID(signature: Self.signature, id: 1)
        let registration = RegisterEventHotKey(
            keyCode,
            modifiers,
            identifier,
            GetApplicationEventTarget(),
            0,
            &hotKey
        )
        guard registration == noErr else {
            throw HotKeyError.registrationFailed(displayName, registration)
        }
    }

    deinit {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }

    nonisolated private static let signature: OSType = 0x5650_5452
}
