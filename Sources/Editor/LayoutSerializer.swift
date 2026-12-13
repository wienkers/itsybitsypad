import Cocoa
import Bonsplit

enum LayoutSerializer {
    @MainActor
    static func captureLayout(controller: BonsplitController, tabIDMap: [UUID: TabID]) -> LayoutNode? {
        let tree = controller.treeSnapshot()
        let mapping = Dictionary(tabIDMap.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        // Bonsplit reports pane IDs in the same first-child/second-child order as its tree snapshot.
        var paneIDs = controller.allPaneIds.makeIterator()
        return convertNode(tree, controller: controller, mapping: mapping, panes: &paneIDs)
    }

    @MainActor
    private static func convertNode(
        _ node: ExternalTreeNode, controller: BonsplitController,
        mapping: [TabID: UUID], panes: inout IndexingIterator<[PaneID]>
    ) -> LayoutNode? {
        switch node {
        case .pane:
            guard let pane = panes.next() else { return nil }
            let tabs = controller.tabs(inPane: pane).compactMap { mapping[$0.id] }
            guard !tabs.isEmpty else { return nil }
            let selected = controller.selectedTab(inPane: pane).flatMap { mapping[$0.id] }
            return .pane(PaneNodeData(tabIDs: tabs, selectedTabID: selected))

        case .split(let split):
            let first = convertNode(split.first, controller: controller, mapping: mapping, panes: &panes)
            let second = convertNode(split.second, controller: controller, mapping: mapping, panes: &panes)
            guard let first, let second else { return first ?? second }
            return .split(SplitNodeData(
                orientation: split.orientation,
                dividerPosition: split.dividerPosition,
                first: first,
                second: second
            ))
        }
    }
}
