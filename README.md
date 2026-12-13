# Notepad

[![Tests](https://github.com/wienkers/notepad/actions/workflows/tests.yml/badge.svg)](https://github.com/wienkers/notepad/actions/workflows/tests.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A scratchpad for Mac with tabs, split panes and syntax highlighting. Double-tap left Option to open it above the current Space, including over a full-screen app. Double-tap Command to switch keyboard focus between the visible scratchpad and the previous app.

## Editor

- **Multi-tab and split view** – work on multiple notes and files in panes built with [Bonsplit](https://github.com/almonk/bonsplit).
- **Syntax highlighting** – automatic language detection and light and dark themes via [highlight.js](https://highlightjs.org).
- **Search** – find and replace in a tab or search across all open tabs.
- **Markdown preview** – view rendered Markdown alongside the source with ⇧⌘P.
- **Session persistence** – the session stores open tabs, pane layout and cursor positions locally. File-backed edits save to disk every minute, on focus changes and when the tab closes.
- **Menu bar and Dock** – configure where Notepad appears, set a global shortcut or open it at login in Settings.

## Lists and checklists

Notepad supports markdown-compatible lists and checklists directly in the editor. All state lives in the text itself.

### Syntax

```
- bullet item
* also a bullet
1. numbered item
- [ ] unchecked task
- [x] completed task
```

### How it works

Type a list prefix and start writing. Press **Enter** to auto-continue with the next item. Press **Enter** on an empty item to exit list mode. Use **Tab** / **Shift+Tab** to indent and outdent list items.

For checklists, press **⇧⌘M** to convert any line(s) to a checklist, or type `- [ ] ` manually. Toggle checkboxes with **⌘Return** or by clicking directly on the `[ ]` / `[x]` brackets. Checked items appear with ~~strikethrough~~ and dimmed text.

Move lines up or down with **⌥⌘↑** / **⌥⌘↓**. Wrapped list lines align to the start of the list text.

### Visual styling

| Element | Appearance |
|---|---|
| Bullet dashes `-`, `*` | 🔴 Magenta/red (`bulletDashColor`) |
| Ordered numbers `1.` | 🔴 Magenta/red (`bulletDashColor`) |
| Checkbox brackets `[ ]`, `[x]` | 🟣 Purple |
| Checked item content | ~~Strikethrough~~ + dimmed |
| URLs `https://...` | 🔵 Blue underlined (`linkColor`) |

## Keyboard shortcuts

| Shortcut | Action |
|----------|--------|
| Double-tap left ⌥ | Show or hide Notepad |
| Double-tap ⌘ | Switch focus between the visible scratchpad and the previous app |
| ⌘T / ⌘N | New tab |
| ⌃D | Close tab |
| ⌘O | Open file |
| ⌘S | Save |
| ⇧⌘S | Save as |
| ⌃⌘L | Next tab |
| ⌃⌘J | Previous tab |
| ⌥⌘J / ⌥⌘L | Move tab left / right |
| ⌃⌘I / ⌃⌘K | Focus split pane above / below |
| ⌘F | Find |
| ⇧⌘F | Search across tabs |
| ⇧⌘P | Toggle Markdown preview |
| ⌥⌘F | Find and replace |
| ⌘G | Find next |
| ⇧⌘G | Find previous |
| ⌘E | Use selection for find |
| ⌘D | Duplicate line |
| ⌘Return | Toggle checkbox |
| ⇧⌘M | Toggle checklist |
| ⇧⌘D | Delete line |
| ⌥⌘↑ | Move line up |
| ⌥⌘↓ | Move line down |
| ⇧⌘I / ⇧⌘K | Move caret up / down |
| ⇧⌘J / ⇧⌘L | Move caret left / right |
| ⌘1–9 | Switch to tab by position |
| ⇧⌘\| | Split right |
| ⇧⌘_ | Split down |
| ⌘+ | Increase font size |
| ⌘- | Decrease font size |
| ⌘0 | Reset font size |
| Tab | Indent line/selection |
| ⇧Tab | Unindent line/selection |
| Fn↓ / Fn↑ | Page down / up (moves cursor) |

## Requirements

- macOS 26 or later
- Swift 6.2 or later
- Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) for the Xcode project

## Building

Generate the Xcode project, then build and test with the `Notepad` scheme.

```bash
xcodegen generate
xcodebuild -scheme Notepad -configuration Debug build
xcodebuild -scheme Notepad -configuration Debug test
```

With the Command Line Tools, `./scripts/build-app.sh` assembles `dist/Notepad.app`. Run `swift test` for the Swift Package Manager test suite.

## Upgrading from Itsypad

On first launch, the direct build copies the legacy session from `~/Library/Application Support/Itsypad/session.json` if Notepad has no session. Compatible preferences are copied into unset Notepad settings. The legacy session and preferences remain available as a backup.

## Distribution

| Scheme | Configs | Entitlements | Use |
|---|---|---|---|
| `Notepad` | `Debug` / `Release` | `notepad-direct.entitlements` | Direct/DMG distribution |
| `Notepad-AppStore` | `Debug-AppStore` / `Release-AppStore` | `notepad.entitlements` | App Store distribution |

The direct build can read the legacy settings and support directory. The App Store build stores its session inside its app container.

## Releasing

### Both versions

1. Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml`
2. Run `xcodegen generate`

### Direct/DMG release

3. Build, sign, and package:

```bash
NOTEPAD_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)" bash scripts/build-release.sh
```

The script archives the `Notepad` scheme, signs with `notepad-direct.entitlements` and creates a DMG. Set `NOTEPAD_PROVISIONING_PROFILE` to embed a provisioning profile.

4. Notarize and staple:

```bash
xcrun notarytool submit dist/Notepad-<VERSION>.dmg \
    --apple-id <APPLE_ID> --team-id <TEAM_ID> \
    --password <APP_SPECIFIC_PASSWORD> --wait
xcrun stapler staple dist/Notepad-<VERSION>.dmg
```

5. Create the GitHub release:

```bash
gh release create v<VERSION> dist/Notepad-<VERSION>.dmg \
    --title "v<VERSION>" --notes "Release notes here"
git fetch --tags
```

### App Store release

3. Archive with the `Notepad-AppStore` scheme (`Release-AppStore` config) in Xcode with your Apple Developer team
4. Upload to App Store Connect via Xcode Organizer
5. Submit for review in App Store Connect

## Localization

Notepad uses a Swift string catalog (`Sources/Resources/Localizable.xcstrings`) for localization. Translations are managed via [Lokalise](https://lokalise.com).

Languages: English (base), Spanish, French, German, Russian, Japanese, Simplified Chinese, Traditional Chinese, Korean, Portuguese (Brazil), Italian, Polish.

### Setup

```bash
brew tap lokalise/cli-2
brew install lokalise2
cp lokalise.yml.example lokalise.yml
# Edit lokalise.yml and add your API token
```

### Push source strings to Lokalise

Extracts English keys and values from the xcstrings file and uploads to Lokalise:

```bash
scripts/push-translations.sh
```

### Pull translations from Lokalise

Downloads all translations from Lokalise and merges them into the xcstrings file:

```bash
scripts/pull-translations.sh
```

### Adding new strings

All user-facing strings use `String(localized:defaultValue:)` with a structured key:

```swift
// SwiftUI
Toggle(String(localized: "settings.general.show_in_menu_bar", defaultValue: "Show in menu bar"), isOn: $store.showInMenuBar)
Section(String(localized: "settings.editor.spacing", defaultValue: "Spacing")) { ... }

// AppKit
NSMenuItem(title: String(localized: "menu.file.new_tab", defaultValue: "New tab"), ...)
alert.messageText = String(localized: "alert.save_changes.title", defaultValue: "Do you want to save changes to \"\(name)\"?")
```

### Key naming convention

Keys use dot-separated structured names: `{area}.{context}.{name}`

| Area | Example keys |
|---|---|
| `menu.*` | `menu.file.new_tab`, `menu.edit.copy`, `menu.view.toggle_preview` |
| `alert.*` | `alert.save_changes.title`, `alert.file_changed.reload` |
| `settings.*` | `settings.general.title`, `settings.editor.font_size` |
| `toolbar.*` | `toolbar.open_file`, `toolbar.new_tab` |
| `tab.*` | `tab.stats.lines`, `tab.stats.words` |

### Workflow after adding new strings

1. Build the project – Xcode auto-populates new keys in `Localizable.xcstrings`
2. Push source strings to Lokalise: `scripts/push-translations.sh`
3. Translate in [Lokalise](https://app.lokalise.com) (or let translators handle it)
4. Pull translations back: `scripts/pull-translations.sh`
5. Build and verify

### How it works

- All strings (SwiftUI and AppKit) use `String(localized:defaultValue:)` with structured keys
- Xcode populates the `.xcstrings` file with discovered keys on each build
- Push extracts English as `.strings` and uploads to Lokalise
- Pull downloads `.strings` per language and merges back into the xcstrings file

## License

MIT. Notepad is based on [Itsypad by Nick Ustinov](https://github.com/nickustinov/itsypad-macos). See [LICENSE](LICENSE).
