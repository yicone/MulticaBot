import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Search field that reports IME composition so an uncommitted marked string does not start a search.
struct ConversationSearchField: View {
    @Binding var text: String
    var focusRequestToken: Int
    var onSubmit: () -> Void
    var onEscape: () -> Void
    var onShiftSubmit: () -> Void
    var onComposingChange: (Bool) -> Void

    var body: some View {
        PlatformConversationSearchField(
            text: $text,
            focusRequestToken: focusRequestToken,
            onSubmit: onSubmit,
            onEscape: onEscape,
            onShiftSubmit: onShiftSubmit,
            onComposingChange: onComposingChange
        )
    }
}

#if os(macOS)
private struct PlatformConversationSearchField: NSViewRepresentable {
    @Binding var text: String
    var focusRequestToken: Int
    var onSubmit: () -> Void
    var onEscape: () -> Void
    var onShiftSubmit: () -> Void
    var onComposingChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onComposingChange: onComposingChange)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.placeholderString = "搜索当前会话消息…"
        field.delegate = context.coordinator
        field.lineBreakMode = .byTruncatingTail
        context.coordinator.field = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onSubmit = onSubmit
        context.coordinator.onEscape = onEscape
        context.coordinator.onShiftSubmit = onShiftSubmit
        context.coordinator.onComposingChange = onComposingChange
        let composing = (field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
        if field.stringValue != text, !composing {
            field.stringValue = text
        }
        if context.coordinator.lastFocusToken != focusRequestToken {
            context.coordinator.lastFocusToken = focusRequestToken
            DispatchQueue.main.async {
                field.window?.makeFirstResponder(field)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var onSubmit: () -> Void = {}
        var onEscape: () -> Void = {}
        var onShiftSubmit: () -> Void = {}
        var onComposingChange: (Bool) -> Void
        var lastFocusToken = 0
        weak var field: NSTextField?

        init(text: Binding<String>, onComposingChange: @escaping (Bool) -> Void) {
            self.text = text
            self.onComposingChange = onComposingChange
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let composing = (field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
            onComposingChange(composing)
            if !composing {
                text.wrappedValue = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    onShiftSubmit()
                } else {
                    onSubmit()
                }
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                onEscape()
                return true
            }
            return false
        }
    }
}
#else
private struct PlatformConversationSearchField: UIViewRepresentable {
    @Binding var text: String
    var focusRequestToken: Int
    var onSubmit: () -> Void
    var onEscape: () -> Void
    var onShiftSubmit: () -> Void
    var onComposingChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onSubmit: onSubmit, onComposingChange: onComposingChange)
    }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.placeholder = "搜索当前会话消息…"
        field.font = .preferredFont(forTextStyle: .callout)
        field.returnKeyType = .search
        field.autocorrectionType = .no
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        context.coordinator.field = field
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onSubmit = onSubmit
        context.coordinator.onComposingChange = onComposingChange
        if field.text != text, field.markedTextRange == nil {
            field.text = text
        }
        if context.coordinator.lastFocusToken != focusRequestToken {
            context.coordinator.lastFocusToken = focusRequestToken
            DispatchQueue.main.async {
                field.becomeFirstResponder()
            }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        var onSubmit: () -> Void
        var onComposingChange: (Bool) -> Void
        var lastFocusToken = 0
        weak var field: UITextField?

        init(text: Binding<String>, onSubmit: @escaping () -> Void, onComposingChange: @escaping (Bool) -> Void) {
            self.text = text
            self.onSubmit = onSubmit
            self.onComposingChange = onComposingChange
        }

        @objc func editingChanged(_ field: UITextField) {
            let composing = field.markedTextRange != nil
            onComposingChange(composing)
            if !composing {
                text.wrappedValue = field.text ?? ""
            }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            onSubmit()
            return true
        }
    }
}
#endif
