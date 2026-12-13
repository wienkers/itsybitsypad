import AppKit

struct EditorTheme {
    let isDark: Bool
    let background: NSColor
    let foreground: NSColor

    var insertionPointColor: NSColor { isDark ? .white : .black }

    // MARK: - Resolve theme for current appearance setting

    static func current(for appearance: String) -> EditorTheme {
        switch appearance {
        case "light": return light
        case "dark": return dark
        default: return NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    // MARK: - Hardcoded fallback (Notepad)

    static let dark = EditorTheme(
        isDark: true,
        background: hex(0x25252c),
        foreground: hex(0xd4d4d4)
    )

    static let light = EditorTheme(
        isDark: false,
        background: hex(0xffffff),
        foreground: hex(0x403e41)
    )

    // Bullet-dash color (matches punctuation.special from old captures)
    let bulletDashColor: NSColor

    // Checkbox bracket color
    let checkboxColor: NSColor
    let checkedTextColor: NSColor

    // Link color
    let linkColor: NSColor

    // Highlight marker (==text==) background color
    var highlightMarkerBackground: NSColor {
        NSColor(srgbRed: 1.0, green: 0.9, blue: 0.0, alpha: isDark ? 0.25 : 0.35)
    }

    init(isDark: Bool, background: NSColor, foreground: NSColor) {
        self.isDark = isDark
        self.background = background
        self.foreground = Self.contrasting(foreground, against: background)
        bulletDashColor = Self.contrasting(Self.hex(isDark ? 0xff6188 : 0xd3284e), against: background)
        checkboxColor = Self.contrasting(Self.hex(isDark ? 0xab9df2 : 0x7c6bb7), against: background)
        linkColor = Self.contrasting(Self.hex(isDark ? 0x78b9f2 : 0x0969b2), against: background)
        let subdued = self.foreground.blended(withFraction: 0.6, of: background) ?? self.foreground
        checkedTextColor = Self.contrasting(subdued, against: background)
    }

    static func luminance(of color: NSColor) -> CGFloat {
        guard let rgb = color.usingColorSpace(.sRGB) else { return 0 }
        func linear(_ c: CGFloat) -> CGFloat {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }

    static func contrasting(_ color: NSColor, against background: NSColor) -> NSColor {
        guard let rgb = color.usingColorSpace(.sRGB) else { return color }
        let bg = luminance(of: background)
        func ratio(_ candidate: NSColor) -> CGFloat {
            let fg = luminance(of: candidate)
            return (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
        }
        guard ratio(rgb) < 4.5 else { return color }

        let light = max(rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
        let dark = min(rgb.redComponent, rgb.greenComponent, rgb.blueComponent)
        let midpoint = (light + dark) / 2
        let chromaAtMidpoint = 1 - abs(2 * midpoint - 1)
        func candidate(at level: CGFloat) -> NSColor {
            // Scale the RGB offsets around their midpoint to hold HSL hue and saturation.
            let scale = chromaAtMidpoint > 0 ? (1 - abs(2 * level - 1)) / chromaAtMidpoint : 0
            return NSColor(srgbRed: level + (rgb.redComponent - midpoint) * scale,
                           green: level + (rgb.greenComponent - midpoint) * scale,
                           blue: level + (rgb.blueComponent - midpoint) * scale, alpha: 1)
        }

        var failing = midpoint
        var passing: CGFloat = (1.05 / (bg + 0.05) >= (bg + 0.05) / 0.05) ? 1 : 0
        for _ in 0..<20 {
            let level = (failing + passing) / 2
            if ratio(candidate(at: level)) >= 4.5 {
                passing = level
            } else {
                failing = level
            }
        }
        return candidate(at: passing)
    }

    // MARK: - Hex color helper

    private static func hex(_ value: UInt32) -> NSColor {
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}
