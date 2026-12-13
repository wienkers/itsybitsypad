import Cocoa

public func launchApp() {
    let app = NSApplication.shared
    if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil {
        app.run()
        return
    }
    LegacyMigration.migrateIfNeeded()
    let delegate = MainActor.assumeIsolated { AppDelegate() }
    app.delegate = delegate
    app.run()
}
