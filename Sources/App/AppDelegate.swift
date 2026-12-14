import Bonsplit
import Cocoa
import SwiftUI

private class EditorPanel: NSPanel {
    var isSearchPresented = false
    weak var pendingSearchReveal: EditorTextView?

    override var hidesOnDeactivate: Bool {
        get { false }
        set { }
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        // SwiftUI may update the selected editor while the search field is editing.
        guard !isSearchPresented || !(responder is EditorTextView) else { return false }
        let accepted = super.makeFirstResponder(responder)
        if accepted, let editor = responder as? EditorTextView, let pendingSearchReveal {
            self.pendingSearchReveal = nil
            if pendingSearchReveal === editor {
                editor.scrollRangeToVisible(editor.selectedRange())
            }
        }
        return accepted
    }
}

final class EditorContentContainer: NSView {
    private final class Decoration: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let backdrop = NSVisualEffectView()
    private let tint = Decoration()
    private let rim = Decoration()

    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets() }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        backdrop.material = .hudWindow
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.autoresizingMask = [.width, .height]
        backdrop.frame = bounds
        addSubview(backdrop)

        tint.wantsLayer = true
        tint.autoresizingMask = [.width, .height]
        tint.frame = bounds
        addSubview(tint)

        rim.wantsLayer = true
        rim.layer?.cornerRadius = 16
        rim.layer?.cornerCurve = .continuous
        rim.layer?.borderWidth = 0.5
        rim.autoresizingMask = [.width, .height]
        rim.frame = bounds
        addSubview(rim)
    }

    required init?(coder: NSCoder) { nil }

    func addEditorContent(_ view: NSView) {
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view, positioned: .below, relativeTo: rim)
    }

    func applyTint(_ color: NSColor, isDark: Bool) {
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        backdrop.isHidden = opaque
        tint.layer?.backgroundColor = color.withAlphaComponent(opaque ? 1 : (isDark ? 0.80 : 0.82)).cgColor
        rim.layer?.borderColor = isDark
            ? NSColor.white.withAlphaComponent(0.14).cgColor
            : NSColor.black.withAlphaComponent(0.08).cgColor
    }
}

private class FileDropView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        NotificationCenter.default.post(
            name: EditorTextView.fileDropNotification,
            object: nil,
            userInfo: ["urls": urls]
        )
        return true
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var editorWindow: NSPanel?
    private var editorCoordinator: EditorCoordinator?
    private(set) var settingsWindow: NSWindow?
    private var windowWasVisible = false
    private var workspaceObserver: Any?
    private var activationObserver: Any?
    private var accessibilityObserver: Any?
    private var lastFrontmostBundleID: String?
    private var settingsObserver: Any?
    private var appearanceObservation: NSKeyValueObservation?
    private var recentFilesMenu: NSMenu?
    private var autosaveTimer: Timer?
    private var windowKeyObservers: [Any] = []
    private var sleepObservers: [Any] = []
    private var pendingFileURLs: [URL] = []
    private var tabSwitchMonitor: Any?
    private var globalSearchController: GlobalSearchController?
    private var recentTabIDs: [TabID] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        updateMenuBarVisibility()
        setupEditorWindow(using: EditorCoordinator())
        setupMainMenu()
        updateDockVisibility()

        // Register hotkey
        HotkeyManager.shared.register()

        installTabSwitchMonitor()
        setupAutosave()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(editorWindowWillClose),
            name: NSWindow.willCloseNotification,
            object: editorWindow
        )
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
                self?.lastFrontmostBundleID = app.bundleIdentifier
            }
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self else { return }
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == self.lastFrontmostBundleID else { return }
                self.restoreWindowIfNeeded()
            }
        }
        // Apply theme to window when settings change
        settingsObserver = NotificationCenter.default.addObserver(
            forName: .settingsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateDockVisibility()
                self?.updateMenuBarVisibility()
                self?.applyWindowAppearance()
            }
        }

        // Re-apply theme when macOS appearance changes (affects "system" mode)
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { _, _ in
            MainActor.assumeIsolated {
                guard SettingsStore.shared.appearanceOverride == "system" else { return }
                NotificationCenter.default.post(name: .settingsChanged, object: nil)
            }
        }

        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyWindowAppearance() }
        }
        trackTabSelection()

        if SettingsStore.shared.newTabOnLaunch {
            let hasEmptyTab = TabStore.shared.tabs.contains { $0.content.isEmpty && $0.fileURL == nil }
            if !hasEmptyTab {
                editorCoordinator?.newTab()
            }
        }

        for url in pendingFileURLs {
            showWindowAndOpen(url: url)
        }
        pendingFileURLs.removeAll()
    }

    @objc private func editorWindowWillClose(_ note: Notification) {
        globalSearchController?.dismiss()
        autosaveAllAsync()
        windowWasVisible = false
        DispatchQueue.main.async { [weak self] in
            self?.updateDockVisibility()
        }
    }

    private func restoreWindowIfNeeded() {
        // Only needed in accessory mode (no dock icon) where macOS won't
        // automatically bring our window forward after the frontmost app quits.
        guard !SettingsStore.shared.showInDock else { return }
        guard windowWasVisible, let window = editorWindow else { return }
        guard window.isVisible, !window.isMiniaturized else { return }
        window.orderFrontRegardless()
        window.makeKey()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let window = editorWindow else { return false }
        windowWasVisible = true
        window.orderFrontRegardless()
        window.makeKey()
        updateDockVisibility()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        autosaveAllSynchronously()
        MarkdownPreviewView.cleanupAllTempFiles()
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        let url = URL(fileURLWithPath: filename)
        showWindowAndOpen(url: url)
        return true
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        for filename in filenames {
            let url = URL(fileURLWithPath: filename)
            showWindowAndOpen(url: url)
        }
        sender.reply(toOpenOrPrint: .success)
    }

    private func showWindowAndOpen(url: URL) {
        guard let window = editorWindow else {
            pendingFileURLs.append(url)
            return
        }
        windowWasVisible = true
        window.orderFrontRegardless()
        window.makeKey()
        updateDockVisibility()
        editorCoordinator?.openFile(url: url)
    }

    // MARK: - Status item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        if let button = statusItem.button {
            button.image = makeMenuBarIcon()
            button.toolTip = "Notepad"
            button.action = #selector(statusItemClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp])
        }
    }

    private func makeMenuBarIcon() -> NSImage {
        let bundle: Bundle
        #if SWIFT_PACKAGE
        bundle = Bundle.module
        #else
        bundle = Bundle.main
        #endif
        guard let image = bundle.image(forResource: "menuBar") else {
            return NSImage(size: NSSize(width: 18, height: 18))
        }
        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = true
        image.accessibilityDescription = "Notepad"
        return image
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if let window = editorWindow, !window.isVisible || !window.isKeyWindow {
            toggleWindow()
        } else {
            showMenu()
        }
    }

    private func showMenu() {
        statusItem.menu = makeHUDContextMenu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    func makeHUDContextMenu() -> NSMenu {
        let menu = NSMenu()

        let recentTitle = String(localized: "statusbar.open_recent", defaultValue: "Open recent")
        let recentItem = NSMenuItem(title: recentTitle, action: nil, keyEquivalent: "")
        recentItem.image = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)
        let recentMenu = NSMenu(title: recentTitle)
        populateRecentFilesMenu(recentMenu)
        recentItem.submenu = recentMenu
        menu.addItem(recentItem)
        menu.addItem(.separator())

        let windowIsVisible = editorWindow?.isVisible == true
        let toggleTitle = windowIsVisible
            ? String(localized: "statusbar.hide", defaultValue: "Hide Notepad")
            : String(localized: "statusbar.show", defaultValue: "Show Notepad")
        let toggleIcon = windowIsVisible ? "eye.slash" : "macwindow"
        let showItem = NSMenuItem(title: toggleTitle, action: #selector(toggleWindow), keyEquivalent: "")
        showItem.image = NSImage(systemSymbolName: toggleIcon, accessibilityDescription: nil)
        showItem.target = self
        let menuFont = NSFont.menuFont(ofSize: 0)
        let attributed = NSMutableAttributedString(string: toggleTitle, attributes: [.font: menuFont])
        if let keys = SettingsStore.shared.shortcutKeys {
            if keys.isTripleTap, let mod = keys.tapModifier {
                let symbol: String
                if mod.contains("option") { symbol = "⌥" }
                else if mod.contains("control") { symbol = "⌃" }
                else if mod.contains("shift") { symbol = "⇧" }
                else if mod.contains("command") { symbol = "⌘" }
                else { symbol = "" }
                let side = mod.hasPrefix("left-") ? " L" : mod.hasPrefix("right-") ? " R" : ""
                let hint = "  \(String(repeating: symbol, count: modifierTapCount))\(side)"
                attributed.append(NSAttributedString(string: hint, attributes: [
                    .font: menuFont,
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            } else if let char = Self.characterForKeyCode(keys.keyCode) {
                showItem.keyEquivalent = char
                showItem.keyEquivalentModifierMask = NSEvent.ModifierFlags(rawValue: UInt(keys.modifiers))
            }
        }
        showItem.attributedTitle = attributed
        menu.addItem(showItem)

        let settingsTitle = String(localized: "statusbar.settings", defaultValue: "Settings…")
            .replacingOccurrences(of: "...", with: "…")
        let settingsItem = NSMenuItem(title: settingsTitle, action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        settingsItem.target = self
        settingsItem.keyEquivalentModifierMask = [.command]
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: String(localized: "statusbar.quit", defaultValue: "Quit Notepad"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        quitItem.target = self
        quitItem.keyEquivalentModifierMask = [.command]
        menu.addItem(quitItem)

        return menu
    }

    // MARK: - Editor window

    @discardableResult
    func setupEditorWindow(using coordinator: EditorCoordinator) -> NSPanel {
        coordinator.controller.tabBarContextMenu = { [weak self] in self?.makeHUDContextMenu() }
        editorCoordinator = coordinator

        let rootView = BonsplitRootView(coordinator: coordinator)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear

        // Wrap hosting view in a container so FileDropView isn't a direct subview of NSHostingView
        let contentContainer = EditorContentContainer()
        let dropView = FileDropView(frame: .zero)
        contentContainer.addEditorContent(dropView)
        contentContainer.addEditorContent(hostingView)

        let panel = EditorPanel(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 600),
            // .nonactivatingPanel lets the panel take keyboard focus WITHOUT activating
            // the app, so summoning it never pulls us off another app's full-screen Space.
            // No .closable/.miniaturizable: this is a chrome-less HUD overlay.
            styleMask: [.titled, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = ""
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        panel.tabbingMode = .disallowed
        // Note: do NOT set isMovableByWindowBackground – it swallows the mouse-drag that
        // Bonsplit uses for tabs.
        panel.isFloatingPanel = false
        panel.animationBehavior = .none   // instant show/hide – no fade flash when refocusing
        // Float above normal windows. Combined with the collection behavior below and
        // orderFrontRegardless() (see revealEditorWindow), this overlays the panel on
        // another app's full-screen Space instead of switching Spaces.
        panel.level = .floating
        // .canJoinAllSpaces keeps the panel on whatever Space is active (including a
        // full-screen one); .fullScreenAuxiliary permits it to draw over a full-screen app.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Hide the traffic-light buttons – chrome-less HUD.
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.minSize = NSSize(width: 320, height: 400)
        panel.contentView = contentContainer
        panel.isReleasedWhenClosed = false
        panel.center()
        panel.setFrameAutosaveName("EditorWindow")

        editorWindow = panel
        updateEditorKeyState()

        applyWindowAppearance()

        // Show window on launch (as a floating overlay; does not switch Spaces).
        revealEditorWindow()
        return panel
    }

    /// Reveal the editor panel as a floating overlay on the CURRENT Space – including over
    /// another app's full-screen Space – without switching Spaces. orderFrontRegardless()
    /// plus makeKey() (instead of NSApp.activate(ignoringOtherApps:)) is what keeps us on
    /// the current Space; the .nonactivatingPanel style lets the panel take keyboard focus
    /// without activating the app. Menu key-equivalents still work because the panel is key.
    private func revealEditorWindow() {
        guard let window = editorWindow else { return }
        windowWasVisible = true
        window.orderFrontRegardless()
        window.makeKey()
        updateDockVisibility()
        updateEditorKeyState()
    }

    private func updateEditorKeyState() {
        let isKey = isEditorWindowKey
        guard let controller = editorCoordinator?.controller, controller.isWindowKey != isKey else { return }
        controller.isWindowKey = isKey
    }

    private func applyWindowAppearance() {
        let resolved = SyntaxHighlightCoordinator.resolvedTheme()
        let appearance = NSAppearance(named: resolved.isDark ? .darkAqua : .aqua)
        editorWindow?.appearance = appearance
        settingsWindow?.appearance = appearance
        (editorWindow?.contentView as? EditorContentContainer)?.applyTint(
            resolved.background,
            isDark: resolved.isDark
        )
        globalSearchController?.applyTheme(resolved)
    }

    @objc func toggleWindow() {
        guard let window = editorWindow else { return }

        // Option double-tap is a pure open/close on visibility: if the panel is on screen
        // (focused or not) it hides; otherwise it shows and takes focus.
        if window.isVisible {
            globalSearchController?.dismiss()
            autosaveAllAsync()
            windowWasVisible = false
            window.orderOut(nil)
            updateDockVisibility()
        } else {
            revealEditorWindow()
        }
    }

    /// Double-tap Command, scoped to whatever is already on screen – it never summons a
    /// hidden panel (only the configured double-tap Option does that):
    /// - Notepad is focused → hand keyboard focus back to the previously active app.
    /// - Notepad is visible but not focused → make it the active window.
    /// - Notepad is hidden → do nothing.
    func commandTapAction() {
        guard let window = editorWindow else { return }
        if window.isKeyWindow {
            returnFocusToPreviousApp()
        } else if window.isVisible {
            revealEditorWindow()
        }
    }

    /// Hand keyboard focus back to the app that was active before Notepad, without hiding the
    /// (floating) panel. Re-activating that app can be a no-op if it was already frontmost,
    /// so we also order the panel out and straight back in *without* makeKey(): that drops
    /// key focus to the active app's window while keeping the panel on screen.
    private func returnFocusToPreviousApp() {
        guard let window = editorWindow else { return }
        if let bid = lastFrontmostBundleID,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
            app.activate()
        }
        window.orderOut(nil)
        window.orderFrontRegardless()
        updateEditorKeyState()
    }

    private func updateDockVisibility() {
        NSApp.setActivationPolicy(SettingsStore.shared.showInDock ? .regular : .accessory)
    }

    private func updateMenuBarVisibility() {
        statusItem.isVisible = SettingsStore.shared.showInMenuBar
    }

    // MARK: - Settings

    @objc func openSettings() {
        globalSearchController?.dismiss()
        let theme = SyntaxHighlightCoordinator.resolvedTheme()
        let window: NSWindow
        if let settingsWindow {
            window = settingsWindow
        } else {
            window = NSWindow(
                contentRect: NSRect(origin: .zero, size: SettingsView.idealSize),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = String(localized: "settings.title", defaultValue: "Notepad settings")
            window.contentViewController = NSHostingController(rootView: SettingsView())
            window.setContentSize(SettingsView.idealSize)
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(settingsWindowWillClose(_:)),
                name: NSWindow.willCloseNotification,
                object: window
            )
        }

        window.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func settingsWindowWillClose(_ notification: Notification) {
        // Restore focus after AppKit has finished closing Settings and choosing its next key window.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.settingsWindow?.isVisible == false,
                  let window = self.editorWindow, window.isVisible else { return }
            window.makeKey()
            self.restoreActiveEditorFocus()
        }
    }

    // MARK: - Main menu

    func setupMainMenu() {
        let builder = MenuBuilder(target: self)

        let recentMenu = NSMenu(title: String(localized: "statusbar.open_recent", defaultValue: "Open recent"))
        recentMenu.delegate = self
        recentFilesMenu = recentMenu

        let mainMenu = NSMenu()
        mainMenu.addItem(builder.buildAppMenuItem())
        mainMenu.addItem(builder.buildFileMenuItem(recentFilesMenu: recentMenu))
        mainMenu.addItem(builder.buildEditMenuItem())
        mainMenu.addItem(builder.buildViewMenuItem())
        mainMenu.addItem(builder.buildHelpMenuItem())
        NSApp.mainMenu = mainMenu
    }

    // MARK: - Menu actions

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    @objc func newTabAction() {
        editorCoordinator?.newTab()
    }

    @objc func openFileAction() {
        editorCoordinator?.openFile()
    }

    @objc func saveFileAction() {
        editorCoordinator?.saveFile()
    }

    @objc func saveFileAsAction() {
        editorCoordinator?.saveFileAs()
    }

    // MARK: - Autosave

    /// Autosave & reconciliation triggers:
    /// - Typing idle (3 s) and continuous ceiling (15 s) per file-backed tab in `EditorCoordinator`.
    /// - Losing key focus or hiding the HUD flushes eligible dirty tabs asynchronously.
    /// - Gaining key focus or activating the app re-arms dropped watchers and reconciles open files against disk/iCloud.
    /// - Sleep, power-off, and quit flush eligible local-ahead tabs synchronously and persist `session.json`.
    private func setupAutosave() {
        autosaveTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autosaveAllAsync() }
        }
        let nc = NotificationCenter.default
        let resignObs = nc.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: editorWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateEditorKeyState()
                self?.autosaveAllAsync()
            }
        }
        let becomeObs = nc.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: editorWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateEditorKeyState()
                self?.editorCoordinator?.reconcileAndFlushOnFocusGain()
            }
        }
        let appActiveObs = nc.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.editorCoordinator?.reconcileAndFlushOnFocusGain()
            }
        }
        windowKeyObservers.append(contentsOf: [resignObs, becomeObs, appActiveObs])

        let wsnc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.willPowerOffNotification] {
            let obs = wsnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.autosaveAllSynchronously()
                }
            }
            sleepObservers.append(obs)
        }
    }

    private func autosaveAllAsync() {
        editorCoordinator?.saveActiveTabCursor()
        TabStore.shared.saveAllAsync()
    }

    private func autosaveAllSynchronously() {
        editorCoordinator?.commitAllActiveCompositions()
        editorCoordinator?.saveActiveTabCursor()
        TabStore.shared.saveAll()
        TabStore.shared.saveSession()
    }

    @objc func findAction(_ sender: NSMenuItem) {
        guard let textView = editorCoordinator?.activeTextView() else { return }

        // Cmd+F toggles the in-tab find bar: close it if it's already showing.
        if sender.tag == Int(NSTextFinder.Action.showFindInterface.rawValue),
           textView.enclosingScrollView?.isFindBarVisible == true {
            let hideItem = NSMenuItem()
            hideItem.tag = Int(NSTextFinder.Action.hideFindInterface.rawValue)
            textView.performFindPanelAction(hideItem)
            return
        }

        textView.performFindPanelAction(sender)
    }

    @objc func toggleChecklistAction() {
        editorCoordinator?.activeTextView()?.toggleChecklist()
    }

    @objc func moveLineUpAction() {
        editorCoordinator?.activeTextView()?.moveLine(.up)
    }

    @objc func moveLineDownAction() {
        editorCoordinator?.activeTextView()?.moveLine(.down)
    }

    @objc func moveTabLeftAction() {
        guard canNavigateEditorTabs else { return }
        editorCoordinator?.moveTabLeft()
    }

    @objc func moveTabRightAction() {
        guard canNavigateEditorTabs else { return }
        editorCoordinator?.moveTabRight()
    }

    @objc func nextTabAction() {
        guard canNavigateEditorTabs else { return }
        editorCoordinator?.selectNextTab()
    }

    @objc func previousTabAction() {
        guard canNavigateEditorTabs else { return }
        editorCoordinator?.selectPreviousTab()
    }

    private var canNavigateEditorTabs: Bool {
        isEditorWindowKey && globalSearchController?.isVisible != true
    }

    var isEditorWindowKey: Bool {
        editorWindow?.isKeyWindow == true
    }

    @objc func focusPaneUpAction() {
        editorCoordinator?.focusPaneUp()
    }

    @objc func focusPaneDownAction() {
        editorCoordinator?.focusPaneDown()
    }

    private func installTabSwitchMonitor() {
        tabSwitchMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = event.window, window === self.editorWindow else { return event }
            return self.handleHUDKeyDown(event)
        }
    }

    func handleHUDKeyDown(_ event: NSEvent) -> NSEvent? {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == [.command], event.charactersIgnoringModifiers == "," {
            openSettings()
            return nil
        }

        if let search = globalSearchController, search.isVisible {
            if event.charactersIgnoringModifiers == "\u{1B}" {
                search.dismiss()
                return nil
            }
            if flags == [.command, .shift] {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "i":
                    search.moveSelection(by: -1)
                    return nil
                case "k":
                    search.moveSelection(by: 1)
                    return nil
                default:
                    break
                }
            }
            return event
        }

        // ⌃D – close the current tab (it autosaves first). Overrides the emacs
        // delete-forward binding inside the text view.
        if flags == [.control], event.charactersIgnoringModifiers?.lowercased() == "d" {
            if !event.isARepeat { editorCoordinator?.closeCurrentTab() }
            return nil
        }

        if flags == [.command, .option] {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "j":
                moveTabLeftAction()
                return nil
            case "l":
                moveTabRightAction()
                return nil
            default:
                break
            }
        }

        // ⇧⌘ navigation: ikjl move the insertion point like arrow keys; | / _ split.
        // (Tab switching and pane focus are ⌃⌘J/L and ⌃⌘I/K – handled as menu items.)
        if flags == [.command, .shift] {
            switch event.charactersIgnoringModifiers?.uppercased() {
            // ikjl as arrow keys: move the insertion point in the focused text view.
            case "I":
                return NSApp.sendAction(#selector(NSResponder.moveUp(_:)), to: nil, from: nil) ? nil : event
            case "K":
                return NSApp.sendAction(#selector(NSResponder.moveDown(_:)), to: nil, from: nil) ? nil : event
            case "J":
                return NSApp.sendAction(#selector(NSResponder.moveLeft(_:)), to: nil, from: nil) ? nil : event
            case "L":
                return NSApp.sendAction(#selector(NSResponder.moveRight(_:)), to: nil, from: nil) ? nil : event
            // Split panes (shifted punctuation matched here for reliability).
            case "|":
                editorCoordinator?.splitRight()
                return nil
            case "_":
                editorCoordinator?.splitDown()
                return nil
            default:
                break
            }
        }

        return event
    }

    @objc func selectTabByNumber(_ sender: NSMenuItem) {
        editorCoordinator?.selectTab(atIndex: sender.tag - 1)
    }

    @objc func splitRight() {
        editorCoordinator?.splitRight()
    }

    @objc func splitDown() {
        editorCoordinator?.splitDown()
    }

    @objc func increaseFontSize() {
        SettingsStore.shared.editorFontSize = min(36, SettingsStore.shared.editorFontSize + 1)
    }

    @objc func decreaseFontSize() {
        SettingsStore.shared.editorFontSize = max(8, SettingsStore.shared.editorFontSize - 1)
    }

    @objc func resetFontSize() {
        SettingsStore.shared.editorFontSize = 14
    }

    @objc func toggleLineNumbers() {
        SettingsStore.shared.showLineNumbers.toggle()
    }

    @objc func toggleWordWrap() {
        SettingsStore.shared.wordWrap.toggle()
    }

    @objc func togglePreviewAction() {
        editorCoordinator?.togglePreview()
    }

    @objc func openHelpURL(_ sender: NSMenuItem) {
        guard let urlString = sender.representedObject as? String,
              let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    private func currentSelectedTabID() -> TabID? {
        guard let focusedPaneId = editorCoordinator?.controller.focusedPaneId else { return nil }
        return editorCoordinator?.controller.selectedTab(inPane: focusedPaneId)?.id
    }

    private func trackTabSelection() {
        let selection = withObservationTracking {
            currentSelectedTabID()
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.trackTabSelection() }
        }
        if let selection, recentTabIDs.first != selection {
            let openIDs = Set(editorCoordinator?.controller.allTabIds ?? [])
            recentTabIDs.removeAll { $0 == selection || !openIDs.contains($0) }
            recentTabIDs.insert(selection, at: 0)
        }
    }

    private func openTabsByRecency() -> [Bonsplit.Tab] {
        guard let controller = editorCoordinator?.controller else { return [] }
        let openTabs = controller.allPaneIds.flatMap { controller.tabs(inPane: $0) }
        var openByID = Dictionary(uniqueKeysWithValues: openTabs.map { ($0.id, $0) })
        let current = currentSelectedTabID().map { [$0] } ?? []
        return (current + recentTabIDs + openTabs.map(\.id)).compactMap { openByID.removeValue(forKey: $0) }
    }

    private func restoreActiveEditorFocus() {
        guard let window = editorWindow,
              let id = currentSelectedTabID(),
              let textView = editorCoordinator?.editorState(for: id)?.textView,
              textView.window === window, !textView.isHiddenOrHasHiddenAncestor else { return }
        window.makeFirstResponder(textView)
    }

    @objc func globalSearchAction() {
        guard let window = editorWindow as? EditorPanel, let editorCoordinator else { return }
        if !window.isVisible || !window.isKeyWindow {
            revealEditorWindow()
        }

        let controller: GlobalSearchController
        if let existing = globalSearchController {
            controller = existing
        } else {
            controller = GlobalSearchController()
            controller.tabsProvider = {
                TabStore.shared.tabs.map { GlobalSearch.Source(id: $0.id, name: $0.name, content: $0.content) }
            }
            controller.openTabsProvider = { [weak self] in self?.openTabsByRecency() ?? [] }
            controller.onVisibilityChange = { [weak window] isVisible in window?.isSearchPresented = isVisible }
            controller.restoreEditorFocus = { [weak self] in self?.restoreActiveEditorFocus() }
            controller.onActivate = { [weak self, weak editorCoordinator, weak window] selection in
                guard let editorCoordinator else { return }
                switch selection {
                case .tab(let id):
                    guard editorCoordinator.controller.allTabIds.contains(id) else { return }
                    if self?.currentSelectedTabID() != id {
                        editorCoordinator.controller.selectTab(id)
                    }
                case .recentFile(let url):
                    editorCoordinator.openFile(url: url)
                case .match(let id, let range):
                    editorCoordinator.revealMatch(tabStoreID: id, range: range)
                    if let tab = self?.currentSelectedTabID(),
                       let editor = editorCoordinator.editorState(for: tab)?.textView,
                       window?.firstResponder !== editor {
                        // A newly selected tab may still be mounting its scroll view.
                        window?.pendingSearchReveal = editor
                    }
                }
            }
            globalSearchController = controller
        }
        controller.toggle(over: window, tabBarHeight: editorCoordinator.controller.configuration.appearance.tabBarHeight)
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentFilesMenu else { return }
        populateRecentFilesMenu(menu)
    }

    private func populateRecentFilesMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let recentURLs = NSDocumentController.shared.recentDocumentURLs
        if recentURLs.isEmpty {
            let emptyItem = NSMenuItem(title: String(localized: "statusbar.no_recent_files", defaultValue: "No recent files"), action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
            return
        }

        for url in recentURLs {
            let item = NSMenuItem(title: url.path, action: #selector(openRecentFile(_:)), keyEquivalent: "")
            item.target = self
            item.toolTip = url.path
            item.representedObject = url
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let clearItem = NSMenuItem(title: String(localized: "statusbar.clear_menu", defaultValue: "Clear menu"), action: #selector(clearRecentFiles), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)
    }

    @objc private func openRecentFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        showWindowAndOpen(url: url)
    }

    @objc private func clearRecentFiles() {
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    private static func characterForKeyCode(_ keyCode: UInt16) -> String? {
        let map: [UInt16: String] = [
            0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x",
            8: "c", 9: "v", 11: "b", 12: "q", 13: "w", 14: "e", 15: "r",
            16: "y", 17: "t", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
            23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
            30: "]", 31: "o", 32: "u", 33: "[", 34: "i", 35: "p", 37: "l",
            38: "j", 39: "'", 40: "k", 41: ";", 42: "\\", 43: ",", 44: "/",
            45: "n", 46: "m", 47: ".",
        ]
        return map[keyCode]
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(moveTabLeftAction), #selector(moveTabRightAction),
             #selector(nextTabAction), #selector(previousTabAction):
            return canNavigateEditorTabs
        default:
            break
        }
        if menuItem.action == #selector(toggleLineNumbers) {
            menuItem.state = SettingsStore.shared.showLineNumbers ? .on : .off
        }
        if menuItem.action == #selector(toggleWordWrap) {
            menuItem.state = SettingsStore.shared.wordWrap ? .on : .off
        }
        if menuItem.action == #selector(togglePreviewAction) {
            let isMarkdown = editorCoordinator?.isCurrentTabMarkdown ?? false
            if isMarkdown, let tabID = currentSelectedTabID() {
                menuItem.state = editorCoordinator?.isPreviewActive(for: tabID) ?? false ? .on : .off
            } else {
                menuItem.state = .off
            }
            return isMarkdown
        }
        return true
    }
}
