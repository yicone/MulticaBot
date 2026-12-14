import SwiftUI
import ImageIO
import MulticaCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

public enum ComposerAttachmentSource: String, Sendable, CaseIterable, Identifiable {
    case photo
    case file
    case screenshot

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .photo: return "照片"
        case .file: return "文件"
        case .screenshot: return "截图"
        }
    }

    var symbol: String {
        switch self {
        case .photo: return "photo"
        case .file: return "doc"
        case .screenshot: return "camera.viewfinder"
        }
    }
}

/// Multi-line composer that stays enabled while an agent runs, so a message steers the run
/// (SPEC.md §4.2.3).
///
/// Extension points: `attachmentPicker` returns picked file URLs (a real `PhotosPicker` /
/// `fileImporter` host), `onVoiceInput` starts dictation. When either is nil the control
/// shows a placeholder notice instead.
public struct OmniComposerView: View {
    public static let runningPlaceholder = "Agent 正在运行中，发送消息可实时插话纠偏..."

    @Binding private var text: String
    private let isAgentRunning: Bool
    private let isChangeRequestMode: Bool
    private let customPlaceholder: String?
    private let agentName: String?
    private let mentionCandidates: [MentionSuggestion]
    @Binding private var focusRequested: Bool
    private let showProjectContext: Bool
    private let selectedProject: MulticaProject?
    private let availableProjects: [MulticaProject]
    private let isUpdatingProject: Bool
    private let onSelectProject: ((String?) -> Void)?
    private let attachmentPicker: (@MainActor (ComposerAttachmentSource) async -> [URL])?
    private let onVoiceInput: (() -> Void)?
    private let onSend: ([URL]) -> Void

    @State private var isComposerFocused = false
    @State private var attachments: [URL] = []
    @State private var highlightedIndex = 0
    @State private var dismissedToken: String?
    @State private var notice: String?
    @State private var isVoicePlaceholderActive = false
    @State private var moveCaretToEndToken = 0
    @State private var focusCommandToken = 0
    @State private var resignFocusCommandToken = 0

    public init(
        text: Binding<String>,
        isAgentRunning: Bool = false,
        isChangeRequestMode: Bool = false,
        customPlaceholder: String? = nil,
        agentName: String? = nil,
        mentionCandidates: [MentionSuggestion] = [],
        focusRequested: Binding<Bool> = .constant(false),
        showProjectContext: Bool = false,
        selectedProject: MulticaProject? = nil,
        availableProjects: [MulticaProject] = [],
        isUpdatingProject: Bool = false,
        onSelectProject: ((String?) -> Void)? = nil,
        attachmentPicker: (@MainActor (ComposerAttachmentSource) async -> [URL])? = nil,
        onVoiceInput: (() -> Void)? = nil,
        onSend: @escaping ([URL]) -> Void
    ) {
        self._text = text
        self.isAgentRunning = isAgentRunning
        self.isChangeRequestMode = isChangeRequestMode
        self.customPlaceholder = customPlaceholder
        self.agentName = agentName
        self.mentionCandidates = mentionCandidates
        self._focusRequested = focusRequested
        self.showProjectContext = showProjectContext
        self.selectedProject = selectedProject
        self.availableProjects = availableProjects
        self.isUpdatingProject = isUpdatingProject
        self.onSelectProject = onSelectProject
        self.attachmentPicker = attachmentPicker
        self.onVoiceInput = onVoiceInput
        self.onSend = onSend
    }

    private var placeholder: String {
        if let customPlaceholder, !customPlaceholder.isEmpty {
            return customPlaceholder
        }
        return isAgentRunning
            ? Self.runningPlaceholder
            : "给 \(agentName ?? "Agent") 发消息，输入 @ 提及 Agent / Skill..."
    }

    private var canSend: Bool {
        if isChangeRequestMode {
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var activeToken: String? {
        MentionQuery.activeToken(in: text)
    }

    private var visibleSuggestions: [MentionSuggestion] {
        guard let activeToken, activeToken != dismissedToken else { return [] }
        return MentionQuery.matches(mentionCandidates, token: activeToken)
    }

    public var body: some View {
        let suggestions = visibleSuggestions

        VStack(alignment: .leading, spacing: 6) {
            if showProjectContext, let onSelectProject {
                ProjectContextPill(
                    selectedProject: selectedProject,
                    projects: availableProjects,
                    isUpdating: isUpdatingProject,
                    onSelectProject: onSelectProject
                )
            }

            if !attachments.isEmpty {
                ComposerAttachmentStrip(attachments: attachments) { url in
                    attachments.removeAll { $0 == url }
                }
            }

            if let notice {
                ComposerNotice(text: notice)
                    .transition(.opacity)
            }

            HStack(alignment: .bottom, spacing: 8) {
                ComposerAccessoryButtons(
                    isVoiceActive: isVoicePlaceholderActive,
                    isKeyboardFocused: isComposerFocused,
                    onPickAttachment: pickAttachment,
                    onVoice: toggleVoice,
                    onDismissKeyboard: {
                        resignFocusCommandToken += 1
                    }
                )

                ComposerTextInput(
                    text: $text,
                    placeholder: placeholder,
                    isHighlighted: isAgentRunning || isChangeRequestMode,
                    isFocused: $isComposerFocused,
                    focusCommandToken: focusCommandToken,
                    resignFocusCommandToken: resignFocusCommandToken,
                    moveCaretToEndToken: moveCaretToEndToken,
                    hasVisibleSuggestions: !suggestions.isEmpty,
                    onSpecialKey: handleSpecialKey,
                    onCommandReturn: send,
                    onPasteImages: { urls in
                        let newlyAdded = urls.filter { !attachments.contains($0) }
                        if !newlyAdded.isEmpty {
                            attachments.append(contentsOf: newlyAdded)
                            notice = newlyAdded.count == 1
                                ? "已粘贴 1 张图片"
                                : "已粘贴 \(newlyAdded.count) 张图片"
                        }
                    },
                    onPasteFailure: { errorMessage in
                        notice = errorMessage
                    }
                )

                ComposerSendButton(
                    isSteering: isAgentRunning && !isChangeRequestMode,
                    isChangeRequestMode: isChangeRequestMode,
                    isEnabled: canSend,
                    action: send
                )
            }

            #if os(macOS)
            Text("⌘↩ 发送 · ↩ 换行 · ⌘V 粘贴图片 · @ 提及 Agent / Skill")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            #endif
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay(alignment: .topLeading) {
            // Zero-height anchor on the composer's top edge: the list hangs off its bottom,
            // so it floats above the composer and over the conversation.
            Color.clear
                .frame(height: 0)
                .overlay(alignment: .bottomLeading) {
                    if !suggestions.isEmpty {
                        MentionSuggestionList(
                            suggestions: suggestions,
                            highlightedId: suggestions[min(highlightedIndex, suggestions.count - 1)].id,
                            onSelect: accept
                        )
                        .fixedSize()
                        .padding(.leading, 12)
                        .padding(.bottom, 4)
                        .transition(.opacity)
                    }
                }
        }
        .animation(.easeOut(duration: 0.15), value: suggestions)
        .animation(.easeOut(duration: 0.15), value: notice)
        .onChange(of: activeToken) {
            highlightedIndex = 0
            if activeToken != dismissedToken {
                dismissedToken = nil
            }
        }
        .task(id: focusRequested) {
            guard focusRequested else { return }
            // Lets a pending draft prefill and any navigation push land before focusing.
            try? await Task.sleep(for: Self.focusDelay)
            guard !Task.isCancelled else { return }
            focusCommandToken += 1
            moveCaretToEndToken += 1
            focusRequested = false
        }
        .task(id: notice) {
            guard notice != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            notice = nil
            isVoicePlaceholderActive = false
        }
    }

    #if os(iOS)
    private static let focusDelay: Duration = .milliseconds(350)
    #else
    private static let focusDelay: Duration = .milliseconds(60)
    #endif

    // MARK: - Actions

    private func send() {
        guard canSend else { return }
        let outgoing = attachments
        attachments = []
        onSend(outgoing)
    }

    private func accept(_ suggestion: MentionSuggestion) {
        text = MentionQuery.completing(text, with: suggestion)
        focusCommandToken += 1
        moveCaretToEndToken += 1
    }

    private func handleSpecialKey(_ key: ComposerSpecialKey) -> Bool {
        let suggestions = visibleSuggestions
        guard !suggestions.isEmpty else { return false }
        let current = min(highlightedIndex, suggestions.count - 1)

        switch key {
        case .upArrow:
            highlightedIndex = (current - 1 + suggestions.count) % suggestions.count
            return true
        case .downArrow:
            highlightedIndex = (current + 1) % suggestions.count
            return true
        case .returnKey, .tab:
            accept(suggestions[current])
            return true
        case .escape:
            dismissedToken = activeToken
            return true
        }
    }

    private func pickAttachment(_ source: ComposerAttachmentSource) {
        guard let attachmentPicker else {
            notice = "\(source.title)上传尚未接入（占位交互）"
            return
        }
        Task {
            let picked = await attachmentPicker(source)
            attachments.append(contentsOf: picked.filter { !attachments.contains($0) })
        }
    }

    private func toggleVoice() {
        if let onVoiceInput {
            onVoiceInput()
            return
        }
        isVoicePlaceholderActive.toggle()
        notice = isVoicePlaceholderActive ? "语音转文字尚未接入（占位交互）" : nil
    }
}

// MARK: - Subviews

private enum ComposerSpecialKey {
    case upArrow
    case downArrow
    case returnKey
    case tab
    case escape
}

// MARK: - Project Context Pill & Searchable Selector

private struct ProjectContextPill: View {
    let selectedProject: MulticaProject?
    let projects: [MulticaProject]
    let isUpdating: Bool
    let onSelectProject: (String?) -> Void

    @State private var isPresentingPicker = false
    @State private var searchText = ""

    var body: some View {
        HStack(spacing: 4) {
            Button {
                searchText = ""
                isPresentingPicker = true
            } label: {
                HStack(spacing: 5) {
                    projectIconView(for: selectedProject)
                    Text(selectedProject?.name ?? "No project")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    if isUpdating {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
                .foregroundStyle(selectedProject != nil ? .primary : .secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Change project context")
            .accessibilityLabel(selectedProject.map { "项目上下文：\($0.name)" } ?? "选择项目上下文")

            if selectedProject != nil {
                Button {
                    onSelectProject(nil)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("清除项目上下文")
                .accessibilityLabel("清除项目上下文")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color.secondary.opacity(0.12), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        #if os(macOS)
        .popover(isPresented: $isPresentingPicker, arrowEdge: .top) {
            ProjectContextPickerPopover(
                selectedProjectId: selectedProject?.id,
                projects: projects,
                searchText: $searchText
            ) { projectId in
                isPresentingPicker = false
                onSelectProject(projectId)
            }
            .frame(width: 240, height: 280)
        }
        #else
        .sheet(isPresented: $isPresentingPicker) {
            NavigationStack {
                ProjectContextPickerPopover(
                    selectedProjectId: selectedProject?.id,
                    projects: projects,
                    searchText: $searchText
                ) { projectId in
                    isPresentingPicker = false
                    onSelectProject(projectId)
                }
                .navigationTitle("Project Context")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { isPresentingPicker = false }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        #endif
    }

    @ViewBuilder
    private func projectIconView(for project: MulticaProject?) -> some View {
        if let icon = project?.icon, !icon.isEmpty {
            if icon.unicodeScalars.first?.properties.isEmojiPresentation == true || icon.count == 1 {
                Text(icon)
                    .font(.caption)
            } else {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } else {
            Image(systemName: project != nil ? "folder.fill" : "folder")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ProjectContextPickerPopover: View {
    let selectedProjectId: String?
    let projects: [MulticaProject]
    @Binding var searchText: String
    let onSelect: (String?) -> Void

    private var filteredProjects: [MulticaProject] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return projects }
        return projects.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Search projects...", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    projectRow(
                        title: "No project",
                        icon: nil,
                        isSelected: selectedProjectId == nil
                    ) {
                        onSelect(nil)
                    }

                    ForEach(filteredProjects) { project in
                        projectRow(
                            title: project.name,
                            icon: project.icon,
                            isSelected: selectedProjectId == project.id
                        ) {
                            onSelect(project.id)
                        }
                    }

                    if filteredProjects.isEmpty && !searchText.isEmpty {
                        Text("无匹配项目")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                    }
                }
                .padding(6)
            }
        }
    }

    private func projectRow(
        title: String,
        icon: String?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon, !icon.isEmpty {
                    if icon.unicodeScalars.first?.properties.isEmojiPresentation == true || icon.count == 1 {
                        Text(icon)
                            .font(.callout)
                            .frame(width: 18)
                    } else {
                        Image(systemName: icon)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                    }
                } else {
                    Image(systemName: title == "No project" ? "folder" : "folder.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                }

                Text(title)
                    .font(.callout)
                    .lineLimit(1)
                    .foregroundStyle(.primary)

                Spacer(minLength: 4)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - IME-Safe Composer Text Input (macOS NSTextView / iOS UITextView)

private struct ComposerTextInput: View {
    @Binding var text: String
    let placeholder: String
    let isHighlighted: Bool
    @Binding var isFocused: Bool
    let focusCommandToken: Int
    let resignFocusCommandToken: Int
    let moveCaretToEndToken: Int
    let hasVisibleSuggestions: Bool
    let onSpecialKey: (ComposerSpecialKey) -> Bool
    let onCommandReturn: () -> Void
    let onPasteImages: ([URL]) -> Void
    let onPasteFailure: (String) -> Void

    @State private var isComposingMarkedText = false

    #if os(iOS)
    private static let textInsets = EdgeInsets(top: 8, leading: 5, bottom: 8, trailing: 5)
    #else
    private static let textInsets = EdgeInsets(top: 4, leading: 5, bottom: 4, trailing: 5)
    #endif

    private var sizingText: String {
        if text.isEmpty { return " " }
        return text.hasSuffix("\n") ? text + " " : text
    }

    private var borderColor: Color {
        if isHighlighted { return .orange.opacity(0.60) }
        return isFocused ? Color.accentColor.opacity(0.45) : .clear
    }

    var body: some View {
        Text(sizingText)
            .font(.body)
            .lineLimit(1...8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Self.textInsets)
            .hidden()
            .overlay {
                #if os(macOS)
                MacComposerTextView(
                    text: $text,
                    isFocused: $isFocused,
                    isComposingMarkedText: $isComposingMarkedText,
                    focusCommandToken: focusCommandToken,
                    resignFocusCommandToken: resignFocusCommandToken,
                    moveCaretToEndToken: moveCaretToEndToken,
                    hasVisibleSuggestions: hasVisibleSuggestions,
                    onSpecialKey: onSpecialKey,
                    onCommandReturn: onCommandReturn,
                    onPasteImages: onPasteImages,
                    onPasteFailure: onPasteFailure
                )
                .accessibilityLabel("消息输入框")
                .accessibilityHint(placeholder)
                #else
                IOSComposerTextView(
                    text: $text,
                    isFocused: $isFocused,
                    isComposingMarkedText: $isComposingMarkedText,
                    focusCommandToken: focusCommandToken,
                    resignFocusCommandToken: resignFocusCommandToken,
                    moveCaretToEndToken: moveCaretToEndToken,
                    onPasteImages: onPasteImages,
                    onPasteFailure: onPasteFailure
                )
                .accessibilityLabel("消息输入框")
                .accessibilityHint(placeholder)
                #endif
            }
            .overlay(alignment: .topLeading) {
                if text.isEmpty && !isComposingMarkedText {
                    Text(placeholder)
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .padding(Self.textInsets)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
    }
}

#if os(macOS)
private enum PasteboardImageOutcome {
    case pasted([URL])
    case failed(String)
    case notImage
}

private final class MulticaComposerNSTextView: NSTextView {
    var onSpecialKey: ((ComposerSpecialKey) -> Bool)?
    var onCommandReturn: (() -> Void)?
    var onPasteImages: (([URL]) -> Void)?
    var onPasteFailure: ((String) -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    var onMarkedTextChanged: ((Bool) -> Void)?

    private static let imagePasteboardTypes: [NSPasteboard.PasteboardType] = [
        .png,
        NSPasteboard.PasteboardType("public.jpeg"),
        .tiff,
        NSPasteboard.PasteboardType("public.heic"),
        NSPasteboard.PasteboardType("public.webp"),
        NSPasteboard.PasteboardType("com.compuserve.gif"),
        .fileURL,
    ]

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        var types = super.readablePasteboardTypes
        for type in Self.imagePasteboardTypes where !types.contains(type) {
            types.append(type)
        }
        return types
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), Self.pasteboardHasImageContent(NSPasteboard.general) {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
                if Self.pasteboardHasImageContent(NSPasteboard.general) {
                    paste(nil)
                    return true
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { onFocusChanged?(true) }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { onFocusChanged?(false) }
        return result
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextChanged?(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextChanged?(hasMarkedText())
    }

    override func keyDown(with event: NSEvent) {
        // Never intercept keys while CJK IME composition is active!
        if !hasMarkedText() {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Cmd+Return sends the message.
            if flags.contains(.command), event.keyCode == 36 || event.keyCode == 76 {
                onCommandReturn?()
                return
            }
            if flags.isEmpty {
                switch event.keyCode {
                case 126: // Up arrow
                    if onSpecialKey?(.upArrow) == true { return }
                case 125: // Down arrow
                    if onSpecialKey?(.downArrow) == true { return }
                case 36, 76: // Return / Enter
                    if onSpecialKey?(.returnKey) == true { return }
                case 48: // Tab
                    if onSpecialKey?(.tab) == true { return }
                case 53: // Escape
                    if onSpecialKey?(.escape) == true { return }
                default:
                    break
                }
            }
        }
        super.keyDown(with: event)
    }

    override func paste(_ sender: Any?) {
        switch Self.extractImages(from: NSPasteboard.general) {
        case .pasted(let urls):
            onPasteImages?(urls)
            return
        case .failed(let message):
            onPasteFailure?(message)
            return
        case .notImage:
            super.paste(sender)
        }
    }

    private static func pasteboardHasImageContent(_ pasteboard: NSPasteboard) -> Bool {
        if let fileURLs = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], fileURLs.contains(where: { ComposerPasteboardImageHelper.isImageFileURL($0) }) {
            return true
        }
        if let types = pasteboard.types {
            for type in Self.imagePasteboardTypes where type != .fileURL {
                if types.contains(type) { return true }
            }
        }
        if let items = pasteboard.pasteboardItems {
            for item in items {
                for type in Self.imagePasteboardTypes where type != .fileURL {
                    if item.types.contains(type) { return true }
                }
                if let urlStr = item.string(forType: .fileURL),
                   let url = URL(string: urlStr),
                   ComposerPasteboardImageHelper.isImageFileURL(url) {
                    return true
                }
            }
        }
        return pasteboard.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    private static func extractImages(from pasteboard: NSPasteboard) -> PasteboardImageOutcome {
        // 1. Check copied image file URLs (e.g. Finder copy of .png/.jpg)
        if let fileURLs = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] {
            let imageFiles = fileURLs.filter { ComposerPasteboardImageHelper.isImageFileURL($0) }
            if !imageFiles.isEmpty {
                return .pasted(imageFiles)
            }
        }

        // 2. Inspect pasteboard items directly for fileURLs or raw image UTIs
        let preferredDataTypes: [(NSPasteboard.PasteboardType, String)] = [
            (.png, "png"),
            (NSPasteboard.PasteboardType("public.jpeg"), "jpg"),
            (NSPasteboard.PasteboardType("public.webp"), "webp"),
            (NSPasteboard.PasteboardType("com.compuserve.gif"), "gif"),
            (NSPasteboard.PasteboardType("public.heic"), "heic"),
            (.tiff, "tiff"),
        ]

        var sawImageType = false
        var extractedURLs: [URL] = []

        if let items = pasteboard.pasteboardItems {
            for item in items {
                if let urlStr = item.string(forType: .fileURL),
                   let url = URL(string: urlStr),
                   ComposerPasteboardImageHelper.isImageFileURL(url) {
                    extractedURLs.append(url)
                    continue
                }
                for (type, ext) in preferredDataTypes {
                    guard item.types.contains(type) else { continue }
                    sawImageType = true
                    if let data = item.data(forType: type), !data.isEmpty,
                       let url = persistImageData(data, sourceExtension: ext) {
                        extractedURLs.append(url)
                        break
                    }
                }
            }
        }
        if !extractedURLs.isEmpty {
            return .pasted(extractedURLs)
        }

        // 3. Direct pasteboard-level raw data fallback
        for (type, ext) in preferredDataTypes {
            if let data = pasteboard.data(forType: type), !data.isEmpty {
                sawImageType = true
                if let url = persistImageData(data, sourceExtension: ext) {
                    return .pasted([url])
                }
            }
        }

        // 4. NSImage fallback (macOS screenshot / preview / browser copy)
        if let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           !images.isEmpty {
            sawImageType = true
            var urls: [URL] = []
            for image in images {
                if let tiff = image.tiffRepresentation,
                   let url = persistImageData(tiff, sourceExtension: "tiff") {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                return .pasted(urls)
            }
        }

        if sawImageType {
            return .failed("剪贴板图片读取失败，请重试或通过附件按钮添加")
        }
        return .notImage
    }

    private static func persistImageData(_ data: Data, sourceExtension: String) -> URL? {
        let outputData: Data
        let outputExt: String
        if sourceExtension == "tiff",
           let rep = NSBitmapImageRep(data: data),
           let png = rep.representation(using: .png, properties: [:]) {
            outputData = png
            outputExt = "png"
        } else {
            outputData = data
            outputExt = sourceExtension
        }
        return try? ComposerPasteboardImageHelper.writeTemporaryImageData(
            outputData,
            preferredExtension: outputExt
        )
    }
}

private struct MacComposerTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    @Binding var isComposingMarkedText: Bool
    let focusCommandToken: Int
    let resignFocusCommandToken: Int
    let moveCaretToEndToken: Int
    let hasVisibleSuggestions: Bool
    let onSpecialKey: (ComposerSpecialKey) -> Bool
    let onCommandReturn: () -> Void
    let onPasteImages: ([URL]) -> Void
    let onPasteFailure: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = MulticaComposerNSTextView()
        textView.delegate = context.coordinator
        textView.font = NSFont.preferredFont(forTextStyle: .body)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 5
        textView.string = text

        context.coordinator.attachCallbacks(to: textView)
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? MulticaComposerNSTextView else { return }
        context.coordinator.attachCallbacks(to: textView)

        let hasMarked = textView.hasMarkedText()
        // CRITICAL IME GUARD: Never overwrite textView.string or selection while IME has marked text!
        if ComposerCaretPolicy.shouldPushModelTextToNativeView(
            nativeText: textView.string,
            modelText: text,
            hasMarkedText: hasMarked
        ) {
            context.coordinator.isProgrammaticUpdate = true
            textView.string = text
            let end = ComposerCaretPolicy.endCaretUTF16Location(for: text)
            textView.setSelectedRange(NSRange(location: end, length: 0))
            context.coordinator.isProgrammaticUpdate = false
        }

        if focusCommandToken > 0 && focusCommandToken != context.coordinator.lastFocusToken {
            context.coordinator.lastFocusToken = focusCommandToken
            textView.window?.makeFirstResponder(textView)
        }

        if resignFocusCommandToken > 0 && resignFocusCommandToken != context.coordinator.lastResignFocusToken {
            context.coordinator.lastResignFocusToken = resignFocusCommandToken
            if textView.window?.firstResponder === textView {
                textView.window?.makeFirstResponder(nil)
            }
        }

        if ComposerCaretPolicy.shouldApplyProgrammaticCaretMove(
            requestedToken: moveCaretToEndToken,
            lastAppliedToken: context.coordinator.lastAppliedCaretToken,
            hasMarkedText: hasMarked
        ) {
            context.coordinator.lastAppliedCaretToken = moveCaretToEndToken
            let end = ComposerCaretPolicy.endCaretUTF16Location(for: textView.string)
            let range = NSRange(location: end, length: 0)
            textView.setSelectedRange(range)
            textView.scrollRangeToVisible(range)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MacComposerTextView
        var isProgrammaticUpdate = false
        var lastAppliedCaretToken = 0
        var lastFocusToken = 0
        var lastResignFocusToken = 0

        init(parent: MacComposerTextView) {
            self.parent = parent
        }

        func attachCallbacks(to textView: MulticaComposerNSTextView) {
            textView.onSpecialKey = { [weak self] key in
                self?.parent.onSpecialKey(key) ?? false
            }
            textView.onCommandReturn = { [weak self] in
                self?.parent.onCommandReturn()
            }
            textView.onPasteImages = { [weak self] urls in
                self?.parent.onPasteImages(urls)
            }
            textView.onPasteFailure = { [weak self] message in
                self?.parent.onPasteFailure(message)
            }
            textView.onFocusChanged = { [weak self] focused in
                Task { @MainActor [weak self] in
                    self?.parent.isFocused = focused
                }
            }
            textView.onMarkedTextChanged = { [weak self] composing in
                Task { @MainActor [weak self] in
                    self?.parent.isComposingMarkedText = composing
                }
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate,
                  let textView = notification.object as? NSTextView else { return }
            let hasMarked = textView.hasMarkedText()
            if parent.isComposingMarkedText != hasMarked {
                parent.isComposingMarkedText = hasMarked
            }
            // CRITICAL IME GUARD: Only sync committed text back to SwiftUI when !hasMarkedText().
            guard ComposerCaretPolicy.shouldSyncNativeTextToModel(hasMarkedText: hasMarked) else {
                return
            }
            let latest = textView.string
            if parent.text != latest {
                parent.text = latest
            }
        }
    }
}
#else
private final class MulticaComposerUITextView: UITextView {
    var onPasteImages: (([URL]) -> Void)?
    var onPasteFailure: ((String) -> Void)?

    private var pasteboardImageCacheDirty = true
    private var cachedHasPasteboardImage = false

    private static let imagePasteboardTypeIdentifiers: [(String, String)] = [
        ("public.png", "png"),
        ("public.jpeg", "jpg"),
        ("public.heic", "heic"),
        ("com.compuserve.gif", "gif"),
        ("public.webp", "webp"),
        ("public.tiff", "tiff"),
        ("public.image", "png"),
    ]
    private static let imagePasteboardUTIs: [String] = imagePasteboardTypeIdentifiers.map(\.0)

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        registerPasteboardInvalidationObservers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerPasteboardInvalidationObservers()
    }

    private func registerPasteboardInvalidationObservers() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(invalidatePasteboardImageCache),
            name: UIPasteboard.changedNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(invalidatePasteboardImageCache),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func invalidatePasteboardImageCache() {
        pasteboardImageCacheDirty = true
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if super.canPerformAction(action, withSender: sender) {
            return true
        }
        if action == #selector(paste(_:)) {
            return cachedPasteboardHasImage()
        }
        return false
    }

    private func cachedPasteboardHasImage() -> Bool {
        if pasteboardImageCacheDirty {
            let pasteboard = UIPasteboard.general
            cachedHasPasteboardImage = Self.pasteboardHasImageContent(pasteboard)
            pasteboardImageCacheDirty = false
        }
        return cachedHasPasteboardImage
    }

    override func paste(_ sender: Any?) {
        let pasteboard = UIPasteboard.general
        if Self.pasteboardHasImageContent(pasteboard) {
            let urls = Self.extractImages(from: pasteboard)
            if !urls.isEmpty {
                onPasteImages?(urls)
            } else {
                onPasteFailure?("剪贴板图片读取失败，请重试或通过附件按钮添加")
            }
            return
        }
        super.paste(sender)
    }

    private static func pasteboardHasImageContent(_ pasteboard: UIPasteboard) -> Bool {
        if pasteboard.hasImages { return true }
        return pasteboard.contains(pasteboardTypes: imagePasteboardUTIs)
    }

    private static func extractImages(from pasteboard: UIPasteboard) -> [URL] {
        var urls: [URL] = []
        if let images = pasteboard.images, !images.isEmpty {
            for image in images {
                if let data = image.pngData() ?? image.jpegData(compressionQuality: 0.9),
                   let url = try? ComposerPasteboardImageHelper.writeTemporaryImageData(data, preferredExtension: "png") {
                    urls.append(url)
                }
            }
            if !urls.isEmpty { return urls }
        }
        for (uti, ext) in imagePasteboardTypeIdentifiers {
            if let data = pasteboard.data(forPasteboardType: uti), !data.isEmpty,
               let url = try? ComposerPasteboardImageHelper.writeTemporaryImageData(data, preferredExtension: ext) {
                return [url]
            }
        }
        return []
    }
}

private struct IOSComposerTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    @Binding var isComposingMarkedText: Bool
    let focusCommandToken: Int
    let resignFocusCommandToken: Int
    let moveCaretToEndToken: Int
    let onPasteImages: ([URL]) -> Void
    let onPasteFailure: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> MulticaComposerUITextView {
        let textView = MulticaComposerUITextView()
        textView.delegate = context.coordinator
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        textView.textContainer.lineFragmentPadding = 5
        textView.showsVerticalScrollIndicator = false
        textView.showsHorizontalScrollIndicator = false
        textView.text = text
        textView.onPasteImages = onPasteImages
        textView.onPasteFailure = onPasteFailure
        return textView
    }

    func updateUIView(_ textView: MulticaComposerUITextView, context: Context) {
        context.coordinator.parent = self
        textView.onPasteImages = onPasteImages
        textView.onPasteFailure = onPasteFailure

        let hasMarked = textView.markedTextRange != nil
        // CRITICAL IME GUARD: Never overwrite textView.text or selection while IME has marked text!
        if ComposerCaretPolicy.shouldPushModelTextToNativeView(
            nativeText: textView.text ?? "",
            modelText: text,
            hasMarkedText: hasMarked
        ) {
            context.coordinator.isProgrammaticUpdate = true
            textView.text = text
            let end = ComposerCaretPolicy.endCaretUTF16Location(for: text)
            textView.selectedRange = NSRange(location: end, length: 0)
            context.coordinator.isProgrammaticUpdate = false
        }

        if focusCommandToken > 0 && focusCommandToken != context.coordinator.lastFocusToken {
            context.coordinator.lastFocusToken = focusCommandToken
            if !textView.isFirstResponder {
                textView.becomeFirstResponder()
            }
        }

        if resignFocusCommandToken > 0 && resignFocusCommandToken != context.coordinator.lastResignFocusToken {
            context.coordinator.lastResignFocusToken = resignFocusCommandToken
            if textView.isFirstResponder {
                textView.resignFirstResponder()
            }
        }

        if ComposerCaretPolicy.shouldApplyProgrammaticCaretMove(
            requestedToken: moveCaretToEndToken,
            lastAppliedToken: context.coordinator.lastAppliedCaretToken,
            hasMarkedText: hasMarked
        ) {
            context.coordinator.lastAppliedCaretToken = moveCaretToEndToken
            let end = ComposerCaretPolicy.endCaretUTF16Location(for: textView.text ?? "")
            textView.selectedRange = NSRange(location: end, length: 0)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: IOSComposerTextView
        var isProgrammaticUpdate = false
        var lastAppliedCaretToken = 0
        var lastFocusToken = 0
        var lastResignFocusToken = 0

        init(parent: IOSComposerTextView) {
            self.parent = parent
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            Task { @MainActor [weak self] in
                self?.parent.isFocused = true
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            Task { @MainActor [weak self] in
                self?.parent.isFocused = false
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isProgrammaticUpdate else { return }
            let hasMarked = textView.markedTextRange != nil
            if parent.isComposingMarkedText != hasMarked {
                parent.isComposingMarkedText = hasMarked
            }
            // CRITICAL IME GUARD: Only sync committed text back to SwiftUI when markedTextRange == nil.
            guard ComposerCaretPolicy.shouldSyncNativeTextToModel(hasMarkedText: hasMarked) else {
                return
            }
            let latest = textView.text ?? ""
            if parent.text != latest {
                parent.text = latest
            }
        }
    }
}
#endif

private struct ComposerAccessoryButtons: View {
    let isVoiceActive: Bool
    let isKeyboardFocused: Bool
    let onPickAttachment: (ComposerAttachmentSource) -> Void
    let onVoice: () -> Void
    let onDismissKeyboard: () -> Void

    #if os(iOS)
    private static let buttonSize: CGFloat = 44
    #else
    private static let buttonSize: CGFloat = 28
    #endif

    var body: some View {
        HStack(spacing: 0) {
            #if os(iOS)
            if isKeyboardFocused {
                Button(action: onDismissKeyboard) {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .frame(width: Self.buttonSize, height: Self.buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起键盘")
                .accessibilityIdentifier("dismissKeyboardButton")
            }
            #endif

            Menu {
                ForEach(ComposerAttachmentSource.allCases) { source in
                    Button(source.title, systemImage: source.symbol) {
                        onPickAttachment(source)
                    }
                }
            } label: {
                Image(systemName: "paperclip")
                    .frame(width: Self.buttonSize, height: Self.buttonSize)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("添加附件")
            .accessibilityLabel("添加附件")

            #if os(iOS)
            if !isKeyboardFocused {
                Button(action: onVoice) {
                    Image(systemName: isVoiceActive ? "mic.fill" : "mic")
                        .symbolEffect(.pulse, isActive: isVoiceActive)
                        .foregroundStyle(isVoiceActive ? Color.red : Color.secondary)
                        .frame(width: Self.buttonSize, height: Self.buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("语音输入")
                .accessibilityLabel("语音输入")
            }
            #else
            Button(action: onVoice) {
                Image(systemName: isVoiceActive ? "mic.fill" : "mic")
                    .symbolEffect(.pulse, isActive: isVoiceActive)
                    .foregroundStyle(isVoiceActive ? Color.red : Color.secondary)
                    .frame(width: Self.buttonSize, height: Self.buttonSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("语音输入")
            .accessibilityLabel("语音输入")
            #endif
        }
        .font(.body)
        .foregroundStyle(.secondary)
        #if os(macOS)
        .padding(.bottom, 4)
        #endif
    }
}

private struct ComposerSendButton: View {
    let isSteering: Bool
    let isChangeRequestMode: Bool
    let isEnabled: Bool
    let action: () -> Void

    private var iconName: String {
        if isChangeRequestMode { return "arrow.uturn.backward" }
        return isSteering ? "arrow.turn.down.right" : "arrow.up"
    }

    private var activeTint: Color {
        (isSteering || isChangeRequestMode) ? Color.orange : Color.accentColor
    }

    private var helpText: String {
        if isChangeRequestMode { return "提交修改意见 (⌘↩)" }
        return isSteering ? "插话纠偏 (⌘↩)" : "发送 (⌘↩)"
    }

    private var accessibilityText: String {
        if isChangeRequestMode { return "提交 Request Changes 意见" }
        return isSteering ? "发送插话" : "发送消息"
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: iconName)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(
                    isEnabled ? activeTint : Color.secondary.opacity(0.4),
                    in: Circle()
                )
                #if os(iOS)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                #else
                .contentShape(Circle())
                #endif
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .keyboardShortcut(.return, modifiers: .command)
        .help(helpText)
        .accessibilityLabel(accessibilityText)
        .padding(.bottom, 4)
    }
}

private struct ComposerAttachmentStrip: View {
    let attachments: [URL]
    let onRemove: (URL) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments, id: \.self) { url in
                    if ComposerPasteboardImageHelper.isImageFileURL(url) {
                        ComposerImageThumbnailChip(url: url, onRemove: { onRemove(url) })
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: "paperclip")
                            Text(url.lastPathComponent)
                                .lineLimit(1)
                            Button {
                                onRemove(url)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除附件")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }
}

private struct ComposerImageThumbnailChip: View {
    let url: URL
    let onRemove: () -> Void

    @State private var thumbnail: PlatformAvatarImage?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let thumbnail {
                    #if os(macOS)
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                    #else
                    Image(uiImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                    #endif
                } else {
                    ZStack {
                        Color.secondary.opacity(0.14)
                        Image(systemName: "photo")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.white, Color.black.opacity(0.65))
            }
            .buttonStyle(.plain)
            .offset(x: 4, y: -4)
            .accessibilityLabel("移除图片")
        }
        .padding(.top, 4)
        .padding(.trailing, 4)
        .task(id: url) {
            guard url.isFileURL else { return }
            let targetURL = url
            let decoded: PlatformAvatarImage? = await Task.detached(priority: .utility) {
                guard let data = try? Data(contentsOf: targetURL) else { return nil }
                #if os(macOS)
                return NSImage(data: data)
                #else
                let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
                if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) {
                    let thumbOptions: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 168
                    ]
                    if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                        return UIImage(cgImage: cgImage)
                    }
                }
                return UIImage(data: data)
                #endif
            }.value
            if !Task.isCancelled {
                thumbnail = decoded
            }
        }
    }
}

private struct ComposerNotice: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "info.circle")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

// MARK: - Previews

private struct ComposerPreviewHost: View {
    @State var text: String
    let isAgentRunning: Bool

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Divider()
            OmniComposerView(
                text: $text,
                isAgentRunning: isAgentRunning,
                agentName: "Lead Bot",
                mentionCandidates: [
                    MentionSuggestion(id: "agent:lead", kind: .agent, handle: "LeadBot", title: "Lead Bot", subtitle: "claude · 待审批", symbol: "sparkles"),
                    MentionSuggestion(id: "agent:codex", kind: .agent, handle: "CodexWorker", title: "Codex Worker", subtitle: "codex · 运行中", symbol: "terminal"),
                ] + MentionSuggestion.placeholderSkills,
                onSend: { _ in text = "" }
            )
        }
        .frame(width: 460, height: 360)
    }
}

#Preview("OmniComposerView · idle") {
    ComposerPreviewHost(text: "", isAgentRunning: false)
}

#Preview("OmniComposerView · running") {
    ComposerPreviewHost(text: "", isAgentRunning: true)
}

#Preview("OmniComposerView · @ suggestions") {
    ComposerPreviewHost(text: "请 @", isAgentRunning: false)
}
