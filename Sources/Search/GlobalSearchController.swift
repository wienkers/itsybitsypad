import AppKit
import Bonsplit

@MainActor
final class GlobalSearchController {
    var tabsProvider: () -> [GlobalSearch.Source] = { [] }
    var openTabsProvider: () -> [Tab] = { [] }
    var onActivate: ((GlobalSearchView.Selection) -> Void)?
    var onVisibilityChange: ((Bool) -> Void)?
    var restoreEditorFocus: (() -> Void)?

    private let contentView = GlobalSearchView()
    private var overlay: SearchOverlay?
    private var resignObserver: NSObjectProtocol?

    var isVisible: Bool { overlay != nil }

    func toggle(over parent: NSWindow, tabBarHeight: CGFloat) {
        if isVisible {
            dismiss()
        } else {
            present(over: parent, tabBarHeight: tabBarHeight)
        }
    }

    private func present(over parent: NSWindow, tabBarHeight: CGFloat) {
        guard let parentContent = parent.contentView else { return }
        let overlay = SearchOverlay(frame: parentContent.bounds, tabBarHeight: tabBarHeight)
        overlay.onDismiss = { [weak self] in self?.dismiss() }
        overlay.glass.contentView = contentView

        contentView.tabsProvider = { [weak self] in self?.tabsProvider() ?? [] }
        contentView.onClose = { [weak self] in self?.dismiss() }
        contentView.onActivate = { [weak self] selection in
            guard let self else { return }
            self.dismiss(restoreFocus: false)
            self.onActivate?(selection)
            self.restoreEditorFocus?()
        }

        self.overlay = overlay
        applyTheme(SyntaxHighlightCoordinator.resolvedTheme())
        if let container = parentContent as? EditorContentContainer {
            container.addEditorContent(overlay)
        } else {
            parentContent.addSubview(overlay, positioned: .above, relativeTo: nil)
        }
        overlay.layoutSubtreeIfNeeded()
        onVisibilityChange?(true)
        let openFilePaths = Set(TabStore.shared.tabs.compactMap { $0.fileURL?.standardizedFileURL.path })
        let filteredRecents = NSDocumentController.shared.recentDocumentURLs.filter {
            !openFilePaths.contains($0.standardizedFileURL.path)
        }
        contentView.prepareForDisplay(
            openTabs: openTabsProvider(), recentURLs: filteredRecents
        )

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: parent, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
    }

    func dismiss(restoreFocus: Bool = true) {
        guard let overlay else { return }
        self.overlay = nil
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }

        // End search field editing before removing its field editor from the responder chain.
        overlay.window?.makeFirstResponder(nil)
        contentView.cancelSearch()
        overlay.glass.contentView = nil
        overlay.removeFromSuperview()
        onVisibilityChange?(false)
        if restoreFocus {
            restoreEditorFocus?()
        }
    }

    func moveSelection(by offset: Int) {
        contentView.moveSelection(by: offset)
    }

    func applyTheme(_ theme: EditorTheme) {
        overlay?.glass.tintColor = theme.background.withAlphaComponent(theme.isDark ? 0.30 : 0.24)
    }
}

private final class SearchOverlay: NSView {
    let glass = NSGlassEffectView()
    var onDismiss: (() -> Void)?
    private let tabBarHeight: CGFloat

    override var isFlipped: Bool { true }

    init(frame: NSRect, tabBarHeight: CGFloat) {
        self.tabBarHeight = tabBarHeight
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.13).cgColor

        glass.cornerRadius = 14
        addSubview(glass)
        needsLayout = true
    }

    required init?(coder: NSCoder) { nil }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = max(0, min(540, bounds.width - 24))
        let height = max(0, min(380, bounds.height - tabBarHeight - 22))
        glass.frame = NSRect(x: (bounds.width - width) / 2, y: tabBarHeight + 10, width: width, height: height)
        glass.contentView?.setFrameSize(glass.bounds.size)
    }

    override func mouseDown(with event: NSEvent) {
        if !glass.frame.contains(convert(event.locationInWindow, from: nil)) {
            onDismiss?()
        }
    }
}
