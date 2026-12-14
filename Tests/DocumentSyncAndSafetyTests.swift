import AppKit
import Combine
import XCTest
@testable import Bonsplit
@testable import NotepadCore

final class DocumentSyncAndSafetyTests: XCTestCase {
    private var rootDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotepadSyncTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: rootDir)
        rootDir = nil
        try super.tearDownWithError()
    }

    // MARK: - 1. Own-save / iCloud echo while typing never raises a false conflict

    @MainActor
    func testOwnSaveEchoDuringContinuedTypingProducesNoFalseConflict() throws {
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let store = TabStore(sessionURL: sessionURL)
        let fileURL = rootDir.appendingPathComponent("icloud-note.md")
        try "initial v1".write(to: fileURL, atomically: true, encoding: .utf8)

        store.openFile(url: fileURL)
        let tabID = try XCTUnwrap(store.selectedTabID)
        XCTAssertEqual(store.selectedTab?.lastKnownDiskHash, FileSyncHash.sha256("initial v1"))

        // Autosave v2 to disk, then immediately type v3 before watcher fires.
        store.updateContent(id: tabID, content: "saved v2")
        XCTAssertTrue(store.saveFile(id: tabID))
        store.updateContent(id: tabID, content: "saved v2 + continued typing v3")
        XCTAssertTrue(store.selectedTab?.isDirty == true)

        // Simulate delayed watcher / bird metadata bounce reading "saved v2" from disk.
        let done = expectation(description: "Watcher reconciliation completed")
        store.reconcileTabFromDiskAsync(id: tabID, isFromWatcher: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            done.fulfill()
        }
        wait(for: [done], timeout: 1.0)

        XCTAssertNil(store.fileIssues[tabID], "Local-ahead buffer against our own saved baseline must not flag conflict")
        XCTAssertEqual(store.selectedTab?.content, "saved v2 + continued typing v3")
        XCTAssertTrue(store.selectedTab?.isDirty == true)

        // Subsequent autosave writes v3 cleanly.
        store.saveAll()
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "saved v2 + continued typing v3")
        XCTAssertFalse(store.selectedTab?.isDirty == true)
    }

    // MARK: - 2. Relaunch with unsaved local edits when disk did not change externally

    @MainActor
    func testRelaunchWithUnsavedLocalEditsAgainstUnchangedDiskProducesNoFalseConflict() throws {
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let fileURL = rootDir.appendingPathComponent("draft.md")
        try "baseline on disk".write(to: fileURL, atomically: true, encoding: .utf8)

        do {
            let store = TabStore(sessionURL: sessionURL)
            store.openFile(url: fileURL)
            let tabID = try XCTUnwrap(store.selectedTabID)
            store.updateContent(id: tabID, content: "baseline on disk + unsaved offline thoughts")
            // Simulate crash/quit where session.json was saved before file write ran.
            store.saveSession()
        }

        let restored = TabStore(sessionURL: sessionURL)
        var conflicts: [RestoredFileConflict] = []
        restored.reconcileRestoredFilesSynchronously(
            onCleanReload: nil,
            onDirtyConflict: { conflicts.append($0) }
        )

        XCTAssertTrue(conflicts.isEmpty, "Unchanged disk matching persisted baseline must not trigger conflict on launch")
        let fileTab = try XCTUnwrap(restored.tabs.first { $0.fileURL != nil })
        XCTAssertNil(restored.fileIssues[fileTab.id])
        XCTAssertEqual(fileTab.content, "baseline on disk + unsaved offline thoughts")
        XCTAssertTrue(fileTab.isDirty)

        // Autosave now safely persists the local-ahead edits to disk.
        restored.saveAll()
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "baseline on disk + unsaved offline thoughts")
    }

    // MARK: - 3. Clean remote iCloud edit reloads silently (even after edit + undo back to baseline)

    @MainActor
    func testUndoBackToBaselineClearsDirtyAndAllowsSilentRemoteReload() throws {
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let store = TabStore(sessionURL: sessionURL)
        let coordinator = EditorCoordinator(tabStore: store)
        let fileURL = rootDir.appendingPathComponent("synced.md")
        try "original line".write(to: fileURL, atomically: true, encoding: .utf8)

        coordinator.openFile(url: fileURL)
        let tabID = try XCTUnwrap(store.selectedTabID)

        // User edits and then reverts back to exact baseline text.
        store.updateContent(id: tabID, content: "original line + scratch")
        XCTAssertTrue(store.selectedTab?.isDirty == true)
        store.updateContent(id: tabID, content: "original line")
        XCTAssertFalse(store.selectedTab?.isDirty == true, "Reverting to baseline bytes should clear dirty state")

        // External iCloud edit arrives on disk.
        try "updated from iPhone".write(to: fileURL, atomically: true, encoding: .utf8)

        let reloaded = expectation(description: "Clean external edit reloaded silently")
        let sub = store.$tabs.dropFirst().first(where: { tabs in
            tabs.first(where: { $0.id == tabID })?.content == "updated from iPhone"
        }).sink { _ in reloaded.fulfill() }
        defer { sub.cancel() }

        store.reconcileTabFromDiskAsync(id: tabID, isFromWatcher: true)
        wait(for: [reloaded], timeout: 2.0)

        XCTAssertNil(store.fileIssues[tabID])
        XCTAssertEqual(coordinator.activeTextView()?.string, "updated from iPhone")
        XCTAssertEqual(store.selectedTab?.lastKnownDiskHash, FileSyncHash.sha256("updated from iPhone"))
    }

    // MARK: - 4. True two-sided divergence blocks overwrite, archives both versions, and supports Compare / Undoable Use Disk / Guarded Keep Mine

    @MainActor
    func testTrueDivergenceBlocksOverwriteArchivesBothVersionsAndSupportsUndoableResolution() throws {
        _ = NSApplication.shared
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let store = TabStore(sessionURL: sessionURL)
        let coordinator = EditorCoordinator(tabStore: store)
        let fileURL = rootDir.appendingPathComponent("important-notes.md")
        try "shared ancestor".write(to: fileURL, atomically: true, encoding: .utf8)

        coordinator.openFile(url: fileURL)
        let tabID = try XCTUnwrap(store.selectedTabID)
        let pane = try XCTUnwrap(coordinator.controller.focusedPaneId)
        let bonsplitTabID = try XCTUnwrap(coordinator.controller.selectedTab(inPane: pane)?.id)
        let textView = try XCTUnwrap(coordinator.activeTextView())

        // User edits locally in the editor.
        textView.string = "local Mac edits – must never be lost"
        textView.didChangeText()
        store.updateContent(id: tabID, content: "local Mac edits – must never be lost")

        // Before autosave fires, iCloud syncs a divergent edit from another device!
        try "remote iPad edits – must also never be lost".write(to: fileURL, atomically: true, encoding: .utf8)

        // Autosave / manual save / close MUST NOT clobber the remote edit!
        store.saveAll()
        XCTAssertEqual(
            try String(contentsOf: fileURL, encoding: .utf8),
            "remote iPad edits – must also never be lost",
            "Autosave must never overwrite an unseen external edit"
        )
        XCTAssertFalse(coordinator.confirmCloseTab( try XCTUnwrap(store.selectedTab) ))

        // Both versions must be durably backed up on disk in Conflicts/!
        guard case .conflict(let conflict) = store.fileIssues[tabID] else {
            XCTFail("Expected tab to enter non-modal .conflict state")
            return
        }
        let receipt = try XCTUnwrap(conflict.archiveReceipt)
        XCTAssertEqual(
            try String(contentsOf: receipt.localSnapshotURL, encoding: .utf8),
            "local Mac edits – must never be lost"
        )
        XCTAssertEqual(
            try String(contentsOf: receipt.diskSnapshotURL, encoding: .utf8),
            "remote iPad edits – must also never be lost"
        )

        // 1) "Compare" opens a separate scratch tab with the disk copy without touching the conflicted tab.
        let tabCountBeforeCompare = store.tabs.count
        coordinator.compareConflictVersion(for: bonsplitTabID)
        XCTAssertEqual(store.tabs.count, tabCountBeforeCompare + 1)
        XCTAssertEqual(store.selectedTab?.content, "remote iPad edits – must also never be lost")
        XCTAssertNil(store.selectedTab?.fileURL)

        // Switch back to the conflicted tab and test "Use disk" + Cmd+Z undo recovery!
        coordinator.controller.selectTab(bonsplitTabID)
        coordinator.useDiskVersion(for: bonsplitTabID)
        XCTAssertNil(store.fileIssues[tabID])
        XCTAssertEqual(textView.string, "remote iPad edits – must also never be lost")
        XCTAssertFalse(store.tabs.first(where: { $0.id == tabID })?.isDirty == true)

        // Pressing Undo (Cmd+Z) immediately restores the user's local Mac edits!
        textView.undoManager?.undo()
        XCTAssertEqual(textView.string, "local Mac edits – must never be lost")
        XCTAssertTrue(store.tabs.first(where: { $0.id == tabID })?.isDirty == true)

        // Now simulate a second external edit arriving while we trigger conflict + "Keep mine" race protection:
        try "remote iPad v3".write(to: fileURL, atomically: true, encoding: .utf8)
        XCTAssertFalse(store.saveFile(id: tabID))
        guard case .conflict = store.fileIssues[tabID] else {
            XCTFail("Expected conflict against remote iPad v3")
            return
        }
        // If disk changes AGAIN to v4 before user clicks "Keep mine", "Keep mine" must NOT clobber v4!
        try "remote iPad v4".write(to: fileURL, atomically: true, encoding: .utf8)
        coordinator.keepLocalVersion(for: bonsplitTabID)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "remote iPad v4")
        guard case .conflict(let updatedConflict) = store.fileIssues[tabID] else {
            XCTFail("Expected conflict to update to v4 rather than clobbering v4")
            return
        }
        XCTAssertEqual(updatedConflict.diskContent, "remote iPad v4")

        // Clicking "Keep mine" when disk is still v4 succeeds and updates baseline cleanly.
        coordinator.keepLocalVersion(for: bonsplitTabID)
        XCTAssertNil(store.fileIssues[tabID])
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "local Mac edits – must never be lost")
        XCTAssertFalse(store.tabs.first(where: { $0.id == tabID })?.isDirty == true)
    }

    // MARK: - 5. Async save revision fencing when typing continues mid-save

    @MainActor
    func testAsyncSaveAdvancesBaselineWithoutClearingDirtyWhenTypingContinuesMidFlight() throws {
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let slowIO = ControlledAsyncFileIO()
        let store = TabStore(sessionURL: sessionURL, fileIO: slowIO)
        let fileURL = rootDir.appendingPathComponent("midflight.txt")
        try "v0".write(to: fileURL, atomically: true, encoding: .utf8)

        store.openFile(url: fileURL)
        let tabID = try XCTUnwrap(store.selectedTabID)

        store.updateContent(id: tabID, content: "v1")
        let firstSaveFinished = expectation(description: "First async save completed")
        store.saveTabAsync(id: tabID) { _ in
            firstSaveFinished.fulfill()
        }

        // Background write of "v1" executes on disk while the user keeps typing "v2" before @MainActor completion runs.
        slowIO.executeNextWriteWithoutDeliveringCompletion()
        store.updateContent(id: tabID, content: "v2")
        slowIO.deliverHeldCompletions()

        wait(for: [firstSaveFinished], timeout: 2.0)

        // Baseline must have advanced to v1, while tab remains dirty with content "v2"!
        let tabAfterFirstSave = try XCTUnwrap(store.selectedTab)
        XCTAssertEqual(tabAfterFirstSave.content, "v2")
        XCTAssertEqual(tabAfterFirstSave.lastKnownDiskHash, FileSyncHash.sha256("v1"))
        XCTAssertTrue(tabAfterFirstSave.isDirty, "Mid-save keystrokes must never be marked clean prematurely")

        // Follow-up queued save now writes "v2" cleanly.
        slowIO.releaseNextPendingAsyncOperation()
        let settled = expectation(description: "Follow-up save finished")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { settled.fulfill() }
        wait(for: [settled], timeout: 1.0)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "v2")
        XCTAssertFalse(store.selectedTab?.isDirty == true)
    }

    // MARK: - 6. Hardened FileWatcher survives atomic delete-gap-recreate swap

    func testFileWatcherRecoversAcrossTransientAtomicDeleteAndRecreateGap() throws {
        let watcher = FileWatcher()
        defer { watcher.stopAll() }

        let fileURL = rootDir.appendingPathComponent("atomic-swap.txt")
        try "before".write(to: fileURL, atomically: true, encoding: .utf8)

        var observedContents: [String] = []
        let sawRecreated = expectation(description: "Watcher recovered after transient unlink gap")

        watcher.watch(url: fileURL) {
            if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                observedContents.append(text)
                if text == "after gap" {
                    sawRecreated.fulfill()
                }
            }
        }

        // Unlink the file and wait 80 ms before recreating it (simulating bird / external atomic swap gap).
        try FileManager.default.removeItem(at: fileURL)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            try? "after gap".write(to: fileURL, atomically: true, encoding: .utf8)
        }

        wait(for: [sawRecreated], timeout: 3.0)
        XCTAssertTrue(observedContents.contains("after gap"))
    }

    // MARK: - 7. Scratch note archival & corrupted session quarantine

    @MainActor
    func testClosingScratchNoteArchivesRecoveryCopyAndCorruptedSessionIsQuarantined() throws {
        let sessionURL = rootDir.appendingPathComponent("session.json")
        do {
            let store = TabStore(sessionURL: sessionURL)
            let scratchID = try XCTUnwrap(store.selectedTabID)
            store.updateContent(id: scratchID, content: "Unsaved scratch idea 42")
            store.closeTab(id: scratchID)

            let closedScratchDir = rootDir.appendingPathComponent("ClosedScratch", isDirectory: true)
            let archived = try FileManager.default.contentsOfDirectory(at: closedScratchDir, includingPropertiesForKeys: nil)
            XCTAssertEqual(archived.count, 1)
            XCTAssertEqual(try String(contentsOf: archived[0], encoding: .utf8), "Unsaved scratch idea 42")
        }

        // Write malformed bytes to session.json and verify TabStore quarantines them rather than destroying them.
        let malformed = Data("{ broken json".utf8)
        try malformed.write(to: sessionURL, options: .atomic)
        _ = TabStore(sessionURL: sessionURL)

        let files = try FileManager.default.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil)
        let quarantined = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("session.corrupted-") })
        XCTAssertEqual(try Data(contentsOf: quarantined), malformed)
    }

    // MARK: - 8. Post-conflict edits (L1 -> L2) are archived before `Use disk`, with unique folders in the same second

    @MainActor
    func testPostConflictEditsAreDurablyArchivedBeforeUseDisk() throws {
        _ = NSApplication.shared
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let store = TabStore(sessionURL: sessionURL)
        let coordinator = EditorCoordinator(tabStore: store)
        let fileURL = rootDir.appendingPathComponent("evolving.md")
        try "base".write(to: fileURL, atomically: true, encoding: .utf8)

        coordinator.openFile(url: fileURL)
        let tabID = try XCTUnwrap(store.selectedTabID)
        let pane = try XCTUnwrap(coordinator.controller.focusedPaneId)
        let bonsplitID = try XCTUnwrap(coordinator.controller.selectedTab(inPane: pane)?.id)

        // Trigger initial conflict with L1 vs D1.
        store.updateContent(id: tabID, content: "L1 initial local")
        try "D1 external".write(to: fileURL, atomically: true, encoding: .utf8)
        XCTAssertFalse(store.saveFile(id: tabID))
        guard case .conflict(let firstConflict) = store.fileIssues[tabID] else {
            return XCTFail("Expected conflict")
        }
        let firstFolder = try XCTUnwrap(firstConflict.archiveReceipt?.directoryURL)

        // User types L2 while the conflict banner is visible, then clicks "Use disk".
        store.updateContent(id: tabID, content: "L2 post-banner edits that must survive")
        coordinator.useDiskVersion(for: bonsplitID)

        let conflictsDir = rootDir.appendingPathComponent("Conflicts", isDirectory: true)
        let folders = try FileManager.default.contentsOfDirectory(at: conflictsDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(folders.count, 2, "Two distinct archive folders must exist without overwriting L1's folder")
        XCTAssertTrue(folders.contains { CanonicalFileIdentity.matches($0, firstFolder) })

        let savedLocalContents = try folders.map { folder -> String in
            let localFile = folder.appendingPathComponent("evolving.local.md")
            return try String(contentsOf: localFile, encoding: .utf8)
        }
        XCTAssertTrue(savedLocalContents.contains("L1 initial local"))
        XCTAssertTrue(savedLocalContents.contains("L2 post-banner edits that must survive"))
    }

    // MARK: - 9. Undo while async save is queued followed by Close leaves the undone baseline on disk

    @MainActor
    func testUndoWhileAsyncSaveQueuedThenCloseLeavesUndoneBaselineOnDisk() throws {
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let controlledIO = ControlledAsyncFileIO()
        let store = TabStore(sessionURL: sessionURL, fileIO: controlledIO)
        let coordinator = EditorCoordinator(tabStore: store)
        let fileURL = rootDir.appendingPathComponent("undo-close.txt")
        try "B".write(to: fileURL, atomically: true, encoding: .utf8)

        coordinator.openFile(url: fileURL)
        let tabID = try XCTUnwrap(store.selectedTabID)

        // Edit to L and queue async save (not yet executed).
        store.updateContent(id: tabID, content: "L")
        store.saveTabAsync(id: tabID)
        XCTAssertTrue(store.hasInFlightSave(id: tabID))

        // Undo back to B before the queued save runs, then close the tab.
        store.updateContent(id: tabID, content: "B")
        coordinator.closeCurrentTab()

        // Release any queued async block after close.
        controlledIO.releaseNextPendingAsyncOperation()
        let settled = expectation(description: "Background queue drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { settled.fulfill() }
        wait(for: [settled], timeout: 1.0)

        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "B")
    }

    // MARK: - 10. Synchronous save after in-flight async write commit never self-conflicts

    @MainActor
    func testSynchronousSaveAfterInFlightAsyncCommitProducesNoSelfConflict() throws {
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let controlledIO = ControlledAsyncFileIO()
        let store = TabStore(sessionURL: sessionURL, fileIO: controlledIO)
        let fileURL = rootDir.appendingPathComponent("sync-after-async.txt")
        try "B".write(to: fileURL, atomically: true, encoding: .utf8)

        store.openFile(url: fileURL)
        let tabID = try XCTUnwrap(store.selectedTabID)

        store.updateContent(id: tabID, content: "L1")
        store.saveTabAsync(id: tabID)

        // Execute the underlying disk write of L1 synchronously, while holding back the @MainActor completion!
        controlledIO.executeNextWriteWithoutDeliveringCompletion()
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "L1")

        // User types L2 and presses Cmd+S (`saveFile`) before @MainActor received L1's completion.
        store.updateContent(id: tabID, content: "L2")
        XCTAssertTrue(store.saveFile(id: tabID))
        controlledIO.deliverHeldCompletions()

        let settled = expectation(description: "Main queue settled")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 1.0)

        XCTAssertNil(store.fileIssues[tabID], "Synchronous save must recognise our own in-flight targetHash")
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "L2")
        XCTAssertFalse(store.selectedTab?.isDirty == true)
    }

    // MARK: - 11. Evicted restored and opened iCloud files unblock automatically once downloaded

    @MainActor
    func testEvictedRestoredFileUnblocksAndReconcilesOnceCloudDownloadCompletes() throws {
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let fileURL = rootDir.appendingPathComponent("evicted.md")
        try "cloud v2".write(to: fileURL, atomically: true, encoding: .utf8)

        let tab = TabData(
            name: "evicted.md",
            content: "cloud v1",
            language: "markdown",
            fileURL: fileURL,
            languageLocked: true,
            isDirty: false,
            lastKnownDiskHash: FileSyncHash.sha256("cloud v1"),
            lastKnownDiskByteCount: "cloud v1".utf8.count
        )
        try JSONEncoder().encode(SessionData(tabs: [tab], selectedTabID: tab.id)).write(to: sessionURL)

        let evictableIO = EvictableMockFileIO(evicted: true)
        let restored = TabStore(sessionURL: sessionURL, fileIO: evictableIO)
        restored.reconcileRestoredFilesSynchronously()

        // While evicted, pendingDiskReconciliation stays set to protect against overwrites.
        XCTAssertTrue(restored.pendingDiskReconciliation.contains(tab.id))
        XCTAssertEqual(restored.tabs.first?.content, "cloud v1")

        // Simulate iCloud finishing download and focus reconciliation running.
        evictableIO.setEvicted(false)
        let reloaded = expectation(description: "Downloaded file reconciled")
        let sub = restored.$tabs.dropFirst().first(where: { $0.first?.content == "cloud v2" })
            .sink { _ in reloaded.fulfill() }
        defer { sub.cancel() }

        restored.reconcileOpenFilesAsync()
        wait(for: [reloaded], timeout: 2.0)

        XCTAssertFalse(restored.pendingDiskReconciliation.contains(tab.id))
        XCTAssertEqual(restored.tabs.first?.content, "cloud v2")
        XCTAssertNil(restored.fileIssues[tab.id])
    }

    // MARK: - 12. IME marked text is not written by periodic/focus saves until committed

    @MainActor
    func testIMEMarkedTextIsDeferredFromDiskUntilCompositionCommits() throws {
        _ = NSApplication.shared
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let store = TabStore(sessionURL: sessionURL)
        let coordinator = EditorCoordinator(tabStore: store)
        let fileURL = rootDir.appendingPathComponent("ime.txt")
        try "hello ".write(to: fileURL, atomically: true, encoding: .utf8)

        coordinator.openFile(url: fileURL)
        let textView = try XCTUnwrap(coordinator.activeTextView())
        textView.setSelectedRange(NSRange(location: 6, length: 0))
        textView.setMarkedText(
            "かな",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())

        // Periodic/focus save while marked text is uncommitted must NOT write uncommitted IME syllables to disk.
        store.saveAll()
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "hello ")

        // Committing marked text propagates the edit and allows saving.
        textView.unmarkText()
        XCTAssertFalse(textView.hasMarkedText())
        store.saveAll()
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "hello かな")
    }

    // MARK: - 13. Unicode NFC -> NFD external rewrite and Cmd+S on clean tab never false-conflict or revert

    @MainActor
    func testUnicodeNFDExternalRewriteAndCleanManualSaveReloadExactBytesWithoutFalseConflict() throws {
        let sessionURL = rootDir.appendingPathComponent("session.json")
        let store = TabStore(sessionURL: sessionURL)
        let fileURL = rootDir.appendingPathComponent("unicode.txt")
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        XCTAssertEqual(nfc, nfd, "Swift String equality treats NFC and NFD as canonically equal")
        XCTAssertNotEqual(FileSyncHash.sha256(nfc), FileSyncHash.sha256(nfd))

        try Data(nfc.utf8).write(to: fileURL, options: .atomic)
        store.openFile(url: fileURL)
        let tabID = try XCTUnwrap(store.selectedTabID)

        // Rewrite file externally with NFD bytes and press Cmd+S (`saveFile`) before watcher fires.
        try Data(nfd.utf8).write(to: fileURL, options: .atomic)
        XCTAssertTrue(store.saveFile(id: tabID))
        XCTAssertNil(store.fileIssues[tabID])
        XCTAssertTrue(store.selectedTab?.content.utf8.elementsEqual(nfd.utf8) == true)
        XCTAssertEqual(store.selectedTab?.lastKnownDiskHash, FileSyncHash.sha256(nfd))
        XCTAssertFalse(store.selectedTab?.isDirty == true)
    }

    // MARK: - 14. Failed scratch archive vetoes close so scratch notes cannot be lost

    @MainActor
    func testFailedScratchArchiveVetoesTabClose() throws {
        let sessionURL = rootDir.appendingPathComponent("session.json")
        // Sabotage `ClosedScratch` by placing a regular file where the directory must be created.
        let blocker = rootDir.appendingPathComponent("ClosedScratch")
        try Data("not a directory".utf8).write(to: blocker)

        let store = TabStore(sessionURL: sessionURL)
        let coordinator = EditorCoordinator(tabStore: store)
        let scratchID = try XCTUnwrap(store.selectedTabID)
        store.updateContent(id: scratchID, content: "irreplaceable scratch note")

        XCTAssertFalse(coordinator.confirmCloseTab(try XCTUnwrap(store.selectedTab)))
        coordinator.closeCurrentTab()
        XCTAssertEqual(store.selectedTab?.content, "irreplaceable scratch note")
    }
}

private final class ControlledAsyncFileIO: DocumentFileIO, @unchecked Sendable {
    private struct PendingOp {
        let executeOperation: () -> (() -> Void)
    }

    private let underlying = CoordinatedDocumentFileIO()
    private let lock = NSLock()
    private var pendingOps: [PendingOp] = []
    private var heldCompletions: [() -> Void] = []

    func readDocument(at url: URL, requestDownloadIfNeeded: Bool, timeout: TimeInterval) -> DiskReadOutcome {
        underlying.readDocument(at: url, requestDownloadIfNeeded: requestDownloadIfNeeded, timeout: timeout)
    }

    func writeDocument(_ request: VerifiedWriteRequest, timeout: TimeInterval) -> VerifiedWriteOutcome {
        underlying.writeDocument(request, timeout: timeout)
    }

    func resolveCloudConflicts(at url: URL, onlyMatchingHashes allowedHashes: Set<String>, timeout: TimeInterval) -> Bool {
        underlying.resolveCloudConflicts(at: url, onlyMatchingHashes: allowedHashes, timeout: timeout)
    }

    func performAsync<T: Sendable>(
        for url: URL,
        _ operation: @escaping @Sendable () -> T,
        completion: @escaping @MainActor (T) -> Void
    ) {
        let op = PendingOp {
            let result = operation()
            return {
                DispatchQueue.main.async {
                    completion(result)
                }
            }
        }
        lock.lock()
        pendingOps.append(op)
        lock.unlock()
    }

    func releaseNextPendingAsyncOperation() {
        lock.lock()
        let next = pendingOps.isEmpty ? nil : pendingOps.removeFirst()
        lock.unlock()
        if let next {
            DispatchQueue.global(qos: .userInitiated).async {
                let deliver = next.executeOperation()
                deliver()
            }
        }
    }

    func executeNextWriteWithoutDeliveringCompletion() {
        lock.lock()
        let next = pendingOps.isEmpty ? nil : pendingOps.removeFirst()
        lock.unlock()
        guard let next else { return }
        let deliver = next.executeOperation()
        lock.lock()
        heldCompletions.append(deliver)
        lock.unlock()
    }

    func deliverHeldCompletions() {
        lock.lock()
        let completions = heldCompletions
        heldCompletions.removeAll()
        lock.unlock()
        for deliver in completions {
            deliver()
        }
    }
}

private final class EvictableMockFileIO: DocumentFileIO, @unchecked Sendable {
    private let underlying = CoordinatedDocumentFileIO()
    private let lock = NSLock()
    private var isEvicted: Bool

    init(evicted: Bool) {
        self.isEvicted = evicted
    }

    func setEvicted(_ evicted: Bool) {
        lock.lock()
        isEvicted = evicted
        lock.unlock()
    }

    private func currentlyEvicted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isEvicted
    }

    func readDocument(at url: URL, requestDownloadIfNeeded: Bool, timeout: TimeInterval) -> DiskReadOutcome {
        if currentlyEvicted() {
            return .evictedOrDownloading
        }
        return underlying.readDocument(at: url, requestDownloadIfNeeded: requestDownloadIfNeeded, timeout: timeout)
    }

    func writeDocument(_ request: VerifiedWriteRequest, timeout: TimeInterval) -> VerifiedWriteOutcome {
        if currentlyEvicted() {
            return .deferredCloudDownload
        }
        return underlying.writeDocument(request, timeout: timeout)
    }

    func resolveCloudConflicts(at url: URL, onlyMatchingHashes allowedHashes: Set<String>, timeout: TimeInterval) -> Bool {
        underlying.resolveCloudConflicts(at: url, onlyMatchingHashes: allowedHashes, timeout: timeout)
    }

    func performAsync<T: Sendable>(
        for url: URL,
        _ operation: @escaping @Sendable () -> T,
        completion: @escaping @MainActor (T) -> Void
    ) {
        underlying.performAsync(for: url, operation, completion: completion)
    }
}
