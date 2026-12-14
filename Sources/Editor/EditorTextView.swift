import AppKit

final class EditorTextView: NSTextView {
    static let fileDropNotification = Notification.Name("editorTextViewFileDrop")
    static let didReceiveClickNotification = Notification.Name("editorTextViewDidReceiveClick")

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var isOpaque: Bool { false }

    // MARK: - Current line highlight

    private var lastDrawnLineHighlightRect: NSRect?

    func currentLineHighlightRect() -> NSRect? {
        let selection = selectedRange()
        guard SettingsStore.shared.highlightCurrentLine, window?.isKeyWindow == true,
              window?.firstResponder === self, selection.length == 0,
              let layoutManager, let storage = textStorage else {
            return nil
        }

        let ns = storage.mutableString
        let location = min(selection.location, storage.length)
        let lineFont = font ?? .monospacedSystemFont(ofSize: 14, weight: .regular)

        var rect = NSRect.null
        if ns.length == 0 {
            rect = layoutManager.extraLineFragmentRect
            if rect.height <= 0 {
                rect = NSRect(x: 0, y: 0, width: bounds.width,
                              height: layoutManager.defaultLineHeight(for: lineFont))
            }
        } else if location == ns.length, Self.isLineBreak(ns.character(at: location - 1)) {
            let lastCharacter = NSRange(location: location - 1, length: 1)
            layoutManager.ensureLayout(forCharacterRange: lastCharacter)
            rect = layoutManager.extraLineFragmentRect
            if rect.height <= 0 {
                let glyphs = layoutManager.glyphRange(forCharacterRange: lastCharacter, actualCharacterRange: nil)
                guard glyphs.length > 0 else { return nil }
                let previous = layoutManager.lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1,
                                                               effectiveRange: nil)
                rect = NSRect(x: 0, y: previous.maxY, width: bounds.width,
                              height: layoutManager.defaultLineHeight(for: lineFont))
            }
        } else {
            let lineRange = ns.lineRange(for: NSRange(location: location, length: 0))
            layoutManager.ensureLayout(forCharacterRange: lineRange)
            let glyphs = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, _, _ in
                rect = rect.union(fragment)
            }
        }
        guard !rect.isNull else { return nil }

        let minX = min(bounds.minX, visibleRect.minX)
        let maxX = max(bounds.maxX, visibleRect.maxX)
        rect.origin.x = minX
        rect.origin.y += textContainerOrigin.y
        rect.size.width = maxX - minX
        return rect
    }

    static func isLineBreak(_ codeUnit: UInt16) -> Bool {
        [0x0A, 0x0D, 0x0085, 0x2028, 0x2029].contains(codeUnit)
    }

    override func drawBackground(in rect: NSRect) {
        if let band = currentLineHighlightRect() {
            let dirtyBand = band.intersection(rect)
            if !dirtyBand.isNull, !dirtyBand.isEmpty {
                let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let color = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.055 : 0.04)
                color.setFill()
                dirtyBand.fill(using: .sourceOver)
                lastDrawnLineHighlightRect = band
            }
        }
        super.drawBackground(in: rect)
    }

    func updateLineHighlight() {
        let band = currentLineHighlightRect()
        guard band != lastDrawnLineHighlightRect else { return }
        hideLineHighlight()
        if let band { setNeedsDisplay(band) }
    }

    private func hideLineHighlight() {
        if let previous = lastDrawnLineHighlightRect {
            setNeedsDisplay(previous)
            lastDrawnLineHighlightRect = nil
        }
    }

    func invalidateLineHighlight() {
        hideLineHighlight()
        if let band = currentLineHighlightRect() { setNeedsDisplay(band) }
    }

    override func becomeFirstResponder() -> Bool {
        let didBecome = super.becomeFirstResponder()
        if didBecome { DispatchQueue.main.async { [weak self] in self?.updateLineHighlight() } }
        return didBecome
    }

    override func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()
        if didResign { hideLineHighlight() }
        return didResign
    }

    override func layout() {
        super.layout()
        updateLineHighlight()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { invalidateLineHighlight() }
    }

    @objc private func windowKeyStatusChanged() { invalidateLineHighlight() }

    var onTextChange: ((String) -> Void)?
    var onCompositionCommitted: (() -> Void)?
    var shouldClaimFocus: (() -> Bool)?
    var initialScrollRange: NSRange?
    var isActiveTab: Bool = true

    private var listsAllowed: Bool {
        guard let coordinator = delegate as? SyntaxHighlightCoordinator else { return true }
        let lang = coordinator.language
        return lang == "plain" || lang == "markdown"
    }

    override func mouseDown(with event: NSEvent) {
        NotificationCenter.default.post(name: Self.didReceiveClickNotification, object: self)

        // Click on a highlighted link — open in browser
        if handleLinkClick(event: event) { return }

        // Check if click lands on a checkbox region
        if listsAllowed, SettingsStore.shared.checklistsEnabled, handleCheckboxClick(event: event) { return }

        super.mouseDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        let keyNotifications: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification]
        for name in keyNotifications {
            center.removeObserver(self, name: name, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(windowKeyStatusChanged), name: name, object: window)
            }
        }
        invalidateLineHighlight()
        registerForDraggedTypes([.fileURL])
        updateLinkTrackingArea()
    }

    // MARK: - Link hover cursor

    private var linkTrackingArea: NSTrackingArea?

    private func updateLinkTrackingArea() {
        if let existing = linkTrackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        linkTrackingArea = area
    }

    private func isOverLink(at point: NSPoint) -> Bool {
        guard SettingsStore.shared.clickableLinks else { return false }
        let charIndex = characterIndexForInsertion(at: point)
        guard let storage = textStorage, charIndex < storage.length else { return false }
        return storage.attribute(SyntaxHighlightCoordinator.linkURLKey, at: charIndex, effectiveRange: nil) != nil
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if isOverLink(at: point) {
            NSCursor.pointingHand.set()
        } else {
            super.mouseMoved(with: event)
        }
    }

    // MARK: - Word wrap

    var wrapsLines: Bool {
        get { textContainer?.widthTracksTextView ?? false }
        set {
            guard newValue != wrapsLines,
                  let textContainer,
                  let scrollView = enclosingScrollView else { return }

            let visibleRange = self.visibleRange

            scrollView.hasHorizontalScroller = !newValue
            isHorizontallyResizable = !newValue

            if newValue {
                let clipWidth = scrollView.contentView.bounds.width
                frame.size.width = clipWidth
                textContainer.size.width = clipWidth
                textContainer.widthTracksTextView = true
            } else {
                textContainer.widthTracksTextView = false
                textContainer.size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            }

            // Reset horizontal scroll and force layout recalculation
            let clipOrigin = scrollView.contentView.bounds.origin
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: clipOrigin.y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            needsLayout = true
            needsDisplay = true

            if let visibleRange {
                scrollRangeToVisible(visibleRange)
            }
        }
    }

    private var visibleRange: NSRange? {
        guard let layoutManager, let textContainer else { return nil }
        let visibleRect = self.visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        let glyphRange = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: visibleRect, in: textContainer)
        return layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
    }

    // MARK: - File drop from Finder

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard isFileURLDrag(sender) else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard isFileURLDrag(sender) else { return false }
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL] ?? []
        if !urls.isEmpty {
            NotificationCenter.default.post(name: Self.fileDropNotification, object: nil, userInfo: ["urls": urls])
        }
        return !urls.isEmpty
    }

    private func isFileURLDrag(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ])
    }

    // MARK: - Layout fix for word-wrapped lines

    override func didChangeText() {
        super.didChangeText()
        let viewport = visibleRect
        if window != nil, wrapsLines, !viewport.isEmpty, let layoutManager, let textContainer {
            let containerViewport = viewport.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
            layoutManager.ensureLayout(forBoundingRect: containerViewport, in: textContainer)
            setNeedsDisplay(viewport)
        }
        invalidateLineHighlight()
    }

    private static func lineBounds(at location: Int, in ns: NSString) -> (lineRange: NSRange, contentsRange: NSRange) {
        var start = 0
        var end = 0
        var contentsEnd = 0
        ns.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
        return (
            NSRange(location: start, length: end - start),
            NSRange(location: start, length: contentsEnd - start)
        )
    }

    private static func transformLines(
        in blockRange: NSRange,
        of ns: NSString,
        transform: (String) -> String
    ) -> (replacement: String, trailingSeparatorLength: Int) {
        if blockRange.length == 0 {
            let transformed = transform("")
            return (transformed, 0)
        }
        var result = ""
        var pos = blockRange.location
        let blockEnd = NSMaxRange(blockRange)
        var lastEndingLen = 0
        while pos < blockEnd {
            var start = 0
            var end = 0
            var contentsEnd = 0
            ns.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: pos, length: 0))
            let clampedContentsEnd = min(contentsEnd, blockEnd)
            let clampedEnd = min(end, blockEnd)
            let body = ns.substring(with: NSRange(location: start, length: clampedContentsEnd - start))
            let ending = ns.substring(with: NSRange(location: clampedContentsEnd, length: clampedEnd - clampedContentsEnd))
            result += transform(body) + ending
            lastEndingLen = clampedEnd - clampedContentsEnd
            pos = max(pos + 1, clampedEnd)
        }
        return (result, lastEndingLen)
    }

    // MARK: - Line editing

    /// Delete the line(s) spanned by the selection, including the trailing newline.
    /// Bound to ⇧⌘D. Goes through shouldChangeText/didChangeText so undo and syntax
    /// highlighting update correctly.
    @objc func deleteCurrentLine(_ sender: Any?) {
        let ns = string as NSString
        guard ns.length > 0 else { return }
        var lineRange = ns.lineRange(for: selectedRange())

        // If this is the last line with no trailing newline, also remove the newline that
        // precedes it so we don't leave a dangling blank line above.
        if NSMaxRange(lineRange) == ns.length, lineRange.location > 0 {
            let prevUnit = ns.character(at: lineRange.location - 1)
            let breakLen: Int
            if prevUnit == 0x0A, lineRange.location >= 2, ns.character(at: lineRange.location - 2) == 0x0D {
                breakLen = 2
            } else if prevUnit == 0x0A || prevUnit == 0x0D || prevUnit == 0x0085 || prevUnit == 0x2028 || prevUnit == 0x2029 {
                breakLen = 1
            } else {
                breakLen = 0
            }
            if breakLen > 0 {
                lineRange = NSRange(location: lineRange.location - breakLen, length: lineRange.length + breakLen)
            }
        }

        guard shouldChangeText(in: lineRange, replacementString: "") else { return }
        textStorage?.replaceCharacters(in: lineRange, with: "")
        didChangeText()
        let caret = min(lineRange.location, (string as NSString).length)
        setSelectedRange(NSRange(location: caret, length: 0))
        scrollRangeToVisible(selectedRange())
    }

    // MARK: - Typing helpers

    private var updatingMarkedText = false

    var isComposingText: Bool { updatingMarkedText || hasMarkedText() }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let wasUpdating = updatingMarkedText
        updatingMarkedText = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        updatingMarkedText = wasUpdating
        finishMarkedTextIfNeeded()
    }

    override func unmarkText() {
        let hadMarkedText = hasMarkedText()
        let wasUpdating = updatingMarkedText
        updatingMarkedText = true
        super.unmarkText()
        updatingMarkedText = wasUpdating
        if hadMarkedText { finishMarkedTextIfNeeded() }
    }

    private func finishMarkedTextIfNeeded() {
        guard !isComposingText else { return }
        if let coordinator = delegate as? SyntaxHighlightCoordinator {
            coordinator.scheduleHighlightIfNeeded()
            coordinator.sanitiseTypingAttributes(in: self)
        }
        onCompositionCommitted?()
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        if isComposingText {
            let wasUpdating = updatingMarkedText
            updatingMarkedText = true
            super.insertText(insertString, replacementRange: replacementRange)
            updatingMarkedText = wasUpdating
            finishMarkedTextIfNeeded()
            return
        }
        (delegate as? SyntaxHighlightCoordinator)?.sanitiseTypingAttributes(in: self)
        guard let s = insertString as? String else {
            super.insertText(insertString, replacementRange: replacementRange)
            return
        }

        // Auto-indent on newline (list-aware)
        if s == "\n" {
            let ns = (string as NSString)
            let sel = selectedRange()
            let lineRange = ns.lineRange(for: NSRange(location: sel.location, length: 0))
            let currentLine = ns.substring(with: NSRange(
                location: lineRange.location,
                length: max(0, sel.location - lineRange.location)
            ))

            if listsAllowed, let match = ListHelper.parseLine(currentLine), ListHelper.isKindEnabled(match.kind) {
                if ListHelper.isEmptyItem(currentLine, match: match) {
                    // Empty list item — remove prefix, exit list mode
                    let prefixRange = NSRange(location: lineRange.location, length: currentLine.utf16.count)
                    if shouldChangeText(in: prefixRange, replacementString: "") {
                        textStorage?.replaceCharacters(in: prefixRange, with: "")
                        didChangeText()
                        setSelectedRange(NSRange(location: lineRange.location, length: 0))
                    }
                } else {
                    // Continue list with next prefix
                    let next = ListHelper.nextPrefix(for: match)
                    super.insertText("\n" + next, replacementRange: replacementRange)
                }
                return
            }

            let indent = currentLine.prefix { $0 == " " || $0 == "\t" }
            super.insertText("\n" + indent, replacementRange: replacementRange)
            return
        }

        // Tab key — indent selection or indent list line
        if s == "\t" {
            let sel = selectedRange()
            if sel.length > 0 {
                indentSelectedLines()
                return
            }
            // On a list line, indent the whole line instead of inserting a tab
            let ns = string as NSString
            let (lineRange, contentsRange) = Self.lineBounds(at: sel.location, in: ns)
            let cleanLine = ns.substring(with: contentsRange)
            if listsAllowed, let listMatch = ListHelper.parseLine(cleanLine), ListHelper.isKindEnabled(listMatch.kind) {
                let indent = SettingsStore.shared.indentString
                if case .ordered(let n) = listMatch.kind, n != 1 {
                    // Indent and reset number to 1 (new sub-list)
                    let numStr = "\(n)"
                    let prefixLen = listMatch.indent.utf16.count + numStr.utf16.count
                    let replaceRange = NSRange(location: lineRange.location, length: prefixLen)
                    let replacement = listMatch.indent + indent + "1"
                    if shouldChangeText(in: replaceRange, replacementString: replacement) {
                        textStorage?.replaceCharacters(in: replaceRange, with: replacement)
                        didChangeText()
                        setSelectedRange(NSRange(location: sel.location + replacement.utf16.count - prefixLen, length: 0))
                    }
                } else {
                    let insertRange = NSRange(location: lineRange.location, length: 0)
                    if shouldChangeText(in: insertRange, replacementString: indent) {
                        textStorage?.replaceCharacters(in: insertRange, with: indent)
                        didChangeText()
                        setSelectedRange(NSRange(location: sel.location + indent.utf16.count, length: 0))
                    }
                }
                return
            }
            let store = SettingsStore.shared
            if store.indentUsingSpaces {
                let spaces = String(repeating: " ", count: store.tabWidth)
                super.insertText(spaces, replacementRange: replacementRange)
            } else {
                super.insertText("\t", replacementRange: replacementRange)
            }
            return
        }

        super.insertText(insertString, replacementRange: replacementRange)
    }

    override func deleteBackward(_ sender: Any?) {
        let sel = selectedRange()
        guard sel.length == 0, sel.location > 0 else {
            super.deleteBackward(sender)
            return
        }

        let ns = string as NSString
        let (lineRange, contentsRange) = Self.lineBounds(at: sel.location, in: ns)
        let columnOffset = sel.location - lineRange.location

        // Check if cursor is at content start of a list item — remove the prefix
        let cleanLine = ns.substring(with: contentsRange)
        if listsAllowed, let match = ListHelper.parseLine(cleanLine), ListHelper.isKindEnabled(match.kind), columnOffset == match.contentStart {
            let prefixRange = NSRange(location: lineRange.location, length: match.contentStart)
            if shouldChangeText(in: prefixRange, replacementString: match.indent) {
                textStorage?.replaceCharacters(in: prefixRange, with: match.indent)
                didChangeText()
                setSelectedRange(NSRange(location: lineRange.location + match.indent.utf16.count, length: 0))
            }
            return
        }

        let store = SettingsStore.shared
        guard store.indentUsingSpaces else {
            super.deleteBackward(sender)
            return
        }

        let textBeforeCursor = ns.substring(with: NSRange(location: lineRange.location, length: columnOffset))

        // Only act if everything before cursor on this line is spaces
        guard !textBeforeCursor.isEmpty, textBeforeCursor.allSatisfy({ $0 == " " }) else {
            super.deleteBackward(sender)
            return
        }

        let width = store.tabWidth
        let toDelete = ((columnOffset - 1) % width) + 1
        let deleteRange = NSRange(location: sel.location - toDelete, length: toDelete)
        if shouldChangeText(in: deleteRange, replacementString: "") {
            textStorage?.replaceCharacters(in: deleteRange, with: "")
            didChangeText()
            setSelectedRange(NSRange(location: deleteRange.location, length: 0))
        }
    }

    // MARK: - Block indent / unindent

    override func insertBacktab(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length > 0 {
            unindentSelectedLines()
        } else {
            unindentCurrentLine()
        }
    }

    private func indentSelectedLines() {
        let indent = SettingsStore.shared.indentString
        let ns = string as NSString
        let sel = selectedRange()
        let lineRange = ns.lineRange(for: sel)
        let (newText, _) = Self.transformLines(in: lineRange, of: ns) { line in
            indent + line
        }

        if shouldChangeText(in: lineRange, replacementString: newText) {
            textStorage?.replaceCharacters(in: lineRange, with: newText)
            didChangeText()
            setSelectedRange(NSRange(location: lineRange.location, length: newText.utf16.count))
        }
    }

    private func unindentCurrentLine() {
        let store = SettingsStore.shared
        let width = store.tabWidth
        let ns = string as NSString
        let sel = selectedRange()
        let (lineRange, contentsRange) = Self.lineBounds(at: sel.location, in: ns)
        let line = ns.substring(with: contentsRange)

        let toRemove: Int
        if line.hasPrefix("\t") {
            toRemove = 1
        } else {
            let spaces = line.prefix { $0 == " " }
            toRemove = min(spaces.utf16.count, width)
        }
        guard toRemove > 0 else { return }

        let removeRange = NSRange(location: lineRange.location, length: toRemove)
        if shouldChangeText(in: removeRange, replacementString: "") {
            textStorage?.replaceCharacters(in: removeRange, with: "")
            didChangeText()
            setSelectedRange(NSRange(location: max(lineRange.location, sel.location - toRemove), length: 0))
        }
    }

    private func unindentSelectedLines() {
        let store = SettingsStore.shared
        let width = store.tabWidth
        let ns = string as NSString
        let sel = selectedRange()
        let lineRange = ns.lineRange(for: sel)
        let (newText, _) = Self.transformLines(in: lineRange, of: ns) { line in
            if line.hasPrefix("\t") {
                return String(line.dropFirst())
            }
            let spaces = line.prefix { $0 == " " }
            let toRemove = min(spaces.count, width)
            return String(line.dropFirst(toRemove))
        }

        if shouldChangeText(in: lineRange, replacementString: newText) {
            textStorage?.replaceCharacters(in: lineRange, with: newText)
            didChangeText()
            setSelectedRange(NSRange(location: lineRange.location, length: newText.utf16.count))
        }
    }

    // MARK: - Fn+Up / Fn+Down: move cursor, not just scroll

    override func scrollPageDown(_ sender: Any?) {
        guard let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView
        let pageHeight = clip.bounds.height
        let newY = min(clip.bounds.origin.y + pageHeight, frame.height - pageHeight)
        clip.scroll(to: NSPoint(x: 0, y: max(0, newY)))
        scrollView.reflectScrolledClipView(clip)
        let cursorY = clip.bounds.origin.y + textContainerOrigin.y
        setSelectedRange(NSRange(location: characterIndexForInsertion(at: NSPoint(x: textContainerOrigin.x, y: cursorY)), length: 0))
    }

    override func scrollPageUp(_ sender: Any?) {
        guard let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView
        let pageHeight = clip.bounds.height
        let newY = max(clip.bounds.origin.y - pageHeight, 0)
        clip.scroll(to: NSPoint(x: 0, y: newY))
        scrollView.reflectScrolledClipView(clip)
        let cursorY = clip.bounds.origin.y + textContainerOrigin.y
        setSelectedRange(NSRange(location: characterIndexForInsertion(at: NSPoint(x: textContainerOrigin.x, y: cursorY)), length: 0))
    }

    // MARK: - Key commands

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers ?? ""

        // Cmd+D — duplicate line
        if mods == .command, key == "d" {
            duplicateLine()
            return
        }

        // Cmd+Return — toggle checkbox
        if mods == .command, event.keyCode == 36, listsAllowed, SettingsStore.shared.checklistsEnabled {
            toggleCheckbox()
            return
        }

        // Cmd+Shift+L — toggle checklist
        if mods == [.command, .shift], key.lowercased() == "l", listsAllowed, SettingsStore.shared.checklistsEnabled {
            toggleChecklist()
            return
        }

        // Cmd+Option+Up — move line up
        if mods == [.command, .option], event.keyCode == 126 {
            moveLine(.up)
            return
        }

        // Cmd+Option+Down — move line down
        if mods == [.command, .option], event.keyCode == 125 {
            moveLine(.down)
            return
        }

        super.keyDown(with: event)
    }

    // MARK: - List helpers

    private func handleLinkClick(event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        let charIndex = characterIndexForInsertion(at: point)
        guard let storage = textStorage, charIndex < storage.length else { return false }

        guard let urlString = storage.attribute(SyntaxHighlightCoordinator.linkURLKey, at: charIndex, effectiveRange: nil) as? String,
              let url = URL(string: urlString) else { return false }

        NSWorkspace.shared.open(url)
        return true
    }

    private func handleCheckboxClick(event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        let charIndex = characterIndexForInsertion(at: point)
        let ns = string as NSString
        guard charIndex < ns.length else { return false }

        let (_, contentsRange) = Self.lineBounds(at: charIndex, in: ns)
        let cleanLine = ns.substring(with: contentsRange)

        guard let match = ListHelper.parseLine(cleanLine),
              match.kind == .unchecked || match.kind == .checked else { return false }

        // Check if click is in the 3-ASCII-unit bracket region "[ ]" or "[x]"
        let bracketRange = NSRange(location: contentsRange.location + match.contentStart - 4, length: 3)
        guard NSLocationInRange(charIndex, bracketRange) else { return false }

        let replacement = match.kind == .unchecked ? "[x]" : "[ ]"
        if shouldChangeText(in: bracketRange, replacementString: replacement) {
            textStorage?.replaceCharacters(in: bracketRange, with: replacement)
            didChangeText()
        }
        return true
    }

    private func toggleCheckbox() {
        let ns = string as NSString
        let sel = selectedRange()
        let (_, contentsRange) = Self.lineBounds(at: sel.location, in: ns)
        let cleanLine = ns.substring(with: contentsRange)

        guard let match = ListHelper.parseLine(cleanLine),
              match.kind == .unchecked || match.kind == .checked else { return }

        let bracketRange = NSRange(location: contentsRange.location + match.contentStart - 4, length: 3)
        let replacement = match.kind == .unchecked ? "[x]" : "[ ]"
        if shouldChangeText(in: bracketRange, replacementString: replacement) {
            textStorage?.replaceCharacters(in: bracketRange, with: replacement)
            didChangeText()
            let safeLoc = min(sel.location, (string as NSString).length)
            setSelectedRange(NSRange(location: safeLoc, length: 0))
        }
    }

    func toggleChecklist() {
        guard listsAllowed, SettingsStore.shared.checklistsEnabled else { return }
        let ns = string as NSString
        let sel = selectedRange()
        let lineRange = ns.lineRange(for: sel)
        let (newText, trailingSeparatorLength) = Self.transformLines(in: lineRange, of: ns) { line in
            ListHelper.toggleChecklist(line: line)
        }

        if shouldChangeText(in: lineRange, replacementString: newText) {
            textStorage?.replaceCharacters(in: lineRange, with: newText)
            didChangeText()
            setSelectedRange(NSRange(
                location: lineRange.location,
                length: max(0, newText.utf16.count - trailingSeparatorLength)
            ))
        }
    }

    func moveLine(_ direction: MoveDirection) {
        guard let storage = textStorage else { return }
        let text = storage.mutableString
        let sel = selectedRange()
        let lineRange = text.lineRange(for: NSRange(location: sel.location, length: 0))
        guard let edit = ListHelper.lineMove(in: text, lineRange: lineRange, direction: direction),
              shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }

        storage.replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        let offset = min(sel.location - lineRange.location, edit.selection.length)
        setSelectedRange(NSRange(location: edit.selection.location + offset, length: 0))
    }

    // MARK: - Duplicate line (Cmd+D)

    private func duplicateLine() {
        let ns = string as NSString
        let sel = selectedRange()
        var lineStart = 0
        var lineEnd = 0
        var contentsEnd = 0
        ns.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: sel)
        let lineRange = NSRange(location: lineStart, length: lineEnd - lineStart)
        let lineText = ns.substring(with: lineRange)

        let insertAt = NSMaxRange(lineRange)
        let insertion: String
        if contentsEnd < lineEnd {
            insertion = lineText
        } else {
            let usesCRLF = lineStart >= 2
                && ns.character(at: lineStart - 2) == 0x0D
                && ns.character(at: lineStart - 1) == 0x0A
            insertion = (usesCRLF ? "\r\n" : "\n") + lineText
        }

        let insertRange = NSRange(location: insertAt, length: 0)
        if shouldChangeText(in: insertRange, replacementString: insertion) {
            textStorage?.replaceCharacters(in: insertRange, with: insertion)
            didChangeText()
            let newCursorPos = sel.location + insertion.utf16.count
            setSelectedRange(NSRange(location: newCursorPos, length: sel.length))
        }
    }
}
