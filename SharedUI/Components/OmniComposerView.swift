import SwiftUI
import MulticaCore
#if os(macOS)
import AppKit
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
    private let attachmentPicker: (@MainActor (ComposerAttachmentSource) async -> [URL])?
    private let onVoiceInput: (() -> Void)?
    private let onSend: ([URL]) -> Void

    @FocusState private var isFocused: Bool
    @State private var attachments: [URL] = []
    @State private var highlightedIndex = 0
    @State private var dismissedToken: String?
    @State private var notice: String?
    @State private var isVoicePlaceholderActive = false
    @State private var moveCaretToEndToken = 0

    public init(
        text: Binding<String>,
        isAgentRunning: Bool = false,
        isChangeRequestMode: Bool = false,
        customPlaceholder: String? = nil,
        agentName: String? = nil,
        mentionCandidates: [MentionSuggestion] = [],
        focusRequested: Binding<Bool> = .constant(false),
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
                    isKeyboardFocused: isFocused,
                    onPickAttachment: pickAttachment,
                    onVoice: toggleVoice,
                    onDismissKeyboard: { isFocused = false }
                )

                ComposerTextInput(
                    text: $text,
                    placeholder: placeholder,
                    isHighlighted: isAgentRunning || isChangeRequestMode,
                    isFocused: $isFocused,
                    moveCaretToEndToken: moveCaretToEndToken,
                    onKeyPress: handleKeyPress
                )

                ComposerSendButton(
                    isSteering: isAgentRunning && !isChangeRequestMode,
                    isChangeRequestMode: isChangeRequestMode,
                    isEnabled: canSend,
                    action: send
                )
            }

            #if os(macOS)
            Text("⌘↩ 发送 · ↩ 换行 · @ 提及 Agent / Skill")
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
            isFocused = true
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
        isFocused = true
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        let suggestions = visibleSuggestions
        guard !suggestions.isEmpty else { return .ignored }
        let current = min(highlightedIndex, suggestions.count - 1)

        switch press.key {
        case .upArrow:
            highlightedIndex = (current - 1 + suggestions.count) % suggestions.count
            return .handled
        case .downArrow:
            highlightedIndex = (current + 1) % suggestions.count
            return .handled
        case .return, .tab:
            guard !press.modifiers.contains(.command) else { return .ignored }
            accept(suggestions[current])
            return .handled
        case .escape:
            dismissedToken = activeToken
            return .handled
        default:
            return .ignored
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

private struct ComposerTextInput: View {
    @Binding var text: String
    let placeholder: String
    let isHighlighted: Bool
    var isFocused: FocusState<Bool>.Binding
    let moveCaretToEndToken: Int
    let onKeyPress: (KeyPress) -> KeyPress.Result

    /// Matches the text container insets `TextEditor` applies on each platform, so the
    /// hidden sizing text and the placeholder line up with the editable text.
    #if os(iOS)
    private static let textInsets = EdgeInsets(top: 8, leading: 5, bottom: 8, trailing: 5)
    #else
    private static let textInsets = EdgeInsets(top: 0, leading: 5, bottom: 0, trailing: 5)
    #endif

    /// A trailing newline has no height of its own in `Text`, so pad it to reserve the line.
    private var sizingText: String {
        if text.isEmpty { return " " }
        return text.hasSuffix("\n") ? text + " " : text
    }

    private var borderColor: Color {
        if isHighlighted { return .orange.opacity(0.60) }
        return isFocused.wrappedValue ? Color.accentColor.opacity(0.45) : .clear
    }

    @State private var lastAppliedCaretToken = 0

    var body: some View {
        Text(sizingText)
            .font(.body)
            .lineLimit(1...8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Self.textInsets)
            .hidden()
            .overlay {
                #if os(iOS)
                if #available(iOS 18.0, *) {
                    SelectableComposerTextEditor(
                        text: $text,
                        placeholder: placeholder,
                        isFocused: isFocused,
                        moveCaretToEndToken: moveCaretToEndToken,
                        onKeyPress: onKeyPress
                    )
                } else {
                    plainTextEditor
                }
                #else
                // On macOS, always use plain `TextEditor(text:)` without a `selection:` binding.
                // Binding `TextSelection?` on macOS 15+ resets `NSTextView.selectedRange` to 0 on
                // every `@Observable` text write, reversing typed characters and breaking IME.
                plainTextEditor
                #endif
            }
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .padding(Self.textInsets)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
    }

    private var plainTextEditor: some View {
        TextEditor(text: $text)
            .font(.body)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.never)
            .focused(isFocused)
            .onKeyPress(
                keys: [.upArrow, .downArrow, .return, .tab, .escape],
                action: onKeyPress
            )
            .accessibilityLabel("消息输入框")
            .accessibilityHint(placeholder)
            #if os(macOS)
            .onChange(of: moveCaretToEndToken) { _, newToken in
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(25))
                    guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else {
                        return
                    }
                    guard ComposerCaretPolicy.shouldApplyProgrammaticCaretMove(
                        requestedToken: newToken,
                        lastAppliedToken: lastAppliedCaretToken,
                        hasMarkedText: textView.hasMarkedText()
                    ) else {
                        return
                    }
                    lastAppliedCaretToken = newToken
                    let end = ComposerCaretPolicy.endCaretUTF16Location(for: textView.string)
                    let range = NSRange(location: end, length: 0)
                    textView.setSelectedRange(range)
                    textView.scrollRangeToVisible(range)
                }
            }
            #endif
    }
}

#if os(iOS)
@available(iOS 18.0, *)
private struct SelectableComposerTextEditor: View {
    @Binding var text: String
    let placeholder: String
    var isFocused: FocusState<Bool>.Binding
    let moveCaretToEndToken: Int
    let onKeyPress: (KeyPress) -> KeyPress.Result

    @State private var selection: TextSelection?

    var body: some View {
        TextEditor(text: $text, selection: $selection)
            .font(.body)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.never)
            .focused(isFocused)
            .onKeyPress(
                keys: [.upArrow, .downArrow, .return, .tab, .escape],
                action: onKeyPress
            )
            .accessibilityLabel("消息输入框")
            .accessibilityHint(placeholder)
            .onChange(of: moveCaretToEndToken) { _, _ in
                selection = TextSelection(insertionPoint: text.endIndex)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(25))
                    selection = TextSelection(insertionPoint: text.endIndex)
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
            HStack(spacing: 6) {
                ForEach(attachments, id: \.self) { url in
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
