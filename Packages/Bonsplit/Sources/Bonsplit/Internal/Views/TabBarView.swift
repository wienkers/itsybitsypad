import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TabBarView: View {
    @Environment(BonsplitController.self) private var controller
    @Environment(SplitViewController.self) private var splitViewController
    @Environment(\.colorScheme) private var colorScheme

    @Bindable var pane: PaneState
    let isFocused: Bool
    var showSplitButtons: Bool = true

    @State private var dropTargetIndex: Int?
    @State private var canScrollLeft = false
    @State private var canScrollRight = false

    private var appearance: BonsplitConfiguration.Appearance {
        controller.configuration.appearance
    }

    private var regularTabs: [(offset: Int, element: TabItem)] {
        pane.tabs.enumerated().filter { !$0.element.isPinned }
    }

    private var pinnedTabs: [(offset: Int, element: TabItem)] {
        pane.tabs.enumerated().filter { $0.element.isPinned }
    }

    private var selection: TabSelection {
        TabSelection(id: pane.selectedTabId, index: pane.tabs.firstIndex { $0.id == pane.selectedTabId })
    }

    var body: some View {
        HStack(spacing: 0) {
            windowDragSurface
                .frame(width: controller.isLeadingEdgePane(pane.id) ? TabBarMetrics.grabWidth : 8)

            GeometryReader { viewport in
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 0) {
                            GlassEffectContainer(spacing: appearance.tabSpacing) {
                                HStack(spacing: appearance.tabSpacing) {
                                    ForEach(regularTabs, id: \.element.id) { index, tab in
                                        tabItem(for: tab)
                                            .modifier(dropTarget(at: index))
                                            .id(tab.id)
                                            .zIndex(pane.selectedTabId == tab.id ? 1 : 0)
                                    }
                                }
                            }

                            windowDragSurface
                                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                                .modifier(dropTarget(at: pinnedTabs.first?.offset ?? pane.tabs.count))
                        }
                        .frame(minWidth: viewport.size.width, minHeight: appearance.tabBarHeight)
                        .background { windowDragSurface }
                    }
                    .scrollIndicators(.hidden)
                    .onScrollGeometryChange(for: ScrollEdges.self) { geometry in
                        ScrollEdges(
                            left: geometry.visibleRect.minX > 1,
                            right: geometry.visibleRect.maxX < geometry.contentSize.width - 1
                        )
                    } action: { _, edges in
                        if canScrollLeft != edges.left { canScrollLeft = edges.left }
                        if canScrollRight != edges.right { canScrollRight = edges.right }
                    }
                    .mask { tabFadeMask(width: viewport.size.width) }
                    .onChange(of: selection, initial: true) { previous, current in
                        guard let id = current.id else { return }
                        let anchor: UnitPoint
                        let duration: Double
                        if previous.id == id, let oldIndex = previous.index,
                           let newIndex = current.index, oldIndex != newIndex {
                            // Keep the moved pill clear of either edge fade when tabs overflow.
                            anchor = canScrollLeft || canScrollRight
                                ? .center : UnitPoint(x: newIndex > oldIndex ? 0.82 : 0.18, y: 0.5)
                            duration = TabBarMetrics.reorderDuration
                        } else {
                            anchor = .center
                            duration = 0.2
                        }
                        if previous == current || !appearance.enableAnimations
                            || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                            proxy.scrollTo(id, anchor: anchor)
                        } else {
                            withAnimation(.easeInOut(duration: duration)) {
                                proxy.scrollTo(id, anchor: anchor)
                            }
                        }
                    }
                }
            }

            ForEach(pinnedTabs, id: \.element.id) { _, tab in
                tabItem(for: tab)
                    .padding(.trailing, appearance.tabSpacing)
            }

            if let accessory = controller.tabBarTrailingAccessory {
                accessory(pane.id)
            }
        }
        .frame(height: appearance.tabBarHeight)
        .background { windowDragSurface }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(colorScheme == .dark ? .white.opacity(0.08) : .black.opacity(0.07))
                .frame(height: 0.5)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func tabItem(for tab: TabItem) -> some View {
        let canClose = tab.isClosable && controller.configuration.allowCloseTabs
        let canReorder = !tab.isPinned && controller.configuration.allowTabReordering
        return TabItemView(
            tab: tab,
            isSelected: pane.selectedTabId == tab.id,
            isFocused: isFocused,
            isWindowKey: controller.isWindowKey,
            appearance: appearance,
            onSelect: {
                guard pane.selectedTabId != tab.id || !isFocused else { return }
                controller.selectTab(TabID(id: tab.id))
            },
            onClose: canClose ? { close(tab) } : nil,
            contextMenuItems: { [weak controller] in
                guard let controller else { return [] }
                return controller.delegate?.splitTabBar(
                    controller,
                    contextMenuItemsForTab: Tab(from: tab),
                    inPane: pane.id
                ) ?? []
            },
            beginTabDrag: canReorder ? { beginDrag(for: tab) } : nil,
            endTabDrag: canReorder ? { endDrag() } : nil
        )
    }

    private func close(_ tab: TabItem) {
        withAnimation(.easeInOut(duration: TabBarMetrics.closeDuration)) {
            _ = controller.closeTab(TabID(id: tab.id), inPane: pane.id)
        }
    }

    private func newTabFromBar() {
        controller.focusPane(pane.id)
        controller.delegate?.splitTabBar(controller, didDoubleClickTabBarInPane: pane.id)
    }

    private var windowDragSurface: some View {
        WindowDragSurface(onDoubleClick: newTabFromBar) { [weak controller] in
            controller?.tabBarContextMenu?()
        }
    }

    private func beginDrag(for tab: TabItem) -> Data? {
        let transfer = TabTransferData(tab: tab, sourcePaneId: pane.id.id)
        guard let data = try? JSONEncoder().encode(transfer) else { return nil }
        splitViewController.draggingTab = tab
        splitViewController.dragSourcePaneId = pane.id
        return data
    }

    private func endDrag() {
        splitViewController.draggingTab = nil
        splitViewController.dragSourcePaneId = nil
    }

    private func dropTarget(at index: Int) -> TabDropTarget {
        TabDropTarget(
            index: index,
            pane: pane,
            controller: controller,
            splitViewController: splitViewController,
            dropTargetIndex: $dropTargetIndex
        )
    }

    private struct ScrollEdges: Equatable {
        let left: Bool
        let right: Bool
    }

    private struct TabSelection: Equatable {
        let id: UUID?
        let index: Int?
    }

    private func tabFadeMask(width: CGFloat) -> some View {
        let fadeWidth = min(width / 2, 20)
        return HStack(spacing: 0) {
            LinearGradient(
                colors: [.black.opacity(canScrollLeft ? 0 : 1), .black],
                startPoint: .leading, endPoint: .trailing
            )
            .frame(width: fadeWidth)

            Rectangle().fill(.black)

            LinearGradient(
                colors: [.black, .black.opacity(canScrollRight ? 0 : 1)],
                startPoint: .leading, endPoint: .trailing
            )
            .frame(width: fadeWidth)
        }
        .animation(.easeInOut(duration: 0.15), value: canScrollLeft)
        .animation(.easeInOut(duration: 0.15), value: canScrollRight)
    }
}

private struct WindowDragSurface: NSViewRepresentable {
    let onDoubleClick: () -> Void
    let contextMenu: () -> NSMenu?

    func makeNSView(context: Context) -> DragView { DragView() }

    func updateNSView(_ view: DragView, context: Context) {
        view.onDoubleClick = onDoubleClick
        view.contextMenu = contextMenu
    }

    final class DragView: NSView {
        var onDoubleClick: (() -> Void)?
        var contextMenu: (() -> NSMenu?)?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control), let menu = menu(for: event) {
                NSMenu.popUpContextMenu(menu, with: event, for: self)
            } else if event.clickCount == 2 {
                onDoubleClick?()
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

private struct TabDropTarget: ViewModifier {
    let index: Int
    let pane: PaneState
    let controller: BonsplitController
    let splitViewController: SplitViewController
    @Binding var dropTargetIndex: Int?

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.tabTransfer], delegate: TabDropDelegate(
                targetIndex: index,
                pane: pane,
                controller: controller,
                splitViewController: splitViewController,
                dropTargetIndex: $dropTargetIndex
            ))
            .overlay(alignment: .leading) {
                if dropTargetIndex == index {
                    Capsule()
                        .fill(Color.primary.opacity(0.45))
                        .frame(width: TabBarMetrics.dropIndicatorWidth, height: TabBarMetrics.dropIndicatorHeight)
                        .offset(x: -1)
                        .allowsHitTesting(false)
                }
            }
    }
}

private struct TabDropDelegate: DropDelegate {
    let targetIndex: Int
    let pane: PaneState
    let controller: BonsplitController
    let splitViewController: SplitViewController
    @Binding var dropTargetIndex: Int?

    func performDrop(info: DropInfo) -> Bool {
        dropTargetIndex = nil
        guard validateDrop(info: info),
              let provider = info.itemProviders(for: [.tabTransfer]).first else { return false }

        _ = provider.loadDataRepresentation(for: .tabTransfer) { data, _ in
            guard let data, let transfer = try? JSONDecoder().decode(TabTransferData.self, from: data) else { return }
            DispatchQueue.main.async {
                let sourcePaneId = PaneID(id: transfer.sourcePaneId)
                if sourcePaneId == pane.id {
                    guard controller.configuration.allowTabReordering,
                          let sourceIndex = pane.tabs.firstIndex(where: { $0.id == transfer.tab.id }) else { return }
                    pane.moveTab(from: sourceIndex, to: targetIndex)
                } else {
                    guard controller.configuration.allowCrossPaneTabMove,
                          let currentTab = splitViewController.rootNode.findPane(sourcePaneId)?.tabs
                            .first(where: { $0.id == transfer.tab.id }) else { return }
                    splitViewController.moveTab(currentTab, from: sourcePaneId, to: pane.id, atIndex: targetIndex)
                }
            }
        }
        return true
    }

    func dropEntered(info: DropInfo) {
        dropTargetIndex = targetIndex
    }

    func dropExited(info: DropInfo) {
        if dropTargetIndex == targetIndex {
            dropTargetIndex = nil
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: validateDrop(info: info) ? .move : .forbidden)
    }

    func validateDrop(info: DropInfo) -> Bool {
        guard let sourcePaneId = splitViewController.dragSourcePaneId,
              info.hasItemsConforming(to: [.tabTransfer]) else { return false }
        return sourcePaneId == pane.id
            ? controller.configuration.allowTabReordering
            : controller.configuration.allowCrossPaneTabMove
    }
}
