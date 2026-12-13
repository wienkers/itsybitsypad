import Foundation

enum ListKind: Equatable {
    case bullet(Character)   // '-' or '*'
    case ordered(Int)        // the number
    case unchecked           // - [ ]
    case checked             // - [x]
}

struct ListMatch: Equatable {
    let indent: String       // leading whitespace
    let prefix: String       // marker text: "- ", "1. ", "- [ ] ", "- [x] "
    let kind: ListKind
    let contentStart: Int    // char offset from line start where content begins
}

enum MoveDirection {
    case up, down
}

enum ListHelper {

    static func isKindEnabled(_ kind: ListKind) -> Bool {
        let store = SettingsStore.shared
        switch kind {
        case .bullet: return store.bulletListsEnabled
        case .ordered: return store.numberedListsEnabled
        case .unchecked, .checked: return store.checklistsEnabled
        }
    }

    // MARK: - Regex patterns (compiled once)

    private static let bulletRegex = try! NSRegularExpression(
        pattern: "^([ \\t]*)([-*]) (\\[[ x]\\] )?",
        options: .anchorsMatchLines
    )

    private static let orderedRegex = try! NSRegularExpression(
        pattern: "^([ \\t]*)([0-9]+)\\. ",
        options: .anchorsMatchLines
    )

    // MARK: - Parse

    static func parseLine(_ line: String) -> ListMatch? {
        let ns = line as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        // Try bullet/checkbox first
        if let m = bulletRegex.firstMatch(in: line, range: fullRange) {
            let indent = ns.substring(with: m.range(at: 1))
            let marker = ns.substring(with: m.range(at: 2)).first!
            let checkboxRange = m.range(at: 3)

            if checkboxRange.location != NSNotFound {
                let checkbox = ns.substring(with: checkboxRange)
                let kind: ListKind = checkbox.hasPrefix("[x]") ? .checked : .unchecked
                let prefix = "\(marker) \(checkbox)"
                return ListMatch(
                    indent: indent,
                    prefix: prefix,
                    kind: kind,
                    contentStart: indent.utf16.count + prefix.utf16.count
                )
            } else {
                let prefix = "\(marker) "
                return ListMatch(
                    indent: indent,
                    prefix: prefix,
                    kind: .bullet(marker),
                    contentStart: indent.utf16.count + prefix.utf16.count
                )
            }
        }

        // Try ordered
        if let m = orderedRegex.firstMatch(in: line, range: fullRange) {
            let indent = ns.substring(with: m.range(at: 1))
            let numStr = ns.substring(with: m.range(at: 2))
            guard let num = Int(numStr) else { return nil }
            let prefix = "\(numStr). "
            return ListMatch(
                indent: indent,
                prefix: prefix,
                kind: .ordered(num),
                contentStart: indent.count + prefix.count
            )
        }

        return nil
    }

    // MARK: - Next prefix

    static func nextPrefix(for match: ListMatch) -> String {
        let marker: String
        switch match.kind {
        case .bullet(let ch):
            marker = "\(ch) "
        case .ordered(let n):
            marker = "\(n + 1). "
        case .unchecked, .checked:
            marker = "- [ ] "
        }
        return match.indent + marker
    }

    // MARK: - Empty item check

    static func isEmptyItem(_ line: String, match: ListMatch) -> Bool {
        line.utf16.count <= match.contentStart
    }

    // MARK: - Toggle checkbox

    static func toggleCheckbox(in line: String) -> String {
        guard let match = parseLine(line) else { return line }
        switch match.kind {
        case .unchecked:
            let ns = line as NSString
            let bracketStart = match.contentStart - 4 // "[ ] " → bracket at -4
            return ns.replacingCharacters(
                in: NSRange(location: bracketStart, length: 3),
                with: "[x]"
            )
        case .checked:
            let ns = line as NSString
            let bracketStart = match.contentStart - 4
            return ns.replacingCharacters(
                in: NSRange(location: bracketStart, length: 3),
                with: "[ ]"
            )
        default:
            return line
        }
    }

    // MARK: - Toggle checklist

    static func toggleChecklist(line: String) -> String {
        guard let match = parseLine(line) else {
            // Plain text → checklist
            let indent = line.prefix { $0 == " " || $0 == "\t" }
            let content = line.dropFirst(indent.count)
            return indent + "- [ ] " + content
        }

        let content = (line as NSString).substring(from: min(match.contentStart, (line as NSString).length))
        switch match.kind {
        case .unchecked, .checked:
            // Checklist → plain (remove indent + prefix)
            return match.indent + content
        case .bullet:
            // Bullet → checklist
            return match.indent + "- [ ] " + content
        case .ordered:
            // Ordered → checklist
            return match.indent + "- [ ] " + content
        }
    }

    // MARK: - Swap lines

    static func swapLines(
        _ text: String,
        lineRange: NSRange,
        direction: MoveDirection
    ) -> (newText: String, newSelection: NSRange)? {
        let ns = text as NSString
        guard let edit = lineMove(in: ns, lineRange: lineRange, direction: direction) else { return nil }
        return (ns.replacingCharacters(in: edit.range, with: edit.replacement), edit.selection)
    }

    static func lineMove(
        in text: NSString, lineRange: NSRange, direction: MoveDirection
    ) -> (range: NSRange, replacement: String, selection: NSRange)? {
        let first: NSRange
        let second: NSRange
        switch direction {
        case .down:
            let end = NSMaxRange(lineRange)
            guard end < text.length else { return nil }
            first = lineRange
            second = text.lineRange(for: NSRange(location: end, length: 0))
        case .up:
            guard lineRange.location > 0 else { return nil }
            first = text.lineRange(for: NSRange(location: lineRange.location - 1, length: 0))
            second = lineRange
        }

        func bodyEnd(of range: NSRange) -> Int {
            guard range.length > 0 else { return range.location }
            var end = 0
            text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: range.location, length: 0))
            return end
        }

        let firstBodyEnd = bodyEnd(of: first)
        let secondBodyEnd = bodyEnd(of: second)
        let secondBody = text.substring(with: NSRange(location: second.location, length: secondBodyEnd - second.location))
        let separator = text.substring(with: NSRange(location: firstBodyEnd, length: NSMaxRange(first) - firstBodyEnd))
        let firstBody = text.substring(with: NSRange(location: first.location, length: firstBodyEnd - first.location))
        let finalEnding = text.substring(with: NSRange(location: secondBodyEnd, length: NSMaxRange(second) - secondBodyEnd))
        let headLength = secondBodyEnd - second.location + separator.utf16.count
        let selection = direction == .up
            ? NSRange(location: first.location, length: headLength)
            : NSRange(location: first.location + headLength, length: firstBodyEnd - first.location + finalEnding.utf16.count)
        return (NSUnionRange(first, second), secondBody + separator + firstBody + finalEnding, selection)
    }
}
