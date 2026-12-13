# Notepad

Scratchpad for macOS 26 and later. Swift, AppKit, SwiftUI.

## Build

```bash
xcodegen generate
xcodebuild -scheme Notepad -configuration Debug build
xcodebuild -scheme Notepad -configuration Debug test
```

Always run `xcodegen generate` after changing `project.yml` or adding/removing source files.

## Project structure

- `Sources/` – app code (App, Editor, Settings, Hotkey, Resources)
- `Tests/` – unit tests
- `Packages/Bonsplit/` – local Swift package for split panes and tab bar
- `scripts/` – build and translation scripts
- `project.yml` – XcodeGen project definition

## Localization

All user-facing strings use `String(localized:defaultValue:)` with structured keys:

```swift
String(localized: "menu.file.new_tab", defaultValue: "New tab")
```

Key format: `{area}.{context}.{name}` – e.g. `menu.file.*`, `alert.save_changes.*`, `settings.general.*`, `toolbar.*`, `tab.context.*`.

After adding new strings:
1. Build (Xcode populates `Sources/Resources/Localizable.xcstrings`)
2. `scripts/push-translations.sh` (push English to Lokalise)
3. Translate in Lokalise
4. `scripts/pull-translations.sh` (pull translations back)

Lokalise config: `lokalise.yml` (gitignored). Copy from `lokalise.yml.example`.

## Distribution

Two schemes from one codebase:
- `Notepad` (Debug/Release) – direct/DMG with `notepad-direct.entitlements`
- `Notepad-AppStore` (Debug-AppStore/Release-AppStore) – App Store with `notepad.entitlements`, sets `APPSTORE` compilation condition

## Conventions

- Version in `project.yml`: `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`
- European-style titles, not American Title Case
- En dashes (–), not em dashes (—)
