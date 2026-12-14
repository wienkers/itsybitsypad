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
    var lastKnownDiskHash: String?
    var lastKnownDiskByteCount: Int?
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
        lastModified: Date = Date(),
        lastKnownDiskHash: String? = nil,
        lastKnownDiskByteCount: Int? = nil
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
        self.lastKnownDiskHash = lastKnownDiskHash
        self.lastKnownDiskByteCount = lastKnownDiskByteCount
    }

    var displayTitle: String {
        Self.strippingMarkdownExtension(from: name)
    }

    static func strippingMarkdownExtension(from title: String) -> String {
        guard title.count > 3, title.lowercased().hasSuffix(".md") else {
            return title
        }
        let stem = String(title.dropLast(3))
        guard !stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return title
        }
        return stem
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
        lastKnownDiskHash = try c.decodeIfPresent(String.self, forKey: .lastKnownDiskHash)
        lastKnownDiskByteCount = try c.decodeIfPresent(Int.self, forKey: .lastKnownDiskByteCount)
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

struct TabConflict: Equatable, Sendable {
    let tabID: UUID
    let fileURL: URL
    let diskData: Data
    let diskContent: String?
    let diskHash: String
    let cloudVersions: [CloudConflictVersion]
    let archiveReceipt: ConflictArchiveReceipt?

    var isICloudConflict: Bool { !cloudVersions.isEmpty }
    var isNonUTF8: Bool { diskContent == nil }
}

enum TabFileIssue: Equatable, Sendable {
    case conflict(TabConflict)
    case missingOnDisk(URL)
    case saveFailed(String)
}

class TabStore: ObservableObject {
    static let shared = TabStore()

    private struct InFlightSave {
        let token: UUID
        let revision: UInt64
        let url: URL
        let targetHash: String
        let cancellationToken: WriteCancellationToken
    }

    @Published var tabs: [TabData] = []
    @Published var selectedTabID: UUID?
    @Published private(set) var fileIssues: [UUID: TabFileIssue] = [:]
    private(set) var savedLayout: LayoutNode?
    var currentLayout: LayoutNode?
    private(set) var pendingDiskReconciliation = Set<UUID>()

    private var startupReadsInFlight = Set<UUID>()
    private var saveDebounceWork: DispatchWorkItem?
    private var languageDetectWork: [UUID: DispatchWorkItem] = [:]
    private var detectionRevisions: [UUID: UInt64] = [:]
    private var nextDetectionRevision: UInt64 = 0
    private var contentRevisions: [UUID: UInt64] = [:]
    private var ioEpochs: [UUID: UInt64] = [:]
    private var statsCache: [UUID: (revision: UInt64, content: String, stats: TabStats)] = [:]

    private var inFlightSaves: [UUID: InFlightSave] = [:]
    private var inFlightReads = Set<UUID>()
    private var needsFollowUpSave = Set<UUID>()
    private var pendingWatchRecheck = Set<UUID>()
    private var pendingZeroByteProbes: [UUID: DispatchWorkItem] = [:]
    private var isSessionPersistenceBlockedByFailedQuarantine = false

    private let persistence = SessionPersistence()
    private let sessionURL: URL
    let fileIO: DocumentFileIO
    let conflictArchive: ConflictArchive

    /// Fires when auto-detection changes a tab's language: (tabID, newLanguage).
    var onLanguageDetected: ((UUID, String) -> Void)?
    /// Fires on `@MainActor` when an external clean reload updates a tab's content: (tabID, newContent).
    var onExternalCleanReload: ((UUID, String) -> Void)?
    /// Fires on `@MainActor` after a file save writes to disk so watchers can ensure descriptor attachment.
    var onFileWritten: ((UUID, URL) -> Void)?

    var selectedTab: TabData? {
        tabs.first { $0.id == selectedTabID }
    }

    init(sessionURL: URL? = nil, fileIO: DocumentFileIO = CoordinatedDocumentFileIO.shared) {
        self.fileIO = fileIO
        let resolvedSessionURL: URL
        if let sessionURL {
            resolvedSessionURL = sessionURL
        } else {
            let supportDirectory = LegacyMigration.notepadSupportDirectory
            try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
            resolvedSessionURL = supportDirectory.appendingPathComponent("session.json")
        }
        self.sessionURL = resolvedSessionURL
        self.conflictArchive = ConflictArchive(supportDirectory: resolvedSessionURL.deletingLastPathComponent())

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

    @discardableResult
    func addScratchTab(name: String, content: String, language: String = "plain", languageLocked: Bool = false) -> TabData {
        let tab = TabData(
            name: name,
            content: content,
            language: language,
            languageLocked: languageLocked,
            isDirty: !content.isEmpty
        )
        tabs.append(tab)
        selectedTabID = tab.id
        if !languageLocked && !content.isEmpty {
            scheduleLanguageDetection(id: tab.id, content: content, name: name, fileURL: nil)
        }
        scheduleSave()
        return tab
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
        let closing = tabs[index]
        if closing.fileURL == nil && !closing.content.isEmpty && closing.content != Self.welcomeContent {
            _ = conflictArchive.archiveClosedScratchNote(tabID: closing.id, name: closing.name, content: closing.content)
        }
        if let inFlight = inFlightSaves.removeValue(forKey: id) {
            inFlight.cancellationToken.cancel()
        }
        ioEpochs[id, default: 0] &+= 1
        if let url = closing.fileURL {
            url.stopAccessingSecurityScopedResource()
        }
        cancelDetection(id: id)
        pendingZeroByteProbes.removeValue(forKey: id)?.cancel()
        pendingDiskReconciliation.remove(id)
        startupReadsInFlight.remove(id)
        inFlightReads.remove(id)
        needsFollowUpSave.remove(id)
        pendingWatchRecheck.remove(id)
        fileIssues.removeValue(forKey: id)
        contentRevisions.removeValue(forKey: id)
        ioEpochs.removeValue(forKey: id)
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
              knownCharacterEdit || !tabs[index].content.utf8.elementsEqual(content.utf8) else { return }
        contentRevisions[id, default: 0] &+= 1
        statsCache.removeValue(forKey: id)

        var tab = tabs[index]
        tab.content = content
        let newContentHash = tab.fileURL != nil ? FileSyncHash.sha256(content) : nil

        if tab.fileURL == nil {
            // Scratch tab emptied back to its initial state has no real changes to preserve.
            tab.isDirty = !content.isEmpty
        } else if let activeSave = inFlightSaves[id] {
            // While an async save is queued/running, disk may commit `activeSave.targetHash`.
            // Keep the tab dirty unless content matches BOTH the baseline and the in-flight target,
            // and cancel any not-yet-started obsolete save so follow-up saves write the latest buffer.
            if activeSave.targetHash != newContentHash {
                activeSave.cancellationToken.cancel()
                needsFollowUpSave.insert(id)
                tab.isDirty = true
            } else {
                tab.isDirty = true
            }
        } else if let baselineHash = tab.lastKnownDiskHash, let newContentHash {
            // Undo back to exact agreed disk baseline bytes clears dirty automatically.
            tab.isDirty = newContentHash != baselineHash
        } else {
            tab.isDirty = true
        }
        tab.lastModified = Date()
        tab.needsLanguageDetection = !tab.languageLocked

        // Auto-name from first line when no file
        if tab.fileURL == nil {
            tab.name = Self.title(for: content)
        }

        tabs[index] = tab

        // If an active conflict happens to converge byte-for-byte with the disk version, clear the conflict automatically.
        if let newContentHash,
           case .conflict(let conflict) = fileIssues[id],
           conflict.cloudVersions.isEmpty,
           newContentHash == conflict.diskHash {
            tabs[index].lastKnownDiskHash = conflict.diskHash
            tabs[index].lastKnownDiskByteCount = conflict.diskData.count
            tabs[index].isDirty = false
            fileIssues.removeValue(forKey: id)
        }

        // Auto-detect language if not locked (debounced to avoid per-keystroke cost)
        if !tab.languageLocked {
            scheduleLanguageDetection(id: tab.id, content: content, name: tab.name, fileURL: tab.fileURL)
        }

        scheduleSave()
    }

    func hasInFlightSave(id: UUID) -> Bool {
        inFlightSaves[id] != nil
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

    // MARK: - File sync eligibility & queries

    func hasBlockingFileIssue(id: UUID) -> Bool {
        if pendingDiskReconciliation.contains(id) { return true }
        switch fileIssues[id] {
        case .conflict, .missingOnDisk:
            return true
        case .saveFailed, nil:
            return false
        }
    }

    private func isEligibleForAutomaticWrite(_ tab: TabData) -> Bool {
        guard tab.fileURL != nil, tab.isDirty, !pendingDiskReconciliation.contains(tab.id) else {
            return false
        }
        switch fileIssues[tab.id] {
        case .conflict, .missingOnDisk:
            return false
        case .saveFailed, nil:
            return true
        }
    }

    // MARK: - File operations (verified & coordinated)

    @discardableResult
    func saveFile(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }

        guard let fileURL = tabs[index].fileURL else {
            return saveFileAs(id: id)
        }

        // Never bypass pending reconciliation or an active conflict/missing-file state.
        guard !pendingDiskReconciliation.contains(id) else { return false }
        if case .conflict = fileIssues[id] { return false }
        if case .missingOnDisk = fileIssues[id] { return false }

        let tab = tabs[index]
        let data = Data(tab.content.utf8)
        let newHash = FileSyncHash.sha256(data)

        // If the tab is clean and no async write is in flight, pressing Cmd+S should reconcile any
        // newly-arrived external update rather than raising a false conflict against a clean buffer.
        if !tab.isDirty && inFlightSaves[id] == nil,
           let baseline = tab.lastKnownDiskHash, baseline == newHash {
            let readOutcome = fileIO.readDocument(at: fileURL, requestDownloadIfNeeded: true, timeout: 1.5)
            return MainActor.assumeIsolated {
                applyReconciledOutcome(
                    readOutcome,
                    forTabID: id,
                    url: fileURL,
                    isFromWatcher: false,
                    confirmedEmptyTruncation: true,
                    flushIfLocalAhead: false,
                    onCleanReload: onExternalCleanReload,
                    onDirtyConflict: nil
                )
                return !hasBlockingFileIssue(id: id)
            }
        }

        // Accept both our stored baseline and any in-flight async save's targetHash (serialised on the same stripe queue).
        var acceptedBaselines = Set<String>()
        if let baseline = tab.lastKnownDiskHash { acceptedBaselines.insert(baseline) }
        if let activeSave = inFlightSaves.removeValue(forKey: id) {
            activeSave.cancellationToken.cancel()
            acceptedBaselines.insert(activeSave.targetHash)
        }
        needsFollowUpSave.remove(id)
        ioEpochs[id, default: 0] &+= 1

        let revision = contentRevisions[id, default: 0]
        let request = VerifiedWriteRequest(
            url: fileURL,
            newData: data,
            newHash: newHash,
            acceptedBaselineHashes: acceptedBaselines,
            existingBookmark: tab.bookmark,
            allowCreatingMissingFile: false,
            allowReplacingWithoutBaseline: false,
            allowedResolvedCloudVersionHashes: []
        )
        let outcome = fileIO.writeDocument(request, timeout: 1.5)
        return MainActor.assumeIsolated {
            applyWriteOutcome(
                outcome,
                tabID: id,
                url: fileURL,
                savedRevision: revision,
                savedHash: newHash
            )
        }
    }

    @MainActor
    func saveTabAsync(id: UUID, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else {
            completion?(false)
            return
        }
        let tab = tabs[index]
        guard let fileURL = tab.fileURL, isEligibleForAutomaticWrite(tab) else {
            completion?(false)
            return
        }

        if inFlightSaves[id] != nil {
            needsFollowUpSave.insert(id)
            completion?(false)
            return
        }

        let token = UUID()
        let revision = contentRevisions[id, default: 0]
        let contentSnapshot = tab.content
        let data = Data(contentSnapshot.utf8)
        let newHash = FileSyncHash.sha256(data)
        let cancelToken = WriteCancellationToken()
        var acceptedBaselines = Set<String>()
        if let baseline = tab.lastKnownDiskHash { acceptedBaselines.insert(baseline) }

        let request = VerifiedWriteRequest(
            url: fileURL,
            newData: data,
            newHash: newHash,
            acceptedBaselineHashes: acceptedBaselines,
            existingBookmark: tab.bookmark,
            allowCreatingMissingFile: false,
            allowReplacingWithoutBaseline: false,
            allowedResolvedCloudVersionHashes: [],
            cancellationToken: cancelToken
        )
        inFlightSaves[id] = InFlightSave(
            token: token,
            revision: revision,
            url: fileURL,
            targetHash: newHash,
            cancellationToken: cancelToken
        )

        let io = fileIO
        io.performAsync(for: fileURL, {
            io.writeDocument(request, timeout: 2.0)
        }, completion: { [weak self] outcome in
            guard let self else {
                completion?(false)
                return
            }
            guard self.inFlightSaves[id]?.token == token else {
                completion?(false)
                return
            }
            self.inFlightSaves.removeValue(forKey: id)
            self.ioEpochs[id, default: 0] &+= 1
            let succeeded = self.applyWriteOutcome(
                outcome,
                tabID: id,
                url: fileURL,
                savedRevision: revision,
                savedHash: newHash
            )
            completion?(succeeded)

            if self.needsFollowUpSave.remove(id) != nil,
               let currentIndex = self.tabs.firstIndex(where: { $0.id == id }) {
                let current = self.tabs[currentIndex]
                if let baseline = current.lastKnownDiskHash,
                   FileSyncHash.sha256(current.content) == baseline {
                    if current.isDirty {
                        self.tabs[currentIndex].isDirty = false
                        self.scheduleSave()
                    }
                } else if self.isEligibleForAutomaticWrite(current) {
                    self.saveTabAsync(id: id)
                    return
                }
            }

            if self.pendingWatchRecheck.remove(id) != nil {
                self.reconcileTabFromDiskAsync(id: id, isFromWatcher: true)
            }
        })
    }

    @MainActor
    @discardableResult
    private func applyWriteOutcome(
        _ outcome: VerifiedWriteOutcome,
        tabID: UUID,
        url: URL,
        savedRevision: UInt64,
        savedHash: String
    ) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }),
              CanonicalFileIdentity.matches(tabs[index].fileURL, url) else {
            return false
        }

        switch outcome {
        case .saved(let hash, let byteCount, let refreshedBookmark):
            var tab = tabs[index]
            tab.lastKnownDiskHash = hash
            tab.lastKnownDiskByteCount = byteCount
            if let refreshedBookmark {
                tab.bookmark = refreshedBookmark
            }
            let currentRevision = contentRevisions[tabID, default: 0]
            if currentRevision == savedRevision || FileSyncHash.sha256(tab.content) == hash {
                tab.isDirty = false
            } else {
                tab.isDirty = true
            }
            tabs[index] = tab
            pendingDiskReconciliation.remove(tabID)
            if case .saveFailed = fileIssues[tabID] {
                _ = fileIssues.removeValue(forKey: tabID)
            }
            if case .missingOnDisk = fileIssues[tabID] {
                _ = fileIssues.removeValue(forKey: tabID)
            }
            persistSession(wait: false)
            onFileWritten?(tabID, url)
            return true

        case .unchanged(let hash, let byteCount):
            var tab = tabs[index]
            tab.lastKnownDiskHash = hash
            tab.lastKnownDiskByteCount = byteCount
            let currentRevision = contentRevisions[tabID, default: 0]
            if currentRevision == savedRevision || FileSyncHash.sha256(tab.content) == hash {
                tab.isDirty = false
            } else {
                tab.isDirty = true
            }
            tabs[index] = tab
            pendingDiskReconciliation.remove(tabID)
            if case .saveFailed = fileIssues[tabID] {
                _ = fileIssues.removeValue(forKey: tabID)
            }
            persistSession(wait: false)
            return true

        case .cancelled:
            // Recompute dirty state cleanly against the unmodified baseline.
            if let baseline = tabs[index].lastKnownDiskHash {
                tabs[index].isDirty = FileSyncHash.sha256(tabs[index].content) != baseline
            }
            return false

        case .conflict(let diskData, let diskText, let diskHash, let conflictVersions):
            let currentContent = tabs[index].content
            let currentHash = FileSyncHash.sha256(currentContent)
            let divergentCloud = conflictVersions.filter { $0.hash != currentHash }
            // If the current local buffer actually matches our baseline and has no cloud conflicts,
            // treat as clean remote-ahead reload rather than a false two-sided conflict.
            if let diskText,
               divergentCloud.isEmpty,
               let baseline = tabs[index].lastKnownDiskHash,
               currentHash == baseline {
                replaceFromDisk(id: tabID, content: diskText, diskHash: diskHash, byteCount: diskData.count)
                onExternalCleanReload?(tabID, diskText)
                return true
            }
            recordConflict(
                tabID: tabID,
                url: url,
                localContent: currentContent,
                diskData: diskData,
                diskText: diskText,
                diskHash: diskHash,
                cloudVersions: divergentCloud
            )
            return false

        case .nonUTF8Conflict(let diskData, let diskHash):
            recordConflict(
                tabID: tabID,
                url: url,
                localContent: tabs[index].content,
                diskData: diskData,
                diskText: nil,
                diskHash: diskHash,
                cloudVersions: []
            )
            return false

        case .deferredCloudDownload:
            return false

        case .missingOnDisk:
            pendingDiskReconciliation.remove(tabID)
            fileIssues[tabID] = .missingOnDisk(url)
            scheduleSave()
            return false

        case .failed(let message):
            NSLog("Failed to save file: %@", message)
            fileIssues[tabID] = .saveFailed(message)
            scheduleSave()
            return false
        }
    }

    @discardableResult
    func saveFileAs(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = tabs[index].name
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url,
              tabs.contains(where: { $0.id == id }) else { return false }

        return saveFileAs(id: id, destinationURL: url)
    }

    @discardableResult
    func saveFileAs(id: UUID, destinationURL url: URL) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }

        // Prevent two open tabs from binding to the same canonical file.
        if tabs.contains(where: { $0.id != id && CanonicalFileIdentity.matches($0.fileURL, url) }) {
            MainActor.assumeIsolated {
                fileIssues[id] = .saveFailed(
                    String(
                        localized: "banner.save_failed.already_open",
                        defaultValue: "That file is already open in another tab."
                    )
                )
            }
            return false
        }

        if let activeSave = inFlightSaves.removeValue(forKey: id) {
            activeSave.cancellationToken.cancel()
        }
        ioEpochs[id, default: 0] &+= 1

        let previousURL = tabs[index].fileURL
        let contentSnapshot = tabs[index].content
        let revision = contentRevisions[id, default: 0]
        let data = Data(contentSnapshot.utf8)
        let newHash = FileSyncHash.sha256(data)
        let request = VerifiedWriteRequest(
            url: url,
            newData: data,
            newHash: newHash,
            acceptedBaselineHashes: [],
            existingBookmark: nil,
            allowCreatingMissingFile: true,
            allowReplacingWithoutBaseline: true,
            allowedResolvedCloudVersionHashes: []
        )

        let outcome = fileIO.writeDocument(request, timeout: 2.0)
        switch outcome {
        case .saved(let hash, let byteCount, _), .unchanged(let hash, let byteCount):
            if let previousURL, !CanonicalFileIdentity.matches(previousURL, url) {
                previousURL.stopAccessingSecurityScopedResource()
            }
            pendingDiskReconciliation.remove(id)
            startupReadsInFlight.remove(id)
            needsFollowUpSave.remove(id)
            pendingWatchRecheck.remove(id)

            var tab = tabs[index]
            tab.fileURL = url
            tab.name = url.lastPathComponent
            tab.lastKnownDiskHash = hash
            tab.lastKnownDiskByteCount = byteCount
            tab.isDirty = contentRevisions[id, default: 0] != revision
            tab.bookmark = try? url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            tabs[index] = tab

            MainActor.assumeIsolated {
                _ = fileIssues.removeValue(forKey: id)
            }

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

            MainActor.assumeIsolated {
                persistSession(wait: false)
                onFileWritten?(id, url)
            }
            return true

        default:
            NSLog("Failed Save As to %@", url.path)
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
        // Check if already open by canonical path
        if let existing = tabs.firstIndex(where: { CanonicalFileIdentity.matches($0.fileURL, url) }) {
            selectedTabID = tabs[existing].id
            return
        }

        let readOutcome = fileIO.readDocument(at: url, requestDownloadIfNeeded: true, timeout: 2.0)
        switch readOutcome {
        case .content(let data, let content, let hash, let conflictVersions):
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
                languageLocked: lang != nil,
                isDirty: false,
                lastKnownDiskHash: hash,
                lastKnownDiskByteCount: data.count
            )
            tabs.append(tab)
            selectedTabID = tab.id
            let divergentCloud = conflictVersions.filter { $0.hash != hash }
            if !divergentCloud.isEmpty {
                MainActor.assumeIsolated {
                    recordConflict(
                        tabID: tab.id,
                        url: url,
                        localContent: content,
                        diskData: data,
                        diskText: content,
                        diskHash: hash,
                        cloudVersions: divergentCloud
                    )
                }
            }
            if lang == nil {
                scheduleLanguageDetection(
                    id: tab.id,
                    content: content,
                    name: nil,
                    fileURL: url,
                    delay: 0,
                    lockResult: true
                )
            }
            scheduleSave()

        case .evictedOrDownloading:
            // Create a placeholder clean tab gated by `pendingDiskReconciliation` so watcher/focus reconciliation
            // populates the text seamlessly as soon as iCloud finishes downloading.
            let name = url.lastPathComponent
            let lang = LanguageDetector.shared.detectFromExtension(name: name)
            let bookmarkData = try? url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            let tab = TabData(
                name: name,
                content: "",
                language: lang ?? "plain",
                fileURL: url,
                bookmark: bookmarkData,
                languageLocked: lang != nil,
                isDirty: false,
                lastKnownDiskHash: nil,
                lastKnownDiskByteCount: nil
            )
            tabs.append(tab)
            selectedTabID = tab.id
            pendingDiskReconciliation.insert(tab.id)
            scheduleSave()

        case .nonUTF8, .missing, .unreadable:
            NSLog("Failed to open file: %@", url.path)
        }
    }

    func reloadFromDisk(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              let fileURL = tabs[index].fileURL else { return false }

        switch fileIO.readDocument(at: fileURL, requestDownloadIfNeeded: true, timeout: 2.0) {
        case .content(let data, let content, let hash, _):
            replaceFromDisk(id: id, content: content, diskHash: hash, byteCount: data.count)
            return true
        default:
            NSLog("Failed to reload file from disk: %@", fileURL.path)
            return false
        }
    }

    func replaceFromDisk(id: UUID, content: String, diskHash: String? = nil, byteCount: Int? = nil) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if let activeSave = inFlightSaves.removeValue(forKey: id) {
            activeSave.cancellationToken.cancel()
        }
        ioEpochs[id, default: 0] &+= 1
        pendingDiskReconciliation.remove(id)
        startupReadsInFlight.remove(id)
        let resolvedHash = diskHash ?? FileSyncHash.sha256(content)
        let resolvedBytes = byteCount ?? content.utf8.count
        var tab = tabs[index]
        // Compare exact UTF-8 byte sequences rather than canonical Unicode equivalence so NFC/NFD disk updates
        // always stay byte-identical to `lastKnownDiskHash`.
        if !tab.content.utf8.elementsEqual(content.utf8) {
            contentRevisions[id, default: 0] &+= 1
            statsCache.removeValue(forKey: id)
            tab.content = content
            tab.needsLanguageDetection = !tab.languageLocked
        }
        tab.isDirty = false
        tab.lastKnownDiskHash = resolvedHash
        tab.lastKnownDiskByteCount = resolvedBytes
        tabs[index] = tab
        MainActor.assumeIsolated {
            _ = fileIssues.removeValue(forKey: id)
        }
        if tab.needsLanguageDetection {
            scheduleLanguageDetection(id: id, content: content, name: tab.name, fileURL: tab.fileURL)
        }
        scheduleSave()
    }

    // MARK: - Conflict & Missing-File Resolution Actions

    /// Resolves an active conflict by keeping the user's live local buffer (archiving any post-conflict edits first)
    /// and writing it via a baseline-verified coordinated transaction that only resolves archived cloud versions.
    @MainActor
    @discardableResult
    func resolveConflictKeepLocal(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              let fileURL = tabs[index].fileURL,
              case .conflict(let conflict) = fileIssues[id] else {
            return false
        }

        let liveLocalContent = tabs[index].content
        guard let receipt = conflictArchive.archiveConflict(
            tabID: id,
            fileName: tabs[index].name,
            originalURL: fileURL,
            localContent: liveLocalContent,
            diskData: conflict.diskData,
            diskHash: conflict.diskHash,
            cloudVersions: conflict.cloudVersions
        ) else {
            return false
        }

        if let activeSave = inFlightSaves.removeValue(forKey: id) {
            activeSave.cancellationToken.cancel()
        }
        ioEpochs[id, default: 0] &+= 1

        let revision = contentRevisions[id, default: 0]
        let data = Data(liveLocalContent.utf8)
        let newHash = FileSyncHash.sha256(data)
        let allowedCloudHashes = receipt.archivedCloudHashes.union([conflict.diskHash, newHash])
        let request = VerifiedWriteRequest(
            url: fileURL,
            newData: data,
            newHash: newHash,
            acceptedBaselineHashes: [conflict.diskHash],
            existingBookmark: tabs[index].bookmark,
            allowCreatingMissingFile: true,
            allowReplacingWithoutBaseline: false,
            allowedResolvedCloudVersionHashes: allowedCloudHashes
        )

        let outcome = fileIO.writeDocument(request, timeout: 2.0)
        let succeeded = applyWriteOutcome(
            outcome,
            tabID: id,
            url: fileURL,
            savedRevision: revision,
            savedHash: newHash
        )
        if succeeded {
            _ = fileIssues.removeValue(forKey: id)
        }
        return succeeded
    }

    /// Resolves an active conflict by adopting the disk version after archiving the LIVE local buffer
    /// (including any edits made while the conflict banner was visible) and verifying no unarchived cloud versions arrived.
    @MainActor
    func resolveConflictUseDisk(id: UUID) -> String? {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              let fileURL = tabs[index].fileURL,
              case .conflict(let conflict) = fileIssues[id],
              let diskText = conflict.diskContent else {
            return nil
        }

        let liveLocalContent = tabs[index].content
        let liveLocalHash = FileSyncHash.sha256(liveLocalContent)
        guard let receipt = conflictArchive.archiveConflict(
            tabID: id,
            fileName: tabs[index].name,
            originalURL: fileURL,
            localContent: liveLocalContent,
            diskData: conflict.diskData,
            diskHash: conflict.diskHash,
            cloudVersions: conflict.cloudVersions
        ) else {
            return nil
        }

        let allowedCloudHashes = receipt.archivedCloudHashes.union([conflict.diskHash, liveLocalHash])
        if !conflict.cloudVersions.isEmpty {
            let allResolved = fileIO.resolveCloudConflicts(
                at: fileURL,
                onlyMatchingHashes: allowedCloudHashes,
                timeout: 1.5
            )
            if !allResolved {
                // Another iCloud conflict branch arrived after our snapshot; refresh conflict rather than dropping it.
                reconcileTabFromDiskAsync(id: id, isFromWatcher: false)
                return nil
            }
        }

        replaceFromDisk(id: id, content: diskText, diskHash: conflict.diskHash, byteCount: conflict.diskData.count)
        persistSession(wait: false)
        return diskText
    }

    /// Recreates a missing/moved file on disk using the current tab buffer (without overwriting if a file reappeared).
    @MainActor
    @discardableResult
    func recreateMissingFile(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              let fileURL = tabs[index].fileURL else {
            return false
        }

        if let activeSave = inFlightSaves.removeValue(forKey: id) {
            activeSave.cancellationToken.cancel()
        }
        ioEpochs[id, default: 0] &+= 1

        let revision = contentRevisions[id, default: 0]
        let contentSnapshot = tabs[index].content
        let data = Data(contentSnapshot.utf8)
        let newHash = FileSyncHash.sha256(data)
        let accepted = Set([tabs[index].lastKnownDiskHash].compactMap { $0 })
        let request = VerifiedWriteRequest(
            url: fileURL,
            newData: data,
            newHash: newHash,
            acceptedBaselineHashes: accepted,
            existingBookmark: tabs[index].bookmark,
            allowCreatingMissingFile: true,
            allowReplacingWithoutBaseline: false,
            allowedResolvedCloudVersionHashes: []
        )
        let outcome = fileIO.writeDocument(request, timeout: 2.0)
        return applyWriteOutcome(
            outcome,
            tabID: id,
            url: fileURL,
            savedRevision: revision,
            savedHash: newHash
        )
    }

    func allowAutosaveAfterConflictKeepLocal(id: UUID) {
        pendingDiskReconciliation.remove(id)
        MainActor.assumeIsolated {
            _ = resolveConflictKeepLocal(id: id)
        }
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
        guard !isSessionPersistenceBlockedByFailedQuarantine else { return }
        let snapshot = sessionSnapshot()
        if wait { persistence.flush(snapshot, to: sessionURL) }
        else { persistence.enqueue(snapshot, to: sessionURL) }
    }

    @MainActor
    private func sessionSnapshot() -> SessionData {
        SessionData(tabs: tabs, selectedTabID: selectedTabID, layout: currentLayout)
    }

    /// Synchronous autosave entry point (used on app termination, sleep, and deterministic unit tests):
    /// writes eligible dirty file-backed tabs after baseline verification and snapshots the session.
    func saveAll() {
        let dirtyFileIDs = tabs.filter { isEligibleForAutomaticWrite($0) }.map(\.id)
        for id in dirtyFileIDs {
            saveFile(id: id)
        }
        MainActor.assumeIsolated { persistSession(wait: false) }
    }

    /// Non-blocking autosave entry point (used during focus changes, HUD hiding, and background timers).
    @MainActor
    func saveAllAsync() {
        let dirtyFileIDs = tabs.filter { isEligibleForAutomaticWrite($0) }.map(\.id)
        for id in dirtyFileIDs {
            saveTabAsync(id: id)
        }
        persistSession(wait: false)
    }

    // MARK: - Live Watcher & Focus Reconciliation

    @MainActor
    func reconcileOpenFilesAsync() {
        for tab in tabs where tab.fileURL != nil {
            if startupReadsInFlight.contains(tab.id) { continue }
            reconcileTabFromDiskAsync(id: tab.id, isFromWatcher: false, flushIfLocalAhead: true)
        }
    }

    @MainActor
    func reconcileTabFromDiskAsync(
        id: UUID,
        isFromWatcher: Bool,
        confirmedEmptyTruncation: Bool = false,
        flushIfLocalAhead: Bool = false
    ) {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              let url = tabs[index].fileURL else { return }

        // If a save or startup read is currently running for this tab, defer watcher inspection until it finishes.
        if inFlightSaves[id] != nil || startupReadsInFlight.contains(id) || inFlightReads.contains(id) {
            pendingWatchRecheck.insert(id)
            return
        }

        inFlightReads.insert(id)
        let startEpoch = ioEpochs[id, default: 0]
        let io = fileIO
        // Request download if tab is awaiting initial materialisation (`pendingDiskReconciliation`), dirty, or user-focused.
        let requestDownload = !isFromWatcher || tabs[index].isDirty || pendingDiskReconciliation.contains(id)
        io.performAsync(for: url, {
            io.readDocument(at: url, requestDownloadIfNeeded: requestDownload, timeout: 1.5)
        }, completion: { [weak self] outcome in
            guard let self else { return }
            self.inFlightReads.remove(id)
            let needsAnotherPass = self.pendingWatchRecheck.remove(id) != nil

            // Discard pre-save stale read samples if a synchronous write/reload occurred while reading.
            guard self.ioEpochs[id, default: 0] == startEpoch else {
                if needsAnotherPass {
                    self.reconcileTabFromDiskAsync(id: id, isFromWatcher: true)
                }
                return
            }

            self.applyReconciledOutcome(
                outcome,
                forTabID: id,
                url: url,
                isFromWatcher: isFromWatcher,
                confirmedEmptyTruncation: confirmedEmptyTruncation,
                flushIfLocalAhead: flushIfLocalAhead,
                onCleanReload: self.onExternalCleanReload,
                onDirtyConflict: nil
            )

            if needsAnotherPass {
                self.reconcileTabFromDiskAsync(id: id, isFromWatcher: true)
            }
        })
    }

    // MARK: - Startup Restore Reconciliation

    @MainActor
    func reconcileRestoredFiles(
        onCleanReload: (@MainActor (UUID, String) -> Void)? = nil,
        onDirtyConflict: (@MainActor (RestoredFileConflict) -> Void)? = nil
    ) {
        let pending = tabs.compactMap { tab -> (id: UUID, url: URL, isDirty: Bool, epoch: UInt64)? in
            guard pendingDiskReconciliation.contains(tab.id), let url = tab.fileURL else { return nil }
            return (tab.id, url, tab.isDirty, ioEpochs[tab.id, default: 0])
        }
        guard !pending.isEmpty else { return }
        for item in pending {
            startupReadsInFlight.insert(item.id)
        }
        let io = fileIO
        Task { @MainActor [weak self] in
            let reads = await Task.detached(priority: .utility) {
                pending.map { item in
                    (
                        id: item.id,
                        url: item.url,
                        epoch: item.epoch,
                        outcome: io.readDocument(at: item.url, requestDownloadIfNeeded: item.isDirty, timeout: 2.0)
                    )
                }
            }.value
            guard let self else { return }
            for read in reads {
                self.startupReadsInFlight.remove(read.id)
                guard self.pendingDiskReconciliation.contains(read.id),
                      self.ioEpochs[read.id, default: 0] == read.epoch else { continue }
                self.applyReconciledOutcome(
                    read.outcome,
                    forTabID: read.id,
                    url: read.url,
                    isFromWatcher: false,
                    confirmedEmptyTruncation: true,
                    flushIfLocalAhead: false,
                    onCleanReload: onCleanReload,
                    onDirtyConflict: onDirtyConflict
                )
                if self.pendingWatchRecheck.remove(read.id) != nil {
                    self.reconcileTabFromDiskAsync(id: read.id, isFromWatcher: true)
                }
            }
        }
    }

    @MainActor
    func reconcileRestoredFilesSynchronously(
        onCleanReload: ((UUID, String) -> Void)? = nil,
        onDirtyConflict: ((RestoredFileConflict) -> Void)? = nil
    ) {
        let pending = tabs.compactMap { tab -> (id: UUID, url: URL, isDirty: Bool)? in
            guard pendingDiskReconciliation.contains(tab.id), let url = tab.fileURL else { return nil }
            return (tab.id, url, tab.isDirty)
        }
        for item in pending where pendingDiskReconciliation.contains(item.id) {
            startupReadsInFlight.remove(item.id)
            let outcome = fileIO.readDocument(at: item.url, requestDownloadIfNeeded: item.isDirty, timeout: 2.0)
            applyReconciledOutcome(
                outcome,
                forTabID: item.id,
                url: item.url,
                isFromWatcher: false,
                confirmedEmptyTruncation: true,
                flushIfLocalAhead: false,
                onCleanReload: onCleanReload,
                onDirtyConflict: onDirtyConflict
            )
        }
    }

    // MARK: - Unified 4-Way Reconciliation State Machine

    @MainActor
    private func applyReconciledOutcome(
        _ outcome: DiskReadOutcome,
        forTabID id: UUID,
        url: URL,
        isFromWatcher: Bool,
        confirmedEmptyTruncation: Bool,
        flushIfLocalAhead: Bool,
        onCleanReload: ((UUID, String) -> Void)?,
        onDirtyConflict: ((RestoredFileConflict) -> Void)?
    ) {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
              CanonicalFileIdentity.matches(tabs[index].fileURL, url) else { return }

        switch outcome {
        case .evictedOrDownloading:
            // Keep `pendingDiskReconciliation` intact so automatic writes stay gated until iCloud finishes
            // downloading, while `startupReadsInFlight` is cleared so watcher/focus retries can complete it.
            return

        case .missing:
            pendingDiskReconciliation.remove(id)
            if !tabs[index].isDirty {
                tabs[index].isDirty = true
            }
            fileIssues[id] = .missingOnDisk(url)
            scheduleSave()

        case .unreadable(let message):
            pendingDiskReconciliation.remove(id)
            fileIssues[id] = .saveFailed(message)
            scheduleSave()

        case .nonUTF8(let diskData, let diskHash):
            pendingDiskReconciliation.remove(id)
            recordConflict(
                tabID: id,
                url: url,
                localContent: tabs[index].content,
                diskData: diskData,
                diskText: nil,
                diskHash: diskHash,
                cloudVersions: []
            )

        case .content(let diskData, let diskText, let diskHash, let conflictVersions):
            // Guard against transient 0-byte observations from uncoordinated POSIX `O_TRUNC` writers.
            if isFromWatcher && !confirmedEmptyTruncation && diskData.isEmpty
                && (tabs[index].lastKnownDiskByteCount ?? 0) > 0 {
                scheduleZeroByteStabilityCheck(id: id)
                return
            }
            pendingZeroByteProbes.removeValue(forKey: id)?.cancel()

            let localContent = tabs[index].content
            let localHash = FileSyncHash.sha256(localContent)
            let baselineHash = tabs[index].lastKnownDiskHash
            let divergentCloudVersions = conflictVersions.filter { $0.hash != localHash }

            // If iCloud reports unresolved conflict versions differing from our buffer, safeguard all versions.
            if !divergentCloudVersions.isEmpty {
                pendingDiskReconciliation.remove(id)
                recordConflict(
                    tabID: id,
                    url: url,
                    localContent: localContent,
                    diskData: diskData,
                    diskText: diskText,
                    diskHash: diskHash,
                    cloudVersions: divergentCloudVersions
                )
                onDirtyConflict?(RestoredFileConflict(
                    tabID: id,
                    tabName: tabs[index].name,
                    fileURL: url,
                    diskContent: diskText
                ))
                return
            }

            if !conflictVersions.isEmpty {
                // Only resolve cloud versions matching `localHash` (verified inside coordinated helper).
                _ = fileIO.resolveCloudConflicts(at: url, onlyMatchingHashes: [localHash], timeout: 1.0)
            }

            // 1. Converged: disk and local buffer have identical bytes.
            if diskHash == localHash {
                pendingDiskReconciliation.remove(id)
                var tab = tabs[index]
                tab.lastKnownDiskHash = diskHash
                tab.lastKnownDiskByteCount = diskData.count
                tab.isDirty = false
                tabs[index] = tab
                if case .conflict = fileIssues[id] { _ = fileIssues.removeValue(forKey: id) }
                if case .missingOnDisk = fileIssues[id] { _ = fileIssues.removeValue(forKey: id) }
                scheduleSave()
                return
            }

            // 2. Strictly local-ahead: disk still matches our last agreed baseline while local buffer moved ahead.
            if let baselineHash, diskHash == baselineHash, localHash != baselineHash {
                pendingDiskReconciliation.remove(id)
                if !tabs[index].isDirty {
                    tabs[index].isDirty = true
                }
                if case .missingOnDisk = fileIssues[id] { _ = fileIssues.removeValue(forKey: id) }
                scheduleSave()
                if flushIfLocalAhead {
                    saveTabAsync(id: id)
                }
                return
            }

            // 3. Strictly remote-ahead: local buffer still matches our agreed baseline while disk changed externally.
            if let baselineHash, localHash == baselineHash, diskHash != baselineHash {
                pendingDiskReconciliation.remove(id)
                replaceFromDisk(id: id, content: diskText, diskHash: diskHash, byteCount: diskData.count)
                onCleanReload?(id, diskText)
                return
            }

            // 4. Legacy clean tab fallback (baselineHash == nil && !isDirty): treat as clean remote update.
            if baselineHash == nil && !tabs[index].isDirty {
                pendingDiskReconciliation.remove(id)
                replaceFromDisk(id: id, content: diskText, diskHash: diskHash, byteCount: diskData.count)
                onCleanReload?(id, diskText)
                return
            }

            // 5. True two-sided divergence (or legacy dirty tab with unknown baseline): archive both & block writes.
            pendingDiskReconciliation.remove(id)
            recordConflict(
                tabID: id,
                url: url,
                localContent: localContent,
                diskData: diskData,
                diskText: diskText,
                diskHash: diskHash,
                cloudVersions: divergentCloudVersions
            )
            onDirtyConflict?(RestoredFileConflict(
                tabID: id,
                tabName: tabs[index].name,
                fileURL: url,
                diskContent: diskText
            ))
        }
    }

    @MainActor
    private func scheduleZeroByteStabilityCheck(id: UUID) {
        pendingZeroByteProbes.removeValue(forKey: id)?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingZeroByteProbes.removeValue(forKey: id)
                self.reconcileTabFromDiskAsync(id: id, isFromWatcher: true, confirmedEmptyTruncation: true)
            }
        }
        pendingZeroByteProbes[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    @MainActor
    private func recordConflict(
        tabID: UUID,
        url: URL,
        localContent: String,
        diskData: Data,
        diskText: String?,
        diskHash: String,
        cloudVersions: [CloudConflictVersion]
    ) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let receipt = conflictArchive.archiveConflict(
            tabID: tabID,
            fileName: tabs[index].name,
            originalURL: url,
            localContent: localContent,
            diskData: diskData,
            diskHash: diskHash,
            cloudVersions: cloudVersions
        )
        if !tabs[index].isDirty {
            tabs[index].isDirty = true
        }
        fileIssues[tabID] = .conflict(TabConflict(
            tabID: tabID,
            fileURL: url,
            diskData: diskData,
            diskContent: diskText,
            diskHash: diskHash,
            cloudVersions: cloudVersions,
            archiveReceipt: receipt
        ))
        scheduleSave()
    }

    private func restoreSession() {
        guard FileManager.default.fileExists(atPath: sessionURL.path),
              let data = try? Data(contentsOf: sessionURL) else { return }

        guard let session = try? JSONDecoder().decode(SessionData.self, from: data) else {
            // Quarantine malformed session snapshot; if quarantine write fails, refuse to overwrite `session.json`!
            let timestamp = Int(Date().timeIntervalSince1970)
            let nonce = String(UUID().uuidString.prefix(8)).lowercased()
            let quarantineURL = sessionURL
                .deletingLastPathComponent()
                .appendingPathComponent("session.corrupted-\(timestamp)-\(nonce).json")
            do {
                try data.write(to: quarantineURL, options: .atomic)
                NSLog("Quarantined unreadable session to %@", quarantineURL.path)
            } catch {
                isSessionPersistenceBlockedByFailedQuarantine = true
                NSLog("Failed to quarantine unreadable session; blocking overwrites of %@", sessionURL.path)
            }
            return
        }

        tabs = session.tabs
        let tabIDs = Set(tabs.map(\.id))
        selectedTabID = session.selectedTabID.flatMap { tabIDs.contains($0) ? $0 : nil } ?? tabs.first?.id
        savedLayout = session.layout?.pruningEmptyPanes(keeping: tabIDs)
        currentLayout = savedLayout

        // Resolve security-scoped bookmarks and backfill clean legacy baselines
        for index in tabs.indices {
            if let bookmarkData = tabs[index].bookmark {
                var isStale = false
                if let resolvedURL = try? URL(
                    resolvingBookmarkData: bookmarkData,
                    options: .withSecurityScope,
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                ) {
                    _ = resolvedURL.startAccessingSecurityScopedResource()
                    tabs[index].fileURL = resolvedURL
                    if isStale,
                       let refreshed = try? resolvedURL.bookmarkData(
                           options: .withSecurityScope,
                           includingResourceValuesForKeys: nil,
                           relativeTo: nil
                       ) {
                        tabs[index].bookmark = refreshed
                    }
                }
            }

            // Upgrade legacy sessions that predate `lastKnownDiskHash`: if the tab was persisted clean,
            // its saved content was the last agreed disk state.
            if tabs[index].fileURL != nil && !tabs[index].isDirty && tabs[index].lastKnownDiskHash == nil {
                tabs[index].lastKnownDiskHash = FileSyncHash.sha256(tabs[index].content)
                tabs[index].lastKnownDiskByteCount = tabs[index].content.utf8.count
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
