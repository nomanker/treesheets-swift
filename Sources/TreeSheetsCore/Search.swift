import Foundation

public struct ScalarSpan: Hashable, Sendable {
    public var start: Int
    public var length: Int

    public init(start: Int, length: Int) {
        self.start = start
        self.length = length
    }
}

public enum TreeSheetsSearch {
    /// Case-sensitive or Unicode case-insensitive literal substring test matching `matches()` in `search.ts`.
    public static func matches(text: String, term: String, caseSensitive: Bool) -> Bool {
        guard !term.isEmpty else { return false }
        if caseSensitive {
            return text.range(of: term, options: .literal) != nil
        }
        let escaped = NSRegularExpression.escapedPattern(for: term)
        guard let regex = try? NSRegularExpression(pattern: escaped, options: [.caseInsensitive]) else {
            return text.localizedCaseInsensitiveContains(term)
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    /// Returns Unicode scalar (`UnicodeScalarView`) spans for non-identical literal matches, matching `replacementRanges()` in `search.ts` (`R021`, `R022`).
    public static func replacementRanges(
        text: String,
        term: String,
        caseSensitive: Bool,
        replacement: String
    ) -> [ScalarSpan] {
        guard !term.isEmpty else { return [] }
        let escaped = NSRegularExpression.escapedPattern(for: term)
        let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
        guard let regex = try? NSRegularExpression(pattern: escaped, options: options) else {
            return []
        }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        var spans: [ScalarSpan] = []
        var lastIndex = text.startIndex
        var scalarOffset = 0
        for m in matches {
            guard let matchRange = Range(m.range, in: text) else { continue }
            if matchRange.lowerBound > lastIndex {
                scalarOffset += text[lastIndex..<matchRange.lowerBound].unicodeScalars.count
            }
            let matchedSubstring = String(text[matchRange])
            let matchScalarLength = matchedSubstring.unicodeScalars.count
            if matchedSubstring != replacement {
                spans.append(ScalarSpan(start: scalarOffset, length: matchScalarLength))
            }
            scalarOffset += matchScalarLength
            lastIndex = matchRange.upperBound
        }
        return spans
    }
}
