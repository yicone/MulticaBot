import Foundation
import Testing
@testable import MulticaCore

@Suite("Prose column, soft breaks, and Markdown tables")
struct ProseLayoutTests {
    @Test("nil, infinite, and non-positive proposals are not column widths")
    func quantizedProposalRejectsUnusableWidths() {
        #expect(ProseColumnMetrics.quantizedProposal(nil) == nil)
        #expect(ProseColumnMetrics.quantizedProposal(.infinity) == nil)
        #expect(ProseColumnMetrics.quantizedProposal(.nan) == nil)
        #expect(ProseColumnMetrics.quantizedProposal(0) == nil)
        #expect(ProseColumnMetrics.quantizedProposal(-12) == nil)
        #expect(ProseColumnMetrics.quantizedProposal(360.9) == 360)
    }

    @Test("list text width subtracts indent, marker, and spacing")
    func listTextWidthLeavesRoomForTheMarker() {
        let nested = ProseColumnMetrics.listTextWidth(
            columnWidth: 420,
            indentLevel: 1,
            markerWidth: ProseColumnMetrics.unorderedMarkerWidth
        )
        #expect(nested == floor(420 - ProseColumnMetrics.indentStride - 16 - 6))

        let ordered = ProseColumnMetrics.listTextWidth(
            columnWidth: 360,
            indentLevel: 0,
            markerWidth: ProseColumnMetrics.orderedMarkerWidth
        )
        #expect(ordered == floor(360 - 28 - 6))
        #expect(ordered < 360)
    }

    @Test("wrapped prose keeps the column width and hard newlines hug")
    func viewWidthDoesNotHugALineThatFilledTheColumn() {
        let wrapped = ProseTextMeasurement(height: 64, maxLineWidth: 410, lineCount: 4)
        #expect(
            ProseColumnMetrics.viewWidth(proposed: 420, measured: wrapped, naturalLineCount: 1) == 420
        )

        let single = ProseTextMeasurement(height: 18, maxLineWidth: 80, lineCount: 1)
        #expect(
            ProseColumnMetrics.viewWidth(proposed: 420, measured: single, naturalLineCount: 1) == 80
        )

        let hardNewline = ProseTextMeasurement(height: 36, maxLineWidth: 90, lineCount: 2)
        #expect(
            ProseColumnMetrics.viewWidth(proposed: 420, measured: hardNewline, naturalLineCount: 2) == 90
        )

        #expect(
            ProseColumnMetrics.viewWidth(proposed: nil, measured: single, naturalLineCount: 1) == 80
        )
    }

    @Test("wide tables keep every column and scroll when the column is narrower")
    func markdownTableLayoutIncludesTheRightmostColumn() {
        let narrow = MarkdownTableLayout(columnCount: 3, containerWidth: 280)
        #expect(narrow.scrollsHorizontally)
        #expect(narrow.columnWidth == MarkdownTableLayout.minimumColumnWidth)
        #expect(narrow.contentWidth == narrow.columnWidth * 3)
        #expect(narrow.contentWidth > 280)

        let medium = MarkdownTableLayout(columnCount: 3, containerWidth: 400)
        #expect(!medium.scrollsHorizontally)
        #expect(medium.contentWidth <= 400)
        #expect(medium.contentWidth == medium.columnWidth * 3)

        let wide = MarkdownTableLayout(columnCount: 3, containerWidth: 900)
        #expect(!wide.scrollsHorizontally)
        #expect(wide.columnWidth == MarkdownTableLayout.maximumColumnWidth)
        #expect(wide.contentWidth == 660)
        #expect(wide.contentWidth <= 900)

        let unknown = MarkdownTableLayout(columnCount: 3, containerWidth: 0)
        #expect(unknown.scrollsHorizontally)
        #expect(unknown.contentWidth == MarkdownTableLayout.maximumColumnWidth * 3)
    }

    @Test("soft breaks wrap long URLs and tokens without touching CJK or short words")
    func softBreaksOnlyLongUnbrokenRuns() {
        let url = "https://aimaiai.cc/zjf"
        let brokenURL = ProseSoftBreak.insertingOpportunities(in: url)
        #expect(brokenURL.contains(ProseSoftBreak.marker))
        #expect(ProseSoftBreak.stripping(brokenURL) == url)

        let branch = "aa-47-translate-payload"
        let brokenBranch = ProseSoftBreak.insertingOpportunities(in: branch)
        #expect(brokenBranch.contains(ProseSoftBreak.marker))
        #expect(ProseSoftBreak.stripping(brokenBranch) == branch)

        #expect(ProseSoftBreak.insertingOpportunities(in: "Keychain pepper") == "Keychain pepper")

        let cjk = "原方案是按企业/多租户安全标准写的；但你是独立开发者在自己的机器上跑"
        #expect(ProseSoftBreak.insertingOpportunities(in: cjk) == cjk)

        let token = String(repeating: "a", count: 48)
        let brokenToken = ProseSoftBreak.insertingOpportunities(in: token)
        #expect(brokenToken.contains(ProseSoftBreak.marker))
        #expect(ProseSoftBreak.stripping(brokenToken) == token)

        let attributed = NSMutableAttributedString(string: url)
        attributed.addAttribute(.underlineStyle, value: 1, range: NSRange(location: 0, length: attributed.length))
        let applied = ProseSoftBreak.applying(to: attributed)
        #expect(ProseSoftBreak.stripping(applied.string) == url)
        let markerIndex = (applied.string as NSString).range(of: ProseSoftBreak.marker).location
        #expect(markerIndex != NSNotFound)
        let underline = applied.attribute(.underlineStyle, at: markerIndex, effectiveRange: nil) as? Int
        #expect(underline == 1)
    }
}

#if os(macOS)
import AppKit

@Suite("TextKit prose measurement")
@MainActor
struct ProseTextKitMeasurementTests {
    private let report = "原方案是按企业/多租户安全标准写的；但你是独立开发者在自己的机器上跑。现在你可以直接在正式环境 https://aimaiai.cc/zjf 继续。方案 B（完整企业级版）：保留原方案的 Keychain pepper、服务端。"

    private func styled(_ text: String, monospaced: Bool = false) -> NSAttributedString {
        SelectableProseMeasuring.styled(
            NSAttributedString(string: text),
            pointSize: 13,
            emphasized: false,
            monospaced: monospaced,
            isLightText: false,
            softBreaks: !monospaced
        )
    }

    @Test("CJK sentences and long tokens stay inside narrow and wide columns")
    func measurementWrapsInsteadOfClipping() {
        let text = styled(report + " " + String(repeating: "a", count: 48))
        let narrow = SelectableProseMeasuring.measure(
            text,
            width: 180,
            minimumHeight: 17,
            cacheKey: "narrow-report",
            characterWrap: false
        )
        let wide = SelectableProseMeasuring.measure(
            text,
            width: 640,
            minimumHeight: 17,
            cacheKey: "wide-report",
            characterWrap: false
        )
        #expect(narrow.lineCount > wide.lineCount)
        #expect(narrow.height > wide.height)
        #expect(narrow.maxLineWidth <= 180.5)
        #expect(wide.maxLineWidth <= 640.5)
        #expect(ProseSoftBreak.stripping(text.string).contains("https://aimaiai.cc/zjf"))
        #expect(ProseSoftBreak.stripping(text.string).contains("自己的机器上跑"))
    }

    @Test("list-item width and a zero container do not lay out one clipped line")
    func listWidthAndZeroContainerStayBounded() {
        let text = styled("远端分支清理：aa-47-translate-payload 已删除（git push origin --delete）。")
        let listWidth = ProseColumnMetrics.listTextWidth(
            columnWidth: 360,
            indentLevel: 0,
            markerWidth: ProseColumnMetrics.unorderedMarkerWidth
        )
        let list = SelectableProseMeasuring.measure(
            text,
            width: listWidth,
            minimumHeight: 17,
            cacheKey: "list-item",
            characterWrap: false
        )
        #expect(list.maxLineWidth <= listWidth + 0.5)
        #expect(list.lineCount >= 1)
        #expect(list.height >= 17)

        let zero = SelectableProseMeasuring.measure(
            text,
            width: 0,
            minimumHeight: 17,
            cacheKey: "zero-width",
            characterWrap: false
        )
        #expect(zero.maxLineWidth < 40)
        #expect(zero.lineCount > 3)
    }

    @Test("monospaced lines character-wrap inside the code column")
    func codeWrapsLongLines() {
        let code = styled(String(repeating: "a", count: 80), monospaced: true)
        let measured = SelectableProseMeasuring.measure(
            code,
            width: 120,
            minimumHeight: 14,
            cacheKey: "code-line",
            characterWrap: true
        )
        #expect(measured.lineCount > 1)
        #expect(measured.maxLineWidth <= 120.5)
    }
}
#endif
