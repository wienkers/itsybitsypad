import Foundation

final class FileWatcher {
    private struct Watch {
        let id = UUID()
        let source: DispatchSourceFileSystemObject
        var pending: DispatchWorkItem?
    }

    private let queue = DispatchQueue(label: "Notepad.FileWatcher", qos: .utility)
    private var watches: [URL: Watch] = [:]

    deinit {
        for watch in watches.values {
            watch.pending?.cancel()
            watch.source.cancel()
        }
    }

    func watch(url: URL, callback: @escaping () -> Void) {
        queue.sync {
            removeWatch(url)
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { return }

            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .delete, .rename, .revoke], queue: queue
            )
            let watch = Watch(source: source)
            let id = watch.id
            source.setEventHandler { [weak self] in
                guard let self, self.watches[url]?.id == id else { return }
                self.watches[url]?.pending?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    DispatchQueue.main.async { [weak self] in
                        guard self?.isCurrent(url, id: id) == true else { return }
                        callback()
                    }
                }
                self.watches[url]?.pending = work
                self.queue.asyncAfter(deadline: .now() + 0.2, execute: work)
            }
            source.setCancelHandler { close(fd) }
            watches[url] = watch
            source.resume()
        }
    }

    func stop(url: URL) {
        queue.sync { removeWatch(url) }
    }

    func stopAll() {
        queue.sync {
            for url in Array(watches.keys) { removeWatch(url) }
        }
    }

    private func removeWatch(_ url: URL) {
        guard let old = watches.removeValue(forKey: url) else { return }
        old.pending?.cancel()
        old.source.cancel()
    }

    private func isCurrent(_ url: URL, id: UUID) -> Bool {
        queue.sync { watches[url]?.id == id }
    }
}
