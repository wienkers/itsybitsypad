import Cocoa
import CoreText

struct EditorState {
    let textView: EditorTextView
    let scrollView: NSScrollView
    let gutterView: LineNumberGutterView
    let highlightCoordinator: SyntaxHighlightCoordinator
}

enum EditorStateFactory {

    @MainActor
    static func create(for tab: TabData) -> EditorState {
        let settings = SettingsStore.shared
        let scrollView = createScrollView()
        let textView = createTextView(settings: settings)

        if !settings.wordWrap {
            textView.isHorizontallyResizable = true
            scrollView.hasHorizontalScroller = true
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }

        scrollView.documentView = textView

        let gutter = createGutter()
        let highlighter = SyntaxHighlightCoordinator()
        highlighter.font = settings.editorFont
        highlighter.languageLocked = tab.languageLocked
        highlighter.language = tab.language
        textView.string = tab.content
        highlighter.textView = textView
        textView.delegate = highlighter

        applySpellChecking(textView: textView, language: tab.language, settings: settings)
        applyTheme(textView: textView, gutter: gutter, coordinator: highlighter)
        highlighter.rehighlight()
        textView.layoutManager?.allowsNonContiguousLayout = true

        let position = min(max(0, tab.cursorPosition), textView.textStorage?.length ?? 0)
        if position > 0 {
            let cursor = NSRange(location: position, length: 0)
            textView.setSelectedRange(cursor)
            textView.initialScrollRange = cursor
        }

        return EditorState(
            textView: textView,
            scrollView: scrollView,
            gutterView: gutter,
            highlightCoordinator: highlighter
        )
    }

    @MainActor
    private static func createScrollView() -> NSScrollView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 600))
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        scrollView.hasVerticalScroller = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        return scrollView
    }

    @MainActor
    private static func createTextView(settings: SettingsStore) -> EditorTextView {
        let textView = EditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 600))
        textView.isEditable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.font = settings.editorFont
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: settings.showLineNumbers ? 4 : 12, height: 12)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor

        textView.isAutomaticTextCompletionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        // Honour user-defined Text Replacements (System Settings ▸ Keyboard)
        // without enabling the dash/quote substitutions that mangle code.
        textView.isAutomaticTextReplacementEnabled = true
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false

        textView.autoresizingMask = [.width, .height]
        textView.textContainer?.containerSize = NSSize(width: 500, height: CGFloat.greatestFiniteMagnitude)
        textView.layoutManager?.allowsNonContiguousLayout = true
        return textView
    }

    private static func createGutter() -> LineNumberGutterView {
        let gutter = LineNumberGutterView()
        gutter.translatesAutoresizingMaskIntoConstraints = false
        gutter.wantsLayer = true
        gutter.layer?.masksToBounds = true
        return gutter
    }

    static func applySpellChecking(textView: EditorTextView, language: String?, settings: SettingsStore = .shared) {
        let enabled = settings.spellChecking && (language == nil || language == "plain" || language == "markdown")
        textView.isContinuousSpellCheckingEnabled = enabled
        textView.isGrammarCheckingEnabled = enabled
    }

    static func applyTheme(textView: EditorTextView, gutter: LineNumberGutterView, coordinator: SyntaxHighlightCoordinator) {
        let settings = SettingsStore.shared
        let isDark = coordinator.themeIsDark

        textView.drawsBackground = false
        textView.insertionPointColor = isDark ? .white : .black

        gutter.bgColor = .clear
        let baseGutter = coordinator.theme.foreground.blended(withFraction: 0.45, of: coordinator.themeBackgroundColor)
            ?? coordinator.theme.foreground
        gutter.lineColor = EditorTheme.contrasting(baseGutter, against: coordinator.themeBackgroundColor)
        let font = settings.editorFont
        let features: [[NSFontDescriptor.FeatureKey: Int]] = [
            [.typeIdentifier: kNumberSpacingType, .selectorIdentifier: kMonospacedNumbersSelector]
        ]
        let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: features])
        gutter.lineFont = NSFont(descriptor: descriptor, size: font.pointSize * 0.85) ?? font
        gutter.textFont = font
        gutter.needsDisplay = true
    }
}
