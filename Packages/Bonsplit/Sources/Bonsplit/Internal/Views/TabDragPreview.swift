import SwiftUI

/// Preview shown during tab drag operations
struct TabDragPreview: View {
    let tab: TabItem
    let appearance: BonsplitConfiguration.Appearance

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: TabBarMetrics.contentSpacing) {
            if let iconName = tab.icon {
                TabIconView(name: iconName, size: TabBarMetrics.iconSize)
            }

            Text(tab.title)
                .font(.system(size: TabBarMetrics.titleFontSize))
                .lineLimit(1)
        }
        .padding(.horizontal, TabBarMetrics.tabHorizontalPadding)
        .frame(maxWidth: appearance.tabMaxWidth)
        .frame(height: TabBarMetrics.tabHeight)
        .background(
            Capsule()
                .fill(colorScheme == .dark
                    ? Color(red: 0.31, green: 0.33, blue: 0.36)
                    : Color(red: 0.83, green: 0.85, blue: 0.88))
                .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
        )
        .opacity(0.9)
    }
}
