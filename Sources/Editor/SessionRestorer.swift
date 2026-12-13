import Cocoa
import Bonsplit

struct SessionRestoreResult {
    var tabIDMap: [UUID: TabID]
    var reverseMap: [TabID: UUID]
    var editorStates: [TabID: EditorState]
}

struct SessionRestorer {
    let controller: BonsplitController
    let tabStore: TabStore
    let createEditorState: (TabData) -> EditorState
    var watchFile: ((URL, UUID) -> Void)? = nil

    @MainActor
    func restore() -> SessionRestoreResult {
        let tabsByID = Dictionary(tabStore.tabs.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let savedSelection = tabStore.selectedTabID
        var result = SessionRestoreResult(tabIDMap: [:], reverseMap: [:], editorStates: [:])
        let rootPane = controller.focusedPaneId
        var paneSelections: [UUID] = []

        if let layout = tabStore.savedLayout, let rootPane {
            restoreNode(layout, inPane: rootPane, tabsByID: tabsByID, result: &result, selections: &paneSelections)

            DispatchQueue.main.async {
                restoreDividerPositions(saved: layout, current: controller.treeSnapshot())
            }
        }

        // Also recover tabs absent from an older or incomplete saved layout.
        for tab in tabStore.tabs where result.tabIDMap[tab.id] == nil {
            register(tab, inPane: rootPane, result: &result)
        }

        for storeID in paneSelections {
            if let tab = result.tabIDMap[storeID] { controller.selectTab(tab) }
        }
        if let savedSelection, let selected = result.tabIDMap[savedSelection] {
            if tabStore.savedLayout == nil {
                controller.selectTab(selected)
            } else if let pane = controller.allPaneIds.first(where: { pane in
                controller.tabs(inPane: pane).contains(where: { $0.id == selected })
            }) {
                if let current = controller.selectedTab(inPane: pane),
                   let id = result.reverseMap[current.id], paneSelections.contains(id) {
                    controller.focusPane(pane)
                } else {
                    controller.selectTab(selected)
                }
            }
        }

        for pane in controller.allPaneIds {
            guard let selected = controller.selectedTab(inPane: pane),
                  let id = result.reverseMap[selected.id], let tab = tabsByID[id] else { continue }
            result.editorStates[selected.id] = createEditorState(tab)
        }

        return result
    }

    @MainActor
    private func register(_ tab: TabData, inPane pane: PaneID?, result: inout SessionRestoreResult) {
        let showsModifiedDot = tab.fileURL != nil && tab.isDirty
        guard let id = controller.createTab(title: tab.name, icon: nil, isDirty: showsModifiedDot, inPane: pane) else { return }
        result.tabIDMap[tab.id] = id
        result.reverseMap[id] = tab.id
        if let url = tab.fileURL { watchFile?(url, tab.id) }
    }

    @MainActor
    private func restoreNode(
        _ node: LayoutNode, inPane pane: PaneID, tabsByID: [UUID: TabData],
        result: inout SessionRestoreResult, selections: inout [UUID]
    ) {
        switch node {
        case .pane(let data):
            for tabID in data.tabIDs {
                if let tab = tabsByID[tabID] { register(tab, inPane: pane, result: &result) }
            }
            if let selected = data.selectedTabID { selections.append(selected) }

        case .split(let data):
            let orientation: SplitOrientation = data.orientation == "vertical" ? .vertical : .horizontal
            let sibling = controller.splitPane(pane, orientation: orientation) ?? pane
            restoreNode(data.first, inPane: pane, tabsByID: tabsByID, result: &result, selections: &selections)
            restoreNode(data.second, inPane: sibling, tabsByID: tabsByID, result: &result, selections: &selections)
        }
    }

    @MainActor
    private func restoreDividerPositions(saved: LayoutNode, current: ExternalTreeNode) {
        guard case .split(let savedSplit) = saved,
              case .split(let currentSplit) = current else { return }

        if let splitID = UUID(uuidString: currentSplit.id) {
            controller.setDividerPosition(CGFloat(savedSplit.dividerPosition), forSplit: splitID, fromExternal: true)
        }

        restoreDividerPositions(saved: savedSplit.first, current: currentSplit.first)
        restoreDividerPositions(saved: savedSplit.second, current: currentSplit.second)
    }
}
