import AppKit
import SwiftUI
import XCTest
@testable import NotepadCore

/// WCAG contrast for opaque sRGB colours, calculated independently of EditorTheme.
func contrastRatio(_ foreground: NSColor, against background: NSColor) throws -> CGFloat {
    func luminance(_ colour: NSColor) throws -> CGFloat {
        let rgb = try XCTUnwrap(colour.usingColorSpace(.sRGB))
        let components = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
        let linear = components.map { value in
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }

    let fg = try luminance(foreground)
    let bg = try luminance(background)
    return (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
}

final class NotepadRedesignAndPerformanceTests: XCTestCase {
    func testMigratedSessionPrunesNestedClipboardPanesAndPreservesOriginalFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let legacy = root.appendingPathComponent("Itsypad", isDirectory: true)
        let target = root.appendingPathComponent("Notepad", isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let noteID = UUID()
        let originalSession = Data("""
        {
          "tabs": [{
            "id": "\(noteID.uuidString)", "name": "A scratch note", "content": "Keep this 🌊",
            "language": "plain", "languageLocked": false, "cursorPosition": 4
          }],
          "selectedTabID": "\(noteID.uuidString)",
          "layout": {"split": {"_0": {
            "orientation": "horizontal", "dividerPosition": 0.4,
            "first": {"pane": {"_0": {"tabIDs": [], "hasClipboard": true}}},
            "second": {"split": {"_0": {
              "orientation": "vertical", "dividerPosition": 0.6,
              "first": {"pane": {"_0": {"tabIDs": ["\(noteID.uuidString)"], "selectedTabID": "\(noteID.uuidString)"}}},
              "second": {"pane": {"_0": {"tabIDs": [], "hasClipboard": true}}}
            }}}
          }}}
        }
        """.utf8)
        let originalURL = legacy.appendingPathComponent("session.json")
        let legacyClipboard = legacy.appendingPathComponent("clipboard.json")
        let clipboardData = Data("legacy clipboard".utf8)
        try originalSession.write(to: originalURL)
        try clipboardData.write(to: legacyClipboard)

        let isolatedURL = root.appendingPathComponent("test-session.json")
        let isolated = TabStore(sessionURL: isolatedURL)
        XCTAssertFalse(isolated.tabs.contains { $0.id == noteID })
        isolated.saveSession()
        XCTAssertTrue(fm.fileExists(atPath: isolatedURL.path))
        XCTAssertFalse(fm.fileExists(atPath: target.path))

        let domain = "com.wienkers.notepad.regression.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        LegacyMigration.migrateIfNeeded(fileManager: fm, legacySupportDir: legacy,
                                        targetSupportDir: target, sourceDefaults: nil,
                                        targetDefaults: defaults)

        let copiedURL = target.appendingPathComponent("session.json")
        XCTAssertEqual(try Data(contentsOf: copiedURL), originalSession)
        let restored = TabStore(sessionURL: copiedURL)
        let pane = LayoutNode.pane(PaneNodeData(tabIDs: [noteID], selectedTabID: noteID))
        XCTAssertEqual(restored.savedLayout, pane)
        XCTAssertEqual(restored.selectedTab?.id, noteID)
        XCTAssertEqual(restored.selectedTab?.content, "Keep this 🌊")
        XCTAssertEqual(restored.selectedTab?.cursorPosition, 4)
        restored.saveSession()
        XCTAssertEqual(TabStore(sessionURL: copiedURL).savedLayout, pane)
        XCTAssertEqual(try Data(contentsOf: originalURL), originalSession)
        XCTAssertEqual(try Data(contentsOf: legacyClipboard), clipboardData)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target.path), ["session.json"])
    }

    @MainActor
    func testIncrementalPlainTextEditsMatchFreshFormatting() throws {
        let document = """
        first 🔧 plain
        - [ ] check 🚀 https://example.com/path
        ==start 😺
        mid😀dle
        end==
        trailer
        """
        let state = editor(document)
        let view = state.textView
        let storage = try XCTUnwrap(view.textStorage)
        let settings = SettingsStore.shared
        assertSameFormatting(state)

        try replace("first", with: "first note", in: state)
        try replace("🔧", with: "🌊", in: state)
        try replace("[ ]", with: "[x]", in: state)
        if settings.checklistsEnabled {
            let text = storage.string
            let item = try XCTUnwrap(text.range(of: "check 🚀"))
            let location = NSRange(item, in: text).location
            XCTAssertEqual(storage.attribute(.strikethroughStyle, at: location, effectiveRange: nil) as? Int,
                           NSUnderlineStyle.single.rawValue)
        }
        try replace("https://", with: "http://", in: state)
        if settings.clickableLinks {
            let url = "http://example.com/path"
            let text = storage.string
            let link = try XCTUnwrap(text.range(of: url))
            let location = NSRange(link, in: text).location
            let linkValue = storage.attribute(SyntaxHighlightCoordinator.linkURLKey, at: location, effectiveRange: nil)
            XCTAssertEqual(linkValue as? String, url)
        }
        try replace("😀", with: "\n😀", in: state)
        try replace("😀", with: "", in: state)
        let highlighted = (storage.string as NSString).range(of: "dle")
        XCTAssertNotNil(storage.attribute(.backgroundColor, at: highlighted.location, effectiveRange: nil))

        try replace("mid\ndle", with: "middle", in: state)
        try replace("end==", with: "end", in: state)
        let cleared = (storage.string as NSString).range(of: "middle")
        XCTAssertNil(storage.attribute(.backgroundColor, at: cleared.location, effectiveRange: nil))
        try replace("[x]", with: "[ ]", in: state)
    }

    @MainActor
    func testMoveLineOnlyReplacesAdjacentLinesAndMatchesFreshFormatting() throws {
        let text = "keep this\n- [x] 🌊 finished\n==🚀== https://example.com\nkeep that"
        let state = editor(text)
        let view = state.textView
        let storage = try XCTUnwrap(view.textStorage)
        let ns = text as NSString
        let moved = ns.range(of: "- [x] 🌊 finished\n")
        let neighbour = ns.range(of: "==🚀== https://example.com\n")
        let expectedEdit = NSUnionRange(moved, neighbour)
        let caretOffset = ("- [x] 🌊" as NSString).length
        view.setSelectedRange(NSRange(location: moved.location + caretOffset, length: 0))

        let characterEdit = expectation(description: "Adjacent lines replaced")
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
        ) { notification in
            guard let edited = notification.object as? NSTextStorage,
                  edited.editedMask.contains(.editedCharacters) else { return }
            XCTAssertEqual(edited.editedRange, expectedEdit)
            characterEdit.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        view.moveLine(.down)
        wait(for: [characterEdit], timeout: 0.1)
        XCTAssertEqual(view.string, "keep this\n==🚀== https://example.com\n- [x] 🌊 finished\nkeep that")
        XCTAssertEqual(view.selectedRange(),
                       NSRange(location: moved.location + neighbour.length + caretOffset, length: 0))
        assertSameFormatting(state)
    }

    @MainActor
    private func editor(_ text: String) -> EditorState {
        EditorStateFactory.create(for: TabData(content: text, language: "plain"))
    }

    @MainActor
    private func replace(_ old: String, with replacement: String, in state: EditorState,
                         file: StaticString = #filePath, line: UInt = #line) throws {
        let view = state.textView
        let storage = try XCTUnwrap(view.textStorage, file: file, line: line)
        let before = storage.string
        let swiftRange = try XCTUnwrap(before.range(of: old), file: file, line: line)
        let range = NSRange(swiftRange, in: before)
        guard view.shouldChangeText(in: range, replacementString: replacement) else {
            XCTFail("Editor rejected edit to '\(old)'", file: file, line: line)
            return
        }
        storage.replaceCharacters(in: range, with: replacement)
        view.didChangeText()
        XCTAssertEqual(view.string, before.replacingCharacters(in: swiftRange, with: replacement),
                       file: file, line: line)
        assertSameFormatting(state, file: file, line: line)
    }

    @MainActor
    private func assertSameFormatting(_ state: EditorState, file: StaticString = #filePath, line: UInt = #line) {
        let view = state.textView
        let fresh = editor(view.string)
        let expected = fresh.textView.attributedString()
        XCTAssertTrue(view.attributedString().isEqual(to: expected),
                      "Incremental attributes differ from fresh formatting in '\(view.string)'",
                      file: file, line: line)
    }

    @MainActor
    func testGutterDrawsFiveDigitsAtLineFiftyThousand() throws {
        let gutter = LineNumberGutterView()
        gutter.bgColor = .white
        gutter.lineColor = .black
        let number = "50000" as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: gutter.lineFont, .foregroundColor: NSColor.black]
        let numberSize = number.size(withAttributes: attributes)
        let width = LineNumberGutterView.calculateWidth(lineCount: 50_000, font: gutter.lineFont)
        XCTAssertGreaterThan(width, LineNumberGutterView.calculateWidth(lineCount: 9_999, font: gutter.lineFont))
        XCTAssertGreaterThanOrEqual(width, numberSize.width + LineNumberGutterView.rightPadding)

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 64))
        gutter.frame = NSRect(x: 0, y: 0, width: ceil(width), height: root.bounds.height)
        let scroll = NSScrollView(frame: NSRect(x: gutter.frame.maxX, y: 0, width: 240, height: root.bounds.height))
        root.addSubview(gutter)
        root.addSubview(scroll)
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 64))
        let prefix = String(repeating: "x\n", count: 49_999)
        view.string = prefix + "tail 🌊"
        view.font = gutter.textFont
        view.textContainerInset = NSSize(width: 4, height: 4)
        scroll.documentView = view
        gutter.attach(to: scroll, textView: view)
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        layout.ensureLayout(for: container)
        view.setFrameSize(NSSize(width: 240, height: ceil(layout.usedRect(for: container).height) + 8))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: view.frame.height - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)

        let location = prefix.utf16.count
        XCTAssertEqual(LineNumberGutterView.lineNumber(atCharacterLocation: location, in: view.string as NSString),
                       50_000)
        let glyph = layout.glyphIndexForCharacter(at: location)
        let lastLine = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let origin = gutter.convert(view.textContainerOrigin, from: view)
        let numberY = origin.y + lastLine.minY + gutter.textFont.ascender - gutter.lineFont.ascender
        let row = NSRect(x: 0, y: floor(numberY), width: gutter.bounds.width, height: ceil(numberSize.height) + 1)
        XCTAssertTrue(gutter.bounds.contains(row), "Expected the final row to be on screen")
        let numberOrigin = NSPoint(x: gutter.bounds.width - numberSize.width - LineNumberGutterView.rightPadding, y: numberY)
        let actual = try renderGutterRow(row) { gutter.draw(gutter.bounds) }
        let expected = try renderGutterRow(row) {
            NSColor.white.setFill()
            row.fill()
            number.draw(at: numberOrigin, withAttributes: attributes)
        }
        XCTAssertTrue(expected.contains { $0 < 128 }, "Reference row must contain visible digits")
        XCTAssertTrue(actual == expected, "Expected the gutter to paint 50000 at the final line")
    }

    private func renderGutterRow(_ row: NSRect, draw: () -> Void) throws -> Data {
        let bitmap = try XCTUnwrap(CGContext(
            data: nil, width: Int(row.width), height: Int(row.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        bitmap.translateBy(x: 0, y: row.maxY)
        bitmap.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
        draw()
        let pixels = try XCTUnwrap(bitmap.data)
        return Data(bytes: pixels, count: bitmap.height * bitmap.bytesPerRow)
    }

    func testSearchMinified200KBLineMeetsLatencyAndUTF16Bounds() throws {
        let prefix = String(repeating: "a", count: 4_092) + "🌊"
        let needle = "nEeDlE"
        let segment = prefix + needle
        let matchCount = 48
        let body = String(repeating: segment, count: matchCount)
        let text = body + String(repeating: "z", count: 200_000 - body.utf8.count)
        let input = [GlobalSearch.Source(id: UUID(), name: "Minified", content: text)]

        let results = GlobalSearch.run(query: "needle", in: input)
        let matches = try XCTUnwrap(results.first?.matches)
        XCTAssertEqual(matches.count, matchCount)
        let longestSnippet = try XCTUnwrap(matches.map { $0.snippet.utf16.count }.max())
        XCTAssertLessThanOrEqual(longestSnippet, GlobalSearch.snippetMaxLength + 2, "The snippet budget is snippetMaxLength plus optional leading/trailing ellipses")
        for (index, match) in matches.enumerated() {
            let location = index * segment.utf16.count + prefix.utf16.count
            XCTAssertEqual(match.range, NSRange(location: location, length: needle.utf16.count))
            XCTAssertEqual(match.lineNumber, 1)
            let snippet = match.snippet as NSString
            guard match.highlightRange.location != NSNotFound,
                  NSMaxRange(match.highlightRange) <= snippet.length else {
                XCTFail("Search highlight lies outside its snippet")
                continue
            }
            XCTAssertEqual(snippet.substring(with: match.highlightRange), needle)
        }

        let clock = ContinuousClock()
        let times = (0..<5).map { _ in
            clock.measure { _ = GlobalSearch.run(query: "needle", in: input) }
        }.sorted()
        XCTAssertLessThan(times[2], .milliseconds(50), "Median search time for the 200 KB line")
    }

    func testBundledSyntaxPalettesMeetContrastFloorInBothAppearances() throws {
        XCTAssertEqual(try contrastRatio(.white, against: .black), 21, accuracy: 0.001)
        XCTAssertEqual(try contrastRatio(.white, against: .white), 1, accuracy: 0.001)

        for definition in SyntaxThemeRegistry.themes {
            for name in [definition.darkResource, definition.lightResource] {
                let palette = try XCTUnwrap(HighlightJS.palette(named: name), name)
                XCTAssertGreaterThanOrEqual(try contrastRatio(palette.foreground, against: palette.background), 4.5, name)
                let baseGutter = palette.foreground.blended(withFraction: 0.45, of: palette.background) ?? palette.foreground
                let gutterColor = EditorTheme.contrasting(baseGutter, against: palette.background)
                XCTAssertGreaterThanOrEqual(try contrastRatio(gutterColor, against: palette.background), 4.5,
                                            "\(name), gutter")
                for (token, attributes) in palette.attributes {
                    guard let foreground = attributes[.foregroundColor] as? NSColor else { continue }
                    XCTAssertGreaterThanOrEqual(try contrastRatio(foreground, against: palette.background), 4.5,
                                                "\(name), \(token)")
                }
            }
        }
    }

    @MainActor
    func testMenuBarGlyphLoadsWithRetinaRepresentation() throws {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        let image = try XCTUnwrap(bundle.image(forResource: "menuBar"))
        XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
        XCTAssertTrue(image.representations.contains { $0.pixelsWide == 36 && $0.pixelsHigh == 36 })
    }

    @MainActor
    func testEmojiAndCRLFListIndentAndGutterOperationsPreserveUTF16AndLineEndings() throws {
        let initial = "- [ ] 🌊🚀 wave\r\n  second 😀 line\r\nthird 😺"
        let state = editor(initial)
        let view = state.textView
        let gutter = state.gutterView
        gutter.attach(to: state.scrollView, textView: view)
        XCTAssertEqual(gutter.lineCount, 3)

        // Toggle checkbox via Cmd+Return on a CRLF + multi-emoji line
        view.setSelectedRange(NSRange(location: 8, length: 0))
        let cmdReturn = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        view.keyDown(with: cmdReturn)
        XCTAssertEqual(view.string, "- [x] 🌊🚀 wave\r\n  second 😀 line\r\nthird 😺")
        XCTAssertEqual(gutter.lineCount, 3)

        // Select across CRLF + emoji lines and indent + unindent preserving CRLF and UTF-16 selection
        let fullLen = (view.string as NSString).length
        view.setSelectedRange(NSRange(location: 0, length: fullLen))
        view.insertText("\t", replacementRange: view.selectedRange())
        let indent = SettingsStore.shared.indentString
        let expectedIndented = "\(indent)- [x] 🌊🚀 wave\r\n\(indent)  second 😀 line\r\n\(indent)third 😺"
        XCTAssertEqual(view.string, expectedIndented)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: (expectedIndented as NSString).length))

        view.insertBacktab(nil)
        XCTAssertEqual(view.string, "- [x] 🌊🚀 wave\r\n  second 😀 line\r\nthird 😺")

        // Toggle checklist across CRLF + emoji lines
        view.setSelectedRange(NSRange(location: 0, length: (view.string as NSString).length))
        view.toggleChecklist()
        XCTAssertEqual(view.string, "🌊🚀 wave\r\n  - [ ] second 😀 line\r\n- [ ] third 😺")
        XCTAssertEqual(TabStats.compute(content: view.string).lines, 3)

        // Surrogate-adjacent edit before emoji updates gutter lineStarts accurately
        let ns = view.string as NSString
        let emojiLoc = ns.range(of: "🌊").location
        view.textStorage?.replaceCharacters(in: NSRange(location: emojiLoc, length: 0), with: "lead\n")
        view.didChangeText()
        XCTAssertEqual(gutter.lineCount, 4)
    }

    @MainActor
    func testFailedFileSaveVetoesTabCloseAndPreservesDirtySession() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let sessionURL = root.appendingPathComponent("session.json")
        let store = TabStore(sessionURL: sessionURL)
        let missingDirFile = root
            .appendingPathComponent("deleted-folder", isDirectory: true)
            .appendingPathComponent("note.txt")
        let tabID = try XCTUnwrap(store.tabs.first?.id)
        store.tabs[0].fileURL = missingDirFile
        store.tabs[0].name = "note.txt"
        store.updateContent(id: tabID, content: "unsaved important data")
        XCTAssertTrue(store.tabs[0].isDirty)

        let coordinator = EditorCoordinator(tabStore: store)
        XCTAssertFalse(coordinator.confirmCloseTab(store.tabs[0]))
        coordinator.closeCurrentTab()

        XCTAssertEqual(store.tabs.count, 1)
        XCTAssertEqual(store.tabs[0].id, tabID)
        XCTAssertEqual(store.tabs[0].content, "unsaved important data")
        XCTAssertTrue(store.tabs[0].isDirty)
    }

    @MainActor
    func testRestoredFileBackedTabsProtectExternalDiskEditsAndRefreshCleanFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let dirtyFile = root.appendingPathComponent("dirty.txt")
        let cleanFile = root.appendingPathComponent("clean.txt")
        try "v1".write(to: dirtyFile, atomically: true, encoding: .utf8)
        try "clean-v1".write(to: cleanFile, atomically: true, encoding: .utf8)

        let dirtyID = UUID()
        let cleanID = UUID()
        let sessionURL = root.appendingPathComponent("session.json")
        let initialSession = SessionData(
            tabs: [
                TabData(id: dirtyID, name: "dirty.txt", content: "stale-dirty-buffer", language: "plain",
                        fileURL: dirtyFile, languageLocked: true, isDirty: true),
                TabData(id: cleanID, name: "clean.txt", content: "clean-v1", language: "plain",
                        fileURL: cleanFile, languageLocked: true, isDirty: false),
            ],
            selectedTabID: dirtyID,
            layout: nil
        )
        try JSONEncoder().encode(initialSession).write(to: sessionURL)

        // Simulate external modifications while Notepad was closed
        try "external-disk-v2".write(to: dirtyFile, atomically: true, encoding: .utf8)
        try "clean-external-v2".write(to: cleanFile, atomically: true, encoding: .utf8)

        let restored = TabStore(sessionURL: sessionURL)
        // Automatic saveAll() on focus/timer before reconciliation MUST NOT clobber external-disk-v2
        restored.saveAll()
        XCTAssertEqual(try String(contentsOf: dirtyFile, encoding: .utf8), "external-disk-v2")

        var detectedConflicts: [RestoredFileConflict] = []
        restored.reconcileRestoredFilesSynchronously(
            onCleanReload: nil,
            onDirtyConflict: { detectedConflicts.append($0) }
        )

        // Clean tab auto-reloaded external disk update; dirty tab surfaced conflict and remains protected
        XCTAssertEqual(restored.tabs.first { $0.id == cleanID }?.content, "clean-external-v2")
        XCTAssertEqual(detectedConflicts.count, 1)
        XCTAssertEqual(detectedConflicts.first?.tabID, dirtyID)
        XCTAssertEqual(detectedConflicts.first?.diskContent, "external-disk-v2")

        restored.saveAll()
        XCTAssertEqual(try String(contentsOf: dirtyFile, encoding: .utf8), "external-disk-v2")
    }

    @MainActor
    func testThreePaneSplitCollapseMountsBothSurvivingEditorsAndClosingLastTabStaysSynced() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let store = TabStore(sessionURL: root.appendingPathComponent("session.json"))
        let coordinator = EditorCoordinator(tabStore: store)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: BonsplitRootView(coordinator: coordinator))
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 520)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        // Split right, then split the right pane down -> 3 panes
        coordinator.splitRight()
        coordinator.splitDown()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(coordinator.controller.allPaneIds.count, 3)

        // Focus the left pane and close its only tab to collapse the outer split
        let leftPane = try XCTUnwrap(coordinator.controller.allPaneIds.first {
            coordinator.controller.isLeadingEdgePane($0)
        })
        coordinator.controller.focusPane(leftPane)
        coordinator.closeCurrentTab()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()

        XCTAssertEqual(coordinator.controller.allPaneIds.count, 2)
        for tabID in coordinator.controller.allTabIds {
            let editor = try XCTUnwrap(coordinator.editorState(for: tabID)?.textView)
            XCTAssertTrue(editor.window === window, "Surviving split editor must remain mounted in the window")
            XCTAssertFalse(editor.isHiddenOrHasHiddenAncestor, "Surviving split editor must be visible")
        }

        // Close remaining tabs down to the last one, then close the last one: controller and store stay synced
        coordinator.closeCurrentTab()
        XCTAssertEqual(coordinator.controller.allTabIds.count, 1)
        let beforeLastStoreID = store.selectedTabID
        coordinator.closeCurrentTab()
        XCTAssertEqual(coordinator.controller.allTabIds.count, 1)
        XCTAssertEqual(store.tabs.count, 1)
        XCTAssertNotEqual(store.selectedTabID, beforeLastStoreID)
    }

    func testLegacyTripleTapShortcutsNormaliseAcrossAllModifiers() {
        XCTAssertEqual(LegacyMigration.normaliseLegacyShortcut("⌥⌥⌥ L"), "⌥⌥ L")
        XCTAssertEqual(LegacyMigration.normaliseLegacyShortcut("⌃⌃⌃ R"), "⌃⌃ R")
        XCTAssertEqual(LegacyMigration.normaliseLegacyShortcut("⇧⇧⇧ L"), "⇧⇧ L")
        XCTAssertEqual(LegacyMigration.normaliseLegacyShortcut("⌘⌘⌘ R"), "⌘⌘ R")
        XCTAssertEqual(LegacyMigration.normaliseLegacyShortcut("⌃⌥Space"), "⌃⌥Space")
    }
}
