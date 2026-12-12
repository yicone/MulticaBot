import Foundation
import Testing
@testable import MulticaCore

@Suite("Composer IME Guard, Markdown Parser, Pasteboard Images & Project Context")
struct ComposerAndMarkdownTests {
    // MARK: - 1. IME markedText Protection

    @Test("IME markedText blocks external model overwrites and deferred native-to-model sync")
    func imeMarkedTextGuardsBlockOverwriteAndPrematureSync() {
        // Active IME composition: even if background WS refresh passes a different modelText,
        // updateNSView / updateUIView MUST NOT overwrite the native text view.
        #expect(
            ComposerCaretPolicy.shouldPushModelTextToNativeView(
                nativeText: "ni hao",
                modelText: "",
                hasMarkedText: true
            ) == false
        )
        #expect(ComposerCaretPolicy.shouldSyncNativeTextToModel(hasMarkedText: true) == false)
        #expect(
            ComposerCaretPolicy.shouldApplyProgrammaticCaretMove(
                requestedToken: 1,
                lastAppliedToken: 0,
                hasMarkedText: true
            ) == false
        )

        // Once IME commits (hasMarkedText == false), normal sync resumes.
        #expect(ComposerCaretPolicy.shouldSyncNativeTextToModel(hasMarkedText: false) == true)
        #expect(
            ComposerCaretPolicy.shouldPushModelTextToNativeView(
                nativeText: "旧文本",
                modelText: "新文本",
                hasMarkedText: false
            ) == true
        )
        #expect(
            ComposerCaretPolicy.shouldPushModelTextToNativeView(
                nativeText: "相同文本",
                modelText: "相同文本",
                hasMarkedText: false
            ) == false
        )
    }

    // MARK: - 2. Full Markdown Parsing & Image Extraction

    @Test("MarkdownDocumentParser parses headings, lists, tables, quotes, code blocks, and images")
    func markdownParserHandlesAllCommonElements() {
        let sample = """
        # 项目周报
        ## 进展摘要

        > 注意：请核对 [Mika](mention://agent/mika) 提交的截图。

        1. 给 Runtime 配上图标
        2. 修复地图页问题
          - 子项 A
          - 子项 B ![image.png](/api/uploads/shot-1.png)

        | 模块 | 状态 | 进度 |
        | :--- | :---: | ---: |
        | IME | 已修复 | 100% |
        | Markdown | 已补齐 | 100% |

        ```swift
        let ready = true
        ```

        ---

        ![screenshot](https://example.com/demo.png)
        <img src="https://example.com/html-shot.jpg" alt="HTML 截图" />
        """

        let blocks = MarkdownDocumentParser.parse(sample)

        // Headings
        #expect(blocks.contains(.heading(level: 1, text: "项目周报")))
        #expect(blocks.contains(.heading(level: 2, text: "进展摘要")))

        // Blockquote containing mention:// link
        let hasQuote = blocks.contains { block in
            if case .blockquote(let inner) = block {
                return inner.contains {
                    if case .paragraph(let text) = $0 { return text.contains("mention://agent/mika") }
                    return false
                }
            }
            return false
        }
        #expect(hasQuote)

        // Ordered & nested unordered lists (with image extracted from list item)
        let hasOrdered = blocks.contains {
            if case .orderedList(let items) = $0 { return items.count == 2 }
            return false
        }
        #expect(hasOrdered)

        let hasNestedUnorderedWithImage = blocks.contains {
            if case .unorderedList(let items) = $0 {
                return items.count == 2
                    && items[0].indentLevel == 1
                    && items[1].images == [MarkdownImageNode(alt: "image.png", urlString: "/api/uploads/shot-1.png")]
            }
            return false
        }
        #expect(hasNestedUnorderedWithImage)

        // Table
        let hasTable = blocks.contains {
            if case .table(let headers, let alignments, let rows) = $0 {
                return headers == ["模块", "状态", "进度"]
                    && alignments == [.leading, .center, .trailing]
                    && rows.count == 2
                    && rows[0] == ["IME", "已修复", "100%"]
            }
            return false
        }
        #expect(hasTable)

        // Fenced code block
        #expect(blocks.contains(.codeBlock(language: "swift", code: "let ready = true")))

        // Thematic break
        #expect(blocks.contains(.thematicBreak))

        // Markdown & HTML images extracted as image nodes (NOT collapsed into plain text)
        #expect(blocks.contains(.image(MarkdownImageNode(alt: "screenshot", urlString: "https://example.com/demo.png"))))
        #expect(blocks.contains(.image(MarkdownImageNode(alt: "HTML 截图", urlString: "https://example.com/html-shot.jpg"))))
    }

    @Test("MessageRenderCache caches parsed Markdown blocks and clears cleanly")
    func messageRenderCacheCachesMarkdownBlocks() {
        let md = "### Title\n\n![img](https://example.com/a.png)"
        let first = MessageRenderCache.shared.markdownBlocks(for: md)
        let second = MessageRenderCache.shared.markdownBlocks(for: md)
        #expect(first == second)
        #expect(first.count == 2)
        MessageRenderCache.shared.clearAll()
    }

    // MARK: - 3. Clipboard Image Recognition & Temp File Storage

    @Test("ComposerPasteboardImageHelper recognizes image URLs and binary magic headers")
    func pasteboardImageHelperRecognizesFormatsAndWritesTempFile() throws {
        #expect(ComposerPasteboardImageHelper.isImageFileURL(URL(fileURLWithPath: "/tmp/shot.PNG")))
        #expect(ComposerPasteboardImageHelper.isImageFileURL(URL(fileURLWithPath: "/tmp/photo.heic")))
        #expect(!ComposerPasteboardImageHelper.isImageFileURL(URL(fileURLWithPath: "/tmp/notes.txt")))

        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let plainText = Data("hello world".utf8)

        #expect(ComposerPasteboardImageHelper.detectedImageExtension(for: pngBytes) == "png")
        #expect(ComposerPasteboardImageHelper.detectedImageExtension(for: jpegBytes) == "jpg")
        #expect(ComposerPasteboardImageHelper.detectedImageExtension(for: plainText) == nil)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MulticaCoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = try ComposerPasteboardImageHelper.writeTemporaryImageData(pngBytes, directory: tempDir)
        #expect(fileURL.pathExtension == "png")
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(try Data(contentsOf: fileURL) == pngBytes)
    }

    // MARK: - 4. Project Context Selection & Rollback

    @Test("ChatStore loads projects, updates session projectId, and clears binding")
    @MainActor
    func chatStoreUpdatesAndClearsProjectContext() async {
        let mock = MockMulticaService()
        let store = ChatStore(service: mock, mode: .mock)
        await store.loadInitialData()

        #expect(!store.projects.isEmpty)
        let targetProject = store.projects[0]
        guard let directThread = store.threads.first(where: { $0.kind == .directChat }) else {
            Issue.record("Expected at least one directChat thread in MockMulticaService")
            return
        }

        let bound = await store.updateThreadProject(targetProject.id, for: directThread.id)
        #expect(bound == true)
        if let updated = store.threads.first(where: { $0.id == directThread.id }) {
            #expect(updated.projectId == targetProject.id)
            #expect(store.project(for: updated)?.id == targetProject.id)
        } else {
            Issue.record("Thread disappeared after project update")
        }

        let cleared = await store.updateThreadProject(nil, for: directThread.id)
        #expect(cleared == true)
        if let updated = store.threads.first(where: { $0.id == directThread.id }) {
            #expect(updated.projectId == nil)
            #expect(store.project(for: updated) == nil)
        }
    }

    @Test("ChatStore reverts projectId when PATCH /api/chat/sessions/{id} fails")
    @MainActor
    func chatStoreRevertsProjectContextOnError() async {
        struct FailingProjectService: MulticaServiceProtocol {
            func fetchAgents() async throws -> [AgentContact] { [] }
            func fetchRuntimes() async throws -> [RuntimeNode] { [] }
            func fetchThreads() async throws -> [ChatThread] {
                [
                    ChatThread(
                        id: "chat-session-1",
                        title: "Lead Bot",
                        isGroup: false,
                        kind: .directChat,
                        participants: [],
                        projectId: "proj-original"
                    )
                ]
            }
            func fetchProjects() async throws -> [MulticaProject] {
                [
                    MulticaProject(id: "proj-original", name: "Original"),
                    MulticaProject(id: "proj-next", name: "Next"),
                ]
            }
            func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] { [] }
            func sendMessage(text: String, attachments: [URL], in threadId: String) async throws -> AsyncStream<ChatStreamUpdate> {
                AsyncStream { $0.finish() }
            }
            func steerActiveRun(message: String, in threadId: String, runId: String?) async throws -> AsyncStream<ChatStreamUpdate> {
                AsyncStream { $0.finish() }
            }
            func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?) async throws {}
            func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?, attachments: [URL]) async throws {}
            func answerBlocker(option: String, for issueId: String, in threadId: String) async throws {}
            func updateChatSessionProject(sessionId: String, projectId: String?) async throws {
                throw MulticaAPIError.httpError(statusCode: 500, code: "server_error", message: "更新失败")
            }
        }

        let store = ChatStore(service: FailingProjectService(), mode: .live)
        await store.loadInitialData()

        let ok = await store.updateThreadProject("proj-next", for: "chat-session-1")
        #expect(ok == false)
        #expect(store.threads.first?.projectId == "proj-original")
        #expect(store.lastErrorMessage != nil)
    }

    // MARK: - 5. Workspace Switch Non-Blocking Load, iOS Notification Routing & Outline Hover Policy

    @Test("ChatStore.loadInitialData unblocks immediately without waiting for slow secondary threads or projects")
    @MainActor
    func loadInitialDataDoesNotBlockOnSecondaryThreadsOrProjects() async {
        struct SlowSecondaryService: MulticaServiceProtocol {
            func fetchAgents() async throws -> [AgentContact] { [] }
            func fetchRuntimes() async throws -> [RuntimeNode] { [] }
            func fetchThreads() async throws -> [ChatThread] {
                [
                    ChatThread(id: "chat-1", title: "Primary", isGroup: false, kind: .directChat, participants: []),
                    ChatThread(id: "chat-2", title: "Secondary", isGroup: false, kind: .directChat, participants: []),
                ]
            }
            func fetchProjects() async throws -> [MulticaProject] {
                try? await Task.sleep(for: .seconds(5))
                return [MulticaProject(id: "p1", name: "Slow Project")]
            }
            func fetchMessages(for threadId: String) async throws -> [ChatMessageItem] {
                if threadId == "chat-2" {
                    try? await Task.sleep(for: .seconds(5))
                }
                return []
            }
            func sendMessage(text: String, attachments: [URL], in threadId: String) async throws -> AsyncStream<ChatStreamUpdate> {
                AsyncStream { $0.finish() }
            }
            func steerActiveRun(message: String, in threadId: String, runId: String?) async throws -> AsyncStream<ChatStreamUpdate> {
                AsyncStream { $0.finish() }
            }
            func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?) async throws {}
            func submitReviewDecision(_ decision: ReviewDecision, for issueId: String, in threadId: String, comment: String?, attachments: [URL]) async throws {}
            func answerBlocker(option: String, for issueId: String, in threadId: String) async throws {}
        }

        let store = ChatStore(service: SlowSecondaryService(), mode: .live)
        let start = Date()
        await store.loadInitialData()
        let elapsed = Date().timeIntervalSince(start)

        // Must complete well under 1s instead of blocking for the 5s secondary fetches.
        #expect(elapsed < 1.0)
        #expect(store.threads.count == 2)
        #expect(store.isLoading == false)
        #expect(store.isLoadingThreads == false)
    }

    @Test("IssueNotificationNavigationPolicy opens Issue detail directly on iOS without pushing Diff first")
    func issueNotificationOpensIssueDetailDirectlyOnIOS() {
        let issueThread = ChatThread(
            id: "issue-uuid-42",
            title: "Fix Auth Timeout",
            isGroup: false,
            kind: .issue,
            participants: [],
            activeIssueId: "uuid-42",
            issueIdentifier: "MUL-42"
        )

        let iosTarget = IssueNotificationNavigationPolicy.resolveReviewTarget(
            issueId: "MUL-42",
            preferredThreadId: nil,
            threads: [issueThread],
            messagesByThread: [:],
            isMobilePlatform: true
        )
        #expect(iosTarget?.threadId == "issue-uuid-42")
        #expect(iosTarget?.shouldAutoPresentDiff == false)

        let macTarget = IssueNotificationNavigationPolicy.resolveReviewTarget(
            issueId: "MUL-42",
            preferredThreadId: nil,
            threads: [issueThread],
            messagesByThread: [:],
            isMobilePlatform: false
        )
        #expect(macTarget?.threadId == "issue-uuid-42")
        #expect(macTarget?.shouldAutoPresentDiff == true)
    }

    @Test("ConversationOutlineHoverPolicy clears macOS scrollbar and keeps overlay open across minimap/card hover")
    func outlineHoverPolicyClearsScrollbarAndHandlesHoverState() {
        #expect(ConversationOutlineHoverPolicy.minimapTrailingPadding >= 20)
        #expect(ConversationOutlineHoverPolicy.floatingCardTrailingPadding > ConversationOutlineHoverPolicy.minimapTrailingPadding)

        #expect(ConversationOutlineHoverPolicy.shouldRemainExpanded(isHoveringMinimap: true, isHoveringCard: false, isPinnedOpen: false) == true)
        #expect(ConversationOutlineHoverPolicy.shouldRemainExpanded(isHoveringMinimap: false, isHoveringCard: true, isPinnedOpen: false) == true)
        #expect(ConversationOutlineHoverPolicy.shouldRemainExpanded(isHoveringMinimap: false, isHoveringCard: false, isPinnedOpen: true) == true)
        #expect(ConversationOutlineHoverPolicy.shouldRemainExpanded(isHoveringMinimap: false, isHoveringCard: false, isPinnedOpen: false) == false)
    }

    // MARK: - 6. Wakeup Post-Trigger Live Feedback

    @Test("ChatStore shows live wakeup feedback after wakeupDivider and clears once agent replies")
    @MainActor
    func wakeupDividerTriggersLiveThinkingStateAndClearsOnAgentReply() async {
        let mock = MockMulticaService()
        let store = ChatStore(service: mock, mode: .mock)
        await store.loadInitialData()

        guard let directThread = store.threads.first(where: { $0.kind == .directChat }) else {
            Issue.record("Expected directChat thread in MockMulticaService")
            return
        }

        // 1. Receiving a wakeup divider via WS immediately surfaces live feedback ("回调唤醒执行中"),
        // even when older agentText / reviewGate messages existed earlier in the thread.
        let wakeupMessage = ChatMessageItem.wakeupDivider(
            createdAt: Date(),
            wakeupId: "wk-live-1",
            title: "等待 Reviewer · Hermes 完成 ACM-1134"
        )
        store.applySSEEvent(.messageUpserted(threadId: directThread.id, message: wakeupMessage))

        let thinking = store.pendingThinkingState(for: directThread.id)
        #expect(thinking != nil)
        #expect(thinking?.label == "回调唤醒执行中")

        // 2. Once the agent starts emitting non-empty reply tokens after the wakeup, the thinking
        // placeholder yields smoothly to the real reply.
        let replyId = UUID()
        store.applySSEEvent(
            .agentTextDelta(
                threadId: directThread.id,
                messageId: replyId,
                senderAgentId: directThread.primaryAgent?.id,
                senderName: directThread.primaryAgent?.name,
                delta: "ACM-1134 复验已完成。",
                isStreaming: true
            )
        )
        #expect(store.pendingThinkingState(for: directThread.id) == nil)
    }
}
