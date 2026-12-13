import AppKit

final class LineNumberGutterView: NSView {
    weak var textView: NSTextView?
    weak var scrollView: NSScrollView?

    var showLineNumbers = true { didSet { needsDisplay = true } }
    var lineFont: NSFont = .monospacedSystemFont(ofSize: 11, weight: .regular) {
        didSet {
            if lineFont != oldValue { updateWidth() }
            needsDisplay = true
        }
    }
    var lineColor: NSColor = .secondaryLabelColor { didSet { needsDisplay = true } }
    var bgColor: NSColor = .textBackgroundColor { didSet { needsDisplay = true } }

    /// The editor's text font – used for baseline alignment between gutter numbers and text.
    var textFont: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular) { didSet { needsDisplay = true } }

    static let rightPadding: CGFloat = 8
    private var lineStarts = [0]
    var lineCount: Int { lineStarts.count }

    func installWidthConstraint() {
        if !constraints.contains(where: { $0.identifier == "gutterWidth" }) {
            let constraint = widthAnchor.constraint(equalToConstant: 0)
            constraint.identifier = "gutterWidth"
            constraint.isActive = true
        }
        updateWidth()
    }

    func attach(to scrollView: NSScrollView, textView: NSTextView) {
        guard self.textView !== textView || self.scrollView !== scrollView else { return }
        NotificationCenter.default.removeObserver(self)
        self.textView = textView
        self.scrollView = scrollView
        if let storage = textView.textStorage {
            lineStarts = [0] + Self.lineStarts(in: storage.mutableString, from: 0, to: storage.length)
            NotificationCenter.default.addObserver(
                self, selector: #selector(storageDidEdit(_:)),
                name: NSTextStorage.didProcessEditingNotification, object: storage
            )
        }
        updateWidth()

        textView.postsFrameChangedNotifications = true

        NotificationCenter.default.addObserver(
            self, selector: #selector(needsRedisplay),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(needsRedisplay),
            name: NSView.frameDidChangeNotification,
            object: textView
        )
    }

    @objc private func storageDidEdit(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage,
              storage.editedMask.contains(.editedCharacters) else { return }
        let edit = storage.editedRange
        let delta = storage.changeInLength
        let ns = storage.mutableString
        var start = max(0, edit.location - 1)
        if start > 0, start < ns.length, (0xDC00...0xDFFF).contains(ns.character(at: start)) {
            start -= 1
        }
        var end = min(ns.length, NSMaxRange(edit) + 1)
        if end < ns.length, (0xDC00...0xDFFF).contains(ns.character(at: end)) {
            end += 1
        }
        let first = lineStarts.partitionIndex { $0 > start }
        let last = lineStarts.partitionIndex { $0 > end - delta }
        let inserted = Self.lineStarts(in: ns, from: start, to: end)
        let oldCount = lineStarts.count
        if delta != 0 {
            for index in last..<lineStarts.count { lineStarts[index] += delta }
        }
        if first != last || !inserted.isEmpty { lineStarts.replaceSubrange(first..<last, with: inserted) }
        if Self.digits(oldCount) != Self.digits(lineCount) { updateWidth() }
        needsDisplay = true
    }

    private static let lineBreaks = CharacterSet(charactersIn: "\n\r\u{0085}\u{2028}\u{2029}")

    private static func lineStarts(in text: NSString, from start: Int, to end: Int) -> [Int] {
        var result: [Int] = []
        var position = start
        while position < end {
            let match = text.rangeOfCharacter(from: lineBreaks, range: NSRange(location: position, length: end - position))
            if match.location == NSNotFound { break }
            position = NSMaxRange(match)
            if text.character(at: match.location) == 0x0D,
               position < text.length, text.character(at: position) == 0x0A { continue }
            result.append(position)
        }
        return result
    }

    @objc private func needsRedisplay() { needsDisplay = true }

    override var isFlipped: Bool { true }

    // MARK: - Width calculation

    static func calculateWidth(lineCount: Int, font: NSFont) -> CGFloat {
        let digits = digits(lineCount)
        let digitWidth = ("8" as NSString).size(withAttributes: [.font: font]).width
        return CGFloat(digits) * digitWidth + 16
    }

    private static func digits(_ count: Int) -> Int { max(3, String(count).count) }

    private func updateWidth() {
        updateVisibility(showLineNumbers, lineCount: lineCount)
    }

    // MARK: - Visibility

    func updateVisibility(_ visible: Bool, lineCount: Int) {
        showLineNumbers = visible

        if let constraint = constraints.first(where: { $0.identifier == "gutterWidth" }) {
            constraint.constant = visible ? Self.calculateWidth(lineCount: lineCount, font: lineFont) : 0
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        if bgColor.alphaComponent > 0 {
            bgColor.setFill()
            dirtyRect.fill()
        }

        guard showLineNumbers,
              let textView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        let totalLength = textView.textStorage?.length ?? 0

        let attrs: [NSAttributedString.Key: Any] = [
            .font: lineFont,
            .foregroundColor: lineColor,
        ]

        // Baseline offset: aligns gutter number baseline with text baseline.
        // In a flipped view, text baseline sits at fragmentRect.minY + font.ascender.
        let baselineOffset = textFont.ascender - lineFont.ascender

        // Convert text container origin to gutter coordinates.
        // This single conversion accounts for scrolling, insets, and coordinate systems.
        let containerOriginInGutter = self.convert(
            NSPoint(x: 0, y: textView.textContainerOrigin.y),
            from: textView
        )

        // Empty document
        guard totalLength > 0 else {
            let extraRect = layoutManager.extraLineFragmentRect
            if !extraRect.isEmpty {
                drawLineNumber(1, atFragmentY: extraRect.minY,
                               baselineOffset: baselineOffset,
                               yOffset: containerOriginInGutter.y, attrs: attrs)
            } else {
                drawLineNumber(1, atFragmentY: 0,
                               baselineOffset: baselineOffset,
                               yOffset: containerOriginInGutter.y, attrs: attrs)
            }
            return
        }

        // Determine visible character range
        let containerVisibleRect = textView.visibleRect.offsetBy(
            dx: -textView.textContainerOrigin.x,
            dy: -textView.textContainerOrigin.y
        )
        let visibleGlyphRange = layoutManager.glyphRange(
            forBoundingRectWithoutAdditionalLayout: containerVisibleRect,
            in: textContainer
        )
        let visibleCharRange = layoutManager.characterRange(
            forGlyphRange: visibleGlyphRange, actualGlyphRange: nil
        )

        var line = max(0, lineStarts.partitionIndex { $0 > visibleCharRange.location } - 1)
        while line < lineStarts.count, lineStarts[line] < min(totalLength, NSMaxRange(visibleCharRange)) {
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: lineStarts[line])
            let lineRect = layoutManager.lineFragmentRect(
                forGlyphAt: glyphIndex, effectiveRange: nil, withoutAdditionalLayout: true
            )
            drawLineNumber(line + 1, atFragmentY: lineRect.minY, baselineOffset: baselineOffset,
                           yOffset: containerOriginInGutter.y, attrs: attrs)
            line += 1
        }

        if lineStarts.last == totalLength, !layoutManager.extraLineFragmentRect.isEmpty {
            drawLineNumber(lineCount, atFragmentY: layoutManager.extraLineFragmentRect.minY,
                           baselineOffset: baselineOffset,
                           yOffset: containerOriginInGutter.y, attrs: attrs)
        }
    }

    private func drawLineNumber(_ number: Int, atFragmentY fragmentY: CGFloat,
                                baselineOffset: CGFloat, yOffset: CGFloat,
                                attrs: [NSAttributedString.Key: Any]) {
        let lineStr = "\(number)" as NSString
        let size = lineStr.size(withAttributes: attrs)
        lineStr.draw(
            at: NSPoint(
                x: bounds.width - size.width - Self.rightPadding,
                y: yOffset + fragmentY + baselineOffset
            ),
            withAttributes: attrs
        )
    }

    // MARK: - Line number lookup

    static func lineNumber(atCharacterLocation location: Int, in text: NSString) -> Int {
        let starts = lineStarts(in: text, from: 0, to: min(max(0, location), text.length))
        return 1 + starts.count
    }
}
