import Cocoa
import SwiftUI

struct EditorContentView: NSViewRepresentable {
    let editorState: EditorState
    var isSelected: Bool

    func makeNSView(context: Context) -> NSView {
        let container = Container()
        container.configure(editorState)
        return container
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let container = view as? Container else { return }
        container.configure(editorState)
        let theme = editorState.highlightCoordinator.theme
        container.window?.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)

        if isSelected {
            let textView = editorState.textView
            DispatchQueue.main.async { [weak container] in
                guard container?.editor === textView, textView.shouldClaimFocus?() != false,
                      let window = textView.window, window.firstResponder !== textView else { return }
                window.makeFirstResponder(textView)
            }
        }
    }

    private final class Container: NSView {
        private weak var scrollView: NSScrollView?
        private weak var gutter: LineNumberGutterView?
        weak var editor: EditorTextView?
        private var editorConstraints: [NSLayoutConstraint] = []

        override func layout() {
            super.layout()
            if bounds.width > 0, bounds.height > 0, let editor, let range = editor.initialScrollRange {
                editor.initialScrollRange = nil
                editor.scrollRangeToVisible(range)
            }
        }

        func configure(_ state: EditorState) {
            guard editor !== state.textView else { return }
            NSLayoutConstraint.deactivate(editorConstraints)
            if scrollView?.superview === self { scrollView?.removeFromSuperview() }
            if gutter?.superview === self { gutter?.removeFromSuperview() }

            let scroll = state.scrollView
            let numbers = state.gutterView
            editor = state.textView
            scrollView = scroll
            gutter = numbers
            scroll.translatesAutoresizingMaskIntoConstraints = false
            numbers.translatesAutoresizingMaskIntoConstraints = false
            addSubview(numbers)
            addSubview(scroll)
            numbers.attach(to: scroll, textView: state.textView)

            numbers.showLineNumbers = SettingsStore.shared.showLineNumbers
            numbers.installWidthConstraint()
            editorConstraints = [
                numbers.topAnchor.constraint(equalTo: topAnchor),
                numbers.leadingAnchor.constraint(equalTo: leadingAnchor),
                numbers.bottomAnchor.constraint(equalTo: bottomAnchor),
                scroll.topAnchor.constraint(equalTo: topAnchor),
                scroll.leadingAnchor.constraint(equalTo: numbers.trailingAnchor),
                scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
                scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
            NSLayoutConstraint.activate(editorConstraints)
        }
    }
}
