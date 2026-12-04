#if os(macOS)
import AppKit
import Carbon.HIToolbox

/// A system-wide hotkey registered through Carbon `RegisterEventHotKey`, which works while
/// another app is frontmost and needs no Accessibility permission.
@MainActor
final class GlobalHotKey {
    /// ⌘⇧M, the quick dispatch shortcut from SPEC.md §5.2.
    static let quickDispatch = GlobalHotKey(
        keyCode: UInt32(kVK_ANSI_M),
        modifiers: UInt32(cmdKey | shiftKey),
        identifier: 1
    )

    private static var handlers: [UInt32: @MainActor () -> Void] = [:]
    private static var eventHandler: EventHandlerRef?

    private let keyCode: UInt32
    private let modifiers: UInt32
    private let identifier: UInt32
    private var hotKeyRef: EventHotKeyRef?

    private(set) var isRegistered = false

    init(keyCode: UInt32, modifiers: UInt32, identifier: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.identifier = identifier
    }

    /// Returns false when the system refuses, typically because another app owns the combination.
    @discardableResult
    func register(_ action: @escaping @MainActor () -> Void) -> Bool {
        Self.handlers[identifier] = action
        guard !isRegistered else { return true }
        guard Self.installEventHandlerIfNeeded() else { return false }

        let hotKeyID = EventHotKeyID(signature: Self.signature, id: identifier)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        isRegistered = status == noErr
        return isRegistered
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        hotKeyRef = nil
        isRegistered = false
        Self.handlers[identifier] = nil
    }

    /// Runs the registered action as if the hotkey had been pressed.
    static func fire(identifier: UInt32) {
        handlers[identifier]?()
    }

    /// 'MBot'
    private static let signature: OSType = 0x4D42_6F74

    private static func installEventHandlerIfNeeded() -> Bool {
        guard eventHandler == nil else { return true }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr else { return status }

                let identifier = hotKeyID.id
                // Carbon delivers hotkey events on the main thread.
                MainActor.assumeIsolated {
                    GlobalHotKey.fire(identifier: identifier)
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &eventHandler
        )
        return status == noErr
    }
}
#endif
