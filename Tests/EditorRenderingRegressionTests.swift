import AppKit
import XCTest
@testable import NotepadCore

final class EditorRenderingRegressionTests: XCTestCase {
    private let selection = NSRange(location: NSNotFound, length: 0)

    @MainActor
    func testMarkdownHeadingKeepsSectionColourAtEveryKeystroke() throws {
        try assertHeadingTyping(language: "markdown")
    }

    @MainActor
    func testInsertingHeadingMarkerMidLinePreservesCaret() throws {
        let section = try token("hljs-section")
        for language in ["plain", "markdown"] {
            let state = editor("# test", language: language)
            let view = state.textView
            let storage = try XCTUnwrap(view.textStorage)
            view.setSelectedRange(NSRange(location: 1, length: 0))
            view.insertText("#", replacementRange: selection)
            XCTAssertEqual(view.string, "## test")
            XCTAssertEqual(view.selectedRange(), NSRange(location: 2, length: 0))
            Self.assertForeground(section, in: storage)
        }
    }

    @MainActor
    func testEditingFiveThousandHeadingsReconcilesWithinTypingBudget() throws {
        let state = editor(String(repeating: "# heading\n", count: 5_000) + "```python\nreturnx\n```",
                           language: "markdown")
        let view = state.textView
        let storage = try XCTUnwrap(view.textStorage)
        awaitAttributeReconciliation(in: storage)
        let keyword = try token("hljs-keyword")
        let returnOffset = storage.mutableString.range(of: "returnx").location
        view.setSelectedRange(NSRange(location: returnOffset + 6, length: 1))

        let reconciled = expectation(description: "Large Markdown edit reconciled asynchronously")
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
        ) { notification in
            guard let storage = notification.object as? NSTextStorage,
                  storage.editedMask == .editedAttributes,
                  storage.attribute(.foregroundColor, at: returnOffset, effectiveRange: nil) as? NSColor == keyword
            else { return }
            reconciled.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let start = ProcessInfo.processInfo.systemUptime
        view.deleteBackward(nil)
        wait(for: [reconciled], timeout: 1)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThan(elapsed, 0.25, "Edit and reconciliation took \(elapsed) seconds")
        Self.assertForeground(try token("hljs-section"), in: storage,
                              range: NSRange(location: 4_999 * 10, length: 9))
    }

    @MainActor
    func testScratchHeadingKeepsSectionColourThroughMarkdownDetection() throws {
        let state = try assertHeadingTyping(language: "plain")
        let storage = try XCTUnwrap(state.textView.textStorage)
        let section = try token("hljs-section")
        let heading = NSRange(location: 0, length: 6)
        state.highlightCoordinator.language = "markdown"
        Self.assertForeground(section, in: storage, range: heading)
        awaitAttributeReconciliation(in: storage)
        Self.assertForeground(section, in: storage, range: heading)
    }

    @MainActor
    func testForcePlainTextLeavesHeadingUncoloured() throws {
        let state = editor(languageLocked: true)
        let storage = try XCTUnwrap(state.textView.textStorage)
        for character in "# test" {
            state.textView.insertText(String(character), replacementRange: selection)
            Self.assertForeground(state.highlightCoordinator.theme.foreground, in: storage)
        }

        state.highlightCoordinator.languageLocked = false
        Self.assertForeground(try token("hljs-section"), in: storage)
        state.highlightCoordinator.languageLocked = true
        Self.assertForeground(state.highlightCoordinator.theme.foreground, in: storage)
    }

    @MainActor
    func testHeadingInvalidationAndProseAttributeCleanupAreSynchronous() throws {
        let settings = SettingsStore.shared
        let oldChecklists = settings.checklistsEnabled
        let oldLinks = settings.clickableLinks
        settings.checklistsEnabled = true
        settings.clickableLinks = true
        defer {
            settings.checklistsEnabled = oldChecklists
            settings.clickableLinks = oldLinks
        }

        for language in ["plain", "markdown"] {
            let state = editor("# test\n- [x] task\nhttps://example.com", language: language)
            let storage = try XCTUnwrap(state.textView.textStorage)
            let theme = state.highlightCoordinator.theme
            let override = NSAttributedString.Key("NotepadForegroundOverride")
            let initialTask = storage.mutableString.range(of: "task")
            XCTAssertEqual(attribute(.strikethroughStyle, at: initialTask.location, in: storage) as? Int,
                           NSUnderlineStyle.single.rawValue)
            XCTAssertEqual(attribute(override, at: initialTask.location, in: storage) as? NSColor,
                           theme.checkedTextColor)
            let initialLink = storage.mutableString.range(of: "https://")
            XCTAssertEqual(attribute(SyntaxHighlightCoordinator.linkURLKey, at: initialLink.location, in: storage)
                           as? String, "https://example.com")

            replace("#", with: "", in: state)
            Self.assertForeground(theme.foreground, in: storage, range: storage.mutableString.range(of: " test"))

            replace("[x]", with: "[ ]", in: state)
            let task = storage.mutableString.range(of: "task")
            for key in [.strikethroughStyle, .strikethroughColor, override] as [NSAttributedString.Key] {
                XCTAssertNil(attribute(key, at: task.location, in: storage))
            }
            Self.assertForeground(theme.foreground, in: storage, range: task)

            replace("https", with: "ht ps", in: state)
            let brokenLink = storage.mutableString.range(of: "ht ps://example.com")
            let linkDecoration: [NSAttributedString.Key] = [
                SyntaxHighlightCoordinator.linkURLKey, .underlineStyle, .underlineColor, .backgroundColor
            ]
            for key in linkDecoration {
                for index in brokenLink.location..<NSMaxRange(brokenLink) {
                    XCTAssertNil(attribute(key, at: index, in: storage))
                }
                XCTAssertNil(state.textView.typingAttributes[key])
            }
        }

        let scratch = editor("#")
        let storage = try XCTUnwrap(scratch.textView.textStorage)
        scratch.textView.setSelectedRange(NSRange(location: 1, length: 0))
        scratch.textView.insertText("hashtag", replacementRange: selection)
        Self.assertForeground(scratch.highlightCoordinator.theme.foreground, in: storage)
    }

    @MainActor
    func testCodeInsertionKeepsThePreviousTokenColourUntilReconciliation() throws {
        let state = editor("return 1", language: "python")
        let storage = try XCTUnwrap(state.textView.textStorage)
        let theme = state.highlightCoordinator.theme
        let keyword = try token("hljs-keyword")
        awaitAttributeReconciliation(in: storage)
        Self.assertForeground(keyword, in: storage, range: NSRange(location: 0, length: 6))

        state.textView.setSelectedRange(NSRange(location: 1, length: 0))
        state.textView.insertText("x", replacementRange: selection)
        let word = storage.mutableString.range(of: "rxeturn")
        Self.assertForeground(keyword, in: storage, range: word)
        awaitAttributeReconciliation(in: storage)
        Self.assertForeground(theme.foreground, in: storage, range: word)
    }

    @MainActor
    func testFencedHeadingUsesTheEmbeddedLanguageCommentColour() throws {
        let section = try token("hljs-section")
        let comment = try token("hljs-comment")
        for marker in ["```", "~~~"] {
            let state = editor("\(marker)python\n# comment\n\(marker)\n# heading", language: "markdown")
            let storage = try XCTUnwrap(state.textView.textStorage)
            let commentRange = storage.mutableString.range(of: "# comment")
            let headingRange = storage.mutableString.range(of: "# heading")
            Self.assertForeground(state.highlightCoordinator.theme.foreground, in: storage, range: commentRange)
            Self.assertForeground(section, in: storage, range: headingRange)

            awaitAttributeReconciliation(in: storage)
            Self.assertForeground(comment, in: storage, range: commentRange)
            Self.assertForeground(section, in: storage, range: headingRange)
        }
    }

    @MainActor
    func testEditingFenceDelimitersReclassifiesDownstreamHeadingsAndProse() throws {
        let settings = SettingsStore.shared
        let oldChecklists = settings.checklistsEnabled
        let oldLinks = settings.clickableLinks
        settings.checklistsEnabled = true
        settings.clickableLinks = true
        defer {
            settings.checklistsEnabled = oldChecklists
            settings.clickableLinks = oldLinks
        }

        let section = try token("hljs-section")
        for language in ["plain", "markdown"] {
            for (fence, otherFence) in [("```", "~~~"), ("~~~", "```")] {
                let state = editor("open\r\n\r\n# first\r\n- [x] task https://example.com ==inside==\r\nclose\r\n# last",
                                   language: language)
                let storage = try XCTUnwrap(state.textView.textStorage)
                let plain = state.highlightCoordinator.theme.foreground

                func assertHeadings(first: NSColor, last: NSColor) {
                    Self.assertForeground(first, in: storage, range: storage.mutableString.range(of: "# first"))
                    Self.assertForeground(last, in: storage, range: storage.mutableString.range(of: "# last"))
                }

                func assertProse(decorated: Bool) {
                    for (text, key) in [
                        ("task", NSAttributedString.Key.strikethroughStyle),
                        ("https://", .underlineStyle),
                        ("https://", SyntaxHighlightCoordinator.linkURLKey),
                        ("==inside==", .backgroundColor)
                    ] {
                        let offset = storage.mutableString.range(of: text).location
                        XCTAssertEqual(attribute(key, at: offset, in: storage) != nil, decorated, text)
                    }
                }

                assertHeadings(first: section, last: section)
                assertProse(decorated: true)
                replace("open", with: "\(fence)python", in: state)
                assertHeadings(first: plain, last: plain)
                assertProse(decorated: language == "plain")

                replace("close", with: fence, in: state)
                assertHeadings(first: plain, last: section)
                assertProse(decorated: language == "plain")

                // Shift cached fence boundaries through an edit in their interior.
                replace("# first", with: "# first and more", in: state)
                assertHeadings(first: plain, last: section)
                replace("\r\n\(fence)\r\n", with: "\r\n\(otherFence)\r\n", in: state)
                assertHeadings(first: plain, last: plain)
                assertProse(decorated: language == "plain")

                replace("\(fence)python\r\n", with: "", in: state)
                assertHeadings(first: section, last: plain)
                assertProse(decorated: true)
                replace("\(otherFence)\r\n", with: "", in: state)
                assertHeadings(first: section, last: section)
            }
        }
    }

    @MainActor
    func testMarkedTextDefersStylingAndFlushesOnCommitOrUnmark() throws {
        for commitViaInsert in [true, false] {
            let state = editor("# \n> quoted", language: "markdown")
            let view = state.textView
            let storage = try XCTUnwrap(view.textStorage)
            view.setSelectedRange(NSRange(location: 2, length: 0))
            view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: selection)
            XCTAssertTrue(view.hasMarkedText())
            XCTAssertEqual(view.markedRange(), NSRange(location: 2, length: 2))
            let duringComposition = NSAttributedString(attributedString: storage)

            let priorFont = try XCTUnwrap(view.font)
            let updatedFont = NSFont.monospacedSystemFont(ofSize: priorFont.pointSize + 3, weight: .regular)
            state.highlightCoordinator.font = updatedFont
            XCTAssertEqual(view.font, priorFont)
            XCTAssertTrue(storage.isEqual(to: duringComposition))
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertTrue(storage.isEqual(to: duringComposition))
            XCTAssertTrue(view.hasMarkedText())

            if commitViaInsert {
                view.insertText("仮名", replacementRange: selection)
                XCTAssertEqual(view.string, "# 仮名\n> quoted")
            } else {
                view.unmarkText()
                XCTAssertEqual(view.string, "# かな\n> quoted")
            }
            XCTAssertFalse(view.hasMarkedText())
            XCTAssertEqual(view.font, updatedFont)
            XCTAssertEqual(view.typingAttributes[.font] as? NSFont, updatedFont)
            let heading = NSRange(location: 0, length: 4)
            Self.assertForeground(try token("hljs-section"), in: storage, range: heading)
            XCTAssertEqual(attribute(.font, at: 0, in: storage) as? NSFont, updatedFont)
            for index in 0..<storage.length {
                XCTAssertNil(attribute(.underlineStyle, at: index, in: storage))
                XCTAssertEqual((attribute(.font, at: index, in: storage) as? NSFont)?.pointSize, updatedFont.pointSize)
            }
            awaitAttributeReconciliation(in: storage)
            Self.assertForeground(try token("hljs-section"), in: storage, range: heading)
        }
    }

    @MainActor
    func testDuplicatingMarkerLineClearsInheritedBackgroundOutsideMarkers() throws {
        let state = editor("==a==")
        let view = state.textView
        let storage = try XCTUnwrap(view.textStorage)
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
            context: nil, characters: "d", charactersIgnoringModifiers: "d", isARepeat: false, keyCode: 2
        ))
        view.keyDown(with: event)
        XCTAssertEqual(view.string, "==a==\n==a==")
        let marker = state.highlightCoordinator.theme.highlightMarkerBackground
        XCTAssertEqual(attribute(.backgroundColor, at: 2, in: storage) as? NSColor, marker)
        XCTAssertEqual(attribute(.backgroundColor, at: 8, in: storage) as? NSColor, marker)
        XCTAssertNil(attribute(.backgroundColor, at: 5, in: storage))

        view.setSelectedRange(NSRange(location: storage.length, length: 0))
        view.insertText("\n", replacementRange: selection)
        view.insertText("x", replacementRange: selection)
        XCTAssertEqual(view.string, "==a==\n==a==\nx")
        for index in [5, 11, 12] {
            XCTAssertNil(attribute(.backgroundColor, at: index, in: storage))
        }

        // Force an inherited run outside the cached ranges before changing language.
        storage.addAttribute(.backgroundColor, value: marker, range: NSRange(location: 11, length: 2))
        state.highlightCoordinator.language = "swift"
        for index in 0..<storage.length {
            XCTAssertNil(attribute(.backgroundColor, at: index, in: storage))
        }
    }

    @MainActor
    func testExtensionlessPlainFileNotifiesOnLockOnlyDetection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes")
        try "Here are some simple notes about the weather today.\n".write(to: file, atomically: true, encoding: .utf8)
        let store = TabStore(sessionURL: directory.appendingPathComponent("session.json"))
        store.openFile(url: file)
        let pending = try XCTUnwrap(store.selectedTab)
        XCTAssertEqual(pending.language, "plain")
        XCTAssertFalse(pending.languageLocked)

        let detected = expectation(description: "Lock-only language detection")
        store.onLanguageDetected = { [weak store] id, language in
            XCTAssertEqual(id, pending.id)
            XCTAssertEqual(language, "plain")
            XCTAssertEqual(store?.selectedTab?.languageLocked, true)
            XCTAssertEqual(store?.selectedTab?.needsLanguageDetection, false)
            detected.fulfill()
        }
        wait(for: [detected], timeout: 2)
    }

    @MainActor
    func testCurrentLineBandFollowsGlyphsAndTrailingEmptyLine() throws {
        let state = editor("one\ntwo\nthree\n")
        try withFocusedEditor(state) { window in
            let view = state.textView
            let layout = try XCTUnwrap(view.layoutManager)
            XCTAssertTrue(view.isFlipped)
            XCTAssertNotNil(view.layer)
            var previousY: CGFloat = -.infinity
            for location in [0, 4, 8, 14] {
                view.setSelectedRange(NSRange(location: location, length: 0))
                let band = try XCTUnwrap(view.currentLineHighlightRect())
                let fragment: NSRect
                if location == 14 {
                    fragment = layout.extraLineFragmentRect
                    XCTAssertGreaterThan(fragment.height, 0)
                } else {
                    fragment = try lineFragments(in: view, at: location)[0]
                }
                XCTAssertGreaterThan(band.minY, previousY)
                XCTAssertEqual(band.minY, fragment.minY + view.textContainerOrigin.y, accuracy: 0.01)
                previousY = band.minY
            }

            XCTAssertTrue(window.makeFirstResponder(nil))
            XCTAssertNil(view.currentLineHighlightRect())
            XCTAssertTrue(window.makeFirstResponder(view))
            SettingsStore.shared.highlightCurrentLine = false
            XCTAssertNil(view.currentLineHighlightRect())
        }
    }

    @MainActor
    func testCurrentLineBandKeepsMarkerPixelsAndClearsForSelection() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let state = editor("==a==\nsecond line")
            let view = state.textView
            let clip = state.scrollView.contentView
            clip.drawsBackground = true
            clip.backgroundColor = appearance == .aqua ? .white : .black

            try withFocusedEditor(state, size: NSSize(width: 240, height: 100)) { window in
                window.appearance = NSAppearance(named: appearance)
                view.setSelectedRange(NSRange(location: 0, length: 0))
                let band = try XCTUnwrap(view.currentLineHighlightRect())
                let layout = try XCTUnwrap(view.layoutManager)
                let container = try XCTUnwrap(view.textContainer)
                let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: 0, length: 5),
                                               actualCharacterRange: nil)
                let marker = layout.boundingRect(forGlyphRange: glyphs, in: container)
                    .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
                let bounds = clip.bounds
                let highlighted = try bitmap(of: clip, in: bounds)
                let background = NSPoint(x: bounds.maxX - 25, y: band.midY)
                let bandPixel = try pixel(in: highlighted, at: background, in: bounds)
                XCTAssertEqual(bandPixel.redComponent, bandPixel.greenComponent, accuracy: 0.01)
                XCTAssertEqual(bandPixel.redComponent, bandPixel.blueComponent, accuracy: 0.01)

                // Sample above the glyphs, within the text background run.
                let marked = try pixel(in: highlighted, at: NSPoint(x: marker.midX, y: marker.minY + 1), in: bounds)
                XCTAssertGreaterThan(marked.redComponent - marked.blueComponent, 0.1)

                view.setSelectedRange(NSRange(location: 1, length: 2))
                XCTAssertNil(view.currentLineHighlightRect())
                let selected = try bitmap(of: clip, in: bounds)
                let plainPixel = try pixel(in: selected, at: background, in: bounds)
                XCTAssertNotEqual(bandPixel, plainPixel)

                view.setSelectedRange(NSRange(location: 0, length: 8))
                XCTAssertNil(view.currentLineHighlightRect())
                let secondLine = try XCTUnwrap(lineFragments(in: view, at: 6).first)
                let selectedBackground = NSPoint(x: background.x, y: secondLine.midY + view.textContainerOrigin.y)

                view.setSelectedRange(NSRange(location: 6, length: 0))
                XCTAssertNotNil(view.currentLineHighlightRect())
                let collapsed = try bitmap(of: clip, in: bounds)
                XCTAssertEqual(try pixel(in: collapsed, at: background, in: bounds), plainPixel)
                XCTAssertEqual(try pixel(in: collapsed, at: selectedBackground, in: bounds), bandPixel)
            }
        }
    }

    @MainActor
    func testEmptyDocumentAndWrappedLineUseNativeFragmentGeometry() throws {
        let settings = SettingsStore.shared
        let oldWrap = settings.wordWrap
        settings.wordWrap = true
        defer { settings.wordWrap = oldWrap }

        let state = editor()
        try withFocusedEditor(state, size: NSSize(width: 180, height: 200)) { _ in
            let view = state.textView
            let empty = try XCTUnwrap(view.currentLineHighlightRect())
            XCTAssertEqual(empty.minY, view.textContainerOrigin.y, accuracy: 0.01)
            XCTAssertGreaterThan(empty.height, 0)

            view.insertText(String(repeating: "wrapped text ", count: 25), replacementRange: selection)
            let fragments = try lineFragments(in: view, at: 0)
            XCTAssertGreaterThan(fragments.count, 1)
            let union = fragments.reduce(NSRect.null) { $0.union($1) }
            let band = try XCTUnwrap(view.currentLineHighlightRect())
            XCTAssertEqual(band.minY, union.minY + view.textContainerOrigin.y, accuracy: 0.01)
            XCTAssertEqual(band.height, union.height, accuracy: 0.01)
            XCTAssertGreaterThanOrEqual(band.width, view.visibleRect.width)
        }
    }

    @MainActor
    func testScrolledLineBandDrawsBehindGlyphsAndClearsThePreviousLine() throws {
        let state = editor(String(repeating: "████\n", count: 80))
        let view = state.textView
        let clip = state.scrollView.contentView
        clip.drawsBackground = true
        clip.backgroundColor = .white
        try withFocusedEditor(state, size: NSSize(width: 220, height: 140)) { _ in
            let layout = try XCTUnwrap(view.layoutManager)
            let container = try XCTUnwrap(view.textContainer)
            layout.ensureLayout(for: container)
            let caret = 40 * 5
            view.setSelectedRange(NSRange(location: caret, length: 0))
            let band = try XCTUnwrap(view.currentLineHighlightRect())
            let fragment = try XCTUnwrap(lineFragments(in: view, at: caret).first)
            clip.scroll(to: NSPoint(x: 0, y: band.minY - 30))
            state.scrollView.reflectScrolledClipView(clip)

            let scrolled = try XCTUnwrap(view.currentLineHighlightRect())
            XCTAssertGreaterThan(clip.bounds.minY, 0)
            XCTAssertEqual(scrolled.minY, fragment.minY + view.textContainerOrigin.y, accuracy: 0.01)

            let bounds = clip.bounds
            let highlight = try bitmap(of: clip, in: bounds)
            view.setSelectedRange(NSRange(location: caret + 5, length: 0))
            let moved = try bitmap(of: clip, in: bounds)
            let background = NSPoint(x: bounds.maxX - 20, y: scrolled.midY)
            XCTAssertNotEqual(try pixel(in: highlight, at: background, in: bounds),
                              try pixel(in: moved, at: background, in: bounds))

            let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: caret, length: 4),
                                           actualCharacterRange: nil)
            let glyphRect = layout.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
            let glyph = NSPoint(x: glyphRect.midX - glyphRect.width / 8, y: glyphRect.midY)
            let untinted = try pixel(in: moved, at: glyph, in: bounds)
            XCTAssertNotEqual(untinted, try pixel(in: moved, at: background, in: bounds))
            XCTAssertEqual(try pixel(in: highlight, at: glyph, in: bounds), untinted)
        }
    }

    @MainActor
    @discardableResult
    private func assertHeadingTyping(language: String) throws -> EditorState {
        // The quote provides a syntax run the asynchronous pass can update
        // even when the synchronous pass has already settled the heading.
        let state = editor("\n> quoted", language: language)
        state.textView.setSelectedRange(NSRange(location: 0, length: 0))
        let storage = try XCTUnwrap(state.textView.textStorage)
        let section = try token("hljs-section")
        XCTAssertNotEqual(section, state.highlightCoordinator.theme.foreground)

        for (index, character) in "# test".enumerated() {
            let heading = NSRange(location: 0, length: index + 1)
            let characterEdit = expectation(description: "Heading colour during character edit")
            let observer = NotificationCenter.default.addObserver(
                forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
            ) { notification in
                guard let storage = notification.object as? NSTextStorage,
                      storage.editedMask.contains(.editedCharacters) else { return }
                Self.assertForeground(section, in: storage, range: heading)
                characterEdit.fulfill()
            }
            state.textView.insertText(String(character), replacementRange: selection)
            NotificationCenter.default.removeObserver(observer)
            wait(for: [characterEdit], timeout: 0.1)
            Self.assertForeground(section, in: storage, range: heading)
            if language == "markdown" {
                awaitAttributeReconciliation(in: storage)
                Self.assertForeground(section, in: storage, range: heading)
            }
        }
        XCTAssertEqual(storage.string, "# test\n> quoted")
        return state
    }

    @MainActor
    private func editor(_ text: String = "", language: String = "plain", languageLocked: Bool = false) -> EditorState {
        let state = EditorStateFactory.create(for: TabData(content: text, language: language, languageLocked: languageLocked))
        state.textView.isContinuousSpellCheckingEnabled = false
        state.textView.isGrammarCheckingEnabled = false
        return state
    }

    @MainActor
    private func token(_ name: String) throws -> NSColor {
        let settings = SettingsStore.shared
        let isDark = EditorTheme.current(for: settings.appearanceOverride).isDark
        let resource = SyntaxThemeRegistry.cssResource(for: settings.syntaxTheme, isDark: isDark)
        return try XCTUnwrap(HighlightJS.palette(named: resource)?.attributes[name]?[.foregroundColor] as? NSColor)
    }

    @MainActor
    private func replace(_ original: String, with replacement: String, in state: EditorState) {
        let view = state.textView
        guard let storage = view.textStorage else { return XCTFail("Missing text storage") }
        let range = storage.mutableString.range(of: original)
        guard range.location != NSNotFound, view.shouldChangeText(in: range, replacementString: replacement) else {
            return XCTFail("Unable to replace \(original)")
        }
        storage.replaceCharacters(in: range, with: replacement)
        view.didChangeText()
    }

    private static func assertForeground(_ color: NSColor, in storage: NSTextStorage, range: NSRange? = nil,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let range = range ?? NSRange(location: 0, length: storage.length)
        guard range.location != NSNotFound, range.length > 0 else {
            return XCTFail("Expected nonempty text", file: file, line: line)
        }
        for index in range.location..<NSMaxRange(range) {
            XCTAssertEqual(storage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor, color,
                           "Foreground at UTF-16 offset \(index) in \(storage.string.debugDescription)",
                           file: file, line: line)
        }
    }

    private func attribute(_ key: NSAttributedString.Key, at index: Int, in storage: NSTextStorage) -> Any? {
        storage.attribute(key, at: index, effectiveRange: nil)
    }

    @MainActor
    private func awaitAttributeReconciliation(in storage: NSTextStorage) {
        let completed = expectation(description: "Asynchronous syntax reconciliation")
        completed.assertForOverFulfill = false
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
        ) { notification in
            guard let storage = notification.object as? NSTextStorage,
                  storage.editedMask == .editedAttributes else { return }
            completed.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        wait(for: [completed], timeout: 3)
    }

    // A key window exercises AppKit responder changes without taking focus from the desktop.
    private final class TestWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @MainActor
    private func withFocusedEditor(_ state: EditorState, size: NSSize = NSSize(width: 500, height: 300),
                                   _ body: (NSWindow) throws -> Void) throws {
        let old = SettingsStore.shared.highlightCurrentLine
        SettingsStore.shared.highlightCurrentLine = true
        defer { SettingsStore.shared.highlightCurrentLine = old }

        let window = TestWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                                backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = state.textView
        state.scrollView.wantsLayer = true
        state.scrollView.contentView.wantsLayer = true
        view.wantsLayer = true
        window.contentView = state.scrollView
        state.scrollView.setFrameSize(size)
        state.scrollView.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(view))
        try body(window)
    }

    @MainActor
    private func lineFragments(in view: EditorTextView, at location: Int) throws -> [NSRect] {
        let layout = try XCTUnwrap(view.layoutManager)
        let line = (view.string as NSString).lineRange(for: NSRange(location: location, length: 0))
        layout.ensureLayout(forCharacterRange: line)
        let glyphs = layout.glyphRange(forCharacterRange: line, actualCharacterRange: nil)
        var fragments: [NSRect] = []
        layout.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, _, _ in fragments.append(rect) }
        return fragments
    }

    @MainActor
    private func bitmap(of view: NSView, in rect: NSRect) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: bitmap)
        return bitmap
    }

    private func pixel(in bitmap: NSBitmapImageRep, at point: NSPoint, in bounds: NSRect) throws -> NSColor {
        let x = Int((point.x - bounds.minX) * CGFloat(bitmap.pixelsWide) / bounds.width)
        let y = Int((point.y - bounds.minY) * CGFloat(bitmap.pixelsHigh) / bounds.height)
        return try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
    }
}
