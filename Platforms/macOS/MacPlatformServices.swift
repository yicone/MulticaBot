#if os(macOS)
import AppKit
import MulticaCore

/// The macOS native integrations, created once at launch: the local daemon monitor and the
/// global quick dispatch hotkey with its floating panel.
@MainActor
final class MacPlatformServices {
    /// Reached by `MacAppDelegate`, which AppKit creates without arguments.
    static var current: MacPlatformServices?

    let daemonMonitor: LocalDaemonMonitor
    let quickDispatchPanel: QuickDispatchPanelController
    let webhookStore: WebhookStore

    private(set) var isHotKeyRegistered = false

    init(chatStore: ChatStore, webhookStore: WebhookStore, isMockMode: Bool) {
        daemonMonitor = LocalDaemonMonitor(controller: LocalDaemonMonitor.controller(isMockMode: isMockMode))
        quickDispatchPanel = QuickDispatchPanelController(chatStore: chatStore)
        self.webhookStore = webhookStore
        Self.current = self
    }

    /// Ensures the app runs as a standard `.regular` desktop app (Dock icon + top-left
    /// menu bar) and optionally brings it to the front.
    static func ensureRegularActivation(bringToFront: Bool = true) {
        if NSApplication.shared.activationPolicy() != .regular {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        if bringToFront {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    func applicationDidFinishLaunching() {
        Self.ensureRegularActivation(bringToFront: true)

        let panel = quickDispatchPanel
        isHotKeyRegistered = GlobalHotKey.quickDispatch.register {
            panel.toggle()
        }

        webhookStore.startServerIfEnabled()
    }

    func applicationWillTerminate() {
        GlobalHotKey.quickDispatch.unregister()
        webhookStore.stopServer()
    }
}

final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        MacPlatformServices.ensureRegularActivation(bringToFront: false)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MacPlatformServices.current?.applicationDidFinishLaunching()
        MacPlatformServices.ensureRegularActivation(bringToFront: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MacPlatformServices.ensureRegularActivation(bringToFront: true)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        MacPlatformServices.current?.applicationWillTerminate()
    }
}
#endif
