import Cocoa

struct TabData: Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var content: String
    var language: String
    var fileURL: URL?
    var bookmark: Data?
    var languageLocked: Bool
    var isDirty: Bool
    var cursorPosition: Int
    var lastModified: Date
    var needsLanguageDetection = false

    init(
        id: UUID = UUID(),
        name: String = String(localized: "tab.untitled", defaultValue: "Untitled"),
        content: String = "",
        language: String = "plain",
        fileURL: URL? = nil,
        bookmark: Data? = nil,
        languageLocked: Bool = false,
        isDirty: Bool = false,
        cursorPosition: Int = 0,
        lastModified: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.content = content
        self.language = language
        self.fileURL = fileURL
        self.bookmark = bookmark
        self.languageLocked = languageLocked
        self.isDirty = isDirty
        self.cursorPosition = cursorPosition
        self.lastModified = lastModified
    }
}

extension TabData: Codable {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        content = try c.decode(String.self, forKey: .content)
        language = try c.decode(String.self, forKey: .language)
        fileURL = try c.decodeIfPresent(URL.self, forKey: .fileURL)
        bookmark = try c.decodeIfPresent(Data.self, forKey: .bookmark)
        languageLocked = try c.decode(Bool.self, forKey: .languageLocked)
        isDirty = try c.decodeIfPresent(Bool.self, forKey: .isDirty) ?? false
        cursorPosition = try c.decode(Int.self, forKey: .cursorPosition)
        lastModified = try c.decodeIfPresent(Date.self, forKey: .lastModified) ?? .distantPast
        needsLanguageDetection = try c.decodeIfPresent(Bool.self, forKey: .needsLanguageDetection)
            ?? (lastModified == .distantPast)
    }
}

struct RestoredFileConflict: Sendable {
    let tabID: UUID
    let tabName: String
    let fileURL: URL
    let diskContent: String
}

class TabStore: ObservableObject {
    static let shared = TabStore()

    @Published var tabs: [TabData] = []
    @Published var selectedTabID: UUID?
    private(set) var savedLayout: LayoutNode?
    var currentLayout: LayoutNode?
    private(set) var pendingDiskReconciliation = Set<UUID>()

    private var saveDebounceWork: DispatchWorkItem?
    private var languageDetectWork: [UUID: DispatchWorkItem] = [:]
    private var detectionRevisions: [UUID: UInt64] = [:]
    private var nextDetectionRevision: UInt64 = 0
    private var contentRevisions: [UUID: UInt64] = [:]
    private var statsCache: [UUID: (revision: UInt64, content: String, stats: TabStats)] = [:]
    private let persistence = SessionPersistence()
    private let sessionURL: URL

    var selectedTab: TabData? {
        tabs.first { $0.id == selectedTabID }
    }

    init(sessionURL: URL? = nil) {
        if let sessionURL {
            self.sessionURL = sessionURL
        } else {
            let supportDirectory = LegacyMigration.notepadSupportDirectory
            try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
            self.sessionURL = supportDirectory.appendingPathComponent("session.json")
        }

        let isFirstLaunch = !FileManager.default.fileExists(atPath: self.sessionURL.path)

        restoreSession()

        if tabs.isEmpty {
            if isFirstLaunch {
                addWelcomeTab()
            } else {
                addNewTab()
            }
        }
    }

    // MARK: - Tab operations

    func addNewTab() {
        let tab = TabData()
        tabs.append(tab)
        selectedTabID = tab.id
        scheduleSave()
    }

    static var welcomeContent: String {
        String(localized: "welcome.content", defaultValue: """
        # Welcome to Notepad

        A scratchpad for notes, ideas and code.

        - Double-tap left Option (⌥) to show or hide Notepad.
        - Double-tap Command (⌘) to switch focus between Notepad and your previous app while the scratchpad stays visible.
        - Open a new tab with ⌘T, or split the editor into panes from the View menu.
        - Type `- [ ]` to start a checklist. Click a checkbox or press ⌘Return to toggle it.
        - Paste a code snippet to try automatic language detection and syntax highlighting.
        """)
    }

    func addWelcomeTab() {
        let tab = TabData(
            name: String(localized: "welcome.tab_name", defaultValue: "Welcome to Notepad"),
            content: Self.welcomeContent,
            language: "markdown"
        )
        tabs.append(tab)
        selectedTabID = tab.id
        scheduleSave()
    }

    func closeTab(id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if let url = tabs[index].fileURL {
            url.stopAccessingSecurityScopedResource()
        }
        cancelDetection(id: id)
        pendingDiskReconciliation.remove(id)
        contentRevisions.removeValue(forKey: id)
        statsCache.removeValue(forKey: id)
        tabs.remove(at: index)

        if selectedTabID == id {
            if tabs.isEmpty {
                addNewTab()
            } else {
                let newIndex = min(index, tabs.count - 1)
                selectedTabID = tabs[newIndex].id
            }
        }
        scheduleSave()
    }

    func updateContent(id: UUID, content: String) {
        updateContent(id: id, content: content, knownCharacterEdit: false)
    }

    func updateContent(id: UUID, content: String, knownCharacterEdit: Bool) {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              knownCharacterEdit || tabs[index].content != content else { return }
        contentRevisions[id, default: 0] &+= 1
        statsCache.removeValue(forKey: id)

        // Batch mutations into a single array setter to fire @Published once
        var tab = tabs[index]
        tab.content = content
        // Scratch tab emptied back to its initial state has no real changes to preserve.
        tab.isDirty = !(tab.fileURL == nil && content.isEmpty)
        tab.lastModified = Date()
        tab.needsLanguageDetection = !tab.languageLocked

        // Auto-name from first line when no file
        if tab.fileURL == nil {
            tab.name = Self.title(for: content)
        }

        tabs[index] = tab

        // Auto-detect language if not locked (debounced to avoid per-keystroke cost)
        if !tab.languageLocked {
            scheduleLanguageDetection(id: tab.id, content: content, name: tab.name, fileURL: tab.fileURL)
        }

        scheduleSave()
    }

    private static func title(for content: String) -> String {
        var prefix: Substring = content[content.startIndex..<content.startIndex]
        var start: String.Index?
        var count = 0
        var hasMoreText = false
        var index = content.startIndex
        while index < content.endIndex {
            let character = content[index]
            if character.isNewline { break }
            let next = content.index(after: index)
            if start == nil, !character.isWhitespace { start = index }
            if let start {
                if count < 30 {
                    prefix = content[start..<next]
                    count += 1
                    if count == 30, !character.isWhitespace { break }
                } else if !character.isWhitespace {
                    hasMoreText = true
                    break
                }
            }
            index = next
        }
        guard start != nil else { return String(localized: "tab.untitled", defaultValue: "Untitled") }
        if hasMoreText { return String(prefix) }
        while prefix.last?.isWhitespace == true { prefix.removeLast() }
        return String(prefix)
    }

    func stats(for tab: TabData) -> TabStats {
        let revision = contentRevisions[tab.id, default: 0]
        if let cached = statsCache[tab.id], cached.revision == revision, cached.content == tab.content {
            return cached.stats
        }
        let stats = TabStats.compute(content: tab.content)
        statsCache[tab.id] = (revision, tab.content, stats)
        return stats
    }

    /// Fires when auto-detection changes a tab's language: (tabID, newLanguage).
    var onLanguageDetected: ((UUID, String) -> Void)?

    private func cancelDetection(id: UUID) {
        languageDetectWork.removeValue(forKey: id)?.cancel()
        detectionRevisions.removeValue(forKey: id)
    }

    private func scheduleLanguageDetection(
        id: UUID, content: String, name: String?, fileURL: URL?,
        delay: TimeInterval = 1, lockResult: Bool = false
    ) {
        cancelDetection(id: id)
        guard let index = tabs.firstIndex(where: { $0.id == id }), !tabs[index].languageLocked else { return }
        if !tabs[index].needsLanguageDetection { tabs[index].needsLanguageDetection = true }
        nextDetectionRevision &+= 1
        let revision = nextDetectionRevision
        detectionRevisions[id] = revision
        let work = LanguageDetector.shared.detectionWork(text: content, name: name, fileURL: fileURL) { [weak self] result in
            guard let self, self.detectionRevisions[id] == revision else { return }
            self.cancelDetection(id: id)
            guard let index = self.tabs.firstIndex(where: { $0.id == id }),
                  !self.tabs[index].languageLocked else { return }
            let changed = self.tabs[index].language != result.lang
            let lockChanged = self.tabs[index].languageLocked != lockResult
            var tab = self.tabs[index]
            tab.language = result.lang
            tab.languageLocked = lockResult
            tab.needsLanguageDetection = false
            self.tabs[index] = tab
            if changed || lockChanged { self.onLanguageDetected?(id, result.lang) }
            self.scheduleSave()
        }
        languageDetectWork[id] = work
        LanguageDetector.queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func updateLanguage(id: UUID, language: String) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        cancelDetection(id: id)
        tabs[index].language = language
        tabs[index].languageLocked = true
        tabs[index].needsLanguageDetection = false
        tabs[index].lastModified = Date()
        scheduleSave()
    }

    func unlockLanguage(id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[index].languageLocked = false
        tabs[index].lastModified = Date()
        let tab = tabs[index]
        scheduleLanguageDetection(id: id, content: tab.content, name: tab.name, fileURL: tab.fileURL)
        scheduleSave()
    }

    func updateCursorPosition(id: UUID, position: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        guard tabs[index].cursorPosition != position else { return }
        tabs[index].cursorPosition = position
        scheduleSave()
    }

    // MARK: - File operations

    @discardableResult
    func saveFile(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }

        if let fileURL = tabs[index].fileURL {
            do {
                try tabs[index].content.write(to: fileURL, atomically: true, encoding: .utf8)
                pendingDiskReconciliation.remove(id)
                tabs[index].isDirty = false
                scheduleSave()
                return true
            } catch {
                NSLog("Failed to save file: \(error)")
                return false
            }
        } else {
            return saveFileAs(id: id)
        }
    }

    @discardableResult
    func saveFileAs(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = tabs[index].name
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url,
              let index = tabs.firstIndex(where: { $0.id == id }) else { return false }

        do {
            try tabs[index].content.write(to: url, atomically: true, encoding: .utf8)
            pendingDiskReconciliation.remove(id)
            tabs[index].fileURL = url
            tabs[index].name = url.lastPathComponent
            tabs[index].isDirty = false
            tabs[index].bookmark = try? url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )

            if let lang = LanguageDetector.shared.detectFromExtension(name: url.lastPathComponent) {
                cancelDetection(id: id)
                let languageChanged = tabs[index].language != lang
                tabs[index].language = lang
                tabs[index].languageLocked = true
                tabs[index].needsLanguageDetection = false
                if languageChanged { onLanguageDetected?(id, lang) }
            } else if !tabs[index].languageLocked {
                scheduleLanguageDetection(id: id, content: tabs[index].content, name: nil, fileURL: url)
            }

            scheduleSave()
            return true
        } catch {
            NSLog("Failed to save file: \(error)")
            return false
        }
    }

    func openFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK else { return }

        for url in panel.urls {
            openFile(url: url)
        }
    }

    func openFile(url: URL) {
        // Check if already open
        if let existing = tabs.firstIndex(where: { $0.fileURL == url }) {
            selectedTabID = tabs[existing].id
            return
        }

        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            let name = url.lastPathComponent
            let lang = LanguageDetector.shared.detectFromExtension(name: name)
            let bookmarkData = try? url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )

            let tab = TabData(
                name: name,
                content: content,
                language: lang ?? "plain",
                fileURL: url,
                bookmark: bookmarkData,
                languageLocked: lang != nil
            )
            tabs.append(tab)
            selectedTabID = tab.id
            if lang == nil {
                scheduleLanguageDetection(id: tab.id, content: content, name: nil, fileURL: url,
                                          delay: 0, lockResult: true)
            }
            scheduleSave()
        } catch {
            NSLog("Failed to open file: \(error)")
        }
    }

    func reloadFromDisk(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              let fileURL = tabs[index].fileURL else { return false }

        do {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            replaceFromDisk(id: id, content: content)
            return true
        } catch {
            NSLog("Failed to reload file from disk: \(error)")
            return false
        }
    }

    func replaceFromDisk(id: UUID, content: String) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        pendingDiskReconciliation.remove(id)
        var tab = tabs[index]
        if tab.content != content {
            contentRevisions[id, default: 0] &+= 1
            statsCache.removeValue(forKey: id)
            tab.content = content
            tab.needsLanguageDetection = !tab.languageLocked
        }
        tab.isDirty = false
        tabs[index] = tab
        if tab.needsLanguageDetection {
            scheduleLanguageDetection(id: id, content: content, name: tab.name, fileURL: tab.fileURL)
        }
        scheduleSave()
    }

    func moveTab(from sourceIndex: Int, to destinationIndex: Int) {
        guard sourceIndex != destinationIndex,
              tabs.indices.contains(sourceIndex),
              destinationIndex >= 0, destinationIndex <= tabs.count else { return }
        let tab = tabs.remove(at: sourceIndex)
        let insertAt = destinationIndex > sourceIndex ? destinationIndex - 1 : destinationIndex
        tabs.insert(tab, at: insertAt)
        scheduleSave()
    }

    // MARK: - Session persistence

    func scheduleSave() {
        saveDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.saveDebounceWork = nil
                self.persistSession(wait: false)
            }
        }
        saveDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    func saveSession() {
        MainActor.assumeIsolated { persistSession(wait: true) }
    }

    @MainActor
    private func persistSession(wait: Bool) {
        saveDebounceWork?.cancel()
        saveDebounceWork = nil
        let snapshot = sessionSnapshot()
        if wait { persistence.flush(snapshot, to: sessionURL) }
        else { persistence.enqueue(snapshot, to: sessionURL) }
    }

    @MainActor
    private func sessionSnapshot() -> SessionData {
        SessionData(tabs: tabs, selectedTabID: selectedTabID, layout: currentLayout)
    }

    /// Autosave everything: write any dirty file-backed tabs to disk (excluding unrestored/unreconciled
    /// disk conflicts) and snapshot the session (which captures scratch-tab content).
    func saveAll() {
        let dirtyFileIDs = tabs.filter {
            $0.fileURL != nil && $0.isDirty && !pendingDiskReconciliation.contains($0.id)
        }.map { $0.id }
        for id in dirtyFileIDs {
            saveFile(id: id)
        }
        MainActor.assumeIsolated { persistSession(wait: false) }
    }

    func allowAutosaveAfterConflictKeepLocal(id: UUID) {
        pendingDiskReconciliation.remove(id)
    }

    @MainActor
    func reconcileRestoredFiles(
        onCleanReload: (@MainActor (UUID, String) -> Void)? = nil,
        onDirtyConflict: (@MainActor (RestoredFileConflict) -> Void)? = nil
    ) {
        let pending = tabs.compactMap { tab -> (id: UUID, url: URL, snapshot: String)? in
            guard pendingDiskReconciliation.contains(tab.id), let url = tab.fileURL else { return nil }
            return (tab.id, url, tab.content)
        }
        guard !pending.isEmpty else { return }
        Task { @MainActor [weak self] in
            let reads = await Task.detached(priority: .utility) {
                pending.map { item in
                    (
                        id: item.id,
                        url: item.url,
                        snapshotContent: item.snapshot,
                        diskContent: try? String(contentsOf: item.url, encoding: .utf8)
                    )
                }
            }.value
            self?.applyReconciledDiskReads(reads, onCleanReload: onCleanReload, onDirtyConflict: onDirtyConflict)
        }
    }

    @MainActor
    func reconcileRestoredFilesSynchronously(
        onCleanReload: ((UUID, String) -> Void)? = nil,
        onDirtyConflict: ((RestoredFileConflict) -> Void)? = nil
    ) {
        let reads = tabs.compactMap { tab -> (id: UUID, url: URL, snapshotContent: String, diskContent: String?)? in
            guard pendingDiskReconciliation.contains(tab.id), let url = tab.fileURL else { return nil }
            return (tab.id, url, tab.content, try? String(contentsOf: url, encoding: .utf8))
        }
        applyReconciledDiskReads(reads, onCleanReload: onCleanReload, onDirtyConflict: onDirtyConflict)
    }

    @MainActor
    private func applyReconciledDiskReads(
        _ reads: [(id: UUID, url: URL, snapshotContent: String, diskContent: String?)],
        onCleanReload: ((UUID, String) -> Void)?,
        onDirtyConflict: ((RestoredFileConflict) -> Void)?
    ) {
        for read in reads {
            guard pendingDiskReconciliation.contains(read.id),
                  let index = tabs.firstIndex(where: { $0.id == read.id }),
                  tabs[index].fileURL == read.url else { continue }
            guard let diskContent = read.diskContent else {
                if !tabs[index].isDirty {
                    tabs[index].isDirty = true
                    scheduleSave()
                }
                continue
            }
            if diskContent == tabs[index].content {
                pendingDiskReconciliation.remove(read.id)
                if tabs[index].isDirty {
                    tabs[index].isDirty = false
                    scheduleSave()
                }
            } else if !tabs[index].isDirty, tabs[index].content == read.snapshotContent {
                pendingDiskReconciliation.remove(read.id)
                replaceFromDisk(id: read.id, content: diskContent)
                onCleanReload?(read.id, diskContent)
            } else {
                onDirtyConflict?(RestoredFileConflict(
                    tabID: read.id,
                    tabName: tabs[index].name,
                    fileURL: read.url,
                    diskContent: diskContent
                ))
            }
        }
    }

    private func restoreSession() {
        guard let data = try? Data(contentsOf: sessionURL),
              let session = try? JSONDecoder().decode(SessionData.self, from: data)
        else { return }

        tabs = session.tabs
        let tabIDs = Set(tabs.map(\.id))
        selectedTabID = session.selectedTabID.flatMap { tabIDs.contains($0) ? $0 : nil } ?? tabs.first?.id
        savedLayout = session.layout?.pruningEmptyPanes(keeping: tabIDs)
        currentLayout = savedLayout

        // Resolve security-scoped bookmarks for file-backed tabs
        for index in tabs.indices {
            guard let bookmarkData = tabs[index].bookmark else { continue }
            var isStale = false
            guard let resolvedURL = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) else { continue }
            _ = resolvedURL.startAccessingSecurityScopedResource()
            tabs[index].fileURL = resolvedURL
            if isStale {
                tabs[index].bookmark = try? resolvedURL.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            }
        }

        // Mark restored file-backed tabs for offline disk reconciliation before saveAll() writes them.
        pendingDiskReconciliation = Set(tabs.compactMap { $0.fileURL != nil ? $0.id : nil })

        // Keep persisted formats visible immediately. Revalidate legacy snapshots
        // and file extensions that disagree with the saved format.
        for tab in tabs where !tab.languageLocked && !tab.content.isEmpty {
            let extensionLanguage = tab.fileURL.flatMap {
                LanguageDetector.shared.detectFromExtension(name: $0.lastPathComponent)
            }
            if tab.needsLanguageDetection || extensionLanguage.map({ $0 != tab.language }) == true {
                scheduleLanguageDetection(id: tab.id, content: tab.content, name: tab.name, fileURL: tab.fileURL)
            }
        }
    }
}

private final class SessionPersistence {
    private let queue = DispatchQueue(label: "Notepad.SessionPersistence", qos: .utility)
    private var lastWritten: SessionData?

    func enqueue(_ snapshot: SessionData, to url: URL) {
        queue.async { self.write(snapshot, to: url) }
    }

    func flush(_ snapshot: SessionData, to url: URL) {
        let work = DispatchWorkItem { self.write(snapshot, to: url) }
        queue.async(execute: work)
        work.wait()
    }

    private func write(_ snapshot: SessionData, to url: URL) {
        guard snapshot != lastWritten || !FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: url, options: .atomic)
            lastWritten = snapshot
        } catch {
            NSLog("Failed to save session: %@", error.localizedDescription)
        }
    }
}

struct SessionData: Codable, Equatable, Sendable {
    let tabs: [TabData]
    let selectedTabID: UUID?
    var layout: LayoutNode?
}

indirect enum LayoutNode: Codable, Equatable, Sendable {
    case pane(PaneNodeData)
    case split(SplitNodeData)

    func pruningEmptyPanes(keeping validTabIDs: Set<UUID>) -> LayoutNode? {
        switch self {
        case .pane(let pane):
            let tabIDs = pane.tabIDs.filter { validTabIDs.contains($0) }
            guard !tabIDs.isEmpty else { return nil }
            let selection = pane.selectedTabID.flatMap { tabIDs.contains($0) ? $0 : nil }
            return .pane(PaneNodeData(tabIDs: tabIDs, selectedTabID: selection))

        case .split(let split):
            let first = split.first.pruningEmptyPanes(keeping: validTabIDs)
            let second = split.second.pruningEmptyPanes(keeping: validTabIDs)
            guard let first, let second else { return first ?? second }
            return .split(SplitNodeData(
                orientation: split.orientation,
                dividerPosition: split.dividerPosition,
                first: first,
                second: second
            ))
        }
    }
}

struct PaneNodeData: Codable, Equatable, Sendable {
    let tabIDs: [UUID]
    let selectedTabID: UUID?
}

struct SplitNodeData: Codable, Equatable, Sendable {
    let orientation: String
    let dividerPosition: Double
    let first: LayoutNode
    let second: LayoutNode
}
