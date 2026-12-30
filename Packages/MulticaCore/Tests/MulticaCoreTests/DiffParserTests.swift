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
}
