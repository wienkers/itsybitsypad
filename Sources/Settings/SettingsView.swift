import Bonsplit
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case editor
    case appearance

    var id: String { rawValue }

    var label: String {
        switch self {
        case .general: return String(localized: "settings.tab.general", defaultValue: "General")
        case .editor: return String(localized: "settings.tab.editor", defaultValue: "Editor")
        case .appearance: return String(localized: "settings.tab.appearance", defaultValue: "Appearance")
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .editor: return "square.and.pencil"
        case .appearance: return "paintbrush"
        }
    }
}

struct SettingsView: View {
    static let idealSize = CGSize(width: 600, height: 440)

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState
    @ObservedObject private var store = SettingsStore.shared
    @State private var selectedTab: SettingsTab = .general
    @State private var hoveredTab: SettingsTab?

    var body: some View {
        HStack(spacing: 0) {
            GlassEffectContainer {
                VStack(spacing: 4) {
                    ForEach(SettingsTab.allCases, content: sidebarButton)
                    Spacer()
                }
                .padding(10)
            }
            .frame(width: 170)
            .background(.ultraThinMaterial)

            Divider()

            Group {
                switch selectedTab {
                case .general:
                    GeneralSettingsView(store: store)
                case .editor:
                    EditorSettingsView(store: store)
                case .appearance:
                    AppearanceSettingsView(store: store)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 560, idealWidth: Self.idealSize.width, minHeight: 400, idealHeight: Self.idealSize.height)
        .onAppear {
            store.syncLaunchAtLoginStatus()
        }
    }

    private func sidebarButton(for tab: SettingsTab) -> some View {
        let isSelected = selectedTab == tab
        let isActive = isSelected && controlActiveState == .key
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let glass: Glass = if isActive {
            .regular.tint(TabBarColors.silverActiveTint(for: colorScheme)).interactive()
        } else if isSelected {
            .regular.tint(TabBarColors.silverPassiveTint(for: colorScheme))
        } else {
            .identity
        }
        return Button {
            selectedTab = tab
        } label: {
            Label(tab.label, systemImage: tab.icon)
                .fontWeight(isSelected ? .semibold : .regular)
                .foregroundStyle(isSelected ? Color.primary.opacity(isActive ? 1 : 0.76) : TabBarColors.inactiveText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 7)
                .padding(.horizontal, 10)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background(.primary.opacity(!isSelected && hoveredTab == tab ? 0.07 : 0), in: shape)
        .glassEffect(glass, in: shape)
        .overlay {
            if isActive {
                shape.strokeBorder(TabBarColors.silverActiveRim(for: colorScheme), lineWidth: 0.5)
                    .allowsHitTesting(false)
            } else if isSelected {
                shape.strokeBorder(TabBarColors.silverPassiveRim(for: colorScheme), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                if hovering { hoveredTab = tab }
                else if hoveredTab == tab { hoveredTab = nil }
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct GeneralSettingsView: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        Form {
            Section {
                Toggle(String(localized: "settings.general.open_at_login", defaultValue: "Open at login"), isOn: $store.launchAtLogin)
                ShortcutRecorderView(
                    label: String(localized: "settings.general.show_notepad", defaultValue: "Show Notepad"),
                    shortcut: $store.shortcut,
                    shortcutKeys: Binding(
                        get: { store.shortcutKeys },
                        set: { store.shortcutKeys = $0 }
                    )
                )
                Toggle(String(localized: "settings.general.show_in_dock", defaultValue: "Show in dock"), isOn: $store.showInDock)
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(String(localized: "settings.general.show_in_menu_bar", defaultValue: "Show in menu bar"), isOn: $store.showInMenuBar)
                    if !store.showInDock && !store.showInMenuBar {
                        Text(String(localized: "settings.general.zero_chrome_hint", defaultValue: "Open settings anytime with ⌘, or by right-clicking empty tab-bar space or the top-right buttons."))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(String(localized: "settings.general.new_tab_on_launch", defaultValue: "New tab on launch"), isOn: $store.newTabOnLaunch)
                    Text(String(localized: "settings.general.new_tab_on_launch_description", defaultValue: "Creates an empty tab on launch if none exists."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section(String(localized: "settings.general.about", defaultValue: "About")) {
                HStack {
                    Text(String(localized: "settings.general.version", defaultValue: "Version"))
                    Spacer()
                    Text(appVersion)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text(String(localized: "settings.general.source_code", defaultValue: "Source code"))
                    Spacer()
                    Link(String(localized: "settings.general.github", defaultValue: "GitHub"), destination: URL(string: githubURL)!)
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct EditorSettingsView: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        Form {
            Section {
                Toggle(String(localized: "settings.editor.word_wrap", defaultValue: "Word wrap"), isOn: $store.wordWrap)
                Toggle(String(localized: "settings.editor.show_line_numbers", defaultValue: "Show line numbers"), isOn: $store.showLineNumbers)
                Toggle(String(localized: "settings.editor.highlight_current_line", defaultValue: "Highlight current line"), isOn: $store.highlightCurrentLine)
                Toggle(String(localized: "settings.editor.clickable_links", defaultValue: "Clickable links"), isOn: $store.clickableLinks)
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(String(localized: "settings.editor.spell_checking", defaultValue: "Spell checking"), isOn: $store.spellChecking)
                    Text(String(localized: "settings.editor.spell_checking_description", defaultValue: "Enabled for plain text and markdown only."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section(String(localized: "settings.editor.indentation", defaultValue: "Indentation")) {
                Toggle(String(localized: "settings.editor.indent_using_spaces", defaultValue: "Indent using spaces"), isOn: $store.indentUsingSpaces)
                Picker(String(localized: "settings.editor.tab_width", defaultValue: "Tab width"), selection: $store.tabWidth) {
                    ForEach(1...8, id: \.self) { n in
                        Text("\(n)").tag(n)
                    }
                }
            }

            Section(String(localized: "settings.editor.spacing", defaultValue: "Spacing")) {
                let lineSpacingTitle = String(localized: "settings.editor.line_spacing", defaultValue: "Line spacing")
                HStack {
                    Text(lineSpacingTitle)
                    Spacer()
                    TextField(lineSpacingTitle, value: $store.lineSpacing, format: .number.precision(.fractionLength(1)))
                        .labelsHidden()
                        .frame(width: 60)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(lineSpacingTitle))
                    Stepper(lineSpacingTitle, value: $store.lineSpacing, in: 1.0...2.0, step: 0.1)
                        .labelsHidden()
                        .controlSize(.small)
                }
                let letterSpacingTitle = String(localized: "settings.editor.letter_spacing", defaultValue: "Letter spacing")
                HStack {
                    Text(letterSpacingTitle)
                    Spacer()
                    TextField(letterSpacingTitle, value: $store.letterSpacing, format: .number.precision(.fractionLength(1)))
                        .labelsHidden()
                        .frame(width: 60)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(letterSpacingTitle))
                    Stepper(letterSpacingTitle, value: $store.letterSpacing, in: 0.0...5.0, step: 0.5)
                        .labelsHidden()
                        .controlSize(.small)
                }
            }

            Section(String(localized: "settings.editor.lists", defaultValue: "Lists")) {
                Toggle(String(localized: "settings.editor.bullet_lists", defaultValue: "Bullet lists"), isOn: $store.bulletListsEnabled)
                Toggle(String(localized: "settings.editor.numbered_lists", defaultValue: "Numbered lists"), isOn: $store.numberedListsEnabled)
                Toggle(String(localized: "settings.editor.checklists", defaultValue: "Checklists"), isOn: $store.checklistsEnabled)
            }

        }
        .formStyle(.grouped)
    }
}

struct AppearanceSettingsView: View {
    @ObservedObject var store: SettingsStore

    var body: some View {
        Form {
            Section(String(localized: "settings.appearance.theme", defaultValue: "Theme")) {
                Picker(String(localized: "settings.appearance.appearance", defaultValue: "Appearance"), selection: $store.appearanceOverride) {
                    Text(String(localized: "settings.appearance.system", defaultValue: "System")).tag("system")
                    Text(String(localized: "settings.appearance.light", defaultValue: "Light")).tag("light")
                    Text(String(localized: "settings.appearance.dark", defaultValue: "Dark")).tag("dark")
                }
                Picker(String(localized: "settings.appearance.syntax_theme", defaultValue: "Syntax theme"), selection: $store.syntaxTheme) {
                    ForEach(SyntaxThemeRegistry.themes, id: \.id) { theme in
                        Text(theme.displayName).tag(theme.id)
                    }
                }
            }

            Section(String(localized: "settings.appearance.font", defaultValue: "Font")) {
                Picker(String(localized: "settings.appearance.font_family", defaultValue: "Font family"), selection: $store.editorFontName) {
                    ForEach(SettingsStore.availableFonts, id: \.name) { font in
                        Text(font.displayName).tag(font.name)
                    }
                }
                .labelsHidden()

                let sizeTitle = String(localized: "settings.appearance.size", defaultValue: "Size")
                HStack {
                    Text(sizeTitle)
                    Spacer()
                    TextField(sizeTitle, value: $store.editorFontSize, format: .number)
                        .labelsHidden()
                        .frame(width: 60)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(sizeTitle))
                    Stepper(sizeTitle, value: $store.editorFontSize, in: 8...36, step: 1)
                        .labelsHidden()
                        .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
    }
}
