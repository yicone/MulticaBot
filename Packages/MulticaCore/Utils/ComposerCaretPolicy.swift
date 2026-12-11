import Foundation

/// Pure-Swift caret positioning helpers for `OmniComposerView`.
///
/// Ensures programmatic caret moves (for explicit `Edit` prefill and `Append` actions)
/// only fire once per explicit request token, never interfere with normal typing or
/// active CJK IME composition (`hasMarkedText`), and compute exact UTF-16 end offsets.
public enum ComposerCaretPolicy {
    /// Returns the UTF-16 code unit offset at the end of `text` (suitable for `NSRange(location:length:)`).
    public static func endCaretUTF16Location(for text: String) -> Int {
        text.utf16.count
    }

    /// Returns `true` only when a brand-new programmatic caret-to-end request has arrived
    /// and the text view is not currently composing IME marked text.
    public static func shouldApplyProgrammaticCaretMove(
        requestedToken: Int,
        lastAppliedToken: Int,
        hasMarkedText: Bool
    ) -> Bool {
        requestedToken > 0 && requestedToken != lastAppliedToken && !hasMarkedText
    }

    /// Guard for `updateNSView` / `updateUIView`: NEVER push SwiftUI model text back into the
    /// native text view while an IME composition (`hasMarkedText` / `markedTextRange != nil`)
    /// is active, otherwise background WS/state refreshes wipe pinyin and turn number keys into digits.
    public static func shouldPushModelTextToNativeView(
        nativeText: String,
        modelText: String,
        hasMarkedText: Bool
    ) -> Bool {
        !hasMarkedText && nativeText != modelText
    }

    /// Guard for `textDidChange` / `textViewDidChange`: only propagate text back to the SwiftUI
    /// model once IME composition has committed (`!hasMarkedText`).
    public static func shouldSyncNativeTextToModel(hasMarkedText: Bool) -> Bool {
        !hasMarkedText
    }
}

/// Pure-Swift helpers for pasted image identification and temporary attachment file persistence.
public enum ComposerPasteboardImageHelper {
    public static let supportedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp"
    ]

    public static func isImageFileURL(_ url: URL) -> Bool {
        supportedImageExtensions.contains(url.pathExtension.lowercased())
    }

    /// Detects whether raw bytes begin with a known image magic header (PNG, JPEG, GIF, WebP, TIFF, BMP).
    public static func detectedImageExtension(for data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        let bytes = Array(data.prefix(12))
        if bytes.count >= 8,
           bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
           bytes[4] == 0x0D, bytes[5] == 0x0A, bytes[6] == 0x1A, bytes[7] == 0x0A {
            return "png"
        }
        if bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "jpg"
        }
        if bytes.count >= 6,
           bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38 {
            return "gif"
        }
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return "webp"
        }
        if (bytes[0] == 0x49 && bytes[1] == 0x49 && bytes[2] == 0x2A && bytes[3] == 0x00)
            || (bytes[0] == 0x4D && bytes[1] == 0x4D && bytes[2] == 0x00 && bytes[3] == 0x2A) {
            return "tiff"
        }
        if bytes[0] == 0x42 && bytes[1] == 0x4D {
            return "bmp"
        }
        return nil
    }

    /// Writes pasted image bytes to a unique temporary file suitable for composer attachments.
    public static func writeTemporaryImageData(
        _ data: Data,
        preferredExtension: String? = nil,
        directory: URL? = nil
    ) throws -> URL {
        let baseDir = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("MulticaBotPastedImages", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let ext = preferredExtension ?? detectedImageExtension(for: data) ?? "png"
        let fileURL = baseDir.appendingPathComponent("pasted-\(UUID().uuidString.lowercased()).\(ext)")
        try data.write(to: fileURL, options: [.atomic])
        return fileURL
    }
}
