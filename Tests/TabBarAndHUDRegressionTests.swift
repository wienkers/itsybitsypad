import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Bonsplit
@testable import NotepadCore

final class TabBarAndHUDRegressionTests: XCTestCase {
    @MainActor
    func testMovesStayWithinRegularTabsInTheFocusedPane() throws {
        var configuration = BonsplitConfiguration.default
        configuration.allowTabReordering = false
        configuration.newTabPosition = .end
        let controller = BonsplitController(configuration: configuration)
        for tab in controller.allTabIds {
            XCTAssertTrue(controller.closeTab(tab))
        }
        let pane = try XCTUnwrap(controller.focusedPaneId)
        let a = try XCTUnwrap(controller.createTab(title: "A", inPane: pane))
        let b = try XCTUnwrap(controller.createTab(title: "B", inPane: pane))
        let c = try XCTUnwrap(controller.createTab(title: "C", inPane: pane))
        let neighbour = try XCTUnwrap(controller.splitPane(pane, orientation: .horizontal))
        let d = try XCTUnwrap(controller.createTab(title: "D", inPane: neighbour))
        let e = try XCTUnwrap(controller.createTab(title: "E", inPane: neighbour))
        controller.selectTab(e)
        controller.selectTab(a)

        func assertOrder(_ ids: [TabID], line: UInt = #line) {
            XCTAssertEqual(controller.tabs(inPane: pane).map(\.id), ids, line: line)
            XCTAssertEqual(controller.selectedTab(inPane: pane)?.id, a, line: line)
            XCTAssertEqual(controller.focusedPaneId, pane, line: line)
            XCTAssertEqual(controller.tabs(inPane: neighbour).map(\.id), [d, e], line: line)
            XCTAssertEqual(controller.selectedTab(inPane: neighbour)?.id, e, line: line)
        }

        XCTAssertTrue(controller.moveSelectedTabRight())
        assertOrder([b, a, c])
        XCTAssertTrue(controller.moveSelectedTabRight())
        assertOrder([b, c, a])
        XCTAssertFalse(controller.moveSelectedTabRight())
        assertOrder([b, c, a])
        XCTAssertTrue(controller.moveSelectedTabLeft())
        assertOrder([b, a, c])
        XCTAssertTrue(controller.moveSelectedTabLeft())
        assertOrder([a, b, c])
        XCTAssertFalse(controller.moveSelectedTabLeft())
        assertOrder([a, b, c])

        let pinned = try XCTUnwrap(controller.createTab(title: "Pinned", isPinned: true, inPane: pane))
        controller.selectTab(a)
        XCTAssertTrue(controller.moveSelectedTab(by: 2))
        XCTAssertFalse(controller.moveSelectedTabRight())
        assertOrder([b, c, a, pinned])
        controller.selectTab(pinned)
        XCTAssertFalse(controller.moveSelectedTabLeft())
        XCTAssertFalse(controller.moveSelectedTabRight())
        XCTAssertEqual(controller.tabs(inPane: pane).map(\.id), [b, c, a, pinned])
        XCTAssertEqual(controller.selectedTab(inPane: pane)?.id, pinned)
    }

    @MainActor
    func testClosingABackgroundPanePreservesFocusInAnotherBranch() throws {
        let controller = BonsplitController()
        let left = try XCTUnwrap(controller.focusedPaneId)
        let topRight = try XCTUnwrap(controller.splitPane(left, orientation: .horizontal))
        let bottomRight = try XCTUnwrap(controller.splitPane(topRight, orientation: .vertical))
        controller.focusPane(bottomRight)

        XCTAssertTrue(controller.closePane(left))
        XCTAssertEqual(controller.focusedPaneId, bottomRight)
        XCTAssertTrue(controller.closePane(bottomRight))
        XCTAssertEqual(controller.focusedPaneId, topRight)
    }

    @MainActor
    func testReorderedLayoutIsSavedWithoutChangingSelection() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionURL = directory.appendingPathComponent("session.json")
        let store = TabStore(sessionURL: sessionURL)
        let a = TabData(name: "A")
        let b = TabData(name: "B")
        let c = TabData(name: "C")
        store.tabs = [a, b, c]
        store.selectedTabID = a.id
        let coordinator = EditorCoordinator(tabStore: store)
        let pane = try XCTUnwrap(coordinator.controller.focusedPaneId)
        let selected = try XCTUnwrap(coordinator.controller.selectedTab(inPane: pane))

        func assertRestoredOrder(_ expected: [TabData], line: UInt = #line) throws {
            XCTAssertEqual(coordinator.controller.selectedTab(inPane: pane)?.id, selected.id, line: line)
            store.saveSession()
            let restoredStore = TabStore(sessionURL: sessionURL)
            let restoredCoordinator = EditorCoordinator(tabStore: restoredStore)
            let controller = restoredCoordinator.controller
            let restoredPane = try XCTUnwrap(controller.focusedPaneId)
            XCTAssertEqual(controller.tabs(inPane: restoredPane).map(\.title), expected.map(\.name), line: line)
            XCTAssertEqual(restoredStore.selectedTabID, a.id, line: line)
            XCTAssertEqual(controller.selectedTab(inPane: restoredPane)?.title, a.name, line: line)
            XCTAssertEqual(
                restoredStore.savedLayout,
                .pane(PaneNodeData(tabIDs: expected.map(\.id), selectedTabID: a.id)),
                line: line
            )
        }

        coordinator.moveTabRight()
        coordinator.moveTabRight()
        try assertRestoredOrder([b, c, a])
        coordinator.moveTabLeft()
        try assertRestoredOrder([b, a, c])
    }

    @MainActor
    func testSelectingAfterReorderPersistsTheNewSelectionAndOrder() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionURL = directory.appendingPathComponent("session.json")
        let store = TabStore(sessionURL: sessionURL)
        let a = TabData(name: "A")
        let b = TabData(name: "B")
        let c = TabData(name: "C")
        store.tabs = [a, b, c]
        store.selectedTabID = a.id
        let coordinator = EditorCoordinator(tabStore: store)

        coordinator.moveTabRight()
        coordinator.selectTab(atIndex: 2)
        store.saveSession()

        let restoredStore = TabStore(sessionURL: sessionURL)
        let restoredController = EditorCoordinator(tabStore: restoredStore).controller
        let restoredPane = try XCTUnwrap(restoredController.focusedPaneId)
        XCTAssertEqual(restoredController.tabs(inPane: restoredPane).map(\.title), ["B", "A", "C"])
        XCTAssertEqual(restoredController.selectedTab(inPane: restoredPane)?.title, "C")
        XCTAssertEqual(restoredStore.selectedTabID, c.id)
        XCTAssertEqual(restoredStore.savedLayout, .pane(PaneNodeData(tabIDs: [b.id, a.id, c.id], selectedTabID: c.id)))
    }

    @MainActor
    func testTabConfigurationAndContextMenuCloseSaveTheTargetTab() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TabStore(sessionURL: directory.appendingPathComponent("session.json"))
        let fileURL = directory.appendingPathComponent("note.txt")
        try "on disk".write(to: fileURL, atomically: true, encoding: .utf8)
        let scratch = TabData(name: "Scratch")
        let file = TabData(
            name: fileURL.lastPathComponent,
            content: "unsaved",
            fileURL: fileURL,
            isDirty: true,
            lastKnownDiskHash: FileSyncHash.sha256("on disk"),
            lastKnownDiskByteCount: "on disk".utf8.count
        )
        store.tabs = [scratch, file]
        store.selectedTabID = scratch.id
        let coordinator = EditorCoordinator(tabStore: store)
        let controller = coordinator.controller
        let configuration = controller.configuration
        XCTAssertFalse(configuration.allowCloseTabs)
        XCTAssertEqual(configuration.appearance.tabMinWidth, 48)
        XCTAssertEqual(configuration.appearance.tabMaxWidth, .infinity)
        XCTAssertEqual(configuration.appearance.tabBarHeight, 34)
        XCTAssertEqual(configuration.appearance.tabSpacing, 4)
        XCTAssertEqual(TabBarMetrics.tabHorizontalPadding, 14)
        XCTAssertEqual(TabBarMetrics.grabWidth, 10)
        XCTAssertEqual(TabBarMetrics.reorderDuration, 0.22)

        let pane = try XCTUnwrap(controller.focusedPaneId)
        let tab = try XCTUnwrap(controller.tabs(inPane: pane).first { $0.title == file.name })
        let menuItems = coordinator.splitTabBar(controller, contextMenuItemsForTab: tab, inPane: pane)
        XCTAssertEqual(menuItems.first { $0.title == "Force plain text" }?.icon, "doc.plaintext")
        let close = try XCTUnwrap(menuItems.first { $0.title == "Close tab" })
        XCTAssertEqual(close.icon, "xmark")
        try XCTUnwrap(close.action)()
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), file.content)
        XCTAssertEqual(store.tabs.map(\.id), [scratch.id])
        XCTAssertEqual(store.selectedTabID, scratch.id)
        XCTAssertEqual(controller.tabs(inPane: pane).map(\.title), [scratch.name])
    }

    @MainActor
    func testClosingDirtyRestoredTabWaitsForDiskReconciliation() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionURL = directory.appendingPathComponent("session.json")
        let fileURL = directory.appendingPathComponent("restored.txt")
        let externalContent = "new external edit"
        try externalContent.write(to: fileURL, atomically: true, encoding: .utf8)
        let dirty = TabData(name: fileURL.lastPathComponent, content: "unsaved", fileURL: fileURL, isDirty: true)
        try JSONEncoder().encode(SessionData(tabs: [dirty], selectedTabID: dirty.id)).write(to: sessionURL)
        let store = TabStore(sessionURL: sessionURL)
        let coordinator = EditorCoordinator(tabStore: store)
        let restored = try XCTUnwrap(store.selectedTab)

        XCTAssertTrue(store.pendingDiskReconciliation.contains(restored.id))
        XCTAssertFalse(coordinator.confirmCloseTab(restored))
        coordinator.closeCurrentTab()
        XCTAssertEqual(store.tabs.map(\.id), [dirty.id])
        XCTAssertEqual(store.selectedTab?.content, dirty.content)
        XCTAssertEqual(store.selectedTab?.isDirty, true)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), externalContent)
    }

    @MainActor
    func testChangingEditorFontPreservesMarkedTextUntilItCommits() throws {
        _ = NSApplication.shared
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = SettingsStore.shared
        let previousSize = settings.editorFontSize
        defer { settings.editorFontSize = previousSize }
        let store = TabStore(sessionURL: directory.appendingPathComponent("session.json"))
        let tab = TabData(name: "A", content: "text", language: "plain", languageLocked: true)
        store.tabs = [tab]
        store.selectedTabID = tab.id
        let coordinator = EditorCoordinator(tabStore: store)
        let view = try XCTUnwrap(coordinator.activeTextView())
        let originalFont = try XCTUnwrap(view.font)
        view.setSelectedRange(NSRange(location: 4, length: 0))
        view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())

        let markedRange = view.markedRange()
        let storage = try XCTUnwrap(view.textStorage)
        let duringComposition = NSAttributedString(attributedString: storage)
        settings.editorFontSize = previousSize > 32 ? previousSize - 3 : previousSize + 3

        XCTAssertEqual(view.font, originalFont)
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.markedRange(), markedRange)
        XCTAssertTrue(storage.isEqual(to: duringComposition))
        view.unmarkText()
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.font, settings.editorFont)
        XCTAssertEqual(view.typingAttributes[.font] as? NSFont, settings.editorFont)
    }

    @MainActor
    func testPillsHugFullTitlesWithoutEllipsesAndReserveSameWidthAcrossStates() {
        _ = NSApplication.shared
        var appearance = BonsplitConfiguration.Appearance.default
        appearance.tabMinWidth = 48
        appearance.tabMaxWidth = .infinity

        func width(_ title: String, isSelected: Bool = false, isDirty: Bool = false) -> CGFloat {
            let view = TabItemView(
                tab: TabItem(title: title, icon: nil, isDirty: isDirty),
                isSelected: isSelected,
                isFocused: true,
                isWindowKey: true,
                appearance: appearance,
                onSelect: {},
                onClose: nil,
                contextMenuItems: { [] }
            )
            return NSHostingView(rootView: view).fittingSize.width
        }

        XCTAssertEqual(width("A"), 48, accuracy: 0.5)
        let regularWidth = width("A medium tab")
        let longTitle = "2026-12-14-long-air-sea-mesoscale-coupling-notes.md"
        let longWidth = width(longTitle)
        let veryLongWidth = width(String(repeating: "W", count: 100))
        XCTAssertGreaterThan(regularWidth, 48)
        XCTAssertGreaterThan(longWidth, 170)
        XCTAssertGreaterThan(veryLongWidth, longWidth)
        XCTAssertEqual(width("A medium tab", isSelected: true), regularWidth, accuracy: 0.5)
        XCTAssertEqual(width("A medium tab", isSelected: true, isDirty: true), regularWidth, accuracy: 0.5)
        XCTAssertEqual(width(longTitle, isSelected: true), longWidth, accuracy: 0.5)
        XCTAssertEqual(width("Line one\nLine two"), width("Line one Line two"), accuracy: 0.5)
    }

    @MainActor
    func testMarkdownExtensionIsHiddenInTabTitlesAcrossOpenRestoreAndSaveAs() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionURL = directory.appendingPathComponent("session.json")
        let mdURL = directory.appendingPathComponent("Daily notes.md")
        let upperMDURL = directory.appendingPathComponent("ARCHIVE.MD")
        let txtURL = directory.appendingPathComponent("plain.txt")
        let saveAsURL = directory.appendingPathComponent("Renamed note.md")
        try "# Daily".write(to: mdURL, atomically: true, encoding: .utf8)
        try "# Archive".write(to: upperMDURL, atomically: true, encoding: .utf8)
        try "plain".write(to: txtURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(TabData.strippingMarkdownExtension(from: "Daily notes.md"), "Daily notes")
        XCTAssertEqual(TabData.strippingMarkdownExtension(from: "ARCHIVE.MD"), "ARCHIVE")
        XCTAssertEqual(TabData.strippingMarkdownExtension(from: "my.notes.md"), "my.notes")
        XCTAssertEqual(TabData.strippingMarkdownExtension(from: ".md"), ".md")
        XCTAssertEqual(TabData.strippingMarkdownExtension(from: "plain.txt"), "plain.txt")

        let store = TabStore(sessionURL: sessionURL)
        store.tabs = []
        let coordinator = EditorCoordinator(tabStore: store)
        coordinator.openFile(url: mdURL)
        coordinator.openFile(url: upperMDURL)
        coordinator.openFile(url: txtURL)

        let pane = try XCTUnwrap(coordinator.controller.focusedPaneId)
        XCTAssertEqual(coordinator.controller.tabs(inPane: pane).map(\.title), ["Daily notes", "ARCHIVE", "plain.txt"])
        XCTAssertEqual(store.tabs.map(\.name), ["Daily notes.md", "ARCHIVE.MD", "plain.txt"])

        // Save As onto a `.md` destination also hides `.md` in the tab title while keeping `tab.name`.
        let txtID = try XCTUnwrap(store.tabs.last?.id)
        XCTAssertTrue(store.saveFileAs(id: txtID, destinationURL: saveAsURL))
        coordinator.syncTabDirtyStates()
        XCTAssertEqual(coordinator.controller.tabs(inPane: pane).map(\.title), ["Daily notes", "ARCHIVE", "Renamed note"])
        XCTAssertEqual(store.tabs.last?.name, "Renamed note.md")

        // Session restore preserves `.md`-free tab titles.
        store.saveSession()
        let restoredStore = TabStore(sessionURL: sessionURL)
        let restoredCoordinator = EditorCoordinator(tabStore: restoredStore)
        let restoredPane = try XCTUnwrap(restoredCoordinator.controller.focusedPaneId)
        XCTAssertEqual(
            restoredCoordinator.controller.tabs(inPane: restoredPane).map(\.title),
            ["Daily notes", "ARCHIVE", "Renamed note"]
        )
    }

    @MainActor
    func testSilverTabTintIsAchromaticAndTheLightRimHasContrastOnWhite() throws {
        var environment = EnvironmentValues()
        let cases: [(ColorScheme, Float)] = [(.light, 0.15), (.dark, 0.19)]
        for (scheme, opacity) in cases {
            environment.colorScheme = scheme
            let tint = TabBarColors.silverActiveTint(for: scheme).resolve(in: environment)
            XCTAssertEqual(tint.red, tint.green)
            XCTAssertEqual(tint.green, tint.blue)
            XCTAssertEqual(tint.opacity, opacity, accuracy: 0.0001)
        }

        let rim = Rectangle().fill(TabBarColors.silverActiveRim(for: .light))
            .frame(width: 8, height: 20)
            .background(.white)
        let image = try XCTUnwrap(ImageRenderer(content: rim).cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let nearTop = try XCTUnwrap(bitmap.colorAt(x: 4, y: 1)?.usingColorSpace(.sRGB))
        environment.colorScheme = .light
        let passive = TabBarColors.silverPassiveRim(for: .light).resolve(in: environment)
        XCTAssertLessThan(nearTop.redComponent, 1 - CGFloat(passive.opacity))
    }

    @MainActor
    func testDirtyTabsRenderNoUnsavedDotAndReducedTransparencyHoverKeepsContrast() throws {
        var environment = EnvironmentValues()
        for scheme: ColorScheme in [.light, .dark] {
            environment.colorScheme = scheme
            let primaryOpacity = Color.primary.resolve(in: environment).opacity

            let dirtyTab = TabItemView(
                tab: TabItem(title: "Note.md", icon: nil, isDirty: true),
                isSelected: true,
                isFocused: true,
                isWindowKey: true,
                appearance: .default,
                onSelect: {},
                onClose: nil,
                contextMenuItems: { [] }
            ).environment(\.colorScheme, scheme)
            let cleanTab = TabItemView(
                tab: TabItem(title: "Note.md", icon: nil, isDirty: false),
                isSelected: true,
                isFocused: true,
                isWindowKey: true,
                appearance: .default,
                onSelect: {},
                onClose: nil,
                contextMenuItems: { [] }
            ).environment(\.colorScheme, scheme)

            let dirtyImage = try XCTUnwrap(ImageRenderer(content: dirtyTab).nsImage?.tiffRepresentation)
            let cleanImage = try XCTUnwrap(ImageRenderer(content: cleanTab).nsImage?.tiffRepresentation)
            XCTAssertEqual(dirtyImage, cleanImage, "Dirty tabs must not render an unsaved indicator dot")

            let hoverFill = TabBarColors.hoverFill(for: scheme, reduceTransparency: false).resolve(in: environment)
            let accessibleFill = TabBarColors.hoverFill(for: scheme, reduceTransparency: true).resolve(in: environment)
            XCTAssertEqual(accessibleFill.opacity, primaryOpacity * (scheme == .dark ? 0.09 : 0.08), accuracy: 0.0001)
            XCTAssertGreaterThan(accessibleFill.opacity, hoverFill.opacity)
        }
    }

    @MainActor
    func testCapsLockDoesNotChangeTheHUDCloseAndReorderShortcuts() throws {
        let app = NSApplication.shared
        let activationPolicy = app.activationPolicy()
        defer { app.setActivationPolicy(activationPolicy) }
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let cases: [(NSEvent.ModifierFlags, String)] = [([], "d"), (.capsLock, "d"), (.capsLock, "D")]
        for (index, (capsLock, closeCharacter)) in cases.enumerated() {
            let store = TabStore(sessionURL: directory.appendingPathComponent("session-\(index).json"))
            let a = TabData(name: "A")
            let b = TabData(name: "B")
            let c = TabData(name: "C")
            store.tabs = [a, b, c]
            store.selectedTabID = a.id
            let coordinator = EditorCoordinator(tabStore: store)
            let delegate = FocusControllableAppDelegate()
            delegate.editorIsKey = true
            let panel = delegate.setupEditorWindow(using: coordinator)
            panel.setFrameAutosaveName("")
            defer { panel.close() }
            let pane = try XCTUnwrap(coordinator.controller.focusedPaneId)

            func key(_ letter: String, flags: NSEvent.ModifierFlags, keyCode: UInt16) throws -> NSEvent {
                try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags.union(capsLock),
                                               timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                               characters: letter, charactersIgnoringModifiers: letter,
                                               isARepeat: false, keyCode: keyCode))
            }

            XCTAssertNil(delegate.handleHUDKeyDown(try key("l", flags: [.command, .option], keyCode: 37)))
            XCTAssertEqual(coordinator.controller.tabs(inPane: pane).map(\.title), ["B", "A", "C"])
            XCTAssertEqual(store.selectedTabID, a.id)
            XCTAssertNil(delegate.handleHUDKeyDown(try key(closeCharacter, flags: .control, keyCode: 2)))
            XCTAssertEqual(coordinator.controller.tabs(inPane: pane).map(\.title), ["B", "C"])
        }
    }

    @MainActor
    func testHostedHUDOnlyConsumesContextClicksInsideTheAccessoryCapsule() throws {
        _ = NSApplication.shared
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TabStore(sessionURL: directory.appendingPathComponent("session.json"))
        let tab = TabData(name: "A")
        store.tabs = [tab]
        store.selectedTabID = tab.id
        let coordinator = EditorCoordinator(tabStore: store)
        let menu = NSMenu()
        coordinator.controller.tabBarContextMenu = { menu }
        let hosting = NSHostingView(rootView: BonsplitRootView(coordinator: coordinator))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.contentView = hosting
        window.center()
        window.orderFrontRegardless()
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()

        func findSurface(in view: NSView) -> AccessoryContextMenuSurface.MenuSurface? {
            if let surface = view as? AccessoryContextMenuSurface.MenuSurface { return surface }
            for subview in view.subviews {
                if let surface = findSurface(in: subview) { return surface }
            }
            return nil
        }

        let surface = try XCTUnwrap(findSurface(in: hosting))
        XCTAssertEqual(surface.bounds.width, 60, accuracy: 0.5)
        XCTAssertEqual(surface.bounds.height, 26, accuracy: 0.5)
        let accessoryCenter = surface.convert(NSPoint(x: surface.bounds.midX, y: surface.bounds.midY), to: nil)
        let tabCenter = hosting.convert(NSPoint(x: TabBarMetrics.grabWidth + 24, y: 0), to: nil).x
        let editorCenter = hosting.convert(NSPoint(x: hosting.bounds.midX, y: hosting.bounds.midY), to: nil)

        func click(at point: NSPoint, windowNumber: Int, type: NSEvent.EventType = .rightMouseDown,
                   modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                            timestamp: 0, windowNumber: windowNumber, context: nil,
                                            eventNumber: 0, clickCount: 1, pressure: 1))
        }

        var shown = 0
        func show(_ received: NSMenu, at point: NSPoint) {
            XCTAssertTrue(received === menu)
            XCTAssertTrue(surface.bounds.contains(point))
            shown += 1
        }

        let accessoryClick = try click(at: accessoryCenter, windowNumber: window.windowNumber)
        XCTAssertNil(surface.handleContextClick(accessoryClick, in: window, present: show))
        let controlClick = try click(at: accessoryCenter, windowNumber: window.windowNumber, type: .leftMouseDown, modifiers: .control)
        XCTAssertNil(surface.handleContextClick(controlClick, in: window, present: show))
        let ordinaryClick = try click(at: accessoryCenter, windowNumber: window.windowNumber, type: .leftMouseDown)
        XCTAssertTrue(surface.handleContextClick(ordinaryClick, in: window, present: show) === ordinaryClick)
        for point in [NSPoint(x: tabCenter, y: accessoryCenter.y), editorCenter] {
            let event = try click(at: point, windowNumber: window.windowNumber)
            XCTAssertTrue(surface.handleContextClick(event, in: window, present: show) === event)
        }

        let unattachedClick = try click(at: .zero, windowNumber: 0)
        XCTAssertNil(unattachedClick.window)
        let screenPoint = window.convertPoint(toScreen: accessoryCenter)
        XCTAssertNil(surface.handleContextClick(unattachedClick, in: nil, mouseLocation: screenPoint,
                                                isFrontmost: { $0 === window && $1 == screenPoint }, present: show))
        XCTAssertTrue(surface.handleContextClick(unattachedClick, in: nil, mouseLocation: screenPoint,
                                                 isFrontmost: { _, _ in false },
                                                 present: show) === unattachedClick)

        let pane = try XCTUnwrap(coordinator.controller.focusedPaneId)
        _ = try XCTUnwrap(coordinator.controller.splitPane(pane, orientation: .horizontal))
        XCTAssertFalse(coordinator.controller.isTopTrailingPane(pane))
        XCTAssertTrue(surface.handleContextClick(accessoryClick, in: window, present: show) === accessoryClick)
        XCTAssertEqual(shown, 3)
    }

    @MainActor
    func testAutosaveUpdatesBaselineAndKeepsTabBarFreeOfDirtyIndicators() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TabStore(sessionURL: directory.appendingPathComponent("session.json"))
        let fileURL = directory.appendingPathComponent("autosave.txt")
        try "on disk".write(to: fileURL, atomically: true, encoding: .utf8)
        let file = TabData(
            name: fileURL.lastPathComponent,
            content: "unsaved",
            fileURL: fileURL,
            isDirty: true,
            lastKnownDiskHash: FileSyncHash.sha256("on disk"),
            lastKnownDiskByteCount: "on disk".utf8.count
        )
        let scratch = TabData(name: "Scratch", content: "scratch text", isDirty: true)
        store.tabs = [file, scratch]
        store.selectedTabID = file.id
        let coordinator = EditorCoordinator(tabStore: store)
        let pane = try XCTUnwrap(coordinator.controller.focusedPaneId)
        XCTAssertEqual(coordinator.controller.tabs(inPane: pane).map(\.isDirty), [false, false])

        store.saveAll()
        coordinator.syncTabDirtyStates()
        store.saveSession()

        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), file.content)
        XCTAssertEqual(store.tabs.map(\.isDirty), [false, true])
        XCTAssertEqual(store.tabs.first?.lastKnownDiskHash, FileSyncHash.sha256("unsaved"))
        XCTAssertEqual(coordinator.controller.tabs(inPane: pane).map(\.isDirty), [false, false])
    }

    @MainActor
    func testRestoreReconciliationClearsInternalDirtyStateWhenDiskAlreadyMatches() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("restored.txt")
        let tab = TabData(name: fileURL.lastPathComponent, content: "already saved", fileURL: fileURL, isDirty: true)
        try tab.content.write(to: fileURL, atomically: true, encoding: .utf8)
        let session = SessionData(tabs: [tab], selectedTabID: tab.id)
        let sessionURL = directory.appendingPathComponent("session.json")
        try JSONEncoder().encode(session).write(to: sessionURL)

        let store = TabStore(sessionURL: sessionURL)
        let coordinator = EditorCoordinator(tabStore: store)
        let pane = try XCTUnwrap(coordinator.controller.focusedPaneId)
        XCTAssertEqual(coordinator.controller.selectedTab(inPane: pane)?.isDirty, false)
        let reconciled = expectation(description: "Restored tab matches disk")
        let observation = store.$tabs.dropFirst().first(where: { $0.first?.isDirty == false })
            .sink { _ in reconciled.fulfill() }
        defer { observation.cancel() }
        await fulfillment(of: [reconciled], timeout: 2)
        XCTAssertEqual(store.tabs.first?.isDirty, false)
        XCTAssertEqual(store.tabs.first?.lastKnownDiskHash, FileSyncHash.sha256("already saved"))
        XCTAssertEqual(coordinator.controller.selectedTab(inPane: pane)?.isDirty, false)
    }

    @MainActor
    func testMainMenuShortcutsAndHUDRecentMenuOwnership() throws {
        let app = NSApplication.shared
        let previousMenu = app.mainMenu
        defer { app.mainMenu = previousMenu }
        let delegate = AppDelegate()
        delegate.setupMainMenu()
        let fileMenu = try XCTUnwrap(app.mainMenu?.items[1].submenu)
        let viewMenu = try XCTUnwrap(app.mainMenu?.items[3].submenu)
        XCTAssertFalse(fileMenu.items.contains { $0.keyEquivalent.lowercased() == "w" })
        let moveLeft = try XCTUnwrap(viewMenu.items.first { $0.action == #selector(AppDelegate.moveTabLeftAction) })
        let moveRight = try XCTUnwrap(viewMenu.items.first { $0.action == #selector(AppDelegate.moveTabRightAction) })
        XCTAssertEqual(moveLeft.title, "Move tab left")
        XCTAssertEqual(moveLeft.keyEquivalent, "j")
        XCTAssertEqual(moveLeft.keyEquivalentModifierMask, [.command, .option])
        XCTAssertEqual(moveRight.title, "Move tab right")
        XCTAssertEqual(moveRight.keyEquivalent, "l")
        XCTAssertEqual(moveRight.keyEquivalentModifierMask, [.command, .option])

        let mainRecent = try XCTUnwrap(fileMenu.items.first(where: { $0.title == "Open recent" })?.submenu)
        let hud = delegate.makeHUDContextMenu()
        XCTAssertEqual(hud.items.count, 6)
        XCTAssertEqual(hud.items[0].title, "Open recent")
        XCTAssertTrue(hud.items[1].isSeparatorItem)
        XCTAssertTrue(hud.items[2].title.hasPrefix("Show Notepad"))
        XCTAssertEqual(hud.items[2].action, #selector(AppDelegate.toggleWindow))
        XCTAssertEqual(hud.items[3].title, "Settings…")
        XCTAssertTrue(hud.items[4].isSeparatorItem)
        XCTAssertEqual(hud.items[5].title, "Quit Notepad")
        let hudRecent = try XCTUnwrap(hud.items.first?.submenu)
        XCTAssertFalse(hudRecent === mainRecent)
        XCTAssertFalse(hudRecent.items.isEmpty)
        XCTAssertTrue(hudRecent.supermenu === hud)
        XCTAssertTrue(mainRecent.supermenu === fileMenu)
        XCTAssertEqual(hud.items[3].action, #selector(AppDelegate.openSettings))
        XCTAssertEqual(hud.items[3].keyEquivalent, ",")
        XCTAssertEqual(hud.items[3].keyEquivalentModifierMask, [.command])
        XCTAssertEqual(hud.items[5].keyEquivalent, "q")
        XCTAssertEqual(hud.items[5].keyEquivalentModifierMask, [.command])
    }

    @MainActor
    func testSettingsWindowStaysAboveTheHUDOnOpenAndReuse() throws {
        let app = NSApplication.shared
        let activationPolicy = app.activationPolicy()
        defer { app.setActivationPolicy(activationPolicy) }
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TabStore(sessionURL: directory.appendingPathComponent("session.json"))
        let tabs = [TabData(name: "A"), TabData(name: "B"), TabData(name: "C")]
        store.tabs = tabs
        store.selectedTabID = tabs[1].id
        let coordinator = EditorCoordinator(tabStore: store)
        let pane = try XCTUnwrap(coordinator.controller.focusedPaneId)
        let delegate = FocusControllableAppDelegate()
        delegate.editorIsKey = true
        let settings = SettingsStore.shared
        let previousShortcut = settings.shortcutKeys
        settings.shortcutKeys = ShortcutKeys(modifiers: 0, keyCode: 0, isTripleTap: true, tapModifier: "left-option")
        defer { settings.shortcutKeys = previousShortcut }
        let panel = delegate.setupEditorWindow(using: coordinator)
        panel.setFrameAutosaveName("")
        defer { panel.close() }
        let hide = delegate.makeHUDContextMenu().items[2]
        XCTAssertTrue(hide.title.hasPrefix("Hide Notepad"))
        let image = try XCTUnwrap(hide.image)
        let eyeSlash = try XCTUnwrap(NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil))
        XCTAssertEqual(image.tiffRepresentation, eyeSlash.tiffRepresentation)
        let title = try XCTUnwrap(hide.attributedTitle)
        let font = NSFont.menuFont(ofSize: 0)
        title.enumerateAttribute(.font, in: NSRange(location: 0, length: title.length)) { value, _, _ in
            XCTAssertEqual(value as? NSFont, font)
        }
        XCTAssertEqual(title.attribute(.foregroundColor, at: title.length - 1, effectiveRange: nil) as? NSColor,
                       .secondaryLabelColor)

        let navigation = [#selector(AppDelegate.moveTabLeftAction), #selector(AppDelegate.moveTabRightAction),
                          #selector(AppDelegate.nextTabAction), #selector(AppDelegate.previousTabAction)]
            .map { NSMenuItem(title: "", action: $0, keyEquivalent: "") }
        XCTAssertTrue(navigation.allSatisfy(delegate.validateMenuItem))

        let settingsKey = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .capsLock],
                                                        timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                        characters: ",", charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 43))
        XCTAssertNil(delegate.handleHUDKeyDown(settingsKey))
        let window = try XCTUnwrap(delegate.settingsWindow)
        defer { window.close() }
        let expectedBehavior: NSWindow.CollectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        XCTAssertGreaterThan(window.level.rawValue, NSWindow.Level.floating.rawValue)
        XCTAssertEqual(window.collectionBehavior, expectedBehavior)
        XCTAssertEqual(SettingsView.idealSize.height, 440)
        if window.windowNumber > 0 {
            XCTAssertEqual(window.contentRect(forFrameRect: window.frame).height, 440, accuracy: 0.5)
        }
        XCTAssertEqual(window.appearance?.name, panel.appearance?.name)

        delegate.editorIsKey = false
        for item in navigation {
            XCTAssertFalse(delegate.validateMenuItem(item))
            _ = delegate.perform(try XCTUnwrap(item.action))
            XCTAssertEqual(coordinator.controller.tabs(inPane: pane).map(\.title), ["A", "B", "C"])
            XCTAssertEqual(store.selectedTabID, tabs[1].id)
        }

        window.close()
        window.level = .normal
        window.collectionBehavior = []
        delegate.openSettings()

        XCTAssertTrue(delegate.settingsWindow === window)
        XCTAssertGreaterThan(window.level.rawValue, NSWindow.Level.floating.rawValue)
        XCTAssertEqual(window.collectionBehavior, expectedBehavior)
    }

    @MainActor
    private final class FocusControllableAppDelegate: AppDelegate {
        var editorIsKey = false
        override var isEditorWindowKey: Bool { editorIsKey }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
