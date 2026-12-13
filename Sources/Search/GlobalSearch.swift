import Foundation

/// A single match within a tab's content (or a name-only match preview).
struct GlobalSearchMatch: Equatable, Sendable {
    /// Range of the match in the tab's full content, used to reveal/select it.
    let range: NSRange
    /// 1-based line number of the match.
    let lineNumber: Int
    /// Display line, possibly truncated with leading/trailing ellipses.
    let snippet: String
    /// UTF-16 range of the match within the snippet, or NSNotFound for name-only matches.
    let highlightRange: NSRange
}

/// All matches for one tab.
struct GlobalSearchTabResult: Equatable, Sendable {
    let tabID: UUID
    let tabName: String
    let nameMatched: Bool
    let matches: [GlobalSearchMatch]
}

/// Searches across all open tabs' content and names. Pure logic, no UI.
enum GlobalSearch {
    static let maxMatchesPerTab = 50
    static let snippetMaxLength = 120
    static let snippetContextBefore = 24

    struct Source: Sendable {
        let id: UUID
        let name: String
        let content: String
    }

    static func run(query rawQuery: String, in sources: [Source]) -> [GlobalSearchTabResult] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let asciiPrefilter = ASCIIPrefilter(query: query)

        var results: [GlobalSearchTabResult] = []
        for source in sources {
            guard !Task.isCancelled else { return [] }
            let nameMatched = source.name.localizedCaseInsensitiveContains(query)
            if let asciiPrefilter, !asciiPrefilter.mayMatch(in: source.content) {
                guard nameMatched else { continue }
                let content = source.content as NSString
                results.append(GlobalSearchTabResult(
                    tabID: source.id,
                    tabName: source.name,
                    nameMatched: true,
                    matches: [nameOnlyMatch(content: content)]
                ))
                continue
            }
            let content = source.content as NSString
            var matches = contentMatches(query: query, content: content)
            if matches.isEmpty {
                guard nameMatched else { continue }
                matches = [nameOnlyMatch(content: content)]
            }
            results.append(GlobalSearchTabResult(
                tabID: source.id,
                tabName: source.name,
                nameMatched: nameMatched,
                matches: matches
            ))
        }
        return Task.isCancelled ? [] : results
    }

    /// Fast case-insensitive ASCII Boyer-Moore-Horspool prefilter over contiguous UTF-8 bytes.
    /// Rejects non-matching tabs without bridging String to NSString; falls back conservatively
    /// whenever non-ASCII Latin compatibility lead bytes could case-fold into ASCII letters.
    private struct ASCIIPrefilter {
        private let needle: [UInt8]
        private let skip: [Int]
        private let hasFoldableASCII: Bool

        init?(query: String) {
            var lower: [UInt8] = []
            lower.reserveCapacity(query.utf8.count)
            var foldable = false
            for byte in query.utf8 {
                guard byte < 0x80 else { return nil }
                let l = (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
                lower.append(l)
                if l == 0x73 || l == 0x6B || l == 0x69 || l == 0x66 || l == 0x6C || l == 0x74 {
                    foldable = true
                }
            }
            guard !lower.isEmpty else { return nil }
            self.needle = lower
            self.hasFoldableASCII = foldable

            let m = lower.count
            var table = [Int](repeating: m, count: 256)
            if m > 1 {
                for idx in 0..<(m - 1) {
                    let b = lower[idx]
                    let shift = m - 1 - idx
                    table[Int(b)] = shift
                    if b >= 0x61 && b <= 0x7A {
                        table[Int(b & ~0x20)] = shift
                    }
                }
            }
            self.skip = table
        }

        func mayMatch(in text: String) -> Bool {
            let m = needle.count
            let check = text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
                let n = buf.count
                if n < m {
                    if !hasFoldableASCII { return false }
                    for i in 0..<n where Self.isPotentialFoldLeadByte(buf[i]) { return true }
                    return false
                }
                let lastIdx = m - 1
                let lastNeedle = needle[lastIdx]
                var i = lastIdx
                while i < n {
                    let b = buf[i]
                    let bl = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    if bl == lastNeedle {
                        var j = 0
                        while j < lastIdx {
                            let c = buf[i - lastIdx + j]
                            let cl = (c >= 0x41 && c <= 0x5A) ? (c | 0x20) : c
                            if cl != needle[j] { break }
                            j += 1
                        }
                        if j == lastIdx { return true }
                        i += max(1, skip[Int(b)])
                    } else {
                        i += skip[Int(b)]
                    }
                }
                if hasFoldableASCII {
                    for k in 0..<n where Self.isPotentialFoldLeadByte(buf[k]) {
                        return true
                    }
                }
                return false
            }
            return check ?? true
        }

        @inline(__always)
        private static func isPotentialFoldLeadByte(_ byte: UInt8) -> Bool {
            // U+00DF (ß: C3), U+0130/017F (İ/ſ: C4/C5), U+212A (K: E2), U+FB00..FB06 (ﬀ..ﬆ: EF)
            byte == 0xC3 || byte == 0xC4 || byte == 0xC5 || byte == 0xE2 || byte == 0xEF
        }
    }

    private static func contentMatches(query: String, content: NSString) -> [GlobalSearchMatch] {
        let length = content.length
        guard length > 0 else { return [] }

        let initialSearchRange = NSRange(location: 0, length: length)
        var nextFound = content.range(of: query, options: [.caseInsensitive], range: initialSearchRange)
        guard nextFound.location != NSNotFound else { return [] }

        var matches: [GlobalSearchMatch] = []
        var position = LinePosition()

        while nextFound.location != NSNotFound && !Task.isCancelled {
            let found = nextFound
            guard position.advance(to: found.location, in: content) else { break }

            var start = max(position.indentEnd, found.location - snippetContextBefore)
            let snippet: (text: String, range: NSRange, truncated: Bool)
            if start > position.indentEnd, found.location - position.indentEnd < snippetMaxLength {
                let wholeLine = snippetWindow(in: content, from: position.indentEnd)
                if wholeLine.truncated {
                    snippet = snippetWindow(in: content, from: start)
                } else {
                    start = position.indentEnd
                    snippet = wholeLine
                }
            } else {
                snippet = snippetWindow(in: content, from: start)
            }
            let hasLeadingEllipsis = start > position.indentEnd
            let highlightStart = found.location - snippet.range.location
            let highlightLength = max(0, min(found.length, snippet.range.length - highlightStart))

            matches.append(GlobalSearchMatch(
                range: found,
                lineNumber: position.number,
                snippet: (hasLeadingEllipsis ? "…" : "") + snippet.text,
                highlightRange: NSRange(
                    location: highlightStart + (hasLeadingEllipsis ? 1 : 0),
                    length: highlightLength
                )
            ))
            if matches.count >= maxMatchesPerTab { break }
            let searchStart = found.location + max(found.length, 1)
            guard searchStart < length else { break }
            nextFound = content.range(
                of: query,
                options: [.caseInsensitive],
                range: NSRange(location: searchStart, length: length - searchStart)
            )
        }
        return matches
    }

    /// Carries line and indentation offsets between hits, including on minified input.
    /// Reuse a small UTF-16 buffer so gaps are scanned once and cancellation can be polled.
    private struct LinePosition {
        private(set) var number = 1
        private(set) var indentEnd = 0
        private var offset = 0
        private var inIndent = true
        private var previousWasCR = false
        private var buffer = [UInt16](repeating: 0, count: 4096)

        mutating func advance(to end: Int, in content: NSString) -> Bool {
            while offset < end {
                guard !Task.isCancelled else { return false }
                let count = min(buffer.count, end - offset)
                buffer.withUnsafeMutableBufferPointer {
                    content.getCharacters($0.baseAddress!, range: NSRange(location: offset, length: count))
                }
                for i in 0..<count {
                    let unit = buffer[i]
                    if GlobalSearch.isLineBreak(unit) {
                        if unit != 10 || !previousWasCR { number += 1 }
                        indentEnd = offset + i + 1
                        inIndent = true
                    } else if inIndent {
                        if unit == 32 || unit == 9 {
                            indentEnd = offset + i + 1
                        } else {
                            inIndent = false
                        }
                    }
                    previousWasCR = unit == 13
                }
                offset += count
            }
            return !Task.isCancelled
        }
    }

    /// Copy at most one bounded UTF-16 window and keep both ends on Unicode scalar boundaries.
    private static func snippetWindow(in content: NSString, from start: Int) -> (text: String, range: NSRange, truncated: Bool) {
        let length = content.length
        var start = start
        if start < length, (0xDC00...0xDFFF).contains(content.character(at: start)) { start += 1 }

        let limit = min(length, start + snippetMaxLength)
        var end = start
        while end < limit && !isLineBreak(content.character(at: end)) { end += 1 }

        let truncated = end < length && !isLineBreak(content.character(at: end))
        if end > start, end < length, (0xDC00...0xDFFF).contains(content.character(at: end)) { end -= 1 }
        let range = NSRange(location: start, length: end - start)
        return (content.substring(with: range) + (truncated ? "…" : ""), range, truncated)
    }

    private static func nameOnlyMatch(content: NSString) -> GlobalSearchMatch {
        var start = 0
        let length = content.length
        while start < length {
            if start.isMultiple(of: 4096), Task.isCancelled { break }
            let unit = content.character(at: start)
            guard isLineBreak(unit) || Unicode.Scalar(unit).map(CharacterSet.whitespaces.contains) == true else { break }
            start += 1
        }

        let preview = snippetWindow(in: content, from: start)
        return GlobalSearchMatch(
            range: NSRange(location: 0, length: 0),
            lineNumber: 1,
            snippet: preview.truncated ? preview.text : preview.text.trimmingCharacters(in: .whitespaces),
            highlightRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    private static func isLineBreak(_ unit: UInt16) -> Bool {
        switch unit {
        case 10, 13, 0x0085, 0x2028, 0x2029: true
        default: false
        }
    }
}
