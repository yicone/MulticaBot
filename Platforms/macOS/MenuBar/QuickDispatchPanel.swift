#if os(macOS)
import AppKit
import SwiftUI
import MulticaCore

/// Floating quick dispatch window raised by the global hotkey above whatever app is
/// frontmost (SPEC.md §5.2). Dismisses on Escape, on losing focus, or after dispatching.
@MainActor
final class QuickDispatchPanelController: NSObject, NSWindowDelegate {
    private let chatStore: ChatStore
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    init(chatStore: ChatStore) {
        self.chatStore = chatStore
    }

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        dismissTask?.cancel()
        let panel = panel ?? makePanel()
        self.panel = panel

        // Rebuilt on every show so the field starts empty and focused.
        panel.contentView = NSHostingView(
            rootView: QuickDispatchPanelView(chatStore: chatStore) { [weak self] in
                self?.hideAfterConfirmation()
            } onCancel: { [weak self] in
                self?.hide()
            }
        )

        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            let size = panel.frame.size
            panel.setFrameOrigin(
                NSPoint(x: frame.midX - size.width / 2, y: frame.minY + frame.height * 0.62)
            )
        }

        if chatStore.threads.isEmpty, !chatStore.isLoading {
            Task { await chatStore.loadInitialData() }
        }

        MacPlatformServices.ensureRegularActivation(bringToFront: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        dismissTask?.cancel()
        panel?.orderOut(nil)
    }

    /// Leaves the confirmation line on screen briefly before closing.
    private func hideAfterConfirmation() {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        hide()
    }

    private func makePanel() -> NSPanel {
        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 96),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.identifier = NSUserInterfaceItemIdentifier("quick-dispatch-panel")
        panel.title = "快速派单"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.delegate = self
        return panel
    }
}

/// A borderless-looking panel still has to accept key status for its text field.
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

private struct QuickDispatchPanelView: View {
    let chatStore: ChatStore
    let onDispatched: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("快速派单", systemImage: "sparkles")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)

                Spacer()

                Text("Enter 派发 · Esc 关闭")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            QuickDispatchField(chatStore: chatStore, autoFocus: true, onDispatched: onDispatched)
        }
        .padding(14)
        .frame(width: 560)
        // The panel's hidden title bar would otherwise leave an empty band above the content.
        .ignoresSafeArea()
        .onExitCommand(perform: onCancel)
    }
}
#endif
