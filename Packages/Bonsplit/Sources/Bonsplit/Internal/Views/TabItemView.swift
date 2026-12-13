import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TabItemView: View {
    let tab: TabItem
    let isSelected: Bool
    let isFocused: Bool
    let isWindowKey: Bool
    let appearance: BonsplitConfiguration.Appearance
    let onSelect: () -> Void
    let onClose: (() -> Void)?
    let contextMenuItems: () -> [TabContextMenuItem]
    var beginTabDrag: (() -> Data?)? = nil
    var endTabDrag: (() -> Void)? = nil

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var isHovered = false
    @State private var isCloseHovered = false

    private var isActive: Bool { isSelected && isFocused && isWindowKey }

    private var titleColor: Color {
        guard isSelected && isFocused else { return TabBarColors.inactiveText }
        return isActive ? TabBarColors.activeText : Color.primary.opacity(0.76)
    }

    private var glass: Glass {
        if isActive { return .regular.tint(TabBarColors.silverActiveTint(for: colorScheme)) }
        if isSelected {
            return .regular.tint(TabBarColors.silverPassiveTint(for: colorScheme))
        }
        return .identity
    }

    var dirtyDotFill: Color {
        Color.primary.opacity(isActive ? 0.58 : (isSelected && isFocused ? 0.48 : 0.44))
    }

    var body: some View {
        HStack(spacing: TabBarMetrics.contentSpacing) {
            if let iconName = tab.icon {
                TabIconView(name: iconName, size: TabBarMetrics.iconSize)
            }

            Text(tab.title)
                .font(.system(size: TabBarMetrics.titleFontSize, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .hidden()
                .overlay(alignment: .center) {
                    Text(tab.title)
                        .font(.system(
                            size: TabBarMetrics.titleFontSize,
                            weight: isSelected && isFocused ? .semibold : .regular
                        ))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

            if onClose != nil {
                Spacer(minLength: 2)
                closeGlyph
            }
        }
        .foregroundStyle(titleColor)
        .padding(.horizontal, TabBarMetrics.tabHorizontalPadding)
        .frame(
            minWidth: tab.isPinned ? nil : appearance.tabMinWidth,
            maxWidth: tab.isPinned ? nil : appearance.tabMaxWidth
        )
        .frame(height: TabBarMetrics.tabHeight)
        .fixedSize(horizontal: tab.isPinned, vertical: false)
        .background {
            if isHovered && !isSelected {
                Capsule().fill(TabBarColors.hoverFill(for: colorScheme, reduceTransparency: reduceTransparency))
            }
        }
        .glassEffect(glass, in: Capsule())
        .overlay {
            if isActive {
                Capsule().strokeBorder(TabBarColors.silverActiveRim(for: colorScheme), lineWidth: 0.5)
                    .allowsHitTesting(false)
            } else if isSelected {
                Capsule().strokeBorder(TabBarColors.silverPassiveRim(for: colorScheme), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .leading) {
            if tab.isDirty {
                Circle()
                    .fill(dirtyDotFill)
                    .frame(width: 4, height: 4)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
            }
        }
        .animation(nil, value: tab.title)
        .overlay {
            TabMouseSurface(
                tab: tab,
                layoutDirection: layoutDirection,
                appearance: appearance,
                colorScheme: colorScheme,
                onSelect: onSelect,
                onClose: onClose,
                onHover: { hovered, closeHovered in
                    withAnimation(.easeInOut(duration: TabBarMetrics.hoverDuration)) {
                        isHovered = hovered
                        isCloseHovered = closeHovered
                    }
                },
                contextMenuItems: contextMenuItems,
                beginTabDrag: beginTabDrag,
                endTabDrag: endTabDrag
            )
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tab.title)
        .accessibilityValue(tab.isDirty ? String(localized: "tab.state.modified", defaultValue: "Modified") : "")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onSelect() }
        .accessibilityActions {
            if let onClose {
                Button(String(localized: "tab.action.close", defaultValue: "Close tab"), action: onClose)
            }
        }
    }

    private var closeGlyph: some View {
        Image(systemName: "xmark")
            .font(.system(size: TabBarMetrics.closeIconSize, weight: .semibold))
            .foregroundStyle(isCloseHovered ? TabBarColors.activeText : TabBarColors.inactiveText)
            .frame(width: TabBarMetrics.closeButtonSize, height: TabBarMetrics.closeButtonSize)
            .background(Circle().fill(.primary.opacity(isCloseHovered ? 0.10 : 0)))
            .opacity(isHovered ? 1 : 0)
    }
}

/// Leaves scroll handling to the enclosing scroll view and receives clicks and drags
/// through AppKit hit testing. No tab installs an event monitor.
private struct TabMouseSurface: NSViewRepresentable {
    let tab: TabItem
    let layoutDirection: LayoutDirection
    let appearance: BonsplitConfiguration.Appearance
    let colorScheme: ColorScheme
    let onSelect: () -> Void
    let onClose: (() -> Void)?
    let onHover: (Bool, Bool) -> Void
    let contextMenuItems: () -> [TabContextMenuItem]
    let beginTabDrag: (() -> Data?)?
    let endTabDrag: (() -> Void)?

    func makeNSView(context: Context) -> MouseView { MouseView() }

    func updateNSView(_ view: MouseView, context: Context) {
        view.surface = self
    }

    final class MouseView: NSView, NSDraggingSource {
        var surface: TabMouseSurface?
        private var tracking: NSTrackingArea?
        private var wasHovered = false
        private var wasCloseHovered = false
        private var mouseDownEvent: NSEvent?
        private var pressedClose = false
        private var finishDrag: (() -> Void)?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect, .enabledDuringMouseDrag],
                owner: self
            )
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) { updateHover(event) }
        override func mouseMoved(with event: NSEvent) { updateHover(event) }
        override func mouseExited(with event: NSEvent) { setHover(false, close: false) }

        private var hitRect: NSRect { bounds.intersection(visibleRect) }

        private func updateHover(_ event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            setHover(hitRect.contains(point), close: closeHit(at: point))
        }

        private func setHover(_ hover: Bool, close: Bool) {
            guard hover != wasHovered || close != wasCloseHovered else { return }
            wasHovered = hover
            wasCloseHovered = close
            surface?.onHover(hover, close)
        }

        private func closeHit(at point: NSPoint) -> Bool {
            guard let surface, surface.onClose != nil, hitRect.contains(point) else { return false }
            let padding = TabBarMetrics.tabHorizontalPadding
            let size = TabBarMetrics.closeButtonSize
            let x = surface.layoutDirection == .leftToRight
                ? bounds.maxX - padding - size : bounds.minX + padding
            return CGRect(x: x, y: bounds.midY - size / 2, width: size, height: size).contains(point)
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control), let menu = menu(for: event) {
                NSMenu.popUpContextMenu(menu, with: event, for: self)
                return
            }
            pressedClose = wasHovered && closeHit(at: convert(event.locationInWindow, from: nil))
            mouseDownEvent = event
        }

        override func mouseUp(with event: NSEvent) {
            guard mouseDownEvent != nil else { return }
            mouseDownEvent = nil
            let point = convert(event.locationInWindow, from: nil)
            guard hitRect.contains(point) else { return }
            if pressedClose {
                if closeHit(at: point) { surface?.onClose?() }
            } else {
                surface?.onSelect()
            }
        }

        override func otherMouseUp(with event: NSEvent) {
            if event.buttonNumber == 2, let close = surface?.onClose,
               hitRect.contains(convert(event.locationInWindow, from: nil)) {
                close()
            } else {
                super.otherMouseUp(with: event)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let mouseDownEvent, let surface, !pressedClose else { return }
            let dx = abs(event.locationInWindow.x - mouseDownEvent.locationInWindow.x)
            let dy = abs(event.locationInWindow.y - mouseDownEvent.locationInWindow.y)
            guard hypot(dx, dy) > 4 else { return }

            self.mouseDownEvent = nil
            guard dy <= 1.4 * dx, let transfer = surface.beginTabDrag?() else {
                window?.performDrag(with: mouseDownEvent)
                return
            }

            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setData(transfer, forType: NSPasteboard.PasteboardType(UTType.tabTransfer.identifier))
            let item = NSDraggingItem(pasteboardWriter: pasteboardItem)
            let preview = ImageRenderer(content: TabDragPreview(tab: surface.tab, appearance: surface.appearance)
                .environment(\.colorScheme, surface.colorScheme)).nsImage
            let size = preview?.size ?? bounds.size
            let point = convert(event.locationInWindow, from: nil)
            item.setDraggingFrame(
                CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                       width: size.width, height: size.height),
                contents: preview
            )
            finishDrag = surface.endTabDrag
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(
            _ session: NSDraggingSession,
            sourceOperationMaskFor context: NSDraggingContext
        ) -> NSDragOperation {
            context == .withinApplication ? .move : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            finishDrag?()
            finishDrag = nil
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let items = surface?.contextMenuItems(), !items.isEmpty else { return nil }
            let menu = NSMenu()
            menu.autoenablesItems = false
            for item in items {
                if item.kind == .separator {
                    menu.addItem(.separator())
                    continue
                }

                let row = NSMenuItem(title: item.title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
                row.target = self
                row.representedObject = item.action
                row.isEnabled = item.isEnabled
                row.state = item.isChecked == true ? .on : .off
                row.image = item.icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
                menu.addItem(row)
            }
            return menu
        }

        @objc private func performMenuAction(_ sender: NSMenuItem) {
            (sender.representedObject as? () -> Void)?()
        }
    }
}
