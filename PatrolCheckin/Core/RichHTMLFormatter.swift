import Foundation
import SwiftUI

// MARK: - 纯 Swift 高性能富文本 HTML 解析器（零 WebKit、零主线程卡顿、适配深浅色模式）

struct RichHTMLTextRun: Equatable, Sendable {
    let text: String
    let isBold: Bool
    let isItalic: Bool
}

enum RichHTMLBlockStyle: Equatable, Sendable {
    case heading(level: Int)
    case subheading
    case paragraph
    case listItem
}

enum RichHTMLBlockAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing
}

struct RichHTMLBlock: Identifiable, Equatable, Sendable {
    let id: Int
    let style: RichHTMLBlockStyle
    let alignment: RichHTMLBlockAlignment
    let hasFirstLineIndent: Bool
    let runs: [RichHTMLTextRun]

    var plainText: String {
        runs.map(\.text).joined()
    }
}

enum RichHTMLFormatter {
    private static let namedEntities: [String: String] = [
        "nbsp": " ",
        "ensp": " ",
        "emsp": " ",
        "thinsp": " ",
        "amp": "&",
        "lt": "<",
        "gt": ">",
        "quot": "\"",
        "apos": "'",
        "ldquo": "“",
        "rdquo": "”",
        "lsquo": "‘",
        "rsquo": "’",
        "mdash": "—",
        "ndash": "–",
        "hellip": "…",
        "middot": "·",
        "bull": "•",
        "times": "×",
        "divide": "÷",
        "plusmn": "±",
        "deg": "°",
        "le": "≤",
        "ge": "≥",
        "ne": "≠",
        "asymp": "≈",
        "copy": "©",
        "reg": "®",
        "trade": "™",
        "rarr": "→",
        "larr": "←",
        "uarr": "↑",
        "darr": "↓",
        "laquo": "«",
        "raquo": "»",
        "sect": "§",
        "para": "¶",
        "micro": "μ",
        "alpha": "α",
        "beta": "β",
        "gamma": "γ",
        "delta": "δ",
        "omega": "ω",
        "Omega": "Ω"
    ]

    private static let blockOpenTags: Set<String> = [
        "p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
        "li", "blockquote", "tr", "section", "article",
        "header", "footer", "table", "ul", "ol", "pre", "dd", "dt"
    ]

    private static let blockCloseTags: Set<String> = [
        "p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
        "li", "blockquote", "tr", "section", "article",
        "header", "footer", "table", "ul", "ol", "pre", "dd", "dt"
    ]

    /// 判断字符串是否像 HTML 富文本（避免误伤纯文本中的 `< 6` 或 `a < b`）
    nonisolated static func looksLikeHTML(_ raw: String) -> Bool {
        guard raw.contains("<") else { return false }
        var idx = raw.startIndex
        while idx < raw.endIndex, let lt = raw[idx...].firstIndex(of: "<") {
            let afterLT = raw.index(after: lt)
            guard afterLT < raw.endIndex else { break }
            let ch = raw[afterLT]
            if ch == "/" || ch == "!" || ch == "?" || isASCIIAlpha(ch) {
                if let gt = raw[afterLT...].firstIndex(of: ">") {
                    let tagToken = raw[afterLT..<gt]
                    if !tagToken.isEmpty {
                        return true
                    }
                }
            }
            idx = afterLT
        }
        return false
    }

    /// 列表摘要用：极速提取单行可读纯文本，支持提前截断，滚动零卡顿
    nonisolated static func plainPreview(_ raw: String, maxLength: Int = 200) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let limit = max(16, maxLength)

        // 快速通道：纯文本且不含实体与标签
        if !trimmed.contains("<") && !trimmed.contains("&") {
            return collapseSingleLine(trimmed, maxLength: limit)
        }

        let normalized = unwrapDoubleEscapedIfNeeded(trimmed)
        if !looksLikeHTML(normalized) {
            return collapseSingleLine(decodeEntities(normalized), maxLength: limit)
        }

        let cleaned = stripIgnoredBlocks(normalized)
        var out = ""
        out.reserveCapacity(min(limit + 8, 256))
        var lastWasSpace = true

        func appendText(_ chunk: Substring) {
            guard out.count < limit else { return }
            let decoded = decodeEntities(String(chunk))
            for ch in decoded {
                if isHorizontalOrVerticalSpace(ch) {
                    if !lastWasSpace {
                        out.append(" ")
                        lastWasSpace = true
                    }
                } else {
                    out.append(ch)
                    lastWasSpace = false
                    if out.count >= limit { break }
                }
            }
        }

        var idx = cleaned.startIndex
        while idx < cleaned.endIndex && out.count < limit {
            if let lt = cleaned[idx...].firstIndex(of: "<") {
                if lt > idx {
                    appendText(cleaned[idx..<lt])
                    if out.count >= limit { break }
                }
                let afterLT = cleaned.index(after: lt)
                if let gt = cleaned[afterLT...].firstIndex(of: ">") {
                    let tagBody = cleaned[afterLT..<gt]
                    let (tagName, _, _) = parseTagHeader(tagBody)
                    if blockOpenTags.contains(tagName) || blockCloseTags.contains(tagName)
                        || tagName == "br" || tagName == "td" || tagName == "th" || tagName == "hr" {
                        if !lastWasSpace && !out.isEmpty {
                            out.append(" ")
                            lastWasSpace = true
                        }
                    }
                    idx = cleaned.index(after: gt)
                } else {
                    appendText(cleaned[lt...])
                    break
                }
            } else {
                appendText(cleaned[idx...])
                break
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 详情页与复制用：解析为结构化段落块（标题、子标题、居中、首行缩进、列表项、行内加粗/斜体）
    nonisolated static func parseBlocks(_ raw: String) -> [RichHTMLBlock] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let normalized = unwrapDoubleEscapedIfNeeded(trimmed)

        // 纯文本模式：保留原有分段换行
        if !looksLikeHTML(normalized) {
            let decoded = decodeEntities(normalized)
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            var blocks: [RichHTMLBlock] = []
            var nextID = 0
            for rawLine in decoded.components(separatedBy: "\n") {
                let line = trimBlankEdges(rawLine)
                guard !line.isEmpty else { continue }
                blocks.append(RichHTMLBlock(
                    id: nextID,
                    style: .paragraph,
                    alignment: .leading,
                    hasFirstLineIndent: false,
                    runs: [RichHTMLTextRun(text: line, isBold: false, isItalic: false)]
                ))
                nextID += 1
            }
            return blocks
        }

        let cleaned = stripIgnoredBlocks(normalized)
        var blocks: [RichHTMLBlock] = []
        var nextID = 0

        var currentRuns: [RichHTMLTextRun] = []
        var currentAlignment: RichHTMLBlockAlignment = .leading
        var currentIndent = false
        var currentHeadingLevel = 0
        var inListItem = false
        var boldDepth = 0
        var italicDepth = 0
        var spanBoldStack: [Bool] = []
        var blockBoldStack: [Bool] = []

        func isCurrentlyBold() -> Bool {
            boldDepth > 0 || currentHeadingLevel > 0 || spanBoldStack.contains(true) || blockBoldStack.contains(true)
        }

        func appendRun(_ text: String, bold: Bool, italic: Bool) {
            guard !text.isEmpty else { return }
            if let last = currentRuns.last, last.isBold == bold && last.isItalic == italic {
                currentRuns[currentRuns.count - 1] = RichHTMLTextRun(
                    text: last.text + text,
                    isBold: bold,
                    isItalic: italic
                )
            } else {
                currentRuns.append(RichHTMLTextRun(text: text, isBold: bold, isItalic: italic))
            }
        }

        func flushBlock() {
            guard !currentRuns.isEmpty else {
                currentAlignment = .leading
                currentIndent = false
                return
            }

            // 裁剪首尾空白（含全角空格与 &nbsp;），避免产生空白占位段
            var trimmedRuns = currentRuns
            while let first = trimmedRuns.first {
                let stripped = stripLeadingBlanks(first.text)
                if stripped.isEmpty {
                    trimmedRuns.removeFirst()
                } else {
                    trimmedRuns[0] = RichHTMLTextRun(text: stripped, isBold: first.isBold, isItalic: first.isItalic)
                    break
                }
            }
            while let last = trimmedRuns.last {
                let stripped = stripTrailingBlanks(last.text)
                if stripped.isEmpty {
                    trimmedRuns.removeLast()
                } else {
                    trimmedRuns[trimmedRuns.count - 1] = RichHTMLTextRun(text: stripped, isBold: last.isBold, isItalic: last.isItalic)
                    break
                }
            }

            let joined = trimmedRuns.map(\.text).joined()
            let hasVisible = joined.contains { !isHorizontalOrVerticalSpace($0) }
            if hasVisible && !trimmedRuns.isEmpty {
                let allBold = trimmedRuns.allSatisfy { run in
                    run.isBold || !run.text.contains(where: { !isHorizontalOrVerticalSpace($0) })
                }
                let style: RichHTMLBlockStyle
                if currentHeadingLevel > 0 {
                    style = .heading(level: currentHeadingLevel)
                } else if inListItem {
                    style = .listItem
                } else if allBold && joined.count <= 64 && !joined.hasSuffix("。") && !joined.contains("\n") {
                    style = .subheading
                } else {
                    style = .paragraph
                }
                blocks.append(RichHTMLBlock(
                    id: nextID,
                    style: style,
                    alignment: currentAlignment,
                    hasFirstLineIndent: currentIndent && style == .paragraph && currentAlignment == .leading,
                    runs: trimmedRuns
                ))
                nextID += 1
            }

            currentRuns.removeAll(keepingCapacity: true)
            currentAlignment = .leading
            currentIndent = false
        }

        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            if let lt = cleaned[idx...].firstIndex(of: "<") {
                if lt > idx {
                    let rawText = String(cleaned[idx..<lt])
                    let decoded = decodeEntities(rawText)
                    let norm = normalizeInlineWhitespace(decoded)
                    if !norm.isEmpty {
                        appendRun(norm, bold: isCurrentlyBold(), italic: italicDepth > 0)
                    }
                }
                let afterLT = cleaned.index(after: lt)
                if let gt = cleaned[afterLT...].firstIndex(of: ">") {
                    let tagBody = cleaned[afterLT..<gt]
                    let (tagName, isClosing, isSelfClosing) = parseTagHeader(tagBody)

                    if tagName == "br" {
                        if !currentRuns.isEmpty {
                            appendRun("\n", bold: false, italic: false)
                        }
                    } else if tagName == "hr" {
                        flushBlock()
                    } else if tagName == "td" || tagName == "th" {
                        if isClosing && !currentRuns.isEmpty {
                            appendRun("  ", bold: false, italic: false)
                        }
                    } else if tagName == "strong" || tagName == "b" {
                        if isClosing {
                            boldDepth = max(0, boldDepth - 1)
                        } else if !isSelfClosing {
                            boldDepth += 1
                        }
                    } else if tagName == "em" || tagName == "i" {
                        if isClosing {
                            italicDepth = max(0, italicDepth - 1)
                        } else if !isSelfClosing {
                            italicDepth += 1
                        }
                    } else if tagName == "span" || tagName == "font" {
                        if isClosing {
                            if !spanBoldStack.isEmpty { spanBoldStack.removeLast() }
                        } else if !isSelfClosing {
                            spanBoldStack.append(hasBoldStyle(tagBody))
                        }
                    } else if blockOpenTags.contains(tagName) {
                        if isClosing {
                            flushBlock()
                            if tagName.hasPrefix("h"), tagName.count == 2 {
                                currentHeadingLevel = 0
                            }
                            if tagName == "li" {
                                inListItem = false
                            }
                            if !blockBoldStack.isEmpty { blockBoldStack.removeLast() }
                        } else if !isSelfClosing {
                            flushBlock()
                            if tagName.hasPrefix("h"), tagName.count == 2, let lvl = Int(String(tagName.dropFirst())) {
                                currentHeadingLevel = lvl
                            }
                            if tagName == "li" {
                                inListItem = true
                            }
                            currentAlignment = extractAlignment(tagBody)
                            currentIndent = hasPositiveTextIndent(tagBody)
                            blockBoldStack.append(hasBoldStyle(tagBody))
                        }
                    }
                    idx = cleaned.index(after: gt)
                } else {
                    let tail = normalizeInlineWhitespace(decodeEntities(String(cleaned[lt...])))
                    if !tail.isEmpty {
                        appendRun(tail, bold: isCurrentlyBold(), italic: italicDepth > 0)
                    }
                    break
                }
            } else {
                let tail = normalizeInlineWhitespace(decodeEntities(String(cleaned[idx...])))
                if !tail.isEmpty {
                    appendRun(tail, bold: isCurrentlyBold(), italic: italicDepth > 0)
                }
                break
            }
        }
        flushBlock()
        return blocks
    }

    /// 导出干净的多段落纯文本（供「复制正文」使用）
    nonisolated static func plainDocumentText(_ raw: String) -> String {
        let blocks = parseBlocks(raw)
        guard !blocks.isEmpty else { return plainPreview(raw, maxLength: 4000) }
        return blocks.map { block in
            switch block.style {
            case .listItem:
                return "• \(block.plainText)"
            case .heading, .subheading, .paragraph:
                return block.plainText
            }
        }.joined(separator: "\n\n")
    }

    /// 解码命名实体、十进制实体（&#12288;）与十六进制实体（&#x3000;）
    nonisolated static func decodeEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var out = ""
        out.reserveCapacity(input.count)
        var idx = input.startIndex
        while idx < input.endIndex {
            if let amp = input[idx...].firstIndex(of: "&") {
                if amp > idx {
                    out.append(contentsOf: input[idx..<amp])
                }
                let afterAmp = input.index(after: amp)
                // 实体最长不超过 16 字符
                let searchEnd = input.index(afterAmp, offsetBy: 16, limitedBy: input.endIndex) ?? input.endIndex
                if let semi = input[afterAmp..<searchEnd].firstIndex(of: ";") {
                    let token = String(input[afterAmp..<semi])
                    if let decoded = decodeSingleEntity(token) {
                        out.append(decoded)
                        idx = input.index(after: semi)
                        continue
                    }
                }
                out.append("&")
                idx = afterAmp
            } else {
                out.append(contentsOf: input[idx...])
                break
            }
        }
        return out
    }

    // MARK: - Private Helpers

    private nonisolated static func decodeSingleEntity(_ token: String) -> String? {
        guard !token.isEmpty else { return nil }
        if token.hasPrefix("#") {
            let numPart = token.dropFirst()
            let codePoint: UInt32?
            if numPart.hasPrefix("x") || numPart.hasPrefix("X") {
                codePoint = UInt32(numPart.dropFirst(), radix: 16)
            } else {
                codePoint = UInt32(numPart, radix: 10)
            }
            if let cp = codePoint, let scalar = UnicodeScalar(cp) {
                if cp == 0x00A0 || cp == 0x2002 || cp == 0x2003 {
                    return " "
                }
                return String(scalar)
            }
            return nil
        }
        if let exact = namedEntities[token] { return exact }
        return namedEntities[token.lowercased()]
    }

    private nonisolated static func unwrapDoubleEscapedIfNeeded(_ input: String) -> String {
        guard !looksLikeHTML(input), input.contains("&lt;") else { return input }
        let decoded = decodeEntities(input)
        return looksLikeHTML(decoded) ? decoded : input
    }

    /// 移除 HTML 注释、`style`、`script`、`head`、`xml` 块，避免 CSS/JS/Word 元数据泄露到正文
    private nonisolated static func stripIgnoredBlocks(_ input: String) -> String {
        var result = input
        // 1. 移除 HTML 注释 <!-- ... -->
        while let start = result.range(of: "<!--") {
            if let end = result.range(of: "-->", range: start.upperBound..<result.endIndex) {
                result.removeSubrange(start.lowerBound..<end.upperBound)
            } else {
                result.removeSubrange(start.lowerBound..<result.endIndex)
                break
            }
        }
        // 2. 移除 <style> / <script> / <head> / <xml>
        for tag in ["style", "script", "head", "xml"] {
            var searchStart = result.startIndex
            while searchStart < result.endIndex,
                  let openStart = result.range(of: "<\(tag)", options: .caseInsensitive, range: searchStart..<result.endIndex) {
                let afterName = openStart.upperBound
                if afterName < result.endIndex {
                    let nextCh = result[afterName]
                    if isASCIIAlpha(nextCh) || nextCh.isNumber {
                        searchStart = afterName
                        continue
                    }
                }
                if let closeRange = result.range(of: "</\(tag)>", options: .caseInsensitive, range: openStart.upperBound..<result.endIndex) {
                    result.removeSubrange(openStart.lowerBound..<closeRange.upperBound)
                    searchStart = openStart.lowerBound
                } else if let gt = result[openStart.upperBound...].firstIndex(of: ">") {
                    result.removeSubrange(openStart.lowerBound...gt)
                    searchStart = openStart.lowerBound
                } else {
                    break
                }
            }
        }
        return result
    }

    private nonisolated static func parseTagHeader(_ tagBody: Substring) -> (name: String, isClosing: Bool, isSelfClosing: Bool) {
        var s = tagBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return ("", false, false) }
        var isClosing = false
        var isSelfClosing = false
        if s.hasPrefix("/") {
            isClosing = true
            s.removeFirst()
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if s.hasSuffix("/") {
            isSelfClosing = true
        }
        var name = ""
        for ch in s {
            if isASCIIAlpha(ch) || ch.isNumber || ch == ":" || ch == "-" {
                name.append(ch)
            } else {
                break
            }
        }
        return (name.lowercased(), isClosing, isSelfClosing)
    }

    private nonisolated static func extractAlignment(_ tagBody: Substring) -> RichHTMLBlockAlignment {
        let low = tagBody.lowercased()
        if low.contains("text-align:center") || low.contains("text-align: center")
            || low.contains("align=\"center\"") || low.contains("align='center'") || low.contains("align=center") {
            return .center
        }
        if low.contains("text-align:right") || low.contains("text-align: right")
            || low.contains("align=\"right\"") || low.contains("align='right'") || low.contains("align=right") {
            return .trailing
        }
        return .leading
    }

    private nonisolated static func hasPositiveTextIndent(_ tagBody: Substring) -> Bool {
        let low = tagBody.lowercased()
        guard let range = low.range(of: "text-indent") else { return false }
        let rest = low[range.upperBound...]
        guard let colon = rest.firstIndex(of: ":") else { return false }
        let afterColon = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        var numStr = ""
        for ch in afterColon {
            if ch.isNumber || ch == "." || (ch == "-" && numStr.isEmpty) {
                numStr.append(ch)
            } else {
                break
            }
        }
        return (Double(numStr) ?? 0) > 0.5
    }

    private nonisolated static func hasBoldStyle(_ tagBody: Substring) -> Bool {
        let low = tagBody.lowercased()
        return low.contains("font-weight:bold")
            || low.contains("font-weight: bold")
            || low.contains("font-weight:700")
            || low.contains("font-weight: 700")
            || low.contains("font-weight:600")
            || low.contains("font-weight: 600")
    }

    private nonisolated static func isASCIIAlpha(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
    }

    private nonisolated static func isHorizontalOrVerticalSpace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\u{00A0}" || ch == "\u{3000}" || ch == "\u{200B}"
    }

    private nonisolated static func collapseSingleLine(_ s: String, maxLength: Int) -> String {
        var out = ""
        out.reserveCapacity(min(s.count, maxLength + 4))
        var lastSpace = true
        for ch in s {
            if isHorizontalOrVerticalSpace(ch) {
                if !lastSpace {
                    out.append(" ")
                    lastSpace = true
                }
            } else {
                out.append(ch)
                lastSpace = false
                if out.count >= maxLength { break }
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func normalizeInlineWhitespace(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var lastSpace = false
        for ch in s {
            if ch == "\u{200B}" { continue }
            if ch == "\r" || ch == "\n" || ch == "\t" || ch == "\u{00A0}" {
                if !lastSpace {
                    out.append(" ")
                    lastSpace = true
                }
            } else if ch == " " {
                if !lastSpace {
                    out.append(" ")
                    lastSpace = true
                }
            } else {
                out.append(ch)
                lastSpace = false
            }
        }
        return out
    }

    private nonisolated static func trimBlankEdges(_ s: String) -> String {
        stripTrailingBlanks(stripLeadingBlanks(s))
    }

    private nonisolated static func stripLeadingBlanks(_ s: String) -> String {
        var i = s.startIndex
        while i < s.endIndex && isHorizontalOrVerticalSpace(s[i]) {
            i = s.index(after: i)
        }
        return String(s[i...])
    }

    private nonisolated static func stripTrailingBlanks(_ s: String) -> String {
        var i = s.endIndex
        while i > s.startIndex {
            let prev = s.index(before: i)
            if isHorizontalOrVerticalSpace(s[prev]) {
                i = prev
            } else {
                break
            }
        }
        return String(s[..<i])
    }
}

// MARK: - 原生 SwiftUI 富文本正文视图（支持多段落、标题层级、居中、首行缩进与深色模式）

struct RichHTMLDocumentView: View {
    let blocks: [RichHTMLBlock]

    init(rawHTML: String) {
        self.blocks = RichHTMLFormatter.parseBlocks(rawHTML)
    }

    init(blocks: [RichHTMLBlock]) {
        self.blocks = blocks
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                RichHTMLBlockRow(block: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Single-block renderer suitable for both standalone VStack layout and per-row SwiftUI `List` / `Form`
/// sections (avoiding iOS 15 `UITableView` oversized single-cell clipping on long Word HTML documents).
struct RichHTMLBlockRow: View {
    let block: RichHTMLBlock

    var body: some View {
        let content = blockView(block)
        if #available(iOS 16.0, *) {
            content.textSelection(.enabled)
        } else {
            content
        }
    }

    @ViewBuilder
    private func blockView(_ block: RichHTMLBlock) -> some View {
        let frameAlign: Alignment = {
            switch block.alignment {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }()
        let textAlign: TextAlignment = {
            switch block.alignment {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }()

        switch block.style {
        case .heading(let level):
            Text(block.plainText)
                .font(level <= 2 ? .headline.weight(.bold) : .subheadline.weight(.bold))
                .foregroundColor(C.text)
                .multilineTextAlignment(textAlign)
                .lineSpacing(4)
                .padding(.top, block.id == 0 ? 0 : 6)
                .frame(maxWidth: .infinity, alignment: frameAlign)

        case .subheading:
            Text(block.plainText)
                .font(block.alignment == .center ? .headline.weight(.bold) : .subheadline.weight(.semibold))
                .foregroundColor(C.text)
                .multilineTextAlignment(textAlign)
                .lineSpacing(4)
                .padding(.top, block.id == 0 ? 0 : 4)
                .frame(maxWidth: .infinity, alignment: frameAlign)

        case .listItem:
            HStack(alignment: .top, spacing: 6) {
                Text("•")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(C.barAccent)
                Text(attributedBody(for: block))
                    .foregroundColor(C.bodyText)
                    .multilineTextAlignment(.leading)
                    .lineSpacing(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

        case .paragraph:
            Text(attributedBody(for: block))
                .foregroundColor(block.alignment == .center && block.plainText.count <= 32 ? C.sub : C.bodyText)
                .multilineTextAlignment(textAlign)
                .lineSpacing(5)
                .frame(maxWidth: .infinity, alignment: frameAlign)
        }
    }

    private func attributedBody(for block: RichHTMLBlock) -> AttributedString {
        let baseFont: Font = (block.alignment == .center && block.plainText.count <= 32) ? .footnote : .subheadline
        let boldFont: Font = baseFont.weight(.semibold)
        let italicFont: Font = baseFont.italic()
        let boldItalicFont: Font = baseFont.weight(.semibold).italic()

        var out = AttributedString()
        if block.hasFirstLineIndent && block.alignment == .leading {
            var indent = AttributedString("\u{3000}\u{3000}")
            indent.font = baseFont
            out.append(indent)
        }
        for run in block.runs {
            var seg = AttributedString(run.text)
            if run.isBold && run.isItalic {
                seg.font = boldItalicFont
            } else if run.isBold {
                seg.font = boldFont
            } else if run.isItalic {
                seg.font = italicFont
            } else {
                seg.font = baseFont
            }
            out.append(seg)
        }
        return out
    }
}
