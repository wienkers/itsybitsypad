import SwiftUI
import WebKit

struct MarkdownPreviewView: NSViewRepresentable {
    let html: String
    let baseURL: URL?
    let theme: EditorTheme

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.preferences.isElementFullscreenEnabled = false

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .clear
        webView.allowsMagnification = true
        applyAppearance(to: webView)
        context.coordinator.load(html, baseURL: baseURL, in: webView, preserveScroll: false)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        applyAppearance(to: webView)
        context.coordinator.load(html, baseURL: baseURL, in: webView, preserveScroll: true)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        coordinator.close()
    }

    private func applyAppearance(to webView: WKWebView) {
        webView.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
    }

    class Coordinator: NSObject, WKNavigationDelegate {
        private let files = PreviewFiles()
        private var lastHTML: String?
        private var lastBaseURL: URL?
        private var generation: UInt64 = 0
        private var pendingScrollY: CGFloat?
        private var navigation: WKNavigation?

        deinit {
            files.remove()
        }

        func close() {
            generation &+= 1
            files.remove()
            navigation = nil
        }

        func load(_ html: String, baseURL: URL?, in webView: WKWebView, preserveScroll: Bool) {
            guard html != lastHTML || baseURL != lastBaseURL else { return }
            lastHTML = html
            lastBaseURL = baseURL
            generation &+= 1
            let requested = generation

            let loadPage: (CGFloat?) -> Void = { [weak self, weak webView] scrollY in
                guard let self, self.generation == requested else { return }
                self.files.prepare(html, relativeTo: baseURL) { [weak self, weak webView] destination in
                    guard let self, let webView, self.generation == requested else { return }
                    self.pendingScrollY = scrollY
                    if let baseURL, let destination {
                        self.navigation = webView.loadFileURL(destination, allowingReadAccessTo: baseURL)
                    } else {
                        self.navigation = webView.loadHTMLString(html, baseURL: baseURL)
                    }
                }
            }
            if preserveScroll {
                webView.evaluateJavaScript("window.scrollY") { result, _ in loadPage(result as? CGFloat) }
            } else {
                loadPage(nil)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation else { return }
            if let scrollY = pendingScrollY, scrollY > 0 {
                webView.evaluateJavaScript("window.scrollTo(0, \(scrollY))")
            }
            pendingScrollY = nil
        }
    }

    static func cleanupAllTempFiles() {
        PreviewFiles.cleanupAll()
    }

    // The file queue owns the current path and serialises writes and deletion.
    private final class PreviewFiles: @unchecked Sendable {
        private static let queue = DispatchQueue(label: "Notepad.MarkdownPreviewFiles", qos: .utility)
        private static var activeFiles = Set<URL>()
        private let id = UUID()
        private var file: URL?

        @MainActor
        func prepare(_ html: String, relativeTo directory: URL?, completion: @escaping @MainActor (URL?) -> Void) {
            guard let directory else {
                remove()
                completion(nil)
                return
            }
            Self.queue.async {
                let target = directory.appendingPathComponent(".notepad-preview-\(self.id.uuidString).html")
                if self.file != target { self.removeFile() }
                let destination: URL?
                do {
                    try html.write(to: target, atomically: true, encoding: .utf8)
                    self.file = target
                    Self.activeFiles.insert(target)
                    destination = target
                } catch {
                    self.removeFile()
                    destination = nil
                }
                DispatchQueue.main.async { completion(destination) }
            }
        }

        func remove() {
            Self.queue.async { self.removeFile() }
        }

        static func cleanupAll() {
            queue.sync {
                for url in activeFiles {
                    try? FileManager.default.removeItem(at: url)
                }
                activeFiles.removeAll()
            }
        }

        private func removeFile() {
            if let file {
                try? FileManager.default.removeItem(at: file)
                Self.activeFiles.remove(file)
            }
            file = nil
        }
    }
}
