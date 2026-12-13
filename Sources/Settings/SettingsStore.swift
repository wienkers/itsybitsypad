import Cocoa
import ServiceManagement

extension Notification.Name {
    static let settingsChanged = Notification.Name("settingsChanged")
}

class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    private var isLoading = true
    let defaults: UserDefaults

    @Published var launchAtLogin: Bool = false {
        didSet {
            guard !isLoading, launchAtLogin != oldValue else { return }
            if launchAtLogin {
                try? SMAppService.mainApp.register()
            } else {
                try? SMAppService.mainApp.unregister()
            }
        }
    }

    @Published var shortcut: String = "" {
        didSet {
            guard !isLoading else { return }
            defaults.set(shortcut, forKey: shortcutKey)
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var shortcutKeys: ShortcutKeys? = nil {
        didSet {
            guard !isLoading else { return }
            if let keys = shortcutKeys, let data = try? JSONEncoder().encode(keys) {
                defaults.set(data, forKey: shortcutKeysKey)
            } else {
                defaults.removeObject(forKey: shortcutKeysKey)
            }
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var editorFontName: String = "System Mono" {
        didSet {
            guard !isLoading else { return }
            defaults.set(editorFontName, forKey: "editorFontName")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var editorFontSize: Double = 14 {
        didSet {
            let clamped = min(36, max(8, editorFontSize))
            if clamped != editorFontSize {
                editorFontSize = clamped
                return
            }
            guard !isLoading else { return }
            defaults.set(editorFontSize, forKey: "editorFontSize")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var appearanceOverride: String = "system" {
        didSet {
            guard !isLoading else { return }
            defaults.set(appearanceOverride, forKey: "appearanceOverride")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var syntaxTheme: String = SyntaxThemeRegistry.defaultTheme.id {
        didSet {
            guard !isLoading else { return }
            defaults.set(syntaxTheme, forKey: "syntaxTheme")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var showInDock: Bool = true {
        didSet {
            guard !isLoading else { return }
            defaults.set(showInDock, forKey: "showInDock")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var showInMenuBar: Bool = true {
        didSet {
            guard !isLoading else { return }
            defaults.set(showInMenuBar, forKey: "showInMenuBar")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var newTabOnLaunch: Bool = false {
        didSet {
            guard !isLoading else { return }
            defaults.set(newTabOnLaunch, forKey: "newTabOnLaunch")
        }
    }

    @Published var showLineNumbers: Bool = true {
        didSet {
            guard !isLoading else { return }
            defaults.set(showLineNumbers, forKey: "showLineNumbers")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var highlightCurrentLine: Bool = false {
        didSet {
            guard !isLoading else { return }
            defaults.set(highlightCurrentLine, forKey: "highlightCurrentLine")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var indentUsingSpaces: Bool = true {
        didSet {
            guard !isLoading else { return }
            defaults.set(indentUsingSpaces, forKey: "indentUsingSpaces")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var tabWidth: Int = 4 {
        didSet {
            let clamped = min(8, max(1, tabWidth))
            if clamped != tabWidth {
                tabWidth = clamped
                return
            }
            guard !isLoading else { return }
            defaults.set(tabWidth, forKey: "tabWidth")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var wordWrap: Bool = true {
        didSet {
            guard !isLoading else { return }
            defaults.set(wordWrap, forKey: "wordWrap")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var bulletListsEnabled: Bool = true {
        didSet {
            guard !isLoading else { return }
            defaults.set(bulletListsEnabled, forKey: "bulletListsEnabled")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var numberedListsEnabled: Bool = true {
        didSet {
            guard !isLoading else { return }
            defaults.set(numberedListsEnabled, forKey: "numberedListsEnabled")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var checklistsEnabled: Bool = true {
        didSet {
            guard !isLoading else { return }
            defaults.set(checklistsEnabled, forKey: "checklistsEnabled")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var clickableLinks: Bool = true {
        didSet {
            guard !isLoading else { return }
            defaults.set(clickableLinks, forKey: "clickableLinks")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var spellChecking: Bool = true {
        didSet {
            guard !isLoading else { return }
            defaults.set(spellChecking, forKey: "spellChecking")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var lineSpacing: Double = 1.0 {
        didSet {
            let clamped = min(2.0, max(1.0, lineSpacing))
            if clamped != lineSpacing {
                lineSpacing = clamped
                return
            }
            guard !isLoading else { return }
            defaults.set(lineSpacing, forKey: "lineSpacing")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    @Published var letterSpacing: Double = 0.0 {
        didSet {
            let clamped = min(5.0, max(0.0, letterSpacing))
            if clamped != letterSpacing {
                letterSpacing = clamped
                return
            }
            guard !isLoading else { return }
            defaults.set(letterSpacing, forKey: "letterSpacing")
            NotificationCenter.default.post(name: .settingsChanged, object: nil)
        }
    }

    var indentString: String {
        indentUsingSpaces ? String(repeating: " ", count: tabWidth) : "\t"
    }

    var editorFont: NSFont {
        if editorFontName == "System Mono" {
            return NSFont.monospacedSystemFont(ofSize: CGFloat(editorFontSize), weight: .regular)
        }
        return NSFont(name: editorFontName, size: CGFloat(editorFontSize))
            ?? NSFont.monospacedSystemFont(ofSize: CGFloat(editorFontSize), weight: .regular)
    }

    static let availableFonts: [(name: String, displayName: String)] = {
        var fonts: [(String, String)] = [("System Mono", "System mono")]
        let monoFamilies = NSFontManager.shared.availableFontFamilies.filter { family in
            guard let font = NSFont(name: family, size: 13) else { return false }
            return font.isFixedPitch || family.lowercased().contains("mono") || family.lowercased().contains("code")
        }
        for family in monoFamilies.sorted() {
            fonts.append((family, family))
        }
        return fonts
    }()

    private let shortcutKey = "shortcut"
    private let shortcutKeysKey = "shortcutKeys"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loadSettings()
        syncLaunchAtLoginStatus()
        isLoading = false
    }

    func syncLaunchAtLoginStatus() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func loadSettings() {
        shortcut = defaults.string(forKey: shortcutKey) ?? "⌥⌥ L"
        editorFontName = defaults.string(forKey: "editorFontName") ?? "System Mono"
        let savedSize = defaults.double(forKey: "editorFontSize")
        editorFontSize = savedSize > 0 ? min(36, max(8, savedSize)) : 14
        appearanceOverride = defaults.string(forKey: "appearanceOverride") ?? "system"
        syntaxTheme = SyntaxThemeRegistry.theme(for: defaults.string(forKey: "syntaxTheme")).id
        showInDock = defaults.object(forKey: "showInDock") as? Bool ?? true
        showInMenuBar = defaults.object(forKey: "showInMenuBar") as? Bool ?? true
        newTabOnLaunch = defaults.bool(forKey: "newTabOnLaunch")
        showLineNumbers = defaults.object(forKey: "showLineNumbers") as? Bool ?? true
        highlightCurrentLine = defaults.bool(forKey: "highlightCurrentLine")
        indentUsingSpaces = defaults.object(forKey: "indentUsingSpaces") as? Bool ?? true
        let savedTabWidth = defaults.integer(forKey: "tabWidth")
        tabWidth = savedTabWidth > 0 ? min(8, max(1, savedTabWidth)) : 4
        wordWrap = defaults.object(forKey: "wordWrap") as? Bool ?? true
        bulletListsEnabled = defaults.object(forKey: "bulletListsEnabled") as? Bool ?? true
        numberedListsEnabled = defaults.object(forKey: "numberedListsEnabled") as? Bool ?? true
        checklistsEnabled = defaults.object(forKey: "checklistsEnabled") as? Bool ?? true
        clickableLinks = defaults.object(forKey: "clickableLinks") as? Bool ?? true
        spellChecking = defaults.object(forKey: "spellChecking") as? Bool ?? true
        let savedLineSpacing = defaults.double(forKey: "lineSpacing")
        lineSpacing = savedLineSpacing > 0 ? min(2.0, max(1.0, savedLineSpacing)) : 1.0
        letterSpacing = min(5.0, max(0.0, defaults.double(forKey: "letterSpacing")))
        if let data = defaults.data(forKey: shortcutKeysKey),
           let keys = try? JSONDecoder().decode(ShortcutKeys.self, from: data) {
            shortcutKeys = keys
        } else if shortcut.isEmpty {
            // User deliberately cleared the shortcut – don't restore default
            shortcutKeys = nil
        } else {
            shortcutKeys = ShortcutKeys(modifiers: 0, keyCode: 0, isTripleTap: true, tapModifier: "left-option")
        }
    }
}
