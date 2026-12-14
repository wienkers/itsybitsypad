import AppKit

class SyntaxHighlightCoordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
    weak var textView: EditorTextView? {
        didSet {
            if oldValue?.textStorage?.delegate === self { oldValue?.textStorage?.delegate = nil }
            textView?.textStorage?.delegate = self
        }
    }
    var language = "plain" {
        didSet {
            if language != oldValue { rehighlight() }
        }
    }
    var languageLocked = false {
        didSet {
            if languageLocked != oldValue, language == "plain" { rehighlight() }
        }
    }
    var font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular) {
        didSet {
            if font != oldValue, textView?.isComposingText == true { rehighlight() }
        }
    }

    private static let highlightQueue = DispatchQueue(label: "Notepad.SyntaxHighlight", qos: .userInitiated)
    private static let highlightJS = HighlightJS.shared
    private static let syntaxLimit = 200_000

    private(set) var theme = EditorTheme.current(for: SettingsStore.shared.appearanceOverride)
    var themeBackgroundColor: NSColor { theme.background }
    var themeIsDark: Bool { theme.isDark }
    private var palette: HighlightJS.Palette?

    private var pendingHighlight: DispatchWorkItem?
    private var documentRevision: UInt64 = 0
    private var formattingRevision: UInt64 = 0
    private var dirtyRange: NSRange?
    private var updateScheduled = false
    private var needsFullRehighlight = false
    private var needsSyntaxReset = false
    private var needsSyntaxHighlight = false

    private var markerDelimiters: [Int] = []
    private var markerRanges: [NSRange] = []
    private var markersNeedRefresh = true
    private var fencedBlocks: [FencedCode] = []

    private struct ParagraphKey: Hashable {
        let indent: Int
        let spacing: Int
    }

    private struct FontKey: Hashable {
        let name: String
        let size: CGFloat
    }

    private var paragraphStyles: [ParagraphKey: NSParagraphStyle] = [:]
    private var spaceWidths: [FontKey: CGFloat] = [:]
    private let tabUndoManager = UndoManager()

    override init() {
        super.init()
        applyTheme()
    }

    deinit {
        pendingHighlight?.cancel()
    }

    func updateTheme() {
        applyTheme()
        needsSyntaxReset = true
        rehighlight()
    }

    private func applyTheme() {
        let settings = SettingsStore.shared
        let fallback = EditorTheme.current(for: settings.appearanceOverride)
        let name = SyntaxThemeRegistry.cssResource(for: settings.syntaxTheme, isDark: fallback.isDark)
        palette = HighlightJS.palette(named: name)
        theme = palette?.editorTheme ?? fallback
    }

    static func resolvedTheme() -> EditorTheme {
        let settings = SettingsStore.shared
        let fallback = EditorTheme.current(for: settings.appearanceOverride)
        let name = SyntaxThemeRegistry.cssResource(for: settings.syntaxTheme, isDark: fallback.isDark)
        return HighlightJS.palette(named: name)?.editorTheme ?? fallback
    }

    func scheduleHighlightIfNeeded(text: String? = nil) {
        guard let textView, let storage = textView.textStorage, !textView.isComposingText else { return }
        if needsFullRehighlight || needsSyntaxReset {
            needsFullRehighlight = false
            dirtyRange = nil
            markersNeedRefresh = true
            fencedBlocks = predictsHeadings ? Self.fencedCode(in: storage.string) : []
            if textView.font != font { textView.font = font }
            let paragraph = paragraphStyle(indent: 0, spacing: lineSpacing(for: font))
            textView.defaultParagraphStyle = paragraph
            textView.typingAttributes[.paragraphStyle] = paragraph
            sanitiseTypingAttributes(in: textView)
            let clearSyntax = needsSyntaxReset || language == "plain" || storage.length > Self.syntaxLimit
            needsSyntaxReset = false
            style(storage, range: NSRange(location: 0, length: storage.length), clearSyntax: clearSyntax)
        } else if let dirtyRange {
            self.dirtyRange = nil
            style(storage, range: Self.paragraphs(around: dirtyRange, in: storage.mutableString))
        } else if !needsSyntaxHighlight {
            return
        }
        needsSyntaxHighlight = false
        scheduleSyntaxHighlight(text: text)
    }

    func rehighlight() {
        formattingRevision &+= 1
        if language == "plain" { needsSyntaxReset = true }
        needsFullRehighlight = true
        scheduleHighlightIfNeeded()
    }

    private func scheduleSyntaxHighlight(text: String?) {
        pendingHighlight?.cancel()
        pendingHighlight = nil
        guard let tv = textView, let storage = tv.textStorage,
              (1...Self.syntaxLimit).contains(storage.length),
              let hlLanguage = LanguageDetector.shared.highlightrLanguage(for: language) else { return }
        let snapshot = text ?? storage.string
        let revision = documentRevision
        let format = formattingRevision
        let palette = self.palette
        let codeFont = font
        let isMarkdown = language == "markdown"
        let work = DispatchWorkItem { [weak self] in
            let highlighter = Self.highlightJS
            if let palette { highlighter.setPalette(palette) }
            highlighter.setCodeFont(codeFont)
            guard let base = highlighter.highlight(snapshot, as: hlLanguage) else { return }
            let highlighted = isMarkdown ? Self.highlightFencedCode(in: snapshot, base: base, using: highlighter) : base
            DispatchQueue.main.async { [weak self] in
                guard let self, self.documentRevision == revision, self.formattingRevision == format else { return }
                self.pendingHighlight = nil
                guard let textView = self.textView, let storage = textView.textStorage,
                      highlighted.length == storage.length else { return }
                guard !textView.isComposingText else {
                    self.needsSyntaxHighlight = true
                    return
                }
                let range = NSRange(location: 0, length: storage.length)
                storage.beginEditing()
                highlighted.enumerateAttribute(.foregroundColor, in: range,
                                                options: .longestEffectiveRangeNotRequired) { value, run, _ in
                    let color = value as? NSColor
                    func applyColor(in segment: NSRange) {
                        if let color, color != self.theme.foreground {
                            storage.addAttribute(Self.syntaxForegroundKey, value: color, range: segment)
                        } else {
                            storage.removeAttribute(Self.syntaxForegroundKey, range: segment)
                        }
                    }
                    if isMarkdown {
                        storage.enumerateAttribute(Self.predictedHeadingKey, in: run,
                                                   options: .longestEffectiveRangeNotRequired) { predicted, segment, _ in
                            if predicted == nil { applyColor(in: segment) }
                        }
                    } else {
                        applyColor(in: run)
                    }
                }
                self.composeForeground(storage, in: range)
                storage.endEditing()
            }
        }
        pendingHighlight = work
        Self.highlightQueue.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private var stylesProse: Bool { language == "plain" || language == "markdown" }

    static let linkURLKey = NSAttributedString.Key("NotepadLinkURL")
    private static let foregroundOverrideKey = NSAttributedString.Key("NotepadForegroundOverride")
    private static let syntaxForegroundKey = NSAttributedString.Key("NotepadSyntaxForeground")
    private static let predictedHeadingKey = NSAttributedString.Key("NotepadPredictedHeading")
    private static let originalFontKey = NSAttributedString.Key("NSOriginalFont")
    private static let proseAttributes: [NSAttributedString.Key] = [
        linkURLKey, foregroundOverrideKey, .underlineStyle, .underlineColor, .strikethroughStyle, .strikethroughColor
    ]
    private static let typingExclusions = proseAttributes
        + [syntaxForegroundKey, predictedHeadingKey, originalFontKey, .backgroundColor]
    private static let headingRegex = try! NSRegularExpression(
        pattern: #"^[ \t]{0,3}#{1,6}(?:[ \t]+[^\r\n\u0085\u2028\u2029]*)?$"#,
        options: .anchorsMatchLines
    )
    private static let fenceRegex = try! NSRegularExpression(
        pattern: #"^[ \t]{0,3}(`{3,}|~{3,})([^\r\n\u0085\u2028\u2029]*)"#,
        options: .anchorsMatchLines
    )
    private static let urlRegex = try! NSRegularExpression(pattern: "https?://\\S*[a-zA-Z0-9/\\-_~=#%&]")
    private static let bulletMarkerRegex = try! NSRegularExpression(
        pattern: "^[ \\t]*[-*](?= )", options: .anchorsMatchLines
    )
    private static let orderedMarkerRegex = try! NSRegularExpression(
        pattern: "^[ \\t]*\\d+\\.(?= )", options: .anchorsMatchLines
    )
    private static let checkboxRegex = try! NSRegularExpression(
        pattern: "^([ \\t]*[-*] )(\\[[ x]\\])( )(.*)", options: .anchorsMatchLines
    )
    private static let highlightMarkerRegex = try! NSRegularExpression(
        pattern: "==[^=](?:[^=]|=[^=])*?=="
    )

    private func style(_ storage: NSTextStorage, range: NSRange, clearSyntax: Bool = false) {
        guard storage.length > 0 else {
            markerRanges.removeAll()
            markerDelimiters.removeAll()
            markersNeedRefresh = false
            return
        }
        let settings = SettingsStore.shared

        storage.beginEditing()
        // AppKit can copy its font fallback metadata from an emoji onto newly inserted text.
        storage.removeAttribute(Self.originalFontKey, range: range)
        storage.addAttribute(.font, value: font, range: range)
        if settings.letterSpacing == 0 {
            storage.removeAttribute(.kern, range: range)
        } else {
            storage.addAttribute(.kern, value: settings.letterSpacing, range: range)
        }
        for key in Self.proseAttributes { storage.removeAttribute(key, range: range) }
        storage.removeAttribute(.backgroundColor, range: range)
        if clearSyntax {
            storage.removeAttribute(Self.syntaxForegroundKey, range: range)
            storage.removeAttribute(Self.predictedHeadingKey, range: range)
        } else {
            storage.enumerateAttribute(Self.predictedHeadingKey, in: range,
                                       options: .longestEffectiveRangeNotRequired) { prediction, run, _ in
                guard prediction != nil else { return }
                storage.removeAttribute(Self.predictedHeadingKey, range: run)
                storage.removeAttribute(Self.syntaxForegroundKey, range: run)
            }
        }
        if stylesProse {
            applyHeadingPrediction(storage, in: range, matching: range)
            let proseRanges = language == "markdown" ? rangesOutsideFences(in: range) : [range]
            for prose in proseRanges {
                applyProseStyling(storage, text: storage.mutableString.substring(with: prose), offset: prose.location)
            }
            applyHighlightMarkers(storage, in: range)
        } else {
            markerRanges.removeAll()
            markerDelimiters.removeAll()
            markersNeedRefresh = true
        }
        composeForeground(storage, in: range)
        applyParagraphStyles(storage, in: range, font: font)
        storage.endEditing()
    }

    private func composeForeground(_ storage: NSTextStorage, in range: NSRange) {
        storage.enumerateAttributes(in: range, options: .longestEffectiveRangeNotRequired) { attributes, run, _ in
            let color = (attributes[Self.foregroundOverrideKey] ?? attributes[Self.syntaxForegroundKey]) as? NSColor
                ?? theme.foreground
            if attributes[.foregroundColor] as? NSColor != color {
                storage.addAttribute(.foregroundColor, value: color, range: run)
            }
        }
    }

    private var predictsHeadings: Bool { language == "markdown" || (language == "plain" && !languageLocked) }

    private func applyHeadingPrediction(_ storage: NSTextStorage, in range: NSRange, matching lines: NSRange) {
        guard predictsHeadings, language != "markdown" || storage.length <= Self.syntaxLimit else { return }
        let color = palette?.attributes["hljs-section"]?[.foregroundColor] as? NSColor ?? theme.bulletDashColor
        for prose in rangesOutsideFences(in: lines) {
            let text = storage.mutableString.substring(with: prose)
            Self.headingRegex.enumerateMatches(in: text, range: NSRange(location: 0, length: prose.length)) { match, _, _ in
                guard let match else { return }
                let heading = NSRange(location: prose.location + match.range.location, length: match.range.length)
                let affected = NSIntersectionRange(heading, range)
                guard affected.length > 0 else { return }
                storage.addAttribute(Self.predictedHeadingKey, value: true, range: affected)
                storage.addAttribute(Self.syntaxForegroundKey, value: color, range: affected)
            }
        }
    }

    private func rangesOutsideFences(in range: NSRange) -> [NSRange] {
        var result: [NSRange] = []
        var start = range.location
        let end = NSMaxRange(range)
        var index = fencedBlocks.partitionIndex { NSMaxRange($0.body) > start }
        while index < fencedBlocks.count, fencedBlocks[index].body.location < end {
            let body = fencedBlocks[index].body
            if body.length > 0 {
                if body.location > start {
                    result.append(NSRange(location: start, length: body.location - start))
                }
                start = NSMaxRange(body)
            }
            index += 1
        }
        if start < end { result.append(NSRange(location: start, length: end - start)) }
        return result
    }

    private struct FencedCode {
        let opening: NSRange
        let closing: NSRange?
        let end: Int
        let language: String?

        var body: NSRange {
            let start = NSMaxRange(opening)
            return NSRange(location: start, length: (closing?.location ?? end) - start)
        }
    }

    private static func fencedCode(in text: String) -> [FencedCode] {
        let ns = text as NSString
        let end = ns.length
        var open: (marker: UInt16, count: Int, line: NSRange, language: String?)?
        var result: [FencedCode] = []
        fenceRegex.enumerateMatches(in: text, range: NSRange(location: 0, length: end)) { match, _, _ in
            guard let match else { return }
            let markers = match.range(at: 1)
            let marker = ns.character(at: markers.location)
            let info = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            if let fence = open {
                if marker == fence.marker, markers.length >= fence.count, info.isEmpty {
                    let closing = ns.lineRange(for: match.range)
                    result.append(FencedCode(opening: fence.line, closing: closing, end: end, language: fence.language))
                    open = nil
                }
            } else if marker != 0x60 || !info.contains("`") {
                let language = info.split(whereSeparator: \.isWhitespace).first?.lowercased()
                open = (marker, markers.length, ns.lineRange(for: match.range), language)
            }
        }
        if let fence = open {
            result.append(FencedCode(opening: fence.line, closing: nil, end: end, language: fence.language))
        }
        return result
    }

    private static func highlightFencedCode(in text: String, base: NSAttributedString,
                                            using highlighter: HighlightJS) -> NSAttributedString {
        let ns = text as NSString
        guard ns.length == base.length else { return base }
        var highlighted: NSMutableAttributedString?
        for fence in fencedCode(in: text) where fence.body.length > 0 {
            guard let language = fence.language,
                  let code = highlighter.highlight(ns.substring(with: fence.body), as: language),
                  code.length == fence.body.length else { continue }
            if highlighted == nil { highlighted = NSMutableAttributedString(attributedString: base) }
            highlighted?.replaceCharacters(in: fence.body, with: code)
        }
        return highlighted ?? base
    }

    private func recordFenceEdit(_ edit: NSRange, delta: Int, in storage: NSTextStorage) {
        let text = storage.mutableString
        let oldEnd = NSMaxRange(edit) - delta
        let nextDelimiter = fencedBlocks.partitionIndex {
            NSMaxRange($0.closing ?? $0.opening) >= edit.location
        }
        var touchesDelimiter = false
        if nextDelimiter < fencedBlocks.count {
            let fence = fencedBlocks[nextDelimiter]
            let openingTouched = NSMaxRange(fence.opening) >= edit.location && fence.opening.location <= oldEnd
            let closingTouched = fence.closing.map { $0.location <= oldEnd } ?? false
            touchesDelimiter = openingTouched || closingTouched
        }
        let lines = text.lineRange(for: edit)
        let containsDelimiter = Self.fenceRegex.firstMatch(in: text.substring(with: lines),
                                                           range: NSRange(location: 0, length: lines.length)) != nil

        if touchesDelimiter || containsDelimiter {
            let updated = Self.fencedCode(in: storage.string)
            var oldCount = fencedBlocks.count
            var newCount = updated.count
            // Compare in the new string's coordinates so shifted but otherwise
            // unchanged trailing blocks don't extend the dirty range.
            while oldCount > 0, newCount > 0,
                  Self.project(fencedBlocks[oldCount - 1].body, through: edit, delta: delta) == updated[newCount - 1].body {
                oldCount -= 1
                newCount -= 1
            }
            if oldCount > 0 || newCount > 0 {
                let oldBody = oldCount > 0 ? Self.project(fencedBlocks[oldCount - 1].body, through: edit, delta: delta) : edit
                let newBody = newCount > 0 ? updated[newCount - 1].body : edit
                let end = min(text.length, max(NSMaxRange(oldBody), NSMaxRange(newBody)))
                if end > NSMaxRange(edit), let dirtyRange {
                    self.dirtyRange = NSUnionRange(dirtyRange, NSRange(location: edit.location, length: end - edit.location))
                }
                if language == "markdown" { markersNeedRefresh = true }
            }
            fencedBlocks = updated
        } else if delta != 0 {
            let firstAffected = fencedBlocks.partitionIndex { NSMaxRange($0.body) >= edit.location }
            for index in firstAffected..<fencedBlocks.count {
                let fence = fencedBlocks[index]
                fencedBlocks[index] = FencedCode(
                    opening: Self.project(fence.opening, through: edit, delta: delta),
                    closing: fence.closing.map { Self.project($0, through: edit, delta: delta) },
                    end: text.length, language: fence.language
                )
            }
        }
    }

    private func applyProseStyling(_ storage: NSTextStorage, text: String, offset: Int) {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let settings = SettingsStore.shared

        func absolute(_ r: NSRange) -> NSRange {
            NSRange(location: r.location + offset, length: r.length)
        }

        func colour(_ color: NSColor, _ range: NSRange) {
            storage.addAttribute(Self.foregroundOverrideKey, value: color, range: range)
        }

        if settings.bulletListsEnabled {
            for match in Self.bulletMarkerRegex.matches(in: text, range: range) {
                colour(theme.bulletDashColor, NSRange(location: offset + NSMaxRange(match.range) - 1, length: 1))
            }
        }
        if settings.numberedListsEnabled {
            for match in Self.orderedMarkerRegex.matches(in: text, range: range) {
                colour(theme.bulletDashColor, absolute(match.range))
            }
        }
        if settings.checklistsEnabled {
            for match in Self.checkboxRegex.matches(in: text, range: range) {
                let bracket = match.range(at: 2)
                if ns.substring(with: bracket) == "[x]" {
                    let checked = theme.checkedTextColor
                    colour(checked, absolute(match.range))
                    storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue,
                                         range: absolute(match.range(at: 4)))
                    storage.addAttribute(.strikethroughColor, value: checked, range: absolute(match.range(at: 4)))
                }
                colour(theme.checkboxColor, absolute(bracket))
            }
        }
        if settings.clickableLinks {
            for match in Self.urlRegex.matches(in: text, range: range) {
                let r = absolute(match.range)
                colour(theme.linkColor, r)
                storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r)
                storage.addAttribute(.underlineColor, value: theme.linkColor, range: r)
                storage.addAttribute(Self.linkURLKey, value: ns.substring(with: match.range), range: r)
            }
        }
    }

    private func applyHighlightMarkers(_ storage: NSTextStorage, in range: NSRange) {
        if markersNeedRefresh {
            for marker in markerRanges where marker.length > 0 {
                storage.removeAttribute(.backgroundColor, range: marker)
            }
            let ns = storage.mutableString
            markerDelimiters = Self.delimiters(in: ns, from: 0, before: ns.length)
            if markerDelimiters.count >= 2 {
                let text = storage.string
                let full = NSRange(location: 0, length: ns.length)
                let proseRanges = language == "markdown" ? rangesOutsideFences(in: full) : [full]
                markerRanges = proseRanges.flatMap { Self.highlightMarkerRegex.matches(in: text, range: $0).map(\.range) }
            } else {
                markerRanges.removeAll()
            }
            for marker in markerRanges {
                storage.addAttribute(.backgroundColor, value: theme.highlightMarkerBackground, range: marker)
            }
            markersNeedRefresh = false
        } else if !markerRanges.isEmpty {
            var index = markerRanges.partitionIndex { NSMaxRange($0) > range.location }
            while index < markerRanges.count, markerRanges[index].location < NSMaxRange(range) {
                let marker = NSIntersectionRange(range, markerRanges[index])
                storage.addAttribute(.backgroundColor, value: theme.highlightMarkerBackground, range: marker)
                index += 1
            }
        }
    }

    /// Includes overlapping pairs so joins or splits inside a run of equals are detected.
    private static func delimiters(in text: NSString, from start: Int, before end: Int) -> [Int] {
        var offsets: [Int] = []
        var cursor = start
        let limit = min(end, text.length - 1)
        while cursor < limit {
            let match = text.range(of: "==", options: .literal,
                                   range: NSRange(location: cursor, length: limit + 1 - cursor))
            if match.location == NSNotFound { break }
            offsets.append(match.location)
            cursor = match.location + 1
        }
        return offsets
    }

    private func recordMarkerEdit(_ edit: NSRange, delta: Int, text: NSString) {
        if delta != 0 {
            let firstAffected = markerRanges.partitionIndex { NSMaxRange($0) >= edit.location }
            for index in firstAffected..<markerRanges.count {
                markerRanges[index] = Self.project(markerRanges[index], through: edit, delta: delta)
            }
        }
        guard !markersNeedRefresh else { return }
        let start = max(0, edit.location - 1)
        let oldEnd = NSMaxRange(edit) - delta
        let first = markerDelimiters.partitionIndex { $0 >= start }
        let end = markerDelimiters.partitionIndex { $0 > oldEnd }
        let nearby = Self.delimiters(in: text, from: start, before: NSMaxRange(edit) + 1)
        if first != end || !nearby.isEmpty {
            // A delimiter can pair with one in another paragraph. Re-evaluate pairing
            // and remove old marker runs before applying the updated set.
            markersNeedRefresh = true
        } else if delta != 0 {
            for index in end..<markerDelimiters.count { markerDelimiters[index] += delta }
        }
    }

    private static func project(_ range: NSRange, through edit: NSRange, delta: Int) -> NSRange {
        let oldEnd = NSMaxRange(edit) - delta
        if range.location >= oldEnd {
            return NSRange(location: range.location + delta, length: range.length)
        }
        if NSMaxRange(range) <= edit.location { return range }
        let start = min(range.location, edit.location)
        let end = max(NSMaxRange(edit), NSMaxRange(range) + delta)
        return NSRange(location: start, length: end - start)
    }

    private static func paragraphs(around dirty: NSRange, in text: NSString) -> NSRange {
        let start = max(0, dirty.location - 1)
        let end = min(text.length, NSMaxRange(dirty) + 1)
        return text.lineRange(for: NSRange(location: start, length: end - start))
    }

    func applyWrapIndent(to textView: EditorTextView, font: NSFont) {
        guard let storage = textView.textStorage, !textView.isComposingText else { return }
        let spacing = lineSpacing(for: font)
        let defaultStyle = paragraphStyle(indent: 0, spacing: spacing)
        textView.defaultParagraphStyle = defaultStyle
        var attrs = textView.typingAttributes
        attrs[.paragraphStyle] = defaultStyle
        textView.typingAttributes = attrs
        storage.beginEditing()
        applyParagraphStyles(storage, in: NSRange(location: 0, length: storage.length), font: font)
        storage.endEditing()
    }

    func sanitiseTypingAttributes(in textView: EditorTextView) {
        guard !textView.isComposingText else { return }
        let original = textView.typingAttributes
        var typing = original
        for key in Self.typingExclusions { typing.removeValue(forKey: key) }
        typing[.font] = font
        typing[.foregroundColor] = theme.foreground
        let spacing = SettingsStore.shared.letterSpacing
        typing[.kern] = spacing == 0 ? nil : spacing
        if !(typing as NSDictionary).isEqual(to: original) { textView.typingAttributes = typing }
    }

    private func seedSyntax(_ storage: NSTextStorage, in range: NSRange) {
        let ns = storage.mutableString
        var start = 0
        var contentsEnd = 0
        ns.getLineStart(&start, end: nil, contentsEnd: &contentsEnd,
                        for: NSRange(location: range.location, length: 0))
        let line = NSRange(location: start, length: contentsEnd - start)
        let inserted = NSIntersectionRange(line, range)
        storage.removeAttribute(Self.syntaxForegroundKey, range: range)
        storage.removeAttribute(Self.predictedHeadingKey, range: range)
        storage.removeAttribute(Self.foregroundOverrideKey, range: range)
        if inserted.length > 0 {
            let neighbour = inserted.location > start ? inserted.location - 1 : NSMaxRange(inserted)
            if NSLocationInRange(neighbour, line) {
                let context = storage.attributes(at: neighbour, effectiveRange: nil)
                for key in [Self.syntaxForegroundKey, Self.foregroundOverrideKey] {
                    if key == Self.syntaxForegroundKey, context[Self.predictedHeadingKey] != nil { continue }
                    if let value = context[key] {
                        storage.addAttribute(key, value: value, range: inserted)
                    }
                }
            }
        }
        // Expanding an attribute edit here changes the selection AppKit computes for the insertion.
        applyHeadingPrediction(storage, in: range, matching: ns.lineRange(for: range))
        composeForeground(storage, in: range)
    }

    private func lineSpacing(for font: NSFont) -> CGFloat {
        max(0, (SettingsStore.shared.lineSpacing - 1) * ceil(font.ascender - font.descender + font.leading))
    }

    private func paragraphStyle(indent: CGFloat, spacing: CGFloat) -> NSParagraphStyle {
        let key = ParagraphKey(indent: Int((2 * indent).rounded()), spacing: Int((2 * spacing).rounded()))
        if let style = paragraphStyles[key] { return style }
        let style = NSMutableParagraphStyle()
        style.headIndent = CGFloat(key.indent) / 2
        style.lineSpacing = CGFloat(key.spacing) / 2
        let immutable = style.copy() as! NSParagraphStyle
        paragraphStyles[key] = immutable
        return immutable
    }

    private func applyParagraphStyles(_ storage: NSTextStorage, in range: NSRange, font: NSFont) {
        let settings = SettingsStore.shared
        let ns = storage.mutableString
        let fontKey = FontKey(name: font.fontName, size: font.pointSize)
        let spaceWidth: CGFloat
        if let cached = spaceWidths[fontKey] {
            spaceWidth = cached
        } else {
            spaceWidth = (" " as NSString).size(withAttributes: [.font: font]).width
            spaceWidths[fontKey] = spaceWidth
        }
        let tabPixelWidth = spaceWidth * CGFloat(settings.tabWidth)
        let spacing = lineSpacing(for: font)
        let end = NSMaxRange(range)
        var position = range.location
        var pendingStyle: NSParagraphStyle?
        var pendingStart = position

        while position < end {
            let line = ns.lineRange(for: NSRange(location: position, length: 0))
            var indent: CGFloat = 0
            var next = position
            while next < NSMaxRange(line) {
                let ch = ns.character(at: next)
                if ch == 0x20 { indent += spaceWidth }
                else if ch == 0x09 { indent += tabPixelWidth }
                else { break }
                next += 1
            }
            if stylesProse, next < NSMaxRange(line) {
                let ch = ns.character(at: next)
                if ch == 0x2D || ch == 0x2A || (0x30...0x39).contains(ch),
                   let match = ListHelper.parseLine(ns.substring(with: line)), ListHelper.isKindEnabled(match.kind) {
                    indent += CGFloat(match.prefix.utf16.count) * spaceWidth
                }
            }
            let style = paragraphStyle(indent: indent, spacing: spacing)
            if style !== pendingStyle {
                if let pendingStyle {
                    storage.addAttribute(.paragraphStyle, value: pendingStyle,
                                         range: NSRange(location: pendingStart, length: position - pendingStart))
                }
                pendingStart = position
                pendingStyle = style
            }
            position = NSMaxRange(line)
        }
        if let pendingStyle {
            storage.addAttribute(.paragraphStyle, value: pendingStyle,
                                 range: NSRange(location: pendingStart, length: end - pendingStart))
        }
    }

    // Record character edits before attribute fixing widens editedRange to full paragraphs.
    // Style in textDidChange, or on the next run loop for programmatic edits with no NSTextView notification.
    func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        documentRevision &+= 1
        let projected = dirtyRange.map { Self.project($0, through: editedRange, delta: delta) }
        dirtyRange = projected.map { NSUnionRange($0, editedRange) } ?? editedRange
        if stylesProse || !markerRanges.isEmpty {
            recordMarkerEdit(editedRange, delta: delta, text: textStorage.mutableString)
        }
        if predictsHeadings { recordFenceEdit(editedRange, delta: delta, in: textStorage) }
        if textStorage.length > Self.syntaxLimit, textStorage.length - delta <= Self.syntaxLimit {
            needsSyntaxReset = true
        }
        if delta > 0, editedRange.length > 0, textView?.isComposingText != true {
            seedSyntax(textStorage, in: editedRange)
        }

        guard !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateScheduled = false
            self.scheduleHighlightIfNeeded()
        }
    }

    func textDidChange(_ notification: Notification) {
        guard let tv = notification.object as? EditorTextView else { return }
        let text = tv.string
        scheduleHighlightIfNeeded(text: text)
        sanitiseTypingAttributes(in: tv)
        tv.onTextChange?(text)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let textView else { return }
        sanitiseTypingAttributes(in: textView)
        textView.updateLineHighlight()
    }

    func undoManager(for view: NSTextView) -> UndoManager? {
        tabUndoManager
    }
}

extension Array {
    func partitionIndex(where predicate: (Element) -> Bool) -> Int {
        var lower = startIndex
        var upper = endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if predicate(self[middle]) { upper = middle } else { lower = middle + 1 }
        }
        return lower
    }
}
