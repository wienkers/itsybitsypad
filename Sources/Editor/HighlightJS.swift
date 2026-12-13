import AppKit
import JavaScriptCore

/// Lightweight highlight.js wrapper with proper compound CSS selector support.
/// NOT thread-safe — caller must serialize access (e.g., via a serial DispatchQueue).
class HighlightJS {
    static let shared = HighlightJS()

    private var hljs: JSValue?
    private let metadataOnly: Bool

    struct Palette {
        let background: NSColor
        let foreground: NSColor
        let attributes: [String: [NSAttributedString.Key: Any]]
        let css: String

        let editorTheme: EditorTheme

        init(background: NSColor, foreground: NSColor, attributes: [String: [NSAttributedString.Key: Any]], css: String) {
            self.background = background
            self.foreground = foreground
            self.attributes = attributes
            self.css = css
            editorTheme = EditorTheme(isDark: EditorTheme.luminance(of: background) < 0.179,
                                      background: background, foreground: foreground)
        }
    }

    private static var palettes: [String: (raw: Palette, accessible: Palette)] = [:]
    private static let paletteLock = NSLock()

    static func palette(named name: String, accessible: Bool = true) -> Palette? {
        paletteLock.lock()
        defer { paletteLock.unlock() }
        if let pair = palettes[name] {
            return accessible ? pair.accessible : pair.raw
        }
        guard let url = appBundle.url(forResource: name, withExtension: "css"),
              let css = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let raw = makePalette(css: css)
        let adjusted = makeAccessible(raw)
        palettes[name] = (raw, adjusted)
        return accessible ? adjusted : raw
    }
    private var didLoadJS = false

    private(set) var backgroundColor: NSColor = .black
    private(set) var foregroundColor: NSColor = .white
    private var themeDict: [String: [NSAttributedString.Key: Any]] = [:]
    private var codeFont: NSFont = .monospacedSystemFont(ofSize: 14, weight: .regular)

    private static let appBundle: Bundle = {
        #if SWIFT_PACKAGE
        return Bundle.module
        #else
        return Bundle.main
        #endif
    }()

    init() {
        metadataOnly = false
    }

    init(metadataOnly: Bool) {
        self.metadataOnly = metadataOnly
    }

    /// Lazily creates the JSContext and loads highlight.js on first use.
    private func ensureLoaded() -> JSValue? {
        if didLoadJS { return hljs }
        didLoadJS = true
        guard let jsContext = JSContext(),
              let jsPath = Self.appBundle.path(forResource: "highlight.min", ofType: "js"),
              let jsSource = try? String(contentsOfFile: jsPath, encoding: .utf8) else {
            return nil
        }
        jsContext.evaluateScript(jsSource)
        if metadataOnly {
            // Detection only uses grammar relevance. Suppress the token tree and HTML emitter
            // in this dedicated context while keeping the same grammar and ranking.
            jsContext.evaluateScript("""
                hljs.configure({ __emitter: class {
                    addText() {} startScope() {} endScope() {} openNode() {}
                    closeNode() {} __addSublanguage() {} finalize() { return true; } toHTML() { return ''; }
                } });
                function notepadDetect(sample, subset) {
                    const result = hljs.highlightAuto(sample, subset);
                    return { language: result.language, relevance: result.relevance };
                }
                """)
        }
        hljs = jsContext.objectForKeyedSubscript("hljs")
        return hljs
    }

    // MARK: - Public API

    func setTheme(css: String) {
        setPalette(Self.makePalette(css: css, background: backgroundColor, foreground: foregroundColor))
    }

    private static func makePalette(css: String, background: NSColor = .black, foreground: NSColor = .white) -> Palette {
        let parsed = parseCSS(css)
        let base = parsed[".hljs"]
        let bg = (base?["background"] ?? base?["background-color"]).map(colorFromCSS) ?? background
        let fg = base?["color"].map(colorFromCSS) ?? foreground
        return Palette(background: bg, foreground: fg, attributes: buildThemeDict(from: parsed), css: css)
    }

    private static func makeAccessible(_ raw: Palette) -> Palette {
        var attributes = raw.attributes
        var overrides = ""
        for key in raw.attributes.keys.sorted() {
            guard let color = raw.attributes[key]?[.foregroundColor] as? NSColor else { continue }
            let corrected = EditorTheme.contrasting(color, against: raw.background)
            guard corrected != color, let rgb = corrected.usingColorSpace(.sRGB) else { continue }
            attributes[key]?[.foregroundColor] = corrected
            overrides += ".\(key){color:color(srgb \(rgb.redComponent) \(rgb.greenComponent) \(rgb.blueComponent))}"
        }
        return Palette(background: raw.background,
                       foreground: EditorTheme.contrasting(raw.foreground, against: raw.background),
                       attributes: attributes, css: raw.css + overrides)
    }

    func setPalette(_ palette: Palette) {
        backgroundColor = palette.background
        foregroundColor = palette.foreground
        themeDict = palette.attributes
    }

    func loadTheme(named name: String) -> Bool {
        guard let palette = Self.palette(named: name, accessible: false) else { return false }
        setPalette(palette)
        return true
    }

    func setCodeFont(_ font: NSFont) {
        codeFont = font
    }

    func highlight(_ code: String, as language: String) -> NSAttributedString? {
        guard let hljs = ensureLoaded(), let ctx = hljs.context else { return nil }
        let options = JSValue(object: ["language": language, "ignoreIllegals": true], in: ctx)
        let result = hljs.invokeMethod("highlight", withArguments: [code, options as Any])
        if result?.isUndefined == true {
            return nil
        }
        guard let html = result?.objectForKeyedSubscript("value")?.toString() else {
            return nil
        }
        return processHTML(html)
    }

    struct AutoResult {
        let language: String
        let relevance: Int
        let attributed: NSAttributedString
    }

    func highlightAuto(_ code: String, subset: [String]? = nil) -> AutoResult? {
        guard let hljs = ensureLoaded() else { return nil }
        var args: [Any] = [code]
        if let subset { args.append(subset) }
        let result = hljs.invokeMethod("highlightAuto", withArguments: args)
        if result?.isUndefined == true { return nil }
        guard let lang = result?.objectForKeyedSubscript("language")?.toString(),
              let html = result?.objectForKeyedSubscript("value")?.toString() else {
            return nil
        }
        let relevance = result?.objectForKeyedSubscript("relevance")?.toInt32() ?? 0
        return AutoResult(language: lang, relevance: Int(relevance), attributed: processHTML(html))
    }

    func autoDetectMetadata(_ sample: String, subset: [String]) -> (language: String, relevance: Int)? {
        guard let context = ensureLoaded()?.context,
              let result = context.objectForKeyedSubscript("notepadDetect")?.call(withArguments: [sample, subset]),
              let language = result.objectForKeyedSubscript("language"), language.isString,
              let name = language.toString() else { return nil }
        return (name, Int(result.objectForKeyedSubscript("relevance")?.toInt32() ?? 0))
    }

    func supportedLanguages() -> [String] {
        guard let hljs = ensureLoaded() else { return [] }
        return (hljs.invokeMethod("listLanguages", withArguments: [])?.toArray() as? [String]) ?? []
    }

    // MARK: - CSS parser

    /// Parses minified CSS into a dict of selector → {property: value}.
    private static func parseCSS(_ css: String) -> [String: [String: String]] {
        let rulePattern = try! NSRegularExpression(pattern: "([^{}]+)\\{([^}]*)\\}")
        let comments = try! NSRegularExpression(pattern: #"/\*.*?\*/"#, options: .dotMatchesLineSeparators)
        let css = comments.stringByReplacingMatches(
            in: css, range: NSRange(location: 0, length: css.utf16.count), withTemplate: ""
        )
        let ns = css as NSString
        var result: [String: [String: String]] = [:]

        for match in rulePattern.matches(in: css, range: NSRange(location: 0, length: ns.length)) {
            let selectorsStr = ns.substring(with: match.range(at: 1))
            let propsStr = ns.substring(with: match.range(at: 2))

            var props: [String: String] = [:]
            for pair in propsStr.components(separatedBy: ";") {
                let parts = pair.components(separatedBy: ":")
                if parts.count == 2 {
                    props[parts[0].trimmingCharacters(in: .whitespacesAndNewlines)] =
                        parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            guard !props.isEmpty else { continue }

            for selector in selectorsStr.components(separatedBy: ",") {
                let sel = selector.trimmingCharacters(in: .whitespacesAndNewlines)
                if !sel.isEmpty {
                    result[sel, default: [:]].merge(props) { _, new in new }
                }
            }
        }

        return result
    }

    /// Converts parsed CSS into a themeDict keyed by normalized class names.
    private static func buildThemeDict(from parsed: [String: [String: String]]) -> [String: [NSAttributedString.Key: Any]] {
        var dict: [String: [NSAttributedString.Key: Any]] = [:]

        for selector in parsed.keys.sorted() {
            guard let props = parsed[selector] else { continue }
            var attrs: [NSAttributedString.Key: Any] = [:]
            if let c = props["color"] { attrs[.foregroundColor] = colorFromCSS(c) }
            if let c = props["background-color"] { attrs[.backgroundColor] = colorFromCSS(c) }
            guard !attrs.isEmpty else { continue }

            if let key = normalizeSelector(selector) {
                dict[key, default: [:]].merge(attrs) { _, new in new }
            }
        }

        return dict
    }

    /// Normalizes a CSS selector to a lookup key.
    ///   `.hljs-keyword`          → `"hljs-keyword"`
    ///   `.hljs-title.function_`  → `"function_.hljs-title"` (sorted compound)
    ///   `.hljs-class .hljs-title`→ `nil` (descendant selectors skipped)
    private static func normalizeSelector(_ selector: String) -> String? {
        let s = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.hasPrefix(".") else { return nil }
        let body = String(s.dropFirst())
        // Descendant selectors contain spaces
        if body.contains(" ") { return nil }
        let classes = body.components(separatedBy: ".")
        return classes.sorted().joined(separator: ".")
    }

    // MARK: - HTML parser

    /// Converts highlight.js HTML output to NSAttributedString.
    private func processHTML(_ html: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let chars = Array(html.utf16)
        let count = chars.count
        var i = 0
        var attributes = [baseAttributes()]
        var classStyles: [String: [NSAttributedString.Key: Any]] = [:]

        while i < count {
            // Scan text until '<'
            let textStart = i
            while i < count && chars[i] != 0x3C { i += 1 } // '<'
            if i > textStart {
                let text = string(from: chars, start: textStart, end: i)
                let decoded = decodeHTMLEntities(text)
                result.append(NSAttributedString(string: decoded, attributes: attributes.last))
            }
            if i >= count { break }

            // Skip '<'
            i += 1
            if i >= count { break }

            if chars[i] == 0x73 { // 's' → <span class="...">
                // Skip 'span class="'
                i = min(count, i + 12)
                // Scan class value until '">'
                let classStart = i
                while i < count - 1 && !(chars[i] == 0x22 && chars[i + 1] == 0x3E) { i += 1 } // '">'
                let classStr = string(from: chars, start: classStart, end: i)
                let classStyle: [NSAttributedString.Key: Any]
                if let existing = classStyles[classStr] {
                    classStyle = existing
                } else {
                    classStyle = classAttributes(classStr.split(separator: " ").map(String.init).sorted())
                    classStyles[classStr] = classStyle
                }
                attributes.append((attributes.last ?? [:]).merging(classStyle) { _, new in new })
                i += 2 // skip '">'
            } else if chars[i] == 0x2F { // '/' → </span>
                // Skip '/span>'
                i += 6 // "/span>"
                if attributes.count > 1 { attributes.removeLast() }
            } else {
                // Literal '<'
                result.append(NSAttributedString(string: "<", attributes: attributes.last))
            }
        }

        return result
    }

    private func string(from utf16: [UInt16], start: Int, end: Int) -> String {
        String(decoding: utf16[start..<end], as: UTF16.self)
    }

    private func baseAttributes() -> [NSAttributedString.Key: Any] {
        let base: [NSAttributedString.Key: Any] = [.font: codeFont, .foregroundColor: foregroundColor]
        return base.merging(themeDict["hljs"] ?? [:]) { _, new in new }
    }

    private func classAttributes(_ classes: [String]) -> [NSAttributedString.Key: Any] {
        if classes.count > 1, let compound = themeDict[classes.joined(separator: ".")] {
            return compound
        }
        if classes.count > 2 {
            for i in classes.indices {
                for j in (i + 1)..<classes.count {
                    if let pair = themeDict["\(classes[i]).\(classes[j])"] { return pair }
                }
            }
        }
        var attrs: [NSAttributedString.Key: Any] = [:]
        for name in classes {
            if let style = themeDict[name] { attrs.merge(style) { _, new in new } }
        }
        return attrs
    }

    // MARK: - Color parsing

    private static func colorFromCSS(_ value: String) -> NSColor {
        let s = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.hasPrefix("#") else {
            switch s {
            case "white": return .white
            case "black": return .black
            case "green": return colorFromCSS("#008000")
            case "red": return colorFromCSS("#ff0000")
            case "gold": return colorFromCSS("#ffd700")
            case "gray", "grey": return colorFromCSS("#808080")
            default: return .gray
            }
        }

        let hex = String(s.dropFirst())
        var r: UInt64 = 0, g: UInt64 = 0, b: UInt64 = 0
        let divisor: CGFloat

        if hex.count == 6 {
            Scanner(string: String(hex.prefix(2))).scanHexInt64(&r)
            Scanner(string: String(hex.dropFirst(2).prefix(2))).scanHexInt64(&g)
            Scanner(string: String(hex.dropFirst(4).prefix(2))).scanHexInt64(&b)
            divisor = 255
        } else if hex.count == 3 {
            Scanner(string: String(hex.prefix(1))).scanHexInt64(&r)
            Scanner(string: String(hex.dropFirst(1).prefix(1))).scanHexInt64(&g)
            Scanner(string: String(hex.dropFirst(2).prefix(1))).scanHexInt64(&b)
            r = r * 17; g = g * 17; b = b * 17
            divisor = 255
        } else {
            return .gray
        }

        return NSColor(srgbRed: CGFloat(r) / divisor, green: CGFloat(g) / divisor,
                        blue: CGFloat(b) / divisor, alpha: 1)
    }

    // MARK: - HTML entity decoding

    private static let entityMap: [String: Character] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
    ]

    private func decodeHTMLEntities(_ string: String) -> String {
        guard string.contains("&") else { return string }
        var result = ""
        result.reserveCapacity(string.count)
        var i = string.startIndex

        while i < string.endIndex {
            if string[i] == "&" {
                let rest = string[i...].prefix(10)
                if let semi = rest.firstIndex(of: ";") {
                    let entity = String(string[string.index(after: i)..<semi])
                    if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                        if let cp = UInt32(entity.dropFirst(2), radix: 16),
                           let scalar = Unicode.Scalar(cp) {
                            result.append(Character(scalar))
                            i = string.index(after: semi)
                            continue
                        }
                    } else if entity.hasPrefix("#") {
                        if let cp = UInt32(entity.dropFirst(), radix: 10),
                           let scalar = Unicode.Scalar(cp) {
                            result.append(Character(scalar))
                            i = string.index(after: semi)
                            continue
                        }
                    } else if let char = Self.entityMap[entity] {
                        result.append(char)
                        i = string.index(after: semi)
                        continue
                    }
                }
            }
            result.append(string[i])
            i = string.index(after: i)
        }

        return result
    }
}
