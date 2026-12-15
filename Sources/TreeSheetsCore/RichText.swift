import Foundation

private protocol RichTextSpan {
    var start: Int { get set }
    var length: Int { get set }
}

extension TextRun: RichTextSpan {}
extension TextLink: RichTextSpan {}

public enum TreeSheetsRichText {
    private static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private static func mergeSpans<T: RichTextSpan>(_ spans: [T], equal: (T, T) -> Bool) -> [T] {
        var out: [T] = []
        out.reserveCapacity(spans.count)
        for span in spans {
            if span.length <= 0 { continue }
            if let lastIdx = out.indices.last,
               out[lastIdx].start + out[lastIdx].length == span.start,
               equal(out[lastIdx], span) {
                out[lastIdx].length += span.length
            } else {
                out.append(span)
            }
        }
        return out
    }

    private static func spliceSpans<T: RichTextSpan>(
        _ spans: [T],
        start: Int,
        count: Int,
        size: Int,
        style: Bool
    ) -> [T] {
        let end = start + count
        var out: [T] = []
        out.reserveCapacity(spans.count)
        for span in spans {
            let stop = span.start + span.length
            // Typing at an edge continues the preceding style, while links only grow on the inside.
            let inherit: Bool
            if count != 0 {
                inherit = span.start <= start && start < stop
            } else if style {
                inherit = (span.start < start && start <= stop) || (start == 0 && span.start == 0)
            } else {
                inherit = span.start < start && start < stop
            }
            let left = max(0, min(stop, start) - span.start)
            let right = max(0, stop - max(span.start, end))
            let length = left + (inherit ? size : 0) + right
            if length == 0 { continue }
            let from: Int
            if left != 0 {
                from = span.start
            } else if inherit {
                from = start
            } else {
                from = max(span.start, end) + size - count
            }
            var updated = span
            updated.start = from
            updated.length = length
            out.append(updated)
        }
        return out
    }

    /// Matches `Text::Rich()` (`upstream/src/text.h:69`): true when any inline style runs or hyperlinks exist.
    public static func isRich(_ cell: Cell) -> Bool {
        !cell.runs.isEmpty || !cell.links.isEmpty
    }

    /// Matches `Text::FilterControls` (`upstream/src/text.h:24-29`): replaces every control scalar (`< 0x20`)
    /// 1-for-1 with ASCII space `' '` so Unicode scalar rich-text offsets stay aligned.
    public static func filterControls(_ text: String) -> String {
        cleanTreeSheetsText(text)
    }

    /// Calls `body(start, length, style, color)` for consecutive Unicode-scalar segments covering `[start, start + length)`
    /// (`upstream/src/text.h:386-421` `Text::ForEachSegment`). Uncovered segments emit `(cell.style, nil)`.
    public static func forEachSegment(
        in cell: Cell,
        start: Int,
        length: Int,
        _ body: (_ start: Int, _ length: Int, _ style: UInt32, _ color: UInt32?) -> Void
    ) {
        let total = cell.text.unicodeScalars.count
        var pos = max(0, min(total, start))
        let end = max(pos, min(total, start + max(0, length)))
        for run in cell.runs {
            let runEnd = run.start + run.length
            if runEnd <= pos { continue }
            if run.start >= end { break }
            if run.start > pos {
                body(pos, run.start - pos, cell.style, nil)
                pos = run.start
            }
            let segEnd = min(runEnd, end)
            if segEnd > pos {
                body(pos, segEnd - pos, run.style, run.color)
                pos = segEnd
            }
        }
        if pos < end {
            body(pos, end - pos, cell.style, nil)
        }
    }

    /// Mirrors `Document::CopyTextRange()` (`upstream/src/document.h:1128-1146`):
    /// slices `[utf16Start, utf16End)` out of `cell` preserving runs & hyperlinks rebased to `[0, sliceLen)`,
    /// returning `nil` if the range is empty or contains no rich runs/links.
    public static func sliceRichCell(_ cell: Cell, utf16Start: Int, utf16End: Int) -> Cell? {
        guard isRich(cell) else { return nil }
        let utf16Len = cell.text.utf16.count
        let loUTF16 = max(0, min(utf16Len, min(utf16Start, utf16End)))
        let hiUTF16 = max(loUTF16, min(utf16Len, max(utf16Start, utf16End)))
        let fromScalar = TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: loUTF16)
        let toScalar = TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: hiUTF16)
        let totalScalars = cell.text.unicodeScalars.count
        guard fromScalar < toScalar else { return nil }

        var sliced = cell
        if toScalar < totalScalars {
            replaceText(&sliced, start: toScalar, length: totalScalars - toScalar, inserted: "", typing: false)
        }
        if fromScalar > 0 {
            replaceText(&sliced, start: 0, length: fromScalar, inserted: "", typing: false)
        }
        guard isRich(sliced) else { return nil }
        sliced.type = 0 // CT_DATA
        sliced.grid = nil
        sliced.image = -1
        sliced.note = ""
        sliced.nodeId = nil
        sliced.markdown = nil
        return sliced
    }

    /// Mirrors `Text::OverlayRuns(int pos, const Text &src)` (`upstream/src/text.h:1330-1344`):
    /// after `src.text` has been inserted into `dest` at Unicode scalar offset `pos`, overlays `src`'s
    /// style segments (including `src.style` on gaps not covered by `src.runs`) and hyperlinks onto `dest`.
    public static func overlayRuns(_ dest: inout Cell, at pos: Int, source src: Cell) {
        let srcLen = src.text.unicodeScalars.count
        guard srcLen > 0 else { return }
        for link in src.links {
            setLink(
                &dest,
                start: pos + link.start,
                end: pos + link.start + link.length,
                target: link.target,
                internalLink: link.internalLink
            )
        }
        forEachSegment(in: src, start: 0, length: srcLen) { segStart, segLen, style, color in
            formatRange(&dest, start: pos + segStart, end: pos + segStart + segLen) { run in
                run.style = style
                run.color = color
            }
        }
        normalizeRuns(&dest)
    }

    /// Validates sorted, non-overlapping, non-empty, in-bounds run invariants (`upstream/src/textruns.h:71-78`).
    public static func validRuns(_ cell: Cell) -> Bool {
        let textLen = cell.text.unicodeScalars.count
        var pos = 0
        for r in cell.runs {
            let (end, overflow) = r.start.addingReportingOverflow(r.length)
            if overflow || r.start < pos || r.length <= 0 || end > textLen {
                return false
            }
            pos = end
        }
        return true
    }

    /// Validates sorted, non-overlapping, non-empty, in-bounds hyperlink invariants (`upstream/src/textruns.h:226-233`).
    public static func validLinks(_ cell: Cell) -> Bool {
        let textLen = cell.text.unicodeScalars.count
        var pos = 0
        for l in cell.links {
            let (end, overflow) = l.start.addingReportingOverflow(l.length)
            if overflow || l.start < pos || l.length <= 0 || end > textLen {
                return false
            }
            pos = end
        }
        return true
    }

    /// Returns true if `utf16Offset` lies on a valid Unicode scalar boundary in `utf16Units`
    /// (i.e. NOT between a high surrogate `0xD800...0xDBFF` and a low surrogate `0xDC00...0xDFFF`).
    private static func isUTF16ScalarBoundary(_ utf16Offset: Int, in utf16Units: [UInt16]) -> Bool {
        guard utf16Offset > 0 && utf16Offset < utf16Units.count else { return true }
        let prev = utf16Units[utf16Offset - 1]
        let curr = utf16Units[utf16Offset]
        return !(prev >= 0xD800 && prev <= 0xDBFF && curr >= 0xDC00 && curr <= 0xDFFF)
    }

    public static func normalizeRuns(_ cell: inout Cell) {
        let baseStyle = cell.style
        let textLen = cell.text.unicodeScalars.count
        var filtered: [TextRun] = []
        filtered.reserveCapacity(cell.runs.count)
        for var run in cell.runs {
            guard run.length > 0 else { continue }
            let clampedStart = max(0, min(textLen, run.start))
            let (rawEnd, overflow) = run.start.addingReportingOverflow(run.length)
            let clampedEnd = overflow ? textLen : max(clampedStart, min(textLen, rawEnd))
            guard clampedEnd > clampedStart else { continue }
            guard run.color != nil || run.style != baseStyle else { continue }
            run.start = clampedStart
            run.length = clampedEnd - clampedStart
            if let c = run.color {
                run.color = c & 0xffffff
            }
            filtered.append(run)
        }
        cell.runs = mergeSpans(filtered) { a, b in
            a.style == b.style && a.color == b.color
        }
    }

    public static func setLink(
        _ cell: inout Cell,
        start rawStart: Int,
        end rawEnd: Int,
        target: String,
        internalLink: Bool
    ) {
        let textScalarCount = cell.text.unicodeScalars.count
        let start = max(0, rawStart)
        let end = min(textScalarCount, rawEnd)
        guard start < end else { return }

        var links: [TextLink] = []
        links.reserveCapacity(cell.links.count + 1)
        for l in cell.links {
            let stop = l.start + l.length
            if stop <= start || l.start >= end {
                links.append(l)
                continue
            }
            if l.start < start {
                var prefix = l
                prefix.length = start - l.start
                links.append(prefix)
            }
            if stop > end {
                var suffix = l
                suffix.start = end
                suffix.length = stop - end
                links.append(suffix)
            }
        }
        if !target.isEmpty {
            links.append(TextLink(start: start, length: end - start, internalLink: internalLink, target: target))
        }
        links.sort { $0.start < $1.start }
        cell.links = mergeSpans(links) { a, b in
            a.target == b.target && a.internalLink == b.internalLink
        }
    }

    /// Updates only the existing link at the caret when editing without a selection (`R067`,
    /// `upstream/src/document.h:4685-4701` `SelectedLink` — including a collapsed caret at the end boundary
    /// of a link `links.At(from - 1)`), or the selected range / entire cell text otherwise.
    public static func setLinkAtCaret(
        _ cell: inout Cell,
        caret: Caret?,
        target: String,
        internalLink: Bool
    ) {
        let range: (Int, Int)?
        if let caret, caret.start != caret.end {
            let loUTF16 = min(caret.start, caret.end)
            let hiUTF16 = max(caret.start, caret.end)
            range = (
                TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: loUTF16),
                TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: hiUTF16)
            )
        } else {
            range = nil
        }

        let caretScalar = range?.0 ?? (caret.map { TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: $0.start) } ?? 0)
        let currentLinks = cell.links
        let linkAt: (Int) -> TextLink? = { pos in
            currentLinks.first { $0.start <= pos && pos < $0.start + $0.length }
        }
        let existing = linkAt(caretScalar) ?? (caret != nil && caretScalar > 0 ? linkAt(caretScalar - 1) : nil)
        let (start, end): (Int, Int)
        if let range {
            (start, end) = range
        } else if let existing, caret != nil {
            (start, end) = (existing.start, existing.start + existing.length)
        } else {
            (start, end) = (0, cell.text.unicodeScalars.count)
        }

        if cell.text.isEmpty && !target.isEmpty {
            updateText(&cell, next: target)
        }
        let stop = end != 0 ? end : cell.text.unicodeScalars.count
        setLink(&cell, start: start, end: stop, target: target, internalLink: internalLink)
    }

    public static func replaceText(
        _ cell: inout Cell,
        start: Int,
        length: Int,
        inserted: String,
        typing: Bool = false
    ) {
        let chars = Array(cell.text.unicodeScalars)
        let add = Array(cleanTreeSheetsText(inserted).unicodeScalars)
        let clampedStart = max(0, min(chars.count, start))
        let clampedLength = max(0, min(chars.count - clampedStart, length))
        var removed = clampedLength

        if typing && clampedLength > 0 && !add.isEmpty {
            cell.runs = spliceSpans(cell.runs, start: clampedStart, count: clampedLength, size: 0, style: true)
            cell.links = spliceSpans(cell.links, start: clampedStart, count: clampedLength, size: 0, style: false)
            normalizeRuns(&cell)
            removed = 0
        }
        cell.runs = spliceSpans(cell.runs, start: clampedStart, count: removed, size: add.count, style: true)
        cell.links = spliceSpans(cell.links, start: clampedStart, count: removed, size: add.count, style: false)

        var newScalars = String.UnicodeScalarView()
        newScalars.reserveCapacity(chars.count - clampedLength + add.count)
        newScalars.append(contentsOf: chars[0..<clampedStart])
        newScalars.append(contentsOf: add)
        newScalars.append(contentsOf: chars[(clampedStart + clampedLength)..<chars.count])
        cell.text = String(newScalars)
        cell.edited = nowMillis()
        normalizeRuns(&cell)
    }

    /// Updates `cell.text` from a full replacement string (e.g. from native text input / IME / paste),
    /// using UTF-16 `caret` offsets when supplied to preserve rich-text spans accurately.
    public static func updateText(_ cell: inout Cell, next rawNext: String, caret: Caret? = nil) {
        let next = cleanTreeSheetsText(rawNext)
        if let caret {
            let currentUTF16 = Array(cell.text.utf16)
            let nextUTF16 = Array(next.utf16)
            let rawLo = min(caret.start, caret.end)
            let rawHi = max(caret.start, caret.end)
            let cStart = max(0, min(currentUTF16.count, rawLo))
            let cEnd = max(cStart, min(currentUTF16.count, rawHi))
            let leftLen = cStart
            let rightLen = currentUTF16.count - cEnd
            // Only splice at UTF-16 boundaries that do not split surrogate pairs (e.g. Emoji),
            // otherwise fall through to Unicode-scalar diff (`upstream/src/textruns.h:35-63`).
            if isUTF16ScalarBoundary(cStart, in: currentUTF16),
               isUTF16ScalarBoundary(cEnd, in: currentUTF16),
               nextUTF16.count >= leftLen + rightLen,
               isUTF16ScalarBoundary(leftLen, in: nextUTF16),
               isUTF16ScalarBoundary(nextUTF16.count - rightLen, in: nextUTF16),
               currentUTF16[0..<leftLen] == nextUTF16[0..<leftLen],
               currentUTF16[cEnd..<currentUTF16.count] == nextUTF16[(nextUTF16.count - rightLen)..<nextUTF16.count] {
                let insertedUnits = Array(nextUTF16[leftLen..<(nextUTF16.count - rightLen)])
                let insertedStr = String(utf16CodeUnits: insertedUnits, count: insertedUnits.count)
                let startScalar = TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: cStart)
                let endScalar = TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: cEnd)
                replaceText(
                    &cell,
                    start: startScalar,
                    length: endScalar - startScalar,
                    inserted: insertedStr,
                    typing: true
                )
                return
            }
        }

        let a = Array(cell.text.unicodeScalars)
        let b = Array(next.unicodeScalars)
        var start = 0
        var endA = a.count
        var endB = b.count
        while start < endA && start < endB && a[start] == b[start] {
            start += 1
        }
        while endA > start && endB > start && a[endA - 1] == b[endB - 1] {
            endA -= 1
            endB -= 1
        }
        let inserted = TreeSheetsTextNavigation.string(from: b[start..<endB])
        replaceText(&cell, start: start, length: endA - start, inserted: inserted, typing: caret != nil)
    }

    public static func formatRange(
        _ cell: inout Cell,
        start: Int,
        end: Int,
        apply: (inout TextRun) -> Void
    ) {
        let total = cell.text.unicodeScalars.count
        let clampedStart = max(0, min(total, start))
        let clampedEnd = max(clampedStart, min(total, end))
        guard clampedStart < clampedEnd else { return }
        var cuts: Set<Int> = [0, total, clampedStart, clampedEnd]
        for r in cell.runs {
            cuts.insert(max(0, min(total, r.start)))
            cuts.insert(max(0, min(total, r.start + r.length)))
        }
        let positions = cuts.sorted()
        var result: [TextRun] = []
        if positions.count >= 2 {
            result.reserveCapacity(positions.count - 1)
            for i in 0..<(positions.count - 1) {
                let pos = positions[i]
                let existing = cell.runs.first { $0.start <= pos && pos < $0.start + $0.length }
                var run = TextRun(
                    start: pos,
                    length: positions[i + 1] - pos,
                    style: existing?.style ?? cell.style,
                    color: existing?.color
                )
                if pos >= clampedStart && pos < clampedEnd {
                    apply(&run)
                }
                result.append(run)
            }
        }
        cell.runs = result
        normalizeRuns(&cell)
    }

    public static func hasStyle(_ cell: Cell, bit: UInt32, range: (Int, Int)? = nil) -> Bool {
        let base = (cell.style & bit) == bit
        if cell.text.isEmpty || cell.runs.isEmpty {
            return base
        }
        let total = cell.text.unicodeScalars.count
        let rawFrom = range?.0 ?? 0
        let rawEnd = range?.1 ?? total
        let from = max(0, min(total, rawFrom))
        let end = max(from, min(total, rawEnd))
        if from >= end {
            return true
        }
        var covered = from
        for run in cell.runs {
            if run.start >= end { break }
            let next = run.start + run.length
            if next <= covered { continue }
            if (covered < run.start && !base) || (run.style & bit) != bit {
                return false
            }
            covered = next
        }
        return covered >= end || base
    }

    public static func hasStyle(_ cell: Cell, flag: TextStyleFlags, range: (Int, Int)? = nil) -> Bool {
        hasStyle(cell, bit: flag.rawValue, range: range)
    }

    public static func setStyle(_ cell: inout Cell, bit: UInt32, on: Bool, range: (Int, Int)? = nil) {
        let change: (UInt32) -> UInt32 = { n in on ? (n | bit) : (n & ~bit) }
        if let range {
            let total = cell.text.unicodeScalars.count
            let clampedStart = max(0, min(total, range.0))
            let clampedEnd = max(clampedStart, min(total, range.1))
            guard clampedStart < clampedEnd else { return }
            formatRange(&cell, start: clampedStart, end: clampedEnd) { run in
                run.style = change(run.style)
            }
        } else {
            cell.style = change(cell.style)
            for i in cell.runs.indices {
                cell.runs[i].style = change(cell.runs[i].style)
            }
            normalizeRuns(&cell)
        }
        cell.edited = nowMillis()
    }

    public static func setStyle(_ cell: inout Cell, flag: TextStyleFlags, on: Bool, range: (Int, Int)? = nil) {
        setStyle(&cell, bit: flag.rawValue, on: on, range: range)
    }

    /// Resets cell and run text style bits and text/vertical alignment (`upstream/src/document.h:3533-3537`)
    /// while preserving independent run foreground colors (`R050`).
    public static func resetStyle(_ cell: inout Cell) {
        cell.style = 0
        for i in cell.runs.indices {
            cell.runs[i].style = 0
        }
        cell.align = 0
        cell.valign = 0
        normalizeRuns(&cell)
    }

    /// Matches `Text::ClearRunColors()` (`upstream/src/text.h:474-477`):
    /// clears per-run foreground colors and normalizes runs so runs matching `cell.style` are pruned
    /// and adjacent matching runs coalesce.
    public static func clearRunColors(_ cell: inout Cell) {
        guard !cell.runs.isEmpty else { return }
        for idx in cell.runs.indices {
            cell.runs[idx].color = nil
        }
        normalizeRuns(&cell)
    }

    /// Resets cell background, foreground, run colors, and subgrid border to defaults.
    public static func resetColor(_ cell: inout Cell) {
        cell.background = TreeSheetsConstants.defaultCellBackground
        cell.color = 0
        clearRunColors(&cell)
        if cell.grid != nil {
            cell.grid!.border = TreeSheetsConstants.defaultGridBorder
        }
    }

    /// Matches `Text::IsURL` (`upstream/src/text.h:159-170`):
    /// like `http://example.com` or `file:///home`: an alphabetic scheme, `"://"`, and no whitespace.
    public static func isURL(_ s: String) -> Bool {
        guard let range = s.range(of: "://"), range.lowerBound > s.startIndex else {
            return false
        }
        for scalar in s[..<range.lowerBound].unicodeScalars {
            let isASCIIAlpha = (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
            if !isASCIIAlpha {
                return false
            }
        }
        for scalar in s.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return false
            }
        }
        return true
    }

    /// Matches `Text::HasURLScheme` (`upstream/src/text.h:173-180`):
    /// RFC 3986 scheme with at least 2 characters (`[A-Za-z][A-Za-z0-9+.-]+:`) so single-letter Windows drive paths do not match.
    public static func hasURLScheme(_ s: String) -> Bool {
        let scalars = Array(s.unicodeScalars)
        guard let colon = scalars.firstIndex(of: ":"), colon >= 2 else { return false }
        let first = scalars[0]
        let isASCIIAlpha: (Unicode.Scalar) -> Bool = { ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) }
        let isASCIIDigit: (Unicode.Scalar) -> Bool = { $0.value >= 48 && $0.value <= 57 }
        guard isASCIIAlpha(first) else { return false }
        for i in 0..<colon {
            let c = scalars[i]
            if !(isASCIIAlpha(c) || isASCIIDigit(c) || c == "+" || c == "-" || c == ".") {
                return false
            }
        }
        return true
    }

    /// Extracts a launchable URL from plain cell text for `A_BROWSE` (`upstream/src/document.h:3748`, `text.h:159-180`):
    /// returns the trimmed string directly if it has no whitespace and a valid URL scheme with non-empty body,
    /// extracts an embedded `scheme://...` / `mailto:...` / `www....` token if present, or prefixes `https://` for bare `www.` URLs.
    public static func extractURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains(where: \.isWhitespace),
           hasURLScheme(trimmed),
           let colonIdx = trimmed.firstIndex(of: ":"),
           trimmed.index(after: colonIdx) < trimmed.endIndex,
           let direct = URL(string: trimmed) {
            return direct
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("www."), !trimmed.contains(where: \.isWhitespace), let url = URL(string: "https://" + trimmed) {
            return url
        }
        let tokens = trimmed.components(separatedBy: .whitespacesAndNewlines)
        for rawToken in tokens where !rawToken.isEmpty {
            let cleaned = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'()[]{}.,;!?"))
            guard !cleaned.isEmpty else { continue }
            if hasURLScheme(cleaned),
               (cleaned.contains("://") || cleaned.lowercased().hasPrefix("mailto:")),
               let colonIdx = cleaned.firstIndex(of: ":"),
               cleaned.index(after: colonIdx) < cleaned.endIndex,
               let url = URL(string: cleaned) {
                return url
            }
            if cleaned.lowercased().hasPrefix("www."), let url = URL(string: "https://" + cleaned) {
                return url
            }
        }
        return nil
    }

    /// Resolves a local file path relative to `documentURL`'s parent directory, matching
    /// `Document::OpenFile` (`upstream/src/document.h:1274-1278`).
    public static func resolveLocalFileURL(_ rawPath: String, relativeTo documentURL: URL?) -> URL? {
        var cleaned = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count >= 2,
           (cleaned.hasPrefix("\"") && cleaned.hasSuffix("\""))
            || (cleaned.hasPrefix("'") && cleaned.hasSuffix("'")) {
            cleaned = String(cleaned.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleaned.isEmpty else { return nil }
        let expanded = (cleaned as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        let baseDir = documentURL?.deletingLastPathComponent()
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        return URL(fileURLWithPath: expanded, relativeTo: baseDir).standardizedFileURL
    }
}
