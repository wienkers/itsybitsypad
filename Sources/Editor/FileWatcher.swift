import Foundation

final class FileWatcher {
    private final class WatchEntry {
        let id = UUID()
        let url: URL
        let callback: () -> Void
        var source: DispatchSourceFileSystemObject?
        var pendingCallback: DispatchWorkItem?
        var pendingRetry: DispatchWorkItem?

        init(url: URL, callback: @escaping () -> Void) {
            self.url = url
            self.callback = callback
        }

        func cancelAll() {
            pendingCallback?.cancel()
            pendingCallback = nil
            pendingRetry?.cancel()
            pendingRetry = nil
            source?.cancel()
            source = nil
        }
    }

    private static let retryDelays: [TimeInterval] = [0.05, 0.15, 0.4, 1.0, 2.5]

    private let queue = DispatchQueue(label: "Notepad.FileWatcher", qos: .utility)
    private var watches: [String: WatchEntry] = [:]

    deinit {
        for entry in watches.values {
            entry.cancelAll()
        }
    }

    func watch(url: URL, callback: @escaping () -> Void) {
        let key = Self.watchKey(for: url)
        queue.sync {
            removeWatch(forKey: key)
            let entry = WatchEntry(url: url, callback: callback)
            watches[key] = entry
            _ = attachDescriptor(for: entry, key: key)
        }
    }

    func stop(url: URL) {
        let key = Self.watchKey(for: url)
        queue.sync {
            removeWatch(forKey: key)
        }
    }

    func stopAll() {
        queue.sync {
            for key in Array(watches.keys) {
                removeWatch(forKey: key)
            }
        }
    }

    /// Re-attaches descriptors for any watched paths whose descriptor could not be opened earlier
    /// (for instance after a prolonged external swap or iCloud download materialisation).
    func rearmAllIfNeeded() {
        queue.async { [weak self] in
            guard let self else { return }
            for (key, entry) in self.watches where entry.source == nil {
                entry.pendingRetry?.cancel()
                entry.pendingRetry = nil
                if self.attachDescriptor(for: entry, key: key) {
                    self.scheduleDebouncedCallback(for: entry, key: key)
                }
            }
        }
    }

    // MARK: - Internal (must run on `queue`)

    private static func watchKey(for url: URL) -> String {
        url.standardizedFileURL.path
    }

    @discardableResult
    private func attachDescriptor(for entry: WatchEntry, key: String) -> Bool {
        entry.source?.cancel()
        entry.source = nil

        let fd = open(entry.url.path, O_EVTONLY)
        guard fd >= 0 else { return false }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .revoke, .attrib],
            queue: queue
        )
        let id = entry.id
        source.setEventHandler { [weak self] in
            guard let self, let current = self.watches[key], current.id == id else { return }
            let flags = source.data
            let inodeReplacedOrRemoved = !flags.intersection([.delete, .rename, .revoke]).isEmpty

            if inodeReplacedOrRemoved {
                current.source?.cancel()
                current.source = nil
                current.pendingRetry?.cancel()
                current.pendingRetry = nil

                if self.attachDescriptor(for: current, key: key) {
                    self.scheduleDebouncedCallback(for: current, key: key)
                } else {
                    // Schedule debounced callback even if removed, and retry re-attaching across atomic swap gaps.
                    self.scheduleDebouncedCallback(for: current, key: key)
                    self.scheduleReattachRetry(for: current, key: key, attempt: 0)
                }
            } else {
                self.scheduleDebouncedCallback(for: current, key: key)
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        entry.source = source
        source.resume()
        return true
    }

    private func scheduleReattachRetry(for entry: WatchEntry, key: String, attempt: Int) {
        guard attempt < Self.retryDelays.count else { return }
        let id = entry.id
        let delay = Self.retryDelays[attempt]
        let work = DispatchWorkItem { [weak self] in
            guard let self, let current = self.watches[key], current.id == id else { return }
            current.pendingRetry = nil
            guard current.source == nil else { return }
            if self.attachDescriptor(for: current, key: key) {
                self.scheduleDebouncedCallback(for: current, key: key)
            } else {
                self.scheduleReattachRetry(for: current, key: key, attempt: attempt + 1)
            }
        }
        entry.pendingRetry?.cancel()
        entry.pendingRetry = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleDebouncedCallback(for entry: WatchEntry, key: String) {
        let id = entry.id
        entry.pendingCallback?.cancel()
        let work = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(key: key, id: id) else { return }
                entry.callback()
            }
        }
        entry.pendingCallback = work
        queue.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func removeWatch(forKey key: String) {
        guard let old = watches.removeValue(forKey: key) else { return }
        old.cancelAll()
    }

    private func isCurrent(key: String, id: UUID) -> Bool {
        queue.sync { watches[key]?.id == id }
    }
}
