#if os(macOS)
import AppKit
import SwiftUI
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
        MainWindowFrameClamp.install()
        MainWindowFrameClamp.clampVisibleMainWindows()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MacPlatformServices.ensureRegularActivation(bringToFront: true)
        MainWindowFrameClamp.clampVisibleMainWindows()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        MacPlatformServices.current?.applicationWillTerminate()
    }
}

/// Clamps the main SwiftUI window into the current screen's `visibleFrame`.
/// A corrupted persisted `NSWindow Frame` otherwise relaunches taller than the display.
@MainActor
enum MainWindowFrameClamp {
    private static var didInstall = false

    static func install() {
        guard !didInstall else { return }
        didInstall = true
        let center = NotificationCenter.default
        center.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let window = notification.object as? NSWindow else { return }
            Task { @MainActor in
                clamp(window)
            }
        }
        center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                clampVisibleMainWindows()
            }
        }
        center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let window = notification.object as? NSWindow else { return }
            Task { @MainActor in
                clamp(window)
            }
        }
    }

    static func clampVisibleMainWindows() {
        for window in NSApplication.shared.windows {
            clamp(window)
        }
    }

    static func clamp(_ window: NSWindow) {
        guard shouldClamp(window) else { return }
        guard let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        window.minSize = NSSize(
            width: min(WindowFrameClampPolicy.minWidth, visible.width),
            height: min(WindowFrameClampPolicy.minHeight, visible.height)
        )
        let frame = window.frame
        let current = WindowFrameRect(
            x: frame.origin.x,
            y: frame.origin.y,
            width: frame.size.width,
            height: frame.size.height
        )
        let visibleRect = WindowFrameRect(
            x: visible.origin.x,
            y: visible.origin.y,
            width: visible.size.width,
            height: visible.size.height
        )
        guard WindowFrameClampPolicy.needsClamp(current, to: visibleRect) else { return }
        let clamped = WindowFrameClampPolicy.clamped(current, to: visibleRect)
        window.setFrame(
            NSRect(x: clamped.x, y: clamped.y, width: clamped.width, height: clamped.height),
            display: true
        )
    }

    private static func shouldClamp(_ window: NSWindow) -> Bool {
        if window is NSPanel { return false }
        if window.styleMask.contains(.fullScreen) { return false }
        return window.styleMask.contains(.titled) && window.isVisible
    }
}

/// Attaches to the SwiftUI hierarchy so the hosting `NSWindow` is clamped as soon as it appears.
struct MainWindowFrameClampView: NSViewRepresentable {
    func makeNSView(context: Context) -> MainWindowFrameClampNSView {
        MainWindowFrameClampNSView()
    }

    func updateNSView(_ nsView: MainWindowFrameClampNSView, context: Context) {
        nsView.clampAttachedWindow()
    }
}

final class MainWindowFrameClampNSView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        clampAttachedWindow()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        clampAttachedWindow()
    }

    func clampAttachedWindow() {
        guard let window else { return }
        MainWindowFrameClamp.install()
        MainWindowFrameClamp.clamp(window)
        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            MainWindowFrameClamp.clamp(window)
        }
    }
}
#endif
