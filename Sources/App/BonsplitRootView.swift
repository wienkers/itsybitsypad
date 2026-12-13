import Bonsplit
import SwiftUI

struct BonsplitRootView: View {
    let coordinator: EditorCoordinator

    var body: some View {
        BonsplitView(controller: coordinator.controller) { tab, paneId in
            BonsplitEditorPane(coordinator: coordinator, tabID: tab.id, paneID: paneId)
        } emptyPane: { paneId in
            Text(String(localized: "editor.no_open_tabs", defaultValue: "No open tabs"))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { coordinator.controller.focusPane(paneId) }
        }
    }
}

/// Each cached host observes selection and pane focus even when the split tree is rebuilt.
private struct BonsplitEditorPane: View {
    let coordinator: EditorCoordinator
    let tabID: TabID
    let paneID: PaneID

    var body: some View {
        let isSelected = coordinator.controller.selectedTab(inPane: paneID)?.id == tabID
        let isPaneFocused = coordinator.controller.focusedPaneId == paneID

        Group {
            if let state = coordinator.editorState(for: tabID) {
                if coordinator.isPreviewActive(for: tabID),
                   let html = coordinator.previewHTML(for: tabID) {
                    HSplitView {
                        EditorContentView(editorState: state, isSelected: isSelected && isPaneFocused)
                            .frame(minWidth: 140)
                        MarkdownPreviewView(
                            html: html,
                            baseURL: coordinator.previewBaseURL(for: tabID),
                            theme: coordinator.cssTheme
                        )
                        .frame(minWidth: 140)
                    }
                } else {
                    EditorContentView(editorState: state, isSelected: isSelected && isPaneFocused)
                }
            } else {
                Text(String(localized: "editor.tab_not_found", defaultValue: "Tab not found"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
