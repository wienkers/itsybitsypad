import Foundation

enum LegacyMigration {
    private static let preferenceFlag = "notepadMigratedPreferencesV1"
    private static let preferenceKeys = [
        "shortcut", "shortcutKeys", "showInDock", "showInMenuBar", "newTabOnLaunch",
        "editorFontName", "editorFontSize", "appearanceOverride", "syntaxTheme",
        "showLineNumbers", "highlightCurrentLine", "indentUsingSpaces", "tabWidth",
        "wordWrap", "bulletListsEnabled", "numberedListsEnabled", "checklistsEnabled",
        "clickableLinks", "spellChecking", "lineSpacing", "letterSpacing",
    ]

    // The direct build has access to these folders outside its sandbox container.
    // App Store builds save their own session inside their container.
    private static var homeDirectory: URL {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else {
            return FileManager.default.homeDirectoryForCurrentUser
        }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
    }

    private static var homeSupportDirectory: URL {
        homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    private static var resolvedLegacySupportDirectory: URL {
        let directDir = homeSupportDirectory.appendingPathComponent("Itsypad", isDirectory: true)
        #if !APPSTORE
        if FileManager.default.fileExists(atPath: directDir.appendingPathComponent("session.json").path) {
            return directDir
        }
        let containerDir = homeDirectory.appendingPathComponent(
            "Library/Containers/com.nickustinov.itsypad/Data/Library/Application Support/Itsypad",
            isDirectory: true
        )
        if FileManager.default.isReadableFile(atPath: containerDir.appendingPathComponent("session.json").path) {
            return containerDir
        }
        #endif
        return directDir
    }

    static var notepadSupportDirectory: URL {
        #if APPSTORE
        let supportDirectory = URL.applicationSupportDirectory
        #else
        let supportDirectory = homeSupportDirectory
        #endif
        return supportDirectory.appendingPathComponent("Notepad", isDirectory: true)
    }

    static func normaliseLegacyShortcut(_ shortcut: String) -> String {
        guard modifierTapCount == 2 else { return shortcut }
        for symbol in ["⌥", "⌃", "⇧", "⌘"] {
            let triple = String(repeating: symbol, count: 3)
            if shortcut.hasPrefix(triple) {
                return String(repeating: symbol, count: 2) + shortcut.dropFirst(triple.count)
            }
        }
        return shortcut
    }

    static func migrateIfNeeded() {
        // A UserDefaults suite can be opened before its persistent domain exists.
        let targetDefaults = UserDefaults.standard
        let sourceDefaults: UserDefaults?
        if targetDefaults.bool(forKey: preferenceFlag) {
            sourceDefaults = nil
        } else {
            sourceDefaults = ["com.wienkers.itsypad", "com.nickustinov.itsypad"].lazy.compactMap { domain -> UserDefaults? in
                guard let suite = UserDefaults(suiteName: domain),
                      let preferences = suite.persistentDomain(forName: domain),
                      preferenceKeys.contains(where: { preferences[$0] != nil }) else { return nil }
                return suite
            }.first
        }

        migrateIfNeeded(
            fileManager: .default,
            legacySupportDir: resolvedLegacySupportDirectory,
            targetSupportDir: notepadSupportDirectory,
            sourceDefaults: sourceDefaults,
            targetDefaults: targetDefaults
        )
    }

    static func migrateIfNeeded(
        fileManager: FileManager,
        legacySupportDir: URL,
        targetSupportDir: URL,
        sourceDefaults: UserDefaults?,
        targetDefaults: UserDefaults
    ) {
        let legacySession = legacySupportDir.appendingPathComponent("session.json")
        let targetSession = targetSupportDir.appendingPathComponent("session.json")
        if !fileManager.fileExists(atPath: targetSession.path),
           fileManager.fileExists(atPath: legacySession.path) {
            do {
                try fileManager.createDirectory(at: targetSupportDir, withIntermediateDirectories: true)
                let staging = targetSupportDir.appendingPathComponent(".session-migration-\(UUID())", isDirectory: true)
                try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
                defer { try? fileManager.removeItem(at: staging) }

                // Publish only after the copy succeeds. Linking fails if another launch created a session.
                let copy = staging.appendingPathComponent("session.json")
                try fileManager.copyItem(at: legacySession, to: copy)
                try fileManager.linkItem(at: copy, to: targetSession)
            } catch CocoaError.fileWriteFileExists {
                // Another launch has already created the destination.
            } catch {
                NSLog("Notepad could not copy the legacy session: %@", String(describing: error))
            }
        }

        guard !targetDefaults.bool(forKey: preferenceFlag) else { return }
        for key in preferenceKeys where targetDefaults.object(forKey: key) == nil {
            guard let value = sourceDefaults?.object(forKey: key) else { continue }
            switch (key, value as? String) {
            case ("syntaxTheme", "itsypad"):
                targetDefaults.set("notepad", forKey: key)
            case ("shortcut", let shortcutValue?):
                targetDefaults.set(normaliseLegacyShortcut(shortcutValue), forKey: key)
            default:
                targetDefaults.set(value, forKey: key)
            }
        }
        targetDefaults.set(true, forKey: preferenceFlag)
    }
}
