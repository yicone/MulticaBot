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

    private(set) var isHotKeyRegistered = false

    init(chatStore: ChatStore, isMockMode: Bool) {
        daemonMonitor = LocalDaemonMonitor(controller: LocalDaemonMonitor.controller(isMockMode: isMockMode))
        quickDispatchPanel = QuickDispatchPanelController(chatStore: chatStore)
        Self.current = self
    }

    func applicationDidFinishLaunching() {
        let panel = quickDispatchPanel
        isHotKeyRegistered = GlobalHotKey.quickDispatch.register {
            panel.toggle()
        }
    }

    func applicationWillTerminate() {
        GlobalHotKey.quickDispatch.unregister()
    }
}

final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MacPlatformServices.current?.applicationDidFinishLaunching()
    }

    func applicationWillTerminate(_ notification: Notification) {
        MacPlatformServices.current?.applicationWillTerminate()
    }
}
#endif
