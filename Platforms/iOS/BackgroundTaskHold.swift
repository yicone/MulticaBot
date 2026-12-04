#if os(iOS)
import UIKit

/// Background execution time held for a piece of work that continues after the app leaves
/// the foreground. Released by `end()`, or by the system when the time runs out.
@MainActor
final class BackgroundTaskHold {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    var isHeld: Bool {
        identifier != .invalid
    }

    func begin(name: String) {
        guard identifier == .invalid else { return }
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor in
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
#endif
