import AppKit
import SwiftUI

public enum TabBarColors {
    public static func silverActiveTint(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(white: 0.88).opacity(0.19)
            : Color(white: 0.46).opacity(0.15)
    }

    public static func silverActiveRim(for colorScheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: colorScheme == .dark
                ? [.white.opacity(0.30), .white.opacity(0.08)]
                : [Color(white: 0.35).opacity(0.18), .black.opacity(0.16)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    public static func silverPassiveTint(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? .white.opacity(0.06) : .black.opacity(0.045)
    }

    public static func silverPassiveRim(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? .white.opacity(0.12) : .black.opacity(0.08)
    }

    static var activeText: Color {
        Color(nsColor: .labelColor)
    }

    public static var inactiveText: Color {
        Color(nsColor: .secondaryLabelColor)
    }

    static func hoverFill(for colorScheme: ColorScheme, reduceTransparency: Bool) -> Color {
        let opacity: Double
        if reduceTransparency {
            opacity = colorScheme == .dark ? 0.09 : 0.08
        } else {
            opacity = colorScheme == .dark ? 0.06 : 0.05
        }
        return Color.primary.opacity(opacity)
    }
}
