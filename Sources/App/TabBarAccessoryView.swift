import AppKit
import Bonsplit
import SwiftUI

struct TabBarAccessoryView: View {
    let coordinator: EditorCoordinator
    let paneID: PaneID

    var body: some View {
        if coordinator.controller.isTopTrailingPane(paneID) {
            GlassEffectContainer {
                HStack(spacing: 2) {
                    accessoryButton(
                        systemImage: "folder",
                        title: String(localized: "toolbar.open_file", defaultValue: "Open file")
                    ) {
                        coordinator.openFile()
                    }

                    accessoryButton(
                        systemImage: "plus",
                        title: String(localized: "toolbar.new_tab", defaultValue: "New tab")
                    ) {
                        coordinator.newTab()
                    }
                }
                .padding(.horizontal, 3)
                .glassEffect(.regular.interactive(), in: Capsule())
                .overlay {
                    AccessoryContextMenuSurface(
                        isTopTrailing: { [weak controller = coordinator.controller, paneID] in
                            controller?.isTopTrailingPane(paneID) == true
                        },
                        makeMenu: { [weak controller = coordinator.controller] in
                            controller?.tabBarContextMenu?()
                        }
                    )
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, 6)
        }
    }

    private func accessoryButton(
        systemImage: String,
        title: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            if coordinator.controller.focusedPaneId == nil {
                coordinator.controller.focusPane(paneID)
            }
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 12))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(title))
        .help(title)
    }
}

struct AccessoryContextMenuSurface: NSViewRepresentable {
    let isTopTrailing: () -> Bool
    let makeMenu: () -> NSMenu?

    func makeNSView(context: Context) -> MenuSurface { MenuSurface() }

    func updateNSView(_ view: MenuSurface, context: Context) {
        view.isTopTrailing = isTopTrailing
        view.makeMenu = makeMenu
    }

    static func dismantleNSView(_ view: MenuSurface, coordinator: ()) {
        view.removeMonitor()
    }

    final class MenuSurface: NSView {
        var isTopTrailing: (() -> Bool)?
        var makeMenu: (() -> NSMenu?)?
        private var monitor: Any?

        deinit { removeMonitor() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            // Handle contextual clicks before either SwiftUI button receives them.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) {
                [weak self] event in
                guard let self else { return event }
                return self.handleContextClick(event, in: event.window) { menu, point in
                    if event.window == nil {
                        menu.popUp(positioning: nil, at: point, in: self)
                    } else {
                        NSMenu.popUpContextMenu(menu, with: event, for: self)
                    }
                }
            }
        }

        func handleContextClick(
            _ event: NSEvent,
            in eventWindow: NSWindow?,
            mouseLocation: @autoclosure () -> NSPoint = NSEvent.mouseLocation,
            isFrontmost: (NSWindow, NSPoint) -> Bool = { window, point in
                window.windowNumber > 0 && NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == window.windowNumber
            },
            present: (NSMenu, NSPoint) -> Void
        ) -> NSEvent? {
            guard let window, isTopTrailing?() == true, !isHiddenOrHasHiddenAncestor,
                  event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            else { return event }

            let windowPoint: NSPoint
            if eventWindow === window {
                windowPoint = event.locationInWindow
            } else if eventWindow == nil, window.isVisible {
                let screenPoint = mouseLocation()
                guard isFrontmost(window, screenPoint) else { return event }
                windowPoint = window.convertPoint(fromScreen: screenPoint)
            } else {
                return event
            }

            let hitRect = bounds.intersection(visibleRect)
            let point = convert(windowPoint, from: nil)
            guard !hitRect.isEmpty, hitRect.contains(point), let menu = makeMenu?() else { return event }
            present(menu, point)
            return nil
        }

        func removeMonitor() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
