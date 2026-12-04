import SwiftUI

/// Single-line syntax colouring for diff rows: comments, strings, numbers, keywords and
/// type names. Each line is tokenized on its own, so a block comment or multi-line string
/// is only coloured on lines that carry its delimiters.
struct DiffSyntaxHighlighter {
    enum Language {
        case swift
        case cFamily
        case python
        case shell
        case data
        case plain

        init(path: String) {
            let fileName = path.split(separator: "/").last.map(String.init) ?? path
            let pathExtension = fileName.split(separator: ".").count > 1
                ? String(fileName.split(separator: ".").last ?? "").lowercased()
                : ""
            switch pathExtension {
            case "swift":
                self = .swift
            case "js", "jsx", "ts", "tsx", "mjs", "cjs", "go", "rs", "java", "kt", "kts",
                 "c", "h", "cc", "cpp", "hpp", "m", "mm", "cs", "dart", "scala", "php":
                self = .cFamily
            case "py", "rb":
                self = .python
            case "sh", "bash", "zsh", "fish":
                self = .shell
            case "json", "yml", "yaml", "toml", "ini", "env", "plist", "xml":
                self = .data
            default:
                self = fileName == "Dockerfile" || fileName == "Makefile" ? .shell : .plain
            }
        }

        fileprivate func isStringQuote(_ character: Character) -> Bool {
            switch self {
            // A Swift backtick escapes an identifier; it does not open a string.
            case .swift: return character == "\""
            case .cFamily, .shell: return character == "\"" || character == "'" || character == "`"
            case .python, .data: return character == "\"" || character == "'"
            case .plain: return false
            }
        }

        fileprivate var keywords: Set<String> {
            switch self {
            case .swift: return Self.swiftKeywords
            case .cFamily: return Self.cFamilyKeywords
            case .python: return Self.pythonKeywords
            case .shell: return Self.shellKeywords
            case .data: return ["true", "false", "null", "yes", "no"]
            case .plain: return []
            }
        }

        fileprivate var highlightsTypeNames: Bool {
            self == .swift || self == .cFamily
        }

        private static let swiftKeywords: Set<String> = [
            "actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class",
            "continue", "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough",
            "false", "fileprivate", "final", "for", "func", "guard", "if", "import", "in", "indirect",
            "init", "inout", "internal", "is", "isolated", "lazy", "let", "mutating", "nil", "nonisolated",
            "open", "operator", "override", "private", "protocol", "public", "repeat", "rethrows", "return",
            "self", "Self", "some", "static", "struct", "subscript", "super", "switch", "throw", "throws",
            "true", "try", "typealias", "var", "weak", "where", "while",
        ]

        private static let cFamilyKeywords: Set<String> = [
            "abstract", "as", "async", "await", "bool", "break", "case", "catch", "char", "class", "const",
            "continue", "default", "defer", "delete", "do", "double", "else", "enum", "export", "extends",
            "false", "final", "finally", "float", "fn", "for", "from", "func", "function", "go", "if", "impl",
            "implements", "import", "in", "int", "interface", "let", "long", "match", "mod", "mut", "new",
            "nil", "null", "of", "package", "private", "protected", "pub", "public", "return", "self",
            "static", "struct", "super", "switch", "this", "throw", "trait", "true", "try", "type", "typeof",
            "undefined", "use", "var", "void", "while", "yield",
        ]

        private static let pythonKeywords: Set<String> = [
            "and", "as", "assert", "async", "await", "begin", "break", "class", "continue", "def", "del",
            "do", "elif", "else", "elsif", "end", "except", "False", "finally", "for", "from", "global",
            "if", "import", "in", "is", "lambda", "module", "nil", "None", "nonlocal", "not", "or", "pass",
            "raise", "require", "return", "self", "then", "True", "try", "unless", "while", "with", "yield",
        ]

        private static let shellKeywords: Set<String> = [
            "case", "do", "done", "elif", "else", "esac", "exit", "export", "fi", "for", "function", "if",
            "in", "local", "return", "set", "then", "until", "while",
        ]
    }

    private enum Token {
        case plain
        case keyword
        case typeName
        case string
        case number
        case comment

        var color: Color? {
            switch self {
            case .plain: return nil
            case .keyword: return .purple
            case .typeName: return .teal
            case .string: return .orange
            case .number: return .blue
            case .comment: return .secondary
            }
        }
    }

    let language: Language

    func highlight(_ line: String) -> AttributedString {
        guard language != .plain, !line.isEmpty else {
            return AttributedString(line)
        }

        let characters = Array(line)
        var output = AttributedString()
        var plainStart = 0
        var index = 0

        func emit(_ range: Range<Int>, _ token: Token) {
            guard !range.isEmpty else { return }
            var piece = AttributedString(String(characters[range]))
            if let color = token.color {
                piece.foregroundColor = color
            }
            output.append(piece)
        }

        func flushPlain(upTo end: Int) {
            emit(plainStart..<end, .plain)
        }

        while index < characters.count {
            let character = characters[index]

            if startsComment(at: index, in: characters) {
                flushPlain(upTo: index)
                emit(index..<characters.count, .comment)
                plainStart = characters.count
                index = characters.count
                break
            }

            if language.isStringQuote(character),
               let end = Self.endOfString(in: characters, from: index, quote: character) {
                flushPlain(upTo: index)
                emit(index..<end, .string)
                index = end
                plainStart = end
                continue
            }

            if character.isNumber, index == 0 || !Self.isIdentifierCharacter(characters[index - 1]) {
                var end = index + 1
                while end < characters.count,
                      characters[end].isNumber || characters[end].isLetter || characters[end] == "." || characters[end] == "_" {
                    // `0..<n` is a range, not a number.
                    if characters[end] == ".", end + 1 < characters.count, characters[end + 1] == "." {
                        break
                    }
                    end += 1
                }
                flushPlain(upTo: index)
                emit(index..<end, .number)
                index = end
                plainStart = end
                continue
            }

            if character.isLetter || character == "_" || character == "@" || character == "#" {
                var end = index + 1
                while end < characters.count, Self.isIdentifierCharacter(characters[end]) {
                    end += 1
                }
                let word = String(characters[index..<end])
                let token: Token
                if language.keywords.contains(word) || word.hasPrefix("@") || (word.hasPrefix("#") && word.count > 1) {
                    token = .keyword
                } else if language.highlightsTypeNames, let first = word.first, first.isUppercase, word.count > 1 {
                    token = .typeName
                } else {
                    token = .plain
                }
                if token != .plain {
                    flushPlain(upTo: index)
                    emit(index..<end, token)
                    plainStart = end
                }
                index = end
                continue
            }

            index += 1
        }

        flushPlain(upTo: characters.count)
        return output
    }

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    private func startsComment(at index: Int, in characters: [Character]) -> Bool {
        switch language {
        case .swift, .cFamily:
            // `://` in a URL is not a comment.
            return characters[index] == "/"
                && index + 1 < characters.count && characters[index + 1] == "/"
                && (index == 0 || characters[index - 1] != ":")
        case .python, .shell, .data:
            return characters[index] == "#" && (index == 0 || characters[index - 1].isWhitespace)
        case .plain:
            return false
        }
    }

    /// Index just past the closing quote. An unterminated double-quoted string runs to the
    /// end of the line; any other lone quote (a Rust lifetime, an apostrophe) is not a string.
    private static func endOfString(in characters: [Character], from start: Int, quote: Character) -> Int? {
        var index = start + 1
        while index < characters.count {
            if characters[index] == "\\" {
                index += 2
                continue
            }
            if characters[index] == quote {
                return index + 1
            }
            index += 1
        }
        return quote == "\"" ? characters.count : nil
    }
}
