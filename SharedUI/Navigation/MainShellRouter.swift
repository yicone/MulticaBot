import SwiftUI
import MulticaCore

extension Notification.Name {
    static let multicaNewAgentSession = Notification.Name("MulticaBot.newAgentSession")
    static let multicaFindInConversation = Notification.Name("MulticaBot.findInConversation")
}

enum MainTab: Hashable {
    case chats
    case agents
    case inbox
}

/// What the macOS Inspector is showing. Resolved against `ChatStore` on every render,
/// so a streaming run keeps updating while it is inspected.
enum InspectorTarget: Hashable {
    case run(threadId: String, messageId: UUID)
    case review(threadId: String, messageId: UUID)

    var threadId: String {
        switch self {
        case .run(let threadId, _), .review(let threadId, _):
            return threadId
        }
    }
}

/// Shell-level routing shared by the iOS tab shell and the macOS split shell:
/// tab and thread navigation, Inspector target, diff presentation, composer focus.
@MainActor
@Observable
final class MainShellRouter {
    var selectedTab: MainTab = .chats
    /// Thread ids pushed on the compact iOS Chats stack.
    var chatPath: [String] = []
    /// Whether the workspace-level 「待决策」 panel is active in the split detail column (macOS / iPad).
    var isShowingPendingDecisions = false

    var inspectorTarget: InspectorTarget?
    var isInspectorPresented = false
    /// Bumped on every inspect request, so re-tapping the same card still switches the Inspector tab.
    private(set) var inspectRequestCount = 0

    /// Drives the iOS full-screen diff sheet.
    var diffSheetContext: ReviewDiffContext?

    /// Presents the 「新建 Agent 会话」 creation sheet on macOS and iOS.
    var isShowingNewSessionSheet = false

    /// Bumped when the user invokes in-conversation search (e.g. `⌘F` on macOS).
    private(set) var conversationSearchRequestCount = 0

    /// Thread whose composer should take focus (Request Changes / New Session).
    var composerFocusThreadId: String?

    func presentNewSessionSheet() {
        isShowingNewSessionSheet = true
    }

    func requestConversationSearch() {
        conversationSearchRequestCount += 1
    }

    func showPendingDecisions() {
        #if os(iOS)
        selectedTab = .inbox
        #endif
        isShowingPendingDecisions = true
    }

    func inspect(_ target: InspectorTarget) {
        inspectorTarget = target
        inspectRequestCount += 1
        isInspectorPresented = true
    }

    /// `View Diff`: Inspector on macOS, full-screen sheet on iOS.
    func presentDiff(_ context: ReviewDiffContext) {
        #if os(macOS)
        inspect(.review(threadId: context.threadId, messageId: context.messageId))
        #else
        diffSheetContext = context
        #endif
    }

    func openThread(_ threadId: String, in chatStore: ChatStore, focusComposer: Bool = false) {
        isShowingPendingDecisions = false
        chatStore.selectThread(threadId)
        selectedTab = .chats
        if chatPath != [threadId] {
            chatPath = [threadId]
        }
        if focusComposer {
            composerFocusThreadId = threadId
        }
    }

    func requestComposerFocus(for threadId: String) {
        composerFocusThreadId = threadId
    }

    func composerFocusBinding(for threadId: String) -> Binding<Bool> {
        Binding(
            get: { self.composerFocusThreadId == threadId },
            set: { isRequested in
                if isRequested {
                    self.composerFocusThreadId = threadId
                } else if self.composerFocusThreadId == threadId {
                    self.composerFocusThreadId = nil
                }
            }
        )
    }
}
