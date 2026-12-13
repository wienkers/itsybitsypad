import Cocoa
import Combine
import SwiftUI
import Bonsplit

@Observable
final class EditorCoordinator: BonsplitDelegate, @unchecked Sendable {
    let controller: BonsplitController
    private let tabStore: TabStore
    private let fileWatcher = FileWatcher()

    private var tabIDMap: [UUID: TabID] = [:]
    private var reverseMap: [TabID: UUID] = [:]
    @ObservationIgnored private var editorStates: [TabID: EditorState] = [:]
    private var isClosingConfirmedTab = false

    private var previousBonsplitTabID: TabID?
    private var isRestoringLayout = false
    private var settingsObserver: Any?
    private var fileDropObserver: Any?
    private var editorFocusObserver: Any?
    @ObservationIgnored private var restoredDirtyStateObservation: AnyCancellable?

    private let previewManager = MarkdownPreviewManager()
    private var previewRevision = 0
    private var editorSettings = EditorSettings(SettingsStore.shared)

    private struct EditorSettings: Equatable {
        let font: NSFont
        let showGutter: Bool
        let wraps: Bool
        let highlightLine: Bool
        let spellChecking: Bool
        let appearance: Bool
        let syntaxTheme: String
        let tabWidth: Int
        let lineSpacing: Double
        let letterSpacing: Double
        let bulletLists: Bool
        let numberedLists: Bool
        let checklists: Bool
        let clickableLinks: Bool

        init(_ settings: SettingsStore) {
            font = settings.editorFont
            showGutter = settings.showLineNumbers
            wraps = settings.wordWrap
            highlightLine = settings.highlightCurrentLine
            spellChecking = settings.spellChecking
            appearance = EditorTheme.current(for: settings.appearanceOverride).isDark
            syntaxTheme = settings.syntaxTheme
            tabWidth = settings.tabWidth
            lineSpacing = settings.lineSpacing
            letterSpacing = settings.letterSpacing
            bulletLists = settings.bulletListsEnabled
            numberedLists = settings.numberedListsEnabled
            checklists = settings.checklistsEnabled
            clickableLinks = settings.clickableLinks
        }

        func formattingDiffers(from other: Self) -> Bool {
            font != other.font || tabWidth != other.tabWidth || lineSpacing != other.lineSpacing
                || letterSpacing != other.letterSpacing || bulletLists != other.bulletLists
                || numberedLists != other.numberedLists || checklists != other.checklists
                || clickableLinks != other.clickableLinks
        }
    }

    @MainActor
    init(tabStore: TabStore = .shared) {
        self.tabStore = tabStore
        var config = BonsplitConfiguration.default
        config.allowSplits = true
        config.allowTabReordering = false
        config.allowCrossPaneTabMove = false
        // Bonsplit creates a host on first selection and retains it while the tab stays open.
        config.contentViewLifecycle = .keepAllAlive
        config.allowCloseLastPane = false
        config.allowCloseTabs = false
        config.newTabPosition = .end
        config.appearance.tabBarHeight = 34
        config.appearance.tabMinWidth = 48
        config.appearance.tabMaxWidth = 170
        config.appearance.tabSpacing = 4

        controller = BonsplitController(configuration: config)

        // Remove Bonsplit's default "Welcome" tab
        for tabId in controller.allTabIds {
            _ = controller.closeTab(tabId)
        }

        controller.delegate = self

        // Trailing tab-bar controls: open file and new tab.
        // Weak capture: the controller is owned by this coordinator, so a strong
        // capture here would form a retain cycle.
        controller.tabBarTrailingAccessory = { [weak self] paneID in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(TabBarAccessoryView(coordinator: self, paneID: paneID))
        }

        restoreSession()
        reconcileRestoredFiles()
        applyBonsplitTheme()

        tabStore.onLanguageDetected = { [weak self] tabID, language in
            MainActor.assumeIsolated {
                self?.applyLanguage(language, tabStoreID: tabID)
            }
        }

        settingsObserver = NotificationCenter.default.addObserver(
            forName: .settingsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applySettings()
            }
        }

        fileDropObserver = NotificationCenter.default.addObserver(
            forName: EditorTextView.fileDropNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let urls = notification.userInfo?["urls"] as? [URL] else { return }
                for url in urls {
                    self?.openFile(url: url)
                }
            }
        }

        editorFocusObserver = NotificationCenter.default.addObserver(
            forName: EditorTextView.didReceiveClickNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let textView = notification.object as? EditorTextView else { return }
                self?.handleEditorFocused(textView)
            }
        }
    }

    deinit {
        fileWatcher.stopAll()
        if let observer = settingsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = fileDropObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = editorFocusObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Session restore

    @MainActor
    private func restoreSession() {
        isRestoringLayout = true
        defer { isRestoringLayout = false }
        let restorer = SessionRestorer(
            controller: controller,
            tabStore: tabStore,
            createEditorState: { [self] tab in self.createEditorState(for: tab) },
            watchFile: { [weak self] url, id in self?.startWatching(url: url, tabID: id) }
        )
        let result = restorer.restore()
        tabIDMap = result.tabIDMap
        reverseMap = result.reverseMap
        editorStates = result.editorStates
        if let pane = controller.focusedPaneId, let selected = controller.selectedTab(inPane: pane) {
            tabStore.selectedTabID = reverseMap[selected.id]
            previousBonsplitTabID = selected.id
        }
    }

    // MARK: - Editor state factory

    @MainActor
    private func createEditorState(for tab: TabData) -> EditorState {
        let state = EditorStateFactory.create(for: tab)
        wireUpTextChanges(textView: state.textView, tabID: tab.id)
        state.textView.shouldClaimFocus = { [weak self] in
            MainActor.assumeIsolated { self?.selectedTabStoreID() == tab.id }
        }
        return state
    }

    @MainActor
    private func wireUpTextChanges(textView: EditorTextView, tabID: UUID) {
        textView.onTextChange = { [weak self] text in
            guard let self else { return }
            guard let tabIndex = self.tabStore.tabs.firstIndex(where: { $0.id == tabID }) else { return }

            let oldName = self.tabStore.tabs[tabIndex].name
            let oldShowsDirty = self.tabStore.tabs[tabIndex].fileURL != nil && self.tabStore.tabs[tabIndex].isDirty

            self.tabStore.updateContent(id: tabID, content: text, knownCharacterEdit: true)

            if let bonsplitID = self.tabIDMap[tabID] {
                let tab = self.tabStore.tabs[tabIndex]
                let newShowsDirty = tab.fileURL != nil && tab.isDirty
                // Only update Bonsplit tab bar when visible properties changed
                if tab.name != oldName || newShowsDirty != oldShowsDirty {
                    self.controller.updateTab(bonsplitID, title: tab.name, isDirty: newShowsDirty)
                }
                self.previewManager.scheduleUpdate(
                    for: bonsplitID,
                    content: tab.content,
                    fileURL: tab.fileURL,
                    theme: self.cssTheme
                ) { [weak self] in self?.previewRevision += 1 }
            }
        }
    }

    // MARK: - Lookup helpers

    func editorState(for bonsplitTabID: TabID) -> EditorState? {
        if let state = editorStates[bonsplitTabID] { return state }
        MainActor.assumeIsolated {
            guard let tab = tabData(for: bonsplitTabID) else { return }
            editorStates[bonsplitTabID] = createEditorState(for: tab)
        }
        return editorStates[bonsplitTabID]
    }

    private func tabData(for bonsplitTabID: TabID) -> TabData? {
        guard let id = reverseMap[bonsplitTabID] else { return nil }
        return tabStore.tabs.first { $0.id == id }
    }

    private func applyLanguage(_ language: String, tabStoreID: UUID) {
        guard let id = tabIDMap[tabStoreID] else { return }
        if let state = editorStates[id] {
            let isLocked = tabStore.tabs.first { $0.id == tabStoreID }?.languageLocked ?? false
            if state.highlightCoordinator.language != language {
                state.highlightCoordinator.languageLocked = isLocked
                state.highlightCoordinator.language = language
            } else {
                state.highlightCoordinator.languageLocked = isLocked
            }
            EditorStateFactory.applySpellChecking(textView: state.textView, language: language)
        }
        if previewManager.exitIfNotMarkdown(for: id, language: language) { previewRevision += 1 }
    }

    @MainActor
    func activeTextView() -> EditorTextView? {
        guard let focusedPaneId = controller.focusedPaneId,
              let selectedTab = controller.selectedTab(inPane: focusedPaneId),
              let state = editorState(for: selectedTab.id) else { return nil }
        return state.textView
    }

    // MARK: - Markdown preview

    @MainActor
    var isCurrentTabMarkdown: Bool {
        guard let focusedPaneId = controller.focusedPaneId,
              let selectedTab = controller.selectedTab(inPane: focusedPaneId) else { return false }
        return tabData(for: selectedTab.id)?.language == "markdown"
    }

    func isPreviewActive(for bonsplitTabID: TabID) -> Bool {
        _ = previewRevision
        return previewManager.isActive(for: bonsplitTabID)
    }

    func previewHTML(for bonsplitTabID: TabID) -> String? {
        _ = previewRevision
        return previewManager.html(for: bonsplitTabID)
    }

    func previewBaseURL(for bonsplitTabID: TabID) -> URL? {
        _ = previewRevision
        return previewManager.baseURL(for: bonsplitTabID)
    }

    @MainActor
    func togglePreview() {
        guard let focusedPaneId = controller.focusedPaneId,
              let selectedTab = controller.selectedTab(inPane: focusedPaneId),
              let tab = tabData(for: selectedTab.id) else { return }

        previewManager.toggle(
            for: selectedTab.id,
            language: tab.language,
            content: tab.content,
            fileURL: tab.fileURL,
            theme: cssTheme
        ) { [weak self] in self?.previewRevision += 1 }
        previewRevision += 1
    }

    // MARK: - Editor focus → pane focus

    @MainActor
    private func handleEditorFocused(_ textView: EditorTextView) {
        // Find which Bonsplit tab owns this text view
        guard let bonsplitTabID = editorStates.first(where: { $0.value.textView === textView })?.key else { return }

        // Find which pane contains that tab
        for paneID in controller.allPaneIds {
            let paneTabs = controller.tabs(inPane: paneID)
            if paneTabs.contains(where: { $0.id == bonsplitTabID }) {
                if controller.focusedPaneId != paneID {
                    controller.focusPane(paneID)
                }
                updateSelection(to: bonsplitTabID)
                return
            }
        }
    }

    // MARK: - Public actions

    @MainActor
    func newTab() {
        saveCursorForSelectedTab()
        tabStore.addNewTab()
        guard let newTab = tabStore.tabs.last else { return }
        if let bonsplitTabID = controller.createTab(
            title: newTab.name,
            icon: nil,
            isDirty: false
        ) {
            tabIDMap[newTab.id] = bonsplitTabID
            reverseMap[bonsplitTabID] = newTab.id
            editorStates[bonsplitTabID] = createEditorState(for: newTab)
            controller.selectTab(bonsplitTabID)
        }
    }

    @MainActor
    func openFile() {
        saveCursorForSelectedTab()

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK else { return }

        for url in panel.urls {
            openFile(url: url)
        }
    }

    @MainActor
    func openFile(url: URL) {
        // Check if already open
        if let existing = tabStore.tabs.first(where: { $0.fileURL == url }) {
            if let bonsplitID = tabIDMap[existing.id] {
                controller.selectTab(bonsplitID)
            }
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            return
        }

        _ = url.startAccessingSecurityScopedResource()
        tabStore.openFile(url: url)
        guard let newTab = tabStore.tabs.last, newTab.fileURL == url else {
            url.stopAccessingSecurityScopedResource()
            return
        }
        if let bonsplitTabID = controller.createTab(
            title: newTab.name,
            icon: nil,
            isDirty: newTab.fileURL != nil && newTab.isDirty
        ) {
            tabIDMap[newTab.id] = bonsplitTabID
            reverseMap[bonsplitTabID] = newTab.id
            startWatching(url: url, tabID: newTab.id)
            editorStates[bonsplitTabID] = createEditorState(for: newTab)
            controller.selectTab(bonsplitTabID)
        }
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
    }

    @MainActor
    func saveFile() {
        saveSelectedFile(saveAs: false)
    }

    @MainActor
    func saveFileAs() {
        saveSelectedFile(saveAs: true)
    }

    @MainActor
    private func saveSelectedFile(saveAs: Bool) {
        guard let id = selectedTabStoreID(),
              let bonsplitID = tabIDMap[id] else { return }
        let oldURL = tabData(for: bonsplitID)?.fileURL
        if saveAs { tabStore.saveFileAs(id: id) } else { tabStore.saveFile(id: id) }
        guard let tab = tabData(for: bonsplitID) else { return }
        controller.updateTab(bonsplitID, title: tab.name, isDirty: tab.fileURL != nil && tab.isDirty)
        if oldURL != tab.fileURL {
            if let oldURL { fileWatcher.stop(url: oldURL) }
            if let fileURL = tab.fileURL { startWatching(url: fileURL, tabID: id) }
            applyLanguage(tab.language, tabStoreID: id)
            previewManager.scheduleUpdate(for: bonsplitID, content: tab.content, fileURL: tab.fileURL, theme: cssTheme) {
                [weak self] in self?.previewRevision += 1
            }
        }
    }

    @MainActor
    func closeCurrentTab() {
        guard let focusedPaneId = controller.focusedPaneId,
              let selectedTab = controller.selectedTab(inPane: focusedPaneId) else { return }
        closeTab(selectedTab.id)
    }

    @MainActor
    func closeTab(_ bonsplitTabID: TabID) {
        guard let tab = tabData(for: bonsplitTabID), confirmCloseTab(tab) else { return }

        if let pane = controller.focusedPaneId, controller.selectedTab(inPane: pane)?.id == bonsplitTabID {
            saveCursorForSelectedTab()
        }
        isClosingConfirmedTab = true
        defer { isClosingConfirmedTab = false }
        _ = controller.closeTab(bonsplitTabID)
    }

    @MainActor
    func moveTabLeft() {
        _ = controller.moveSelectedTabLeft()
    }

    @MainActor
    func moveTabRight() {
        _ = controller.moveSelectedTabRight()
    }

    @MainActor
    func selectNextTab() {
        controller.selectNextTab()
    }

    @MainActor
    func selectPreviousTab() {
        controller.selectPreviousTab()
    }

    @MainActor
    func splitRight() {
        controller.splitPane(orientation: .horizontal)
    }

    @MainActor
    func splitDown() {
        controller.splitPane(orientation: .vertical)
    }

    @MainActor
    func focusPaneUp() {
        controller.navigateFocus(direction: .up)
    }

    @MainActor
    func focusPaneDown() {
        controller.navigateFocus(direction: .down)
    }

    @MainActor
    func selectTab(atIndex index: Int) {
        guard let focusedPaneId = controller.focusedPaneId else { return }
        let tabs = controller.tabs(inPane: focusedPaneId)
        guard index >= 0, index < tabs.count else { return }
        controller.selectTab(tabs[index].id)
    }

    /// Switches to the tab and selects + scrolls to the given content range (global search).
    @MainActor
    func revealMatch(tabStoreID: UUID, range: NSRange) {
        guard let bonsplitID = tabIDMap[tabStoreID] else { return }
        controller.selectTab(bonsplitID)
        guard let state = editorState(for: bonsplitID) else { return }
        let textView = state.textView
        let length = textView.textStorage?.length ?? 0
        let location = min(range.location, length)
        let clamped = NSRange(location: location, length: min(range.length, length - location))

        textView.setSelectedRange(clamped)
        if textView.window != nil, !textView.isHiddenOrHasHiddenAncestor {
            textView.initialScrollRange = nil
            textView.scrollRangeToVisible(clamped)
            textView.window?.makeFirstResponder(textView)
        } else {
            textView.initialScrollRange = clamped
        }
    }

    // MARK: - BonsplitDelegate

    func splitTabBar(
        _ controller: BonsplitController,
        shouldCloseTab tab: Bonsplit.Tab,
        inPane pane: PaneID
    ) -> Bool {
        if isClosingConfirmedTab { return true }

        guard let tabStoreID = reverseMap[tab.id],
              let tabData = tabStore.tabs.first(where: { $0.id == tabStoreID }) else {
            return true
        }
        return confirmCloseTab(tabData)
    }

    func splitTabBar(
        _ controller: BonsplitController,
        didSelectTab tab: Bonsplit.Tab,
        inPane pane: PaneID
    ) {
        MainActor.assumeIsolated {
            guard !isRestoringLayout else { return }
            updateSelection(to: tab.id)
        }
    }

    func splitTabBar(_ controller: BonsplitController, didFocusPane pane: PaneID) {
        MainActor.assumeIsolated {
            guard !isRestoringLayout, let tab = controller.selectedTab(inPane: pane) else { return }
            updateSelection(to: tab.id)
        }
    }

    @MainActor
    private func updateSelection(to id: TabID) {
        guard let tabStoreID = reverseMap[id], previousBonsplitTabID != id else { return }
        if let previous = previousBonsplitTabID, let previousID = reverseMap[previous],
           let state = editorStates[previous] {
            tabStore.updateCursorPosition(id: previousID, position: state.textView.selectedRange().location)
            if state.textView.window?.firstResponder === state.textView {
                state.textView.window?.makeFirstResponder(nil)
            }
        }
        previousBonsplitTabID = id
        tabStore.selectedTabID = tabStoreID
        if let nextState = editorStates[id],
           let window = nextState.textView.window,
           !nextState.textView.isHiddenOrHasHiddenAncestor {
            window.makeFirstResponder(nextState.textView)
        }
        tabStore.currentLayout = LayoutSerializer.captureLayout(controller: controller, tabIDMap: tabIDMap)
        tabStore.scheduleSave()
    }

    func splitTabBar(
        _ controller: BonsplitController,
        didCloseTab tabId: TabID,
        fromPane pane: PaneID
    ) {
        MainActor.assumeIsolated {
            guard let tabStoreID = reverseMap[tabId] else { return }
            if let fileURL = tabStore.tabs.first(where: { $0.id == tabStoreID })?.fileURL {
                fileWatcher.stop(url: fileURL)
            }
            editorStates.removeValue(forKey: tabId)
            previewManager.removeTab(tabId)
            if previousBonsplitTabID == tabId {
                previousBonsplitTabID = nil
            }
            tabIDMap.removeValue(forKey: tabStoreID)
            reverseMap.removeValue(forKey: tabId)
            tabStore.closeTab(id: tabStoreID)

            if controller.allTabIds.isEmpty, let fallbackTab = tabStore.selectedTab ?? tabStore.tabs.first {
                let targetPane = controller.focusedPaneId ?? controller.allPaneIds.first
                if let bonsplitTabID = controller.createTab(
                    title: fallbackTab.name,
                    icon: nil,
                    isDirty: fallbackTab.fileURL != nil && fallbackTab.isDirty,
                    inPane: targetPane
                ) {
                    tabIDMap[fallbackTab.id] = bonsplitTabID
                    reverseMap[bonsplitTabID] = fallbackTab.id
                    editorStates[bonsplitTabID] = createEditorState(for: fallbackTab)
                    controller.selectTab(bonsplitTabID)
                }
            }

            if let focusedPane = controller.focusedPaneId,
               let selected = controller.selectedTab(inPane: focusedPane) {
                updateSelection(to: selected.id)
            }
        }
    }

    func splitTabBar(
        _ controller: BonsplitController,
        didSplitPane originalPane: PaneID,
        newPane: PaneID,
        orientation: SplitOrientation
    ) {
        MainActor.assumeIsolated {
            guard !isRestoringLayout else { return }

            // New panes must never be empty — create an untitled tab
            tabStore.addNewTab()
            guard let newTab = tabStore.tabs.last else { return }
            if let bonsplitTabID = controller.createTab(
                title: newTab.name,
                icon: nil,
                isDirty: false,
                inPane: newPane
            ) {
                tabIDMap[newTab.id] = bonsplitTabID
                reverseMap[bonsplitTabID] = newTab.id
                editorStates[bonsplitTabID] = createEditorState(for: newTab)
                controller.selectTab(bonsplitTabID)

                // The new text view isn't in the window yet; defer first responder
                let newState = editorStates[bonsplitTabID]
                DispatchQueue.main.async {
                    newState?.textView.window?.makeFirstResponder(newState?.textView)
                }
            }
        }
    }

    func splitTabBar(
        _ controller: BonsplitController,
        didMoveTab tab: Bonsplit.Tab,
        fromPane source: PaneID,
        toPane destination: PaneID
    ) {
        MainActor.assumeIsolated {
            tabStore.currentLayout = LayoutSerializer.captureLayout(controller: controller, tabIDMap: tabIDMap)
            tabStore.scheduleSave()
        }
    }

    func splitTabBar(
        _ controller: BonsplitController,
        didDoubleClickTabBarInPane pane: PaneID
    ) {
        MainActor.assumeIsolated {
            newTab()
        }
    }

    func splitTabBar(
        _ controller: BonsplitController,
        contextMenuItemsForTab tab: Bonsplit.Tab,
        inPane pane: PaneID
    ) -> [TabContextMenuItem] {
        guard let tabStoreID = reverseMap[tab.id],
              let tabData = tabStore.tabs.first(where: { $0.id == tabStoreID }) else { return [] }

        var items: [TabContextMenuItem] = []

        let hasFile = tabData.fileURL != nil

        items.append(TabContextMenuItem(title: String(localized: "context_menu.copy_path", defaultValue: "Copy path"), icon: "doc.on.doc", isEnabled: hasFile) {
            if let url = tabData.fileURL {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(url.path, forType: .string)
            }
        })

        items.append(TabContextMenuItem(title: String(localized: "context_menu.reveal_in_finder", defaultValue: "Reveal in Finder"), icon: "folder", isEnabled: hasFile) {
            if let url = tabData.fileURL {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        })

        let isPlainText = tabData.language == "plain" && tabData.languageLocked
        items.append(TabContextMenuItem(title: String(localized: "context_menu.plain_text", defaultValue: "Force plain text"), icon: "doc.plaintext", isChecked: isPlainText) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if isPlainText {
                    self.tabStore.unlockLanguage(id: tabStoreID)
                    let currentLang = self.tabStore.tabs.first { $0.id == tabStoreID }?.language ?? "plain"
                    self.applyLanguage(currentLang, tabStoreID: tabStoreID)
                } else {
                    self.tabStore.updateLanguage(id: tabStoreID, language: "plain")
                    self.applyLanguage("plain", tabStoreID: tabStoreID)
                }
            }
        })

        items.append(.separator)
        items.append(TabContextMenuItem(
            title: String(localized: "tab.context.close", defaultValue: "Close tab"), icon: "xmark"
        ) { [weak self] in
            MainActor.assumeIsolated { self?.closeTab(tab.id) }
        })
        appendStats(for: tabData, to: &items)

        return items
    }

    /// Appends a non-interactive statistics section. Prose tabs (plain text, markdown) show
    /// word/sentence/paragraph counts and reading time; code tabs show only line and character
    /// counts, since prose metrics are meaningless for source.
    private func appendStats(for tab: TabData, to items: inout [TabContextMenuItem]) {
        let stats = tabStore.stats(for: tab)
        let isProse = tab.language == "plain" || tab.language == "markdown"

        items.append(.separator)
        items.append(.info(
            String(localized: "tab.stats.format", defaultValue: "Format: \(TabStats.displayName(forLanguage: tab.language))"),
            icon: "doc.text"
        ))

        if isProse {
            items.append(.info(
                String(localized: "tab.stats.words", defaultValue: "Words: \(stats.words.formatted())"),
                icon: "textformat"
            ))
            items.append(.info(
                String(localized: "tab.stats.characters_with_spaces", defaultValue: "Characters with spaces: \(stats.charactersWithSpaces.formatted())"),
                icon: "character"
            ))
            items.append(.info(
                String(localized: "tab.stats.characters_without_spaces", defaultValue: "Characters without spaces: \(stats.charactersWithoutSpaces.formatted())"),
                icon: "character.textbox"
            ))
            items.append(.info(
                String(localized: "tab.stats.sentences", defaultValue: "Sentences: \(stats.sentences.formatted())"),
                icon: "text.quote"
            ))
            items.append(.info(
                String(localized: "tab.stats.paragraphs", defaultValue: "Paragraphs: \(stats.paragraphs.formatted())"),
                icon: "paragraphsign"
            ))
            items.append(.info(
                String(localized: "tab.stats.reading_time", defaultValue: "Reading time: \(stats.readingTimeText)"),
                icon: "clock"
            ))
        } else {
            items.append(.info(
                String(localized: "tab.stats.lines", defaultValue: "Lines: \(stats.lines.formatted())"),
                icon: "line.3.horizontal"
            ))
            items.append(.info(
                String(localized: "tab.stats.characters", defaultValue: "Characters: \(stats.charactersWithSpaces.formatted())"),
                icon: "character"
            ))
        }

        if let fileURL = tab.fileURL,
           let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            let formattedSize = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            items.append(.info(
                String(localized: "tab.stats.file_size", defaultValue: "Size: \(formattedSize)"),
                icon: "internaldrive"
            ))
        }
    }

    @MainActor
    func saveActiveTabCursor() {
        saveCursorForSelectedTab()
        tabStore.currentLayout = LayoutSerializer.captureLayout(controller: controller, tabIDMap: tabIDMap)
    }

    // MARK: - Private helpers

    @MainActor
    private func selectedTabStoreID() -> UUID? {
        guard let focusedPaneId = controller.focusedPaneId,
              let selectedTab = controller.selectedTab(inPane: focusedPaneId),
              let tabStoreID = reverseMap[selectedTab.id] else { return nil }
        return tabStoreID
    }

    @MainActor
    private func saveCursorForSelectedTab() {
        guard let focusedPaneId = controller.focusedPaneId,
              let selectedTab = controller.selectedTab(inPane: focusedPaneId),
              let tabStoreID = reverseMap[selectedTab.id],
              let state = editorStates[selectedTab.id] else { return }
        tabStore.updateCursorPosition(id: tabStoreID, position: state.textView.selectedRange().location)
    }

    func confirmCloseTab(_ tab: TabData) -> Bool {
        guard tab.fileURL != nil, tab.isDirty else { return true }
        guard !tabStore.pendingDiskReconciliation.contains(tab.id) else { return false }
        let saved = tabStore.saveFile(id: tab.id)
        if !saved, let current = tabStore.tabs.first(where: { $0.id == tab.id }), current.isDirty {
            if NSApp != nil, NSApp.windows.contains(where: \.isVisible) {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(
                    localized: "alert.save_failed.title",
                    defaultValue: "Could not save \"\(current.name)\"."
                )
                alert.informativeText = String(
                    localized: "alert.save_failed.message",
                    defaultValue: "The tab was kept open so your changes are not lost."
                )
                alert.runModal()
            }
            return false
        }
        return true
    }

    @MainActor
    func syncTabDirtyStates() {
        for tab in tabStore.tabs {
            guard let bonsplitID = tabIDMap[tab.id] else { continue }
            controller.updateTab(bonsplitID, title: tab.name, isDirty: tab.fileURL != nil && tab.isDirty)
        }
    }

    @MainActor
    private func reconcileRestoredFiles() {
        var pending = tabStore.pendingDiskReconciliation
        if !pending.isEmpty {
            // Reconciliation also publishes dirty-state changes that do not reload editor text.
            restoredDirtyStateObservation = tabStore.$tabs.dropFirst().sink { [weak self] tabs in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for tab in tabs where pending.contains(tab.id) {
                        guard let id = self.tabIDMap[tab.id] else { continue }
                        self.controller.updateTab(id, isDirty: tab.fileURL != nil && tab.isDirty)
                    }
                    pending.formIntersection(self.tabStore.pendingDiskReconciliation)
                    if pending.isEmpty { self.restoredDirtyStateObservation = nil }
                }
            }
        }
        tabStore.reconcileRestoredFiles(
            onCleanReload: { [weak self] tabID, diskContent in
                self?.applyDiskContentToUI(tabID: tabID, newContent: diskContent)
            },
            onDirtyConflict: { [weak self] conflict in
                guard let self, NSApp != nil, NSApp.windows.contains(where: \.isVisible) else { return }
                let alert = NSAlert()
                alert.messageText = String(
                    localized: "alert.file_changed.title",
                    defaultValue: "\"\(conflict.tabName)\" has been modified externally."
                )
                alert.informativeText = String(
                    localized: "alert.file_changed.message",
                    defaultValue: "Do you want to reload it from disk or keep your changes?"
                )
                alert.addButton(withTitle: String(localized: "alert.file_changed.reload", defaultValue: "Reload"))
                alert.addButton(withTitle: String(localized: "alert.file_changed.keep", defaultValue: "Keep my changes"))
                alert.alertStyle = .informational
                if alert.runModal() == .alertFirstButtonReturn {
                    self.tabStore.replaceFromDisk(id: conflict.tabID, content: conflict.diskContent)
                    self.applyDiskContentToUI(tabID: conflict.tabID, newContent: conflict.diskContent)
                } else {
                    self.tabStore.allowAutosaveAfterConflictKeepLocal(id: conflict.tabID)
                }
            }
        )
        syncTabDirtyStates()
    }

    @MainActor
    private func applyDiskContentToUI(tabID: UUID, newContent: String) {
        guard let bonsplitID = tabIDMap[tabID], let current = tabData(for: bonsplitID) else { return }
        if let state = editorStates[bonsplitID] {
            let cursor = state.textView.selectedRange().location
            state.textView.string = newContent
            let length = state.textView.textStorage?.length ?? 0
            state.textView.setSelectedRange(NSRange(location: min(cursor, length), length: 0))
            state.highlightCoordinator.scheduleHighlightIfNeeded()
            state.textView.invalidateLineHighlight()
        }
        controller.updateTab(bonsplitID, title: current.name, isDirty: false)
        previewManager.scheduleUpdate(for: bonsplitID, content: newContent, fileURL: current.fileURL, theme: cssTheme) {
            [weak self] in self?.previewRevision += 1
        }
    }

    // MARK: - File watching

    @MainActor
    private func startWatching(url: URL, tabID: UUID) {
        fileWatcher.watch(url: url) { [weak self] in
            self?.handleFileChanged(tabID: tabID)
        }
    }

    @MainActor
    private func handleFileChanged(tabID: UUID) {
        guard let bonsplitID = tabIDMap[tabID], let previous = tabData(for: bonsplitID),
              let fileURL = previous.fileURL else { return }

        // Atomic saves replace the watched inode even if the content is identical.
        startWatching(url: fileURL, tabID: tabID)
        guard let newContent = try? String(contentsOf: fileURL, encoding: .utf8),
              previous.content != newContent else { return }

        if previous.isDirty {
            let alert = NSAlert()
            alert.messageText = String(localized: "alert.file_changed.title", defaultValue: "\"\(previous.name)\" has been modified externally.")
            alert.informativeText = String(localized: "alert.file_changed.message", defaultValue: "Do you want to reload it from disk or keep your changes?")
            alert.addButton(withTitle: String(localized: "alert.file_changed.reload", defaultValue: "Reload"))
            alert.addButton(withTitle: String(localized: "alert.file_changed.keep", defaultValue: "Keep my changes"))
            alert.alertStyle = .informational
            guard alert.runModal() == .alertFirstButtonReturn,
                  tabData(for: bonsplitID)?.fileURL == fileURL else { return }
        }

        tabStore.replaceFromDisk(id: tabID, content: newContent)
        if let state = editorStates[bonsplitID] {
            let cursor = state.textView.selectedRange().location
            state.textView.string = newContent
            let length = state.textView.textStorage?.length ?? 0
            state.textView.setSelectedRange(NSRange(location: min(cursor, length), length: 0))
            state.highlightCoordinator.scheduleHighlightIfNeeded()
            state.textView.invalidateLineHighlight()
        }
        controller.updateTab(bonsplitID, title: previous.name, isDirty: false)
        previewManager.scheduleUpdate(for: bonsplitID, content: newContent, fileURL: fileURL, theme: cssTheme) {
            [weak self] in self?.previewRevision += 1
        }
    }

    // MARK: - Settings

    @MainActor
    private func applySettings() {
        let settings = SettingsStore.shared
        let updated = EditorSettings(settings)
        let previous = editorSettings
        guard updated != previous else { return }
        editorSettings = updated

        let themeChanged = updated.appearance != previous.appearance || updated.syntaxTheme != previous.syntaxTheme
        let fontChanged = updated.font != previous.font
        let reformat = updated.formattingDiffers(from: previous)
        for state in editorStates.values {
            if fontChanged {
                state.highlightCoordinator.font = updated.font
                if !state.textView.hasMarkedText() {
                    state.textView.font = updated.font
                }
            }
            if updated.wraps != previous.wraps { state.textView.wrapsLines = updated.wraps }
            if updated.showGutter != previous.showGutter {
                state.gutterView.updateVisibility(updated.showGutter, lineCount: state.gutterView.lineCount)
                state.textView.textContainerInset = NSSize(width: updated.showGutter ? 4 : 12, height: 12)
            }
            if themeChanged {
                state.highlightCoordinator.updateTheme()
            } else if reformat {
                state.highlightCoordinator.rehighlight()
            }
            if themeChanged || fontChanged {
                EditorStateFactory.applyTheme(textView: state.textView, gutter: state.gutterView,
                                              coordinator: state.highlightCoordinator)
            }
            if updated.spellChecking != previous.spellChecking {
                EditorStateFactory.applySpellChecking(textView: state.textView, language: state.highlightCoordinator.language, settings: settings)
            }
            state.textView.invalidateLineHighlight()
        }

        if themeChanged {
            cssTheme = SyntaxHighlightCoordinator.resolvedTheme()
            applyBonsplitTheme()
        }
        if themeChanged || fontChanged {
            let tabs = controller.allTabIds.compactMap { id -> (id: TabID, content: String, fileURL: URL?)? in
                guard previewManager.isActive(for: id), let tab = tabData(for: id) else { return nil }
                return (id, tab.content, tab.fileURL)
            }
            previewManager.renderAll(tabs: tabs, theme: cssTheme) { [weak self] in self?.previewRevision += 1 }
        }
    }

    private(set) var cssTheme = SyntaxHighlightCoordinator.resolvedTheme()

    private func applyBonsplitTheme() {
        let separator: NSColor = cssTheme.isDark ? .white : .black
        BonsplitTheme.shared.barBackground = .clear
        BonsplitTheme.shared.separator = separator.withAlphaComponent(0.12)
    }
}
