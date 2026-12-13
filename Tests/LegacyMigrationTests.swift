import XCTest
@testable import NotepadCore

final class LegacyMigrationTests: XCTestCase {
    private let fileManager = FileManager.default
    private var legacyDirectory: URL!
    private var targetDirectory: URL!
    private var sourceDefaults: UserDefaults!
    private var targetDefaults: UserDefaults!

    override func setUpWithError() throws {
        let identifier = UUID().uuidString
        let root = fileManager.temporaryDirectory.appendingPathComponent(identifier, isDirectory: true)
        legacyDirectory = root.appendingPathComponent("Itsypad", isDirectory: true)
        targetDirectory = root.appendingPathComponent("Notepad", isDirectory: true)
        sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: "com.wienkers.notepad.test.source.\(identifier)"))
        targetDefaults = try XCTUnwrap(UserDefaults(suiteName: "com.wienkers.notepad.test.target.\(identifier)"))
        addTeardownBlock { [fileManager] in
            try fileManager.removeItem(at: root)
        }
        addTeardownBlock { [sourceDefaults, targetDefaults] in
            sourceDefaults?.removePersistentDomain(forName: "com.wienkers.notepad.test.source.\(identifier)")
            targetDefaults?.removePersistentDomain(forName: "com.wienkers.notepad.test.target.\(identifier)")
        }
        try fileManager.createDirectory(at: legacyDirectory, withIntermediateDirectories: true)
    }

    func testCopiesSessionAndPreservesExistingDestinationOnRetry() throws {
        let legacySession = legacyDirectory.appendingPathComponent("session.json")
        let targetSession = targetDirectory.appendingPathComponent("session.json")
        let backup = Data("original session".utf8)
        let updated = Data("edited after migration".utf8)
        try backup.write(to: legacySession)

        migrate()
        XCTAssertEqual(try Data(contentsOf: targetSession), backup)
        XCTAssertEqual(try Data(contentsOf: legacySession), backup)
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: targetDirectory.path), ["session.json"])

        try updated.write(to: targetSession)
        migrate()
        XCTAssertEqual(try Data(contentsOf: targetSession), updated)
        XCTAssertEqual(try Data(contentsOf: legacySession), backup)
    }

    func testMigratesSupportedPreferencesOnceAndPreservesExistingValues() throws {
        sourceDefaults.set("itsypad", forKey: "syntaxTheme")
        sourceDefaults.set("⌥⌥⌥ L", forKey: "shortcut")
        let shortcut = ShortcutKeys(modifiers: 0, keyCode: 0, isTripleTap: true, tapModifier: "left-option")
        sourceDefaults.set(try JSONEncoder().encode(shortcut), forKey: "shortcutKeys")
        sourceDefaults.set(false, forKey: "wordWrap")
        sourceDefaults.set(22.0, forKey: "editorFontSize")
        sourceDefaults.set(false, forKey: "clipboardEnabled")
        targetDefaults.set(17.0, forKey: "editorFontSize")

        migrate()
        XCTAssertFalse(fileManager.fileExists(atPath: targetDirectory.path))
        XCTAssertEqual(targetDefaults.string(forKey: "syntaxTheme"), "notepad")
        XCTAssertEqual(targetDefaults.string(forKey: "shortcut"), "⌥⌥ L")
        XCTAssertEqual(targetDefaults.data(forKey: "shortcutKeys"), sourceDefaults.data(forKey: "shortcutKeys"))
        XCTAssertEqual(targetDefaults.object(forKey: "wordWrap") as? Bool, false)
        XCTAssertEqual(targetDefaults.double(forKey: "editorFontSize"), 17.0)
        XCTAssertNil(targetDefaults.object(forKey: "clipboardEnabled"))
        XCTAssertEqual(sourceDefaults.string(forKey: "syntaxTheme"), "itsypad")
        XCTAssertEqual(sourceDefaults.string(forKey: "shortcut"), "⌥⌥⌥ L")

        sourceDefaults.set(false, forKey: "showLineNumbers")
        migrate()
        XCTAssertNil(targetDefaults.object(forKey: "showLineNumbers"))
        XCTAssertTrue(targetDefaults.bool(forKey: "notepadMigratedPreferencesV1"))
    }

    private func migrate() {
        LegacyMigration.migrateIfNeeded(
            fileManager: fileManager,
            legacySupportDir: legacyDirectory,
            targetSupportDir: targetDirectory,
            sourceDefaults: sourceDefaults,
            targetDefaults: targetDefaults
        )
    }
}
