import XCTest
@testable import MulticaCore

final class DiffParserTests: XCTestCase {
    private let gitDiff = """
    diff --git a/Sources/App/Config.swift b/Sources/App/Config.swift
    index 1a2b3c4..5d6e7f8 100644
    --- a/Sources/App/Config.swift
    +++ b/Sources/App/Config.swift
    @@ -10,6 +10,7 @@ struct Config {
         let host: String
         let port: Int
    -    let timeout = 5
    +    let timeout: Duration
    +    let retries: Int
     
         init() {}
     }
    @@ -40,3 +41,2 @@ extension Config {
     // trailer
    --- not a file header
     end
    diff --git a/README.md b/README.md
    new file mode 100644
    index 0000000..e69de29
    --- /dev/null
    +++ b/README.md
    @@ -0,0 +1,2 @@
    +# Title
    +Body
    \\ No newline at end of file
    diff --git a/Old.swift b/Old.swift
    deleted file mode 100644
    --- a/Old.swift
    +++ /dev/null
    @@ -1 +0,0 @@
    -let legacy = true
    diff --git a/Sources/Old Name.swift b/Sources/New Name.swift
    similarity index 96%
    rename from Sources/Old Name.swift
    rename to Sources/New Name.swift
    diff --git a/Assets/logo.png b/Assets/logo.png
    index 1111111..2222222 100644
    Binary files a/Assets/logo.png and b/Assets/logo.png differ
    """

    func testParsesMultiFileGitDiffWithLineNumbers() throws {
        let files = DiffParser().parse(gitDiff)
        XCTAssertEqual(files.map(\.path), [
            "Sources/App/Config.swift", "README.md", "Old.swift", "Sources/New Name.swift", "Assets/logo.png",
        ])
        XCTAssertEqual(files.map(\.change), [.modified, .added, .deleted, .renamed, .modified])

        let config = files[0]
        XCTAssertEqual(config.additions, 2)
        XCTAssertEqual(config.deletions, 2)
        XCTAssertEqual(config.hunks.count, 2)

        let first = config.hunks[0]
        XCTAssertEqual(first.header, "@@ -10,6 +10,7 @@ struct Config {")
        XCTAssertEqual([first.oldStart, first.oldCount, first.newStart, first.newCount], [10, 6, 10, 7])
        XCTAssertEqual(first.lines.map(\.kind), [
            .context, .context, .deletion, .addition, .addition, .context, .context, .context,
        ])
        XCTAssertEqual(first.lines[0].text, "    let host: String")
        XCTAssertEqual(first.lines[2].oldLineNumber, 12)
        XCTAssertNil(first.lines[2].newLineNumber)
        XCTAssertEqual(first.lines[3].newLineNumber, 12)
        XCTAssertEqual(first.lines[4].newLineNumber, 13)
        XCTAssertEqual(first.lines[5].text, "")
        XCTAssertEqual(first.lines[7].oldLineNumber, 15)
        XCTAssertEqual(first.lines[7].newLineNumber, 16)

        // A deleted line that looks like a file header stays inside its hunk.
        let second = config.hunks[1]
        XCTAssertEqual(second.lines.map(\.kind), [.context, .deletion, .context])
        XCTAssertEqual(second.lines[1].text, "-- not a file header")
        XCTAssertEqual(second.lines[1].oldLineNumber, 41)
        XCTAssertEqual(second.lines[2].newLineNumber, 42)
    }

    func testParsesAddedDeletedRenamedAndBinaryFiles() throws {
        let files = DiffParser().parse(gitDiff)

        let readme = files[1]
        XCTAssertEqual(readme.additions, 2)
        XCTAssertEqual(readme.deletions, 0)
        XCTAssertEqual(readme.hunks[0].lines.map(\.kind), [.addition, .addition, .noNewlineMarker])
        XCTAssertEqual(readme.hunks[0].lines[1].newLineNumber, 2)

        let deleted = files[2]
        XCTAssertEqual(deleted.deletions, 1)
        XCTAssertEqual(deleted.hunks[0].oldCount, 1)
        XCTAssertEqual(deleted.hunks[0].lines[0].oldLineNumber, 1)

        let renamed = files[3]
        XCTAssertEqual(renamed.oldPath, "Sources/Old Name.swift")
        XCTAssertTrue(renamed.hunks.isEmpty)

        let binary = files[4]
        XCTAssertTrue(binary.isBinary)
        XCTAssertTrue(binary.hunks.isEmpty)

        XCTAssertEqual(files.totalAdditions, 4)
        XCTAssertEqual(files.totalDeletions, 3)
    }

    func testParsesGitBinaryPatchAsBinary() throws {
        let binaryPatch = """
        diff --git a/Assets/icon.bin b/Assets/icon.bin
        index 1111111..2222222 100644
        GIT binary patch
        literal 4
        LcmZQzU|<0R002M$

        literal 0
        HcmV?d00001
        """

        let files = DiffParser().parse(binaryPatch)
        XCTAssertEqual(files.count, 1)
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(file.path, "Assets/icon.bin")
        XCTAssertTrue(file.isBinary)
        XCTAssertTrue(file.hunks.isEmpty)
    }

    func testParsesPlainUnifiedDiffAndCRLF() {
        let plain = "--- old/a.txt\t2026-01-01 10:00:00\r\n+++ new/a.txt\t2026-01-02 10:00:00\r\n@@ -1,2 +1,2 @@\r\n one\r\n-two\r\n+2\r\n--- b.txt\r\n+++ b.txt\r\n@@ -3 +3 @@\r\n-x\r\n+y\r\n"
        let files = DiffParser().parse(plain)
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(files[0].path, "new/a.txt")
        XCTAssertEqual(files[0].change, .renamed)
        XCTAssertEqual(files[0].hunks[0].lines.map(\.text), ["one", "two", "2"])
        XCTAssertEqual(files[1].path, "b.txt")
        XCTAssertEqual(files[1].change, .modified)
        XCTAssertEqual(files[1].hunks[0].lines.map(\.oldLineNumber), [3, nil])
        XCTAssertEqual(files[1].hunks[0].lines.map(\.newLineNumber), [nil, 3])
    }

    func testEmptyAndNonDiffInputYieldNoFiles() {
        XCTAssertTrue(DiffParser().parse("").isEmpty)
        XCTAssertTrue(DiffParser().parse("just some text\nwithout a diff\n").isEmpty)
    }

    func testSplitLayoutPairsDeletionsWithAdditions() throws {
        let hunk = try XCTUnwrap(DiffParser().parse(gitDiff).first?.hunks.first)
        let rows = DiffSplitLayout.rows(for: hunk)

        // context, context, (-timeout | +timeout), (nil | +retries), context x3
        XCTAssertEqual(rows.count, 7)
        XCTAssertEqual(rows[0].left, rows[0].right)
        XCTAssertEqual(rows[2].left?.kind, .deletion)
        XCTAssertEqual(rows[2].right?.kind, .addition)
        XCTAssertNil(rows[3].left)
        XCTAssertEqual(rows[3].right?.text, "    let retries: Int")
        XCTAssertEqual(rows[4].left?.kind, .context)
    }

    /// Rows from every hunk and file are laid out in one lazy stack, which drops rows whose
    /// ids repeat.
    func testSplitRowIdsAreUniqueAcrossHunksAndFiles() {
        let files = DiffParser().parse(MockDiffLibrary.unifiedDiff(forIssueId: MockDiffLibrary.authIssueId, title: ""))
        let rows = files.flatMap(\.hunks).flatMap(DiffSplitLayout.rows(for:))
        XCTAssertGreaterThan(files.flatMap(\.hunks).count, 2)
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
    }

    func testSplitLayoutStartsNewBlockWhenDeletionFollowsAddition() {
        let hunk = DiffHunk(header: "@@ -1,2 +1,2 @@", lines: [
            DiffLine(kind: .deletion, oldLineNumber: 1, text: "a"),
            DiffLine(kind: .addition, newLineNumber: 1, text: "A"),
            DiffLine(kind: .deletion, oldLineNumber: 2, text: "b"),
            DiffLine(kind: .addition, newLineNumber: 2, text: "B"),
        ])
        let rows = DiffSplitLayout.rows(for: hunk)
        XCTAssertEqual(rows.map { $0.left?.text }, ["a", "b"])
        XCTAssertEqual(rows.map { $0.right?.text }, ["A", "B"])
    }

    func testMockDiffLibraryIsWellFormedAndMatchesStats() {
        for (issueId, title) in [(MockDiffLibrary.authIssueId, nil), ("ISS-2317", "Add rate limiting\nto the API gateway")] as [(String, String?)] {
            let text = MockDiffLibrary.unifiedDiff(forIssueId: issueId, title: title)
            let files = DiffParser().parse(text)
            let stats = MockDiffLibrary.stats(forIssueId: issueId, title: title)

            XCTAssertEqual(files.count, 3, issueId)
            XCTAssertEqual(stats.filesChanged, 3)
            XCTAssertEqual(stats.additions, files.totalAdditions)
            XCTAssertEqual(stats.deletions, files.totalDeletions)
            XCTAssertGreaterThan(stats.additions, stats.deletions)

            // Every hunk's line counts agree with its header, so nothing was misparsed.
            for hunk in files.flatMap(\.hunks) {
                let oldLines = hunk.lines.filter { $0.kind == .context || $0.kind == .deletion }.count
                let newLines = hunk.lines.filter { $0.kind == .context || $0.kind == .addition }.count
                XCTAssertEqual(oldLines, hunk.oldCount, hunk.header)
                XCTAssertEqual(newLines, hunk.newCount, hunk.header)
            }
        }

        let auth = DiffParser().parse(MockDiffLibrary.unifiedDiff(forIssueId: MockDiffLibrary.authIssueId))
        XCTAssertEqual(auth.map(\.change), [.modified, .added, .modified])
        XCTAssertEqual(auth[0].hunks.count, 2)
        // The second hunk's new start is shifted by the first hunk's net additions.
        let firstHunk = auth[0].hunks[0]
        XCTAssertEqual(firstHunk.newCount - firstHunk.oldCount, 7)
        XCTAssertEqual(auth[0].hunks[1].newStart, auth[0].hunks[1].oldStart + 7)
    }

    func testUnquoteSinglePassGitCStyleEscapesAndOctalUTF8() {
        // Unquoted and non-surrounded strings pass through unchanged.
        XCTAssertEqual(FileBuilder.unquote("Sources/Plain.swift"), "Sources/Plain.swift")
        XCTAssertEqual(FileBuilder.unquote(#"Sources/\t\n\344\270\255.swift"#), #"Sources/\t\n\344\270\255.swift"#)
        XCTAssertEqual(FileBuilder.unquote("\""), "\"")
        XCTAssertEqual(FileBuilder.unquote("\"unclosed"), "\"unclosed")
        XCTAssertEqual(FileBuilder.unquote("unopened\""), "unopened\"")
        XCTAssertEqual(FileBuilder.unquote("\"\""), "")

        // Single-pass backslash & quote decoding without sequential corruption.
        XCTAssertEqual(FileBuilder.unquote(#""a/quote\"here.txt""#), #"a/quote"here.txt"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/back\\slash.txt""#), #"a/back\slash.txt"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/double\\\\slash.txt""#), #"a/double\\slash.txt"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/both\\\"here.txt""#), #"a/both\"here.txt"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/seq\\"here.txt""#), #"a/seq\"here.txt"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/trailing\\""#), #"a/trailing\"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/literal\\t\\n\\344\\270\\255""#), #"a/literal\t\n\344\270\255"#)

        // Control character escapes: \a, \b, \t, \n, \v, \f, \r.
        XCTAssertEqual(
            FileBuilder.unquote(#""a/\a\b\t\n\v\f\r""#),
            "a/\u{07}\u{08}\t\n\u{0B}\u{0C}\r"
        )

        // Multi-byte UTF-8 octal byte escapes (Chinese "中文" and 4-byte emoji "🚀").
        XCTAssertEqual(
            FileBuilder.unquote(#""a/\344\270\255\346\226\207.swift""#),
            "a/中文.swift"
        )
        XCTAssertEqual(
            FileBuilder.unquote(#""a/\360\237\232\200.txt""#),
            "a/🚀.txt"
        )
        XCTAssertEqual(
            FileBuilder.unquote(#""a/mix_中\346\226\207_\101.txt""#),
            "a/mix_中文_A.txt"
        )

        // Invalid, out-of-range, truncated, and invalid-UTF-8 escapes do not crash.
        XCTAssertEqual(FileBuilder.unquote(#""a/\400.txt""#), #"a/\400.txt"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/\777.txt""#), #"a/\777.txt"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/\34""#), #"a/\34"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/\3""#), #"a/\3"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/\380.txt""#), #"a/\380.txt"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/\z.txt""#), #"a/\z.txt"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/trailing\""#), #"a/trailing\"#)
        XCTAssertEqual(FileBuilder.unquote(#""a/\377""#), "a/\u{FFFD}")
    }

    func testParsesCQuotedPathsInGitHeadersMarkersAndRenames() throws {
        let diff = [
            // 1. Modified file with Chinese octal escapes, spaces, " b/", \" , \\, \t, \n and timestamped markers.
            #"diff --git "a/dir b/\344\270\255\346\226\207 \"v1\"\\a\tb\nc.swift" "b/dir b/\344\270\255\346\226\207 \"v1\"\\a\tb\nc.swift""#,
            "index 1111111..2222222 100644",
            #"--- "a/dir b/\344\270\255\346\226\207 \"v1\"\\a\tb\nc.swift""# + "\t2026-01-01 10:00:00 +0800",
            #"+++ "b/dir b/\344\270\255\346\226\207 \"v1\"\\a\tb\nc.swift""# + "\t2026-01-02 10:00:00 +0800",
            "@@ -1 +1 @@",
            "-old",
            "+new",

            // 2. Rename with C-quoted Chinese, \" and \\" sequences across diff --git, rename from/to, and ---/+++.
            #"diff --git "a/\346\227\247/\346\226\207\344\273\266\\\"1\\\".txt" "b/\346\226\260/\346\226\207\344\273\266\t2.txt""#,
            "similarity index 90%",
            #"rename from "\346\227\247/\346\226\207\344\273\266\\\"1\\\".txt""#,
            #"rename to "\346\226\260/\346\226\207\344\273\266\t2.txt""#,
            #"--- "a/\346\227\247/\346\226\207\344\273\266\\\"1\\\".txt""#,
            #"+++ "b/\346\226\260/\346\226\207\344\273\266\t2.txt""#,
            "@@ -1 +1 @@",
            "-before",
            "+after",

            // 3. Pure rename from unquoted path to C-quoted Chinese path containing " b/".
            #"diff --git a/docs/old name.md "b/docs b/\344\270\255\346\226\207.md""#,
            "similarity index 100%",
            "rename from docs/old name.md",
            #"rename to "docs b/\344\270\255\346\226\207.md""#,

            // 4. Binary file whose path only appears in `diff --git` (with " b/", trailing \\, and Chinese octal escapes).
            #"diff --git "a/assets b/\345\233\276\347\211\207\\" "b/assets b/\345\233\276\347\211\207\\""#,
            "index 3333333..4444444 100644",
            #"Binary files "a/assets b/\345\233\276\347\211\207\\" and "b/assets b/\345\233\276\347\211\207\\" differ"#,

            // 5. Quoted old path renamed to unquoted new path (no ---/+++ markers).
            #"diff --git "a/dir b/\344\270\255\346\226\207.txt" b/dir/ascii.txt"#,
            "similarity index 100%",
            #"rename from "dir b/\344\270\255\346\226\207.txt""#,
            "rename to dir/ascii.txt",
        ].joined(separator: "\n")

        let files = DiffParser().parse(diff)
        XCTAssertEqual(files.count, 5)

        let expectedComplex = "dir b/中文 \"v1\"\\a\tb\nc.swift"
        XCTAssertEqual(files[0].path, expectedComplex)
        XCTAssertEqual(files[0].change, .modified)
        XCTAssertEqual(files[0].additions, 1)
        XCTAssertEqual(files[0].deletions, 1)

        XCTAssertEqual(files[1].oldPath, #"旧/文件\"1\".txt"#)
        XCTAssertEqual(files[1].path, "新/文件\t2.txt")
        XCTAssertEqual(files[1].change, .renamed)
        XCTAssertEqual(files[1].additions, 1)
        XCTAssertEqual(files[1].deletions, 1)

        XCTAssertEqual(files[2].oldPath, "docs/old name.md")
        XCTAssertEqual(files[2].path, "docs b/中文.md")
        XCTAssertEqual(files[2].change, .renamed)

        XCTAssertEqual(files[3].path, #"assets b/图片\"#)
        XCTAssertEqual(files[3].change, .modified)
        XCTAssertTrue(files[3].isBinary)

        XCTAssertEqual(files[4].oldPath, "dir b/中文.txt")
        XCTAssertEqual(files[4].path, "dir/ascii.txt")
        XCTAssertEqual(files[4].change, .renamed)
    }

    func testParsesPlainUnifiedDiffWithCQuotedPathsAndTimestamps() {
        let plain = [
            #"--- "a/\344\270\255\346\226\207\t1.txt""# + "\t2026-01-01 10:00:00 +0800",
            #"+++ "b/\344\270\255\346\226\207\t1.txt""# + "\t2026-01-02 10:00:00 +0800",
            "@@ -1 +1 @@",
            "-hello",
            "+world",
        ].joined(separator: "\r\n")

        let files = DiffParser().parse(plain)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].path, "中文\t1.txt")
        XCTAssertEqual(files[0].change, .modified)
        XCTAssertEqual(files[0].additions, 1)
        XCTAssertEqual(files[0].deletions, 1)
    }

    func testParsesAddedAndDeletedCQuotedPathsAndUnquotedPathWithEmbeddedBPrefix() {
        let diff = [
            // Added file with Chinese octal escapes, " b/", \" and \\.
            #"diff --git "a/dir b/\344\270\255\"\\new.txt" "b/dir b/\344\270\255\"\\new.txt""#,
            "new file mode 100644",
            "--- /dev/null",
            #"+++ "b/dir b/\344\270\255\"\\new.txt""# + "\t2026-01-01 00:00:00 +0800",
            "@@ -0,0 +1 @@",
            "+added",

            // Deleted file with Chinese octal escapes and \r\n inside filename.
            #"diff --git "a/\346\226\207\r\n.txt" "b/\346\226\207\r\n.txt""#,
            "deleted file mode 100644",
            #"--- "a/\346\226\207\r\n.txt""#,
            "+++ /dev/null",
            "@@ -1 +0,0 @@",
            "-removed",

            // Unquoted path containing " b/" (must not mis-split on inner " b/").
            "diff --git a/folder b/notes.txt b/folder b/notes.txt",
            "index 1111111..2222222 100644",
            "Binary files a/folder b/notes.txt and b/folder b/notes.txt differ",
        ].joined(separator: "\n")

        let files = DiffParser().parse(diff)
        XCTAssertEqual(files.count, 3)

        XCTAssertEqual(files[0].path, #"dir b/中"\new.txt"#)
        XCTAssertEqual(files[0].change, .added)
        XCTAssertEqual(files[0].additions, 1)

        XCTAssertEqual(files[1].path, "文\r\n.txt")
        XCTAssertEqual(files[1].change, .deleted)
        XCTAssertEqual(files[1].deletions, 1)

        XCTAssertEqual(files[2].path, "folder b/notes.txt")
        XCTAssertEqual(files[2].change, .modified)
        XCTAssertTrue(files[2].isBinary)
    }

    func testLiveReproQuotedBinaryPathStartingWithCombiningMark() {
        let diff = #"""
        diff --git "a/\314\201.txt" "b/\314\201.txt"
        Binary files "a/\314\201.txt" and "b/\314\201.txt" differ
        """#
        XCTAssertEqual(DiffParser().parse(diff).first?.path, "\u{0301}.txt")
    }

    func testStrippingSidePrefixOperatesAtUTF8ByteLevel() {
        XCTAssertEqual(FileBuilder.strippingSidePrefix("a/\u{0301}.txt"), "\u{0301}.txt")
        XCTAssertEqual(FileBuilder.strippingSidePrefix("b/\u{0301}.txt"), "\u{0301}.txt")
        XCTAssertEqual(FileBuilder.strippingSidePrefix("a/\u{FE0F}icon"), "\u{FE0F}icon")
        XCTAssertEqual(FileBuilder.strippingSidePrefix("b/\u{200D}join"), "\u{200D}join")
        // Combining mark attached to 'a' or 'b' is a distinct directory name, not a Git side prefix.
        XCTAssertEqual(FileBuilder.strippingSidePrefix("a\u{0301}/file.txt"), "a\u{0301}/file.txt")
        XCTAssertEqual(FileBuilder.strippingSidePrefix("b\u{0301}/file.txt"), "b\u{0301}/file.txt")
        XCTAssertEqual(FileBuilder.strippingSidePrefix("\u{0301}.txt"), "\u{0301}.txt")
    }

    func testParsesCombiningMarkPathsInQuotedAndUnquotedHeadersAndMarkers() {
        let diff = [
            // 1. Quoted combining-mark path across diff --git and ---/+++ markers with timestamps.
            #"diff --git "a/\314\201.txt" "b/\314\201.txt""#,
            "index 1111111..2222222 100644",
            #"--- "a/\314\201.txt""# + "\t2026-01-01 00:00:00 +0000",
            #"+++ "b/\314\201.txt""# + "\t2026-01-02 00:00:00 +0000",
            "@@ -1,2 +1,2 @@\u{0301}",
            " \u{0301}ctx",
            "-\u{0301}old",
            "+\u{0301}new",

            // 2. Quoted added file starting with combining mark (--- /dev/null, +++ "b/...").
            #"diff --git "a/\314\201added.txt" "b/\314\201added.txt""#,
            "new file mode 100644",
            "--- /dev/null",
            #"+++ "b/\314\201added.txt""#,
            "@@ -0,0 +1 @@",
            "+hello",

            // 3. Quoted deleted file starting with combining mark (--- "a/...", +++ /dev/null).
            #"diff --git "a/\314\201deleted.txt" "b/\314\201deleted.txt""#,
            "deleted file mode 100644",
            #"--- "a/\314\201deleted.txt""#,
            "+++ /dev/null",
            "@@ -1 +0,0 @@",
            "-bye",

            // 4. Unquoted combining-mark paths (`core.quotePath = false`) in diff --git and ---/+++.
            "diff --git a/\u{0301}unquoted.txt b/\u{0301}unquoted.txt",
            "--- a/\u{0301}unquoted.txt\t2026-01-01 00:00:00",
            "+++ b/\u{0301}unquoted.txt\t2026-01-02 00:00:00",
            "@@ -1 +1 @@",
            "-a",
            "+b",

            // 5. Unquoted rename where old path contains " b/" and new path starts with a combining mark.
            "diff --git a/dir b/\u{0301}old.txt b/\u{0301}new.txt",
            "similarity index 100%",
            "rename from dir b/\u{0301}old.txt",
            "rename to \u{0301}new.txt",

            // 6. Unquoted rename without rename from/to headers (relies on Case 4 byte search for " b/").
            "diff --git a/dir b/old.txt b/\u{0301}target.txt",
            "Binary files a/dir b/old.txt and b/\u{0301}target.txt differ",
        ].joined(separator: "\n")

        let files = DiffParser().parse(diff)
        XCTAssertEqual(files.count, 6)

        XCTAssertEqual(files[0].path, "\u{0301}.txt")
        XCTAssertEqual(files[0].change, .modified)
        XCTAssertEqual(files[0].additions, 1)
        XCTAssertEqual(files[0].deletions, 1)
        XCTAssertEqual(files[0].hunks.first?.lines.map(\.kind), [.context, .deletion, .addition])
        XCTAssertEqual(files[0].hunks.first?.lines.map(\.text), ["\u{0301}ctx", "\u{0301}old", "\u{0301}new"])

        XCTAssertEqual(files[1].path, "\u{0301}added.txt")
        XCTAssertEqual(files[1].change, .added)

        XCTAssertEqual(files[2].path, "\u{0301}deleted.txt")
        XCTAssertEqual(files[2].change, .deleted)

        XCTAssertEqual(files[3].path, "\u{0301}unquoted.txt")
        XCTAssertEqual(files[3].change, .modified)

        XCTAssertEqual(files[4].oldPath, "dir b/\u{0301}old.txt")
        XCTAssertEqual(files[4].path, "\u{0301}new.txt")
        XCTAssertEqual(files[4].change, .renamed)

        XCTAssertEqual(files[5].oldPath, "dir b/old.txt")
        XCTAssertEqual(files[5].path, "\u{0301}target.txt")
        XCTAssertEqual(files[5].change, .renamed)
        XCTAssertTrue(files[5].isBinary)
    }

    func testParsesPlainUnifiedDiffWithCombiningMarkAfterMarkerSpaceAndTab() {
        let plain = [
            "--- \u{0301}.txt\t\u{0301}2026-01-01 00:00:00",
            "+++  \u{0301}.txt\t\u{0301}2026-01-02 00:00:00",
            "@@ -1 +1 @@",
            "-old",
            "+new",
        ].joined(separator: "\n")

        let files = DiffParser().parse(plain)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].path, "\u{0301}.txt")
        XCTAssertEqual(files[0].change, .modified)
        XCTAssertEqual(files[0].additions, 1)
        XCTAssertEqual(files[0].deletions, 1)
    }

    func testPreservesTrailingSpaceInUnquotedMarkerPathBeforeTab() {
        let gitTrailingTab = "diff --git a/x  b/x \n--- a/x \t\n+++ b/x \t\n@@ -1 +1 @@\n-old\n+new\n"
        let gitFiles = DiffParser().parse(gitTrailingTab)
        XCTAssertEqual(gitFiles.count, 1)
        XCTAssertEqual(gitFiles.first.map { Array($0.path.utf8) }, [0x78, 0x20])

        let withTimestamp = "--- a/note \t2026-01-01 10:00:00\n+++ b/note \t2026-01-02 10:00:00\n@@ -1 +1 @@\n-a\n+b\n"
        let tsFiles = DiffParser().parse(withTimestamp)
        XCTAssertEqual(tsFiles.count, 1)
        XCTAssertEqual(tsFiles[0].path, "note ")
    }
}
