import Foundation

struct LanguageDetector {
    static let shared = LanguageDetector()
    private init() {}

    /// Dedicated HighlightJS instance for auto-detection (separate from the shared
    /// instance used by SyntaxHighlightCoordinator, since JSContext isn't thread-safe).
    static let queue = DispatchQueue(label: "Notepad.LanguageDetection", qos: .utility)
    private static let hljs = HighlightJS(metadataOnly: true)

    private let extensionMap: [String: String] = [
        "swift": "swift",
        "py": "python",
        "js": "javascript",
        "jsx": "javascript",
        "ts": "typescript",
        "tsx": "typescript",
        "html": "html",
        "htm": "html",
        "css": "css",
        "c": "c",
        "cpp": "cpp",
        "cc": "cpp",
        "hpp": "cpp",
        "h": "c",
        "cs": "csharp",
        "json": "json",
        "md": "markdown",
        "markdown": "markdown",
        "sh": "bash",
        "bash": "bash",
        "zsh": "zsh",
        "java": "java",
        "kt": "kotlin",
        "kts": "kotlin",
        "go": "go",
        "rb": "ruby",
        "rs": "rust",
        "sql": "sql",
        "xml": "xml",
        "yaml": "yaml",
        "yml": "yaml",
        "toml": "toml",
        "m": "objective-c",
        "mm": "objective-c",
        "php": "php",
        "ps1": "powershell",
        "txt": "plain",
    ]

    static let allLanguages: [String] = [
        "plain", "swift", "python", "javascript", "typescript", "html", "css",
        "c", "cpp", "csharp", "json", "markdown", "bash", "zsh", "java",
        "kotlin", "go", "ruby", "rust", "sql", "xml", "yaml", "toml",
        "objective-c", "php", "powershell",
    ]

    /// highlight.js names for auto-detect subset — maps back to our canonical names.
    /// Most are identical; only list exceptions here.
    private static let hljsToCanonical: [String: String] = [
        "objectivec": "objective-c",
    ]

    /// Languages excluded from auto-detect (too many false positives on plain text).
    /// These are still detected by file extension.
    private static let autoDetectExcluded: Set<String> = ["plain", "zsh", "sql", "css", "markdown", "kotlin", "csharp"]

    /// Minimum relevance score from highlight.js auto-detect to accept a result.
    ///
    /// highlight.js relevance is an unbounded integer that accumulates as the
    /// highlighter matches language-specific keywords and modes.  Rough guide:
    ///   0–4   very low confidence, almost certainly a false positive
    ///   5–7   moderate, unreliable for short or mixed text
    ///   8+    decent confidence, multiple distinctive features matched
    ///   15+   high confidence
    ///
    /// Default threshold is 8.  Per-language overrides below for languages that
    /// need a higher (or could tolerate a lower) bar.
    private static let defaultRelevanceThreshold = 8

    private static let relevanceThreshold: [String: Int] = [
        "swift": 10,     // common English words overlap Swift keywords
    ]

    /// Languages to pass as subset to highlightAuto (using highlight.js identifiers).
    private static let autoDetectSubset: [String] = {
        allLanguages.compactMap { lang in
            if autoDetectExcluded.contains(lang) { return nil }
            return hljsToCanonical.first(where: { $0.value == lang })?.key ?? lang
        }
    }()

    private static let sourceSubset = autoDetectSubset.filter { $0 != "yaml" }
    private static let braceDeclaration = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:(?:public|private|internal|final|open|static)[ \t]+)*(?:struct|class|enum|protocol|extension|actor|func|function)[ \t]+\w+[^\r\n{]*\{"#,
        options: .anchorsMatchLines
    )

    struct Result: Sendable {
        let lang: String
        let confidence: Int
    }

    func detect(text: String, name: String?, fileURL: URL?) -> Result {
        dispatchPrecondition(condition: .notOnQueue(Self.queue))
        if let language = languageFromExtension(name: name, fileURL: fileURL) {
            return Result(lang: language, confidence: 100)
        }
        var result = Result(lang: "plain", confidence: 0)
        let work = DispatchWorkItem { result = detectSample(of: text) }
        Self.queue.async(execute: work)
        work.wait()
        return result
    }

    func detectionWork(
        text: String,
        name: String?,
        fileURL: URL?,
        completion: @escaping @MainActor (Result) -> Void
    ) -> DispatchWorkItem {
        DispatchWorkItem {
            let result: Result
            if let language = languageFromExtension(name: name, fileURL: fileURL) {
                result = Result(lang: language, confidence: 100)
            } else {
                result = detectSample(of: text)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func languageFromExtension(name: String?, fileURL: URL?) -> String? {
        if let fileURL { return extensionMap[fileURL.pathExtension.lowercased()] }
        return name.flatMap(detectFromExtension)
    }

    private func detectSample(of text: String) -> Result {
        let sample = Self.samplePrefix(text, limit: 16_384)
        // Retain enough lines for prose and Markdown heuristics, and bound the
        // expensive pass over every grammar independently.
        if !sample.isEmpty, !Self.looksLikeProse(sample) {
            let code = Self.samplePrefix(sample, limit: 1_536)
            let range = NSRange(location: 0, length: code.utf16.count)
            // Typed declarations can accumulate false YAML key matches. A
            // brace-delimited source declaration is evidence for the code grammars.
            let subset = Self.braceDeclaration.firstMatch(in: code, range: range) == nil
                ? Self.autoDetectSubset : Self.sourceSubset
            if let auto = Self.hljs.autoDetectMetadata(code, subset: subset) {
                let canonical = Self.hljsToCanonical[auto.language] ?? auto.language
                let threshold = Self.relevanceThreshold[canonical] ?? Self.defaultRelevanceThreshold
                if auto.relevance >= threshold {
                    return Result(lang: canonical, confidence: auto.relevance)
                }
            }
        }
        if Self.looksLikeMarkdown(sample) {
            return Result(lang: "markdown", confidence: 10)
        }
        return Result(lang: "plain", confidence: 0)
    }

    private static func samplePrefix(_ text: String, limit: Int) -> String {
        let ns = text as NSString
        guard ns.length > limit else { return text }
        let range = NSRange(location: 0, length: limit)
        let lastNewline = ns.rangeOfCharacter(from: .newlines, options: .backwards, range: range)
        if lastNewline.location != NSNotFound, lastNewline.location >= limit / 2 {
            let end = NSMaxRange(lastNewline)
            let splitsCRLF = ns.character(at: end - 1) == 0x0D && ns.character(at: end) == 0x0A
            return ns.substring(to: end - (splitsCRLF ? 1 : 0))
        }
        let boundary = ns.character(at: limit)
        let splitsSurrogate = (0xDC00...0xDFFF).contains(boundary)
        let splitsCRLF = boundary == 0x0A && ns.character(at: limit - 1) == 0x0D
        return ns.substring(to: limit - (splitsSurrogate || splitsCRLF ? 1 : 0))
    }

    /// Returns true when text contains distinctive markdown syntax.
    private static let markdownPatterns: [NSRegularExpression] = {
        let patterns = [
            "\\*\\*[^*]+\\*\\*",           // **bold**
            "(?:^|\\n)#{1,6} \\S",         // # heading
            "(?:^|\\n)- \\[[ xX]\\] ",     // - [ ] checklist
            "\\[[^\\]]+\\]\\([^)]+\\)",     // [link](url)
            "==[^=]+==" ,                   // ==highlight==
            "(?:^|\\n)> ",                  // > blockquote
            "(?:^|\\n)[ \\t]*\\|?[ \\t]*:?-{3,}:?[ \\t]*(?:\\|[ \\t]*:?-{3,}:?[ \\t]*)+\\|?", // | --- | --- | table separator
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static func looksLikeMarkdown(_ text: String) -> Bool {
        let range = NSRange(location: 0, length: min((text as NSString).length, 4000))
        for pattern in markdownPatterns {
            if pattern.firstMatch(in: text, range: range) != nil {
                return true
            }
        }
        return false
    }

    /// Returns true when text is predominantly natural-language prose.
    /// Prose lines tend to have many space-separated words (8+), while code lines
    /// are short and punctuation-heavy.  If ≥ 30 % of non-empty lines are "long"
    /// (8+ words), we treat the text as prose and skip highlight.js auto-detection.
    private static func looksLikeProse(_ text: String) -> Bool {
        var lines = 0
        var longLines = 0
        var words = 0
        var inWord = false
        var hasBrace = false
        var semicolons = 0

        func finishLine() {
            if words > 0 { lines += 1 }
            if words >= 8, !hasBrace, semicolons < 2 { longLines += 1 }
        }

        for scalar in text.unicodeScalars {
            if CharacterSet.newlines.contains(scalar) {
                finishLine()
                words = 0
                inWord = false
                hasBrace = false
                semicolons = 0
            } else if CharacterSet.whitespaces.contains(scalar) {
                inWord = false
            } else {
                if scalar == "{" || scalar == "}" { hasBrace = true }
                if scalar == ";" { semicolons += 1 }
                if !inWord {
                    words += 1
                    inWord = true
                }
            }
        }
        finishLine()
        return lines >= 3 && longLines * 10 >= lines * 3
    }

    func detectFromExtension(name: String) -> String? {
        let parts = name.split(separator: ".")
        guard parts.count > 1, let ext = parts.last else { return nil }
        return extensionMap[String(ext).lowercased()]
    }

    // MARK: - Highlightr language mapping

    private static let highlightrMap: [String: String] = [
        "objective-c": "objectivec",
        "zsh": "bash",
        "plain": "",
    ]

    func highlightrLanguage(for lang: String) -> String? {
        if lang == "plain" { return nil }
        return Self.highlightrMap[lang] ?? lang
    }
}
