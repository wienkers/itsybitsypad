import SwiftUI

/// Container for a single pane with its tab bar and content area
struct PaneContainerView<Content: View, EmptyContent: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var pane: PaneState
    let controller: SplitViewController
    let contentBuilder: (TabItem, PaneID) -> Content
    let emptyPaneBuilder: (PaneID) -> EmptyContent
    var showSplitButtons: Bool = true
    var contentViewLifecycle: ContentViewLifecycle = .recreateOnSwitch

    private var isFocused: Bool {
        controller.focusedPaneId == pane.id
    }

    var body: some View {
        VStack(spacing: 0) {
            // Tab bar — wrapped in ArrowCursorOverlay to explicitly set arrow cursor,
            // since CursorPassthroughHostingView at the parent level neutralizes cursor handling.
            TabBarView(
                pane: pane,
                isFocused: isFocused,
                showSplitButtons: showSplitButtons
            )
            .overlay { ArrowCursorOverlay().allowsHitTesting(false) }

            // Content area
            contentArea
                .clipped()
                .overlay {
                    if case .split = controller.rootNode {
                        PaneFocusOverlay(isFocused: isFocused, reduceMotion: reduceMotion)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Content Area

    @ViewBuilder
    private var contentArea: some View {
        if pane.tabs.isEmpty {
            emptyPaneView
        } else {
            switch contentViewLifecycle {
            case .recreateOnSwitch:
                // Original behavior: only render selected tab
                if let selectedTab = pane.selectedTab {
                    contentBuilder(selectedTab, pane.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

            case .keepAllAlive:
                // Keep visited tab views alive using a flat AppKit container.
                // Each tab gets its own CursorPassthroughHostingView managed at
                // the AppKit level. isHidden prevents cursor rect leaking.
                // This avoids nested SwiftUI hosting views which cause
                // AttributeGraph cycles and blank content.
                TabContentContainer(
                    tabs: pane.tabs,
                    selectedTabId: pane.selectedTabId,
                    paneId: pane.id,
                    pane: pane,
                    contentBuilder: contentBuilder
                )
            }
        }
    }

    // MARK: - Empty Pane View

    @ViewBuilder
    private var emptyPaneView: some View {
        emptyPaneBuilder(pane.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PaneFocusOverlay: View {
    let isFocused: Bool
    let reduceMotion: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle()
            .fill(.black.opacity(isFocused ? 0 : (colorScheme == .dark ? 0.10 : 0.07)))
            .overlay {
                if !reduceMotion {
                    Rectangle()
                        .strokeBorder(Color.accentColor, lineWidth: 1)
                        .keyframeAnimator(initialValue: 0.0, trigger: isFocused) { border, opacity in
                            border.opacity(isFocused ? opacity : 0)
                        } keyframes: { _ in
                            MoveKeyframe(0.65)
                            CubicKeyframe(0, duration: 0.12)
                        }
                }
            }
    }
}

// MARK: - Arrow cursor overlay

/// Transparent NSView overlay that sets an arrow cursor rect over its entire bounds.
/// Used on the tab bar to restore the arrow cursor in areas where
/// CursorPassthroughHostingView has neutralized the hosting view's default behavior.
private struct ArrowCursorOverlay: NSViewRepresentable {
    func makeNSView(context: Context) -> ArrowCursorNSView {
        ArrowCursorNSView()
    }

    func updateNSView(_ nsView: ArrowCursorNSView, context: Context) {}
}

private class ArrowCursorNSView: NSView {
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }
}

// MARK: - Tab content container

/// Manages all tab content views at the AppKit level using a flat container.
/// Each tab gets its own CursorPassthroughHostingView as a direct subview,
/// with isHidden controlling visibility. This avoids the nested hosting view
/// pattern (NSViewRepresentable -> NSHostingView -> NSViewRepresentable)
/// that causes AttributeGraph cycles.
///
/// Hosting views are cached in PaneState.hostingViewCache so they survive
/// view lifecycle transitions (e.g. pane collapse). When a split collapses,
/// the old TabContentContainer is destroyed but the cached hosting views are
/// reused by the new TabContentContainer, avoiding AppKit view reparenting
/// that fails to render on macOS 14-15.
private struct TabContentContainer<Content: View>: NSViewRepresentable {
    let tabs: [TabItem]
    let selectedTabId: UUID?
    let paneId: PaneID
    let pane: PaneState
    let contentBuilder: (TabItem, PaneID) -> Content

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        pane.hostingContentContainer = container
        updateHostedTabs(in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        // A collapsing split can leave an old view mounted for another update.
        guard pane.hostingContentContainer === container else { return }
        updateHostedTabs(in: container)
    }

    private func updateHostedTabs(in container: NSView) {
        let currentTabIds = Set(tabs.map(\.id))

        for (tabId, hosting) in pane.hostingViewCache where !currentTabIds.contains(tabId) {
            hosting.removeFromSuperview()
            pane.hostingViewCache.removeValue(forKey: tabId)
        }

        for tab in tabs {
            let cached = pane.hostingViewCache[tab.id]
            let isSelected = tab.id == selectedTabId
            guard isSelected || cached != nil else { continue }

            let content = AnyView(contentBuilder(tab, paneId).frame(maxWidth: .infinity, maxHeight: .infinity))
            let hosting: CursorPassthroughHostingView<AnyView>
            if let cached {
                hosting = cached
                hosting.rootView = content
            } else {
                hosting = CursorPassthroughHostingView(rootView: content)
                hosting.autoresizingMask = [.width, .height]
                pane.hostingViewCache[tab.id] = hosting
            }
            hosting.isHidden = !isSelected
            if hosting.superview !== container {
                hosting.removeFromSuperview()
                hosting.frame = container.bounds
                container.addSubview(hosting)
            }
        }
    }
}
