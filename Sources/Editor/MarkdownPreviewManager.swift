import Foundation
import Bonsplit

final class MarkdownPreviewManager {
    private var previewingTabs: Set<TabID> = []
    private var htmlCache: [TabID: String] = [:]
    private var baseURLCache: [TabID: URL] = [:]
    private var pending: [TabID: DispatchWorkItem] = [:]
    private var generations: [TabID: UInt64] = [:]
    private var nextGeneration: UInt64 = 0

    deinit {
        for work in pending.values { work.cancel() }
    }

    func isActive(for tabID: TabID) -> Bool { previewingTabs.contains(tabID) }

    func html(for tabID: TabID) -> String? { htmlCache[tabID] }

    func baseURL(for tabID: TabID) -> URL? { baseURLCache[tabID] }

    @discardableResult
    func toggle(for tabID: TabID, language: String?, content: String, fileURL: URL?, theme: EditorTheme) -> Bool {
        toggle(for: tabID, language: language, content: content, fileURL: fileURL, theme: theme, onChange: nil)
    }

    @discardableResult
    func toggle(for tabID: TabID, language: String?, content: String, fileURL: URL?, theme: EditorTheme,
                onChange: (() -> Void)?) -> Bool {
        if previewingTabs.contains(tabID) {
            removeTab(tabID)
            return false
        }
        guard language == "markdown" else { return false }

        previewingTabs.insert(tabID)
        baseURLCache[tabID] = fileURL?.deletingLastPathComponent()
        if let onChange {
            enqueue(tabID, content: content, fileURL: fileURL, theme: theme, delay: 0, onChange: onChange)
        } else {
            renderImmediately(tabID, content: content, fileURL: fileURL, theme: theme)
        }
        return true
    }

    func scheduleUpdate(for tabID: TabID, content: String, fileURL: URL?, theme: EditorTheme,
                        onChange: (() -> Void)? = nil) {
        guard previewingTabs.contains(tabID) else { return }
        enqueue(tabID, content: content, fileURL: fileURL, theme: theme, delay: 0.3, onChange: onChange)
    }

    func renderAll(tabs: [(id: TabID, content: String, fileURL: URL?)], theme: EditorTheme,
                   onChange: (() -> Void)? = nil) {
        for tab in tabs where previewingTabs.contains(tab.id) {
            if let onChange {
                enqueue(tab.id, content: tab.content, fileURL: tab.fileURL, theme: theme, delay: 0, onChange: onChange)
            } else {
                renderImmediately(tab.id, content: tab.content, fileURL: tab.fileURL, theme: theme)
            }
        }
    }

    func removeTab(_ tabID: TabID) {
        cancelRender(tabID)
        previewingTabs.remove(tabID)
        htmlCache.removeValue(forKey: tabID)
        baseURLCache.removeValue(forKey: tabID)
    }

    @discardableResult
    func exitIfNotMarkdown(for tabID: TabID, language: String) -> Bool {
        guard language != "markdown", previewingTabs.contains(tabID) else { return false }
        removeTab(tabID)
        return true
    }

    private func cancelRender(_ tabID: TabID) {
        pending.removeValue(forKey: tabID)?.cancel()
        generations.removeValue(forKey: tabID)
    }

    private func renderImmediately(_ tabID: TabID, content: String, fileURL: URL?, theme: EditorTheme) {
        cancelRender(tabID)
        htmlCache[tabID] = MarkdownRenderer.shared.render(markdown: content, theme: theme)
        baseURLCache[tabID] = fileURL?.deletingLastPathComponent()
    }

    private func enqueue(_ tabID: TabID, content: String, fileURL: URL?, theme: EditorTheme,
                         delay: TimeInterval, onChange: (() -> Void)?) {
        cancelRender(tabID)
        nextGeneration &+= 1
        let generation = nextGeneration
        generations[tabID] = generation
        let style = MarkdownRenderer.Style(theme: theme)
        let work = DispatchWorkItem { [weak self] in
            let html = MarkdownRenderer.shared.render(markdown: content, style: style)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generations[tabID] == generation, self.isActive(for: tabID) else { return }
                self.pending.removeValue(forKey: tabID)
                self.htmlCache[tabID] = html
                self.baseURLCache[tabID] = fileURL?.deletingLastPathComponent()
                onChange?()
            }
        }
        pending[tabID] = work
        MarkdownRenderer.queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
