import CryptoKit
import Darwin
import Foundation

enum FileSyncHash {
    static func sha256(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var hex = String()
        hex.reserveCapacity(64)
        for byte in digest {
            let hi = byte >> 4
            let lo = byte & 0x0F
            hex.append(Character(UnicodeScalar(hi < 10 ? 48 + hi : 87 + hi)))
            hex.append(Character(UnicodeScalar(lo < 10 ? 48 + lo : 87 + lo)))
        }
        return hex
    }

    static func sha256(_ string: String) -> String {
        sha256(Data(string.utf8))
    }
}

enum CanonicalFileIdentity {
    static func key(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func matches(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs else { return false }
        if lhs == rhs { return true }
        return key(for: lhs) == key(for: rhs)
    }

    static func stripeIndex(for url: URL, stripeCount: Int) -> Int {
        let key = self.key(for: url)
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Int(hash % UInt64(max(1, stripeCount)))
    }
}

final class WriteCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

struct CloudConflictVersion: Equatable, Sendable {
    let localizedNameOfSavingComputer: String?
    let modificationDate: Date?
    let data: Data
    let text: String?
    let hash: String
}

enum DiskReadOutcome: Sendable {
    case content(data: Data, text: String, hash: String, conflictVersions: [CloudConflictVersion])
    case nonUTF8(data: Data, hash: String)
    case missing
    case evictedOrDownloading
    case unreadable(String)
}

struct VerifiedWriteRequest: Sendable {
    let url: URL
    let newData: Data
    let newHash: String
    let acceptedBaselineHashes: Set<String>
    let existingBookmark: Data?
    let allowCreatingMissingFile: Bool
    let allowReplacingWithoutBaseline: Bool
    let allowedResolvedCloudVersionHashes: Set<String>
    var cancellationToken: WriteCancellationToken? = nil
}

enum VerifiedWriteOutcome: Sendable {
    case saved(hash: String, byteCount: Int, refreshedBookmark: Data?)
    case unchanged(hash: String, byteCount: Int)
    case conflict(diskData: Data, diskText: String?, diskHash: String, conflictVersions: [CloudConflictVersion])
    case nonUTF8Conflict(diskData: Data, diskHash: String)
    case deferredCloudDownload
    case missingOnDisk
    case cancelled
    case failed(String)
}

protocol DocumentFileIO: Sendable {
    func readDocument(at url: URL, requestDownloadIfNeeded: Bool, timeout: TimeInterval) -> DiskReadOutcome
    func writeDocument(_ request: VerifiedWriteRequest, timeout: TimeInterval) -> VerifiedWriteOutcome
    func resolveCloudConflicts(at url: URL, onlyMatchingHashes allowedHashes: Set<String>, timeout: TimeInterval) -> Bool
    func performAsync<T: Sendable>(
        for url: URL,
        _ operation: @escaping @Sendable () -> T,
        completion: @escaping @MainActor (T) -> Void
    )
}

final class CoordinatedDocumentFileIO: DocumentFileIO, @unchecked Sendable {
    static let shared = CoordinatedDocumentFileIO()

    private static let stripeCount = 16
    private static let stripeKey = DispatchSpecificKey<Int>()

    private let stripeQueues: [DispatchQueue]

    init() {
        var queues: [DispatchQueue] = []
        queues.reserveCapacity(Self.stripeCount)
        for index in 0..<Self.stripeCount {
            let q = DispatchQueue(label: "Notepad.DocumentIO.stripe.\(index)", qos: .userInitiated)
            q.setSpecific(key: Self.stripeKey, value: index)
            queues.append(q)
        }
        self.stripeQueues = queues
    }

    private func runOnStripe<T>(for url: URL, _ work: () -> T) -> T {
        let index = CanonicalFileIdentity.stripeIndex(for: url, stripeCount: Self.stripeCount)
        if DispatchQueue.getSpecific(key: Self.stripeKey) == index {
            return work()
        }
        return stripeQueues[index].sync(execute: work)
    }

    func performAsync<T: Sendable>(
        for url: URL,
        _ operation: @escaping @Sendable () -> T,
        completion: @escaping @MainActor (T) -> Void
    ) {
        let index = CanonicalFileIdentity.stripeIndex(for: url, stripeCount: Self.stripeCount)
        stripeQueues[index].async {
            let outcome = operation()
            DispatchQueue.main.async {
                completion(outcome)
            }
        }
    }

    func readDocument(at url: URL, requestDownloadIfNeeded: Bool, timeout: TimeInterval = 1.5) -> DiskReadOutcome {
        runOnStripe(for: url) {
            readDocumentOnStripe(at: url, requestDownloadIfNeeded: requestDownloadIfNeeded, timeout: timeout)
        }
    }

    func writeDocument(_ request: VerifiedWriteRequest, timeout: TimeInterval = 1.5) -> VerifiedWriteOutcome {
        if request.cancellationToken?.isCancelled == true {
            return .cancelled
        }
        return runOnStripe(for: request.url) {
            if request.cancellationToken?.isCancelled == true {
                return .cancelled
            }
            return writeDocumentOnStripe(request, timeout: timeout)
        }
    }

    func resolveCloudConflicts(at url: URL, onlyMatchingHashes allowedHashes: Set<String>, timeout: TimeInterval = 1.5) -> Bool {
        guard !allowedHashes.isEmpty else { return true }
        return runOnStripe(for: url) {
            let coordinator = NSFileCoordinator(filePresenter: nil)
            let gate = CoordinationGate<Bool>(false)
            let semaphore = DispatchSemaphore(value: 0)

            DispatchQueue.global(qos: .userInitiated).async {
                var coordError: NSError?
                coordinator.coordinate(writingItemAt: url, options: [], error: &coordError) { coordinatedURL in
                    guard gate.tryBeginAccessor() else { return }
                    let clean = Self.resolveMatchingCloudConflicts(at: coordinatedURL, allowedHashes: allowedHashes)
                    gate.finish(clean)
                }
                if !gate.hasResult {
                    gate.finish(false)
                }
                semaphore.signal()
            }

            if semaphore.wait(timeout: .now() + timeout) == .timedOut {
                if gate.abortIfNotStarted() {
                    coordinator.cancel()
                    return false
                }
                _ = semaphore.wait(timeout: .now() + 2.0)
            }
            return gate.result
        }
    }

    // MARK: - Stripe-Serialised Coordinated Workers

    private func readDocumentOnStripe(at url: URL, requestDownloadIfNeeded: Bool, timeout: TimeInterval) -> DiskReadOutcome {
        switch Self.inspectCloudAvailability(at: url, requestDownloadIfNeeded: requestDownloadIfNeeded) {
        case .evictedOrDownloading:
            return .evictedOrDownloading
        case .missing:
            return .missing
        case .availableLocal:
            break
        }

        let coordinator = NSFileCoordinator(filePresenter: nil)
        let semaphore = DispatchSemaphore(value: 0)
        let gate = CoordinationGate<DiskReadOutcome>(.unreadable("Unknown read failure."))

        DispatchQueue.global(qos: .userInitiated).async {
            var coordError: NSError?
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordError) { coordinatedURL in
                guard gate.tryBeginAccessor() else { return }
                let outcome = Self.readUncoordinated(at: coordinatedURL, requestDownloadIfNeeded: requestDownloadIfNeeded)
                gate.finish(outcome)
            }
            if !gate.hasResult {
                if let coordError {
                    gate.finish(Self.classifyReadError(coordError))
                } else {
                    gate.finish(.unreadable("File coordination did not complete."))
                }
            }
            semaphore.signal()
        }

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            if gate.abortIfNotStarted() {
                coordinator.cancel()
                return .evictedOrDownloading
            }
            // Accessor already entered local disk read; wait briefly so we never drop an active read.
            _ = semaphore.wait(timeout: .now() + 2.0)
        }

        return gate.result
    }

    private func writeDocumentOnStripe(_ request: VerifiedWriteRequest, timeout: TimeInterval) -> VerifiedWriteOutcome {
        if request.cancellationToken?.isCancelled == true {
            return .cancelled
        }

        let initialAvailability = Self.inspectCloudAvailability(at: request.url, requestDownloadIfNeeded: true)
        switch initialAvailability {
        case .evictedOrDownloading:
            return .deferredCloudDownload
        case .missing where !request.allowCreatingMissingFile:
            return .missingOnDisk
        case .missing, .availableLocal:
            break
        }

        let coordinator = NSFileCoordinator(filePresenter: nil)
        let semaphore = DispatchSemaphore(value: 0)
        let gate = CoordinationGate<VerifiedWriteOutcome>(.failed("Unknown write failure."))
        let fileInitiallyExists = initialAvailability == .availableLocal

        DispatchQueue.global(qos: .userInitiated).async {
            var coordError: NSError?
            let options: NSFileCoordinator.WritingOptions = fileInitiallyExists ? .forMerging : []
            coordinator.coordinate(writingItemAt: request.url, options: options, error: &coordError) { coordinatedURL in
                guard gate.tryBeginAccessor() else { return }
                if request.cancellationToken?.isCancelled == true {
                    gate.finish(.cancelled)
                    return
                }
                let outcome = Self.writeInsideCoordination(at: coordinatedURL, request: request)
                gate.finish(outcome)
            }
            if !gate.hasResult {
                if let coordError {
                    if Self.isMissingFileError(coordError) && !request.allowCreatingMissingFile {
                        gate.finish(.missingOnDisk)
                    } else {
                        gate.finish(.failed(coordError.localizedDescription))
                    }
                } else {
                    gate.finish(.failed("File coordination did not complete."))
                }
            }
            semaphore.signal()
        }

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            if gate.abortIfNotStarted() {
                coordinator.cancel()
                return .deferredCloudDownload
            }
            // Accessor already began local disk verification/write; never orphan a committing write.
            _ = semaphore.wait(timeout: .now() + 3.0)
        }

        return gate.result
    }

    // MARK: - Helpers

    private enum CloudAvailability {
        case availableLocal
        case evictedOrDownloading
        case missing
    }

    private enum ConflictVersionReadResult {
        case versions([CloudConflictVersion])
        case pendingOrUnreadable
    }

    private struct FileStatSignature: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int

        static func capture(at path: String) -> FileStatSignature? {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            return FileStatSignature(
                dev: st.st_dev,
                ino: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
        }
    }

    private static func inspectCloudAvailability(at url: URL, requestDownloadIfNeeded: Bool) -> CloudAvailability {
        var st = stat()
        let statResult = stat(url.path, &st)
        let existsViaStat = (statResult == 0)
        let statErrno = errno

        if existsViaStat && (st.st_flags & UInt32(SF_DATALESS)) != 0 {
            if requestDownloadIfNeeded {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            }
            return .evictedOrDownloading
        }

        var freshURL = URL(fileURLWithPath: url.path)
        freshURL.removeAllCachedResourceValues()
        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemIsDownloadingKey,
        ]
        if let values = try? freshURL.resourceValues(forKeys: keys), values.isUbiquitousItem == true {
            if values.ubiquitousItemIsDownloading == true {
                return .evictedOrDownloading
            }
            if let status = values.ubiquitousItemDownloadingStatus, status != .current {
                if requestDownloadIfNeeded {
                    try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                }
                return .evictedOrDownloading
            }
        }

        if !existsViaStat && statErrno == ENOENT {
            // Check for `.filename.icloud` evicted placeholder stub in parent directory when accessible.
            let placeholderName = ".\(url.lastPathComponent).icloud"
            let placeholderURL = url.deletingLastPathComponent().appendingPathComponent(placeholderName)
            if FileManager.default.fileExists(atPath: placeholderURL.path) {
                if requestDownloadIfNeeded {
                    try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                }
                return .evictedOrDownloading
            }
            return .missing
        }

        return .availableLocal
    }

    private static func readUncoordinated(at url: URL, requestDownloadIfNeeded: Bool) -> DiskReadOutcome {
        switch inspectCloudAvailability(at: url, requestDownloadIfNeeded: requestDownloadIfNeeded) {
        case .evictedOrDownloading:
            return .evictedOrDownloading
        case .missing:
            return .missing
        case .availableLocal:
            break
        }

        do {
            let data = try Data(contentsOf: url)
            let hash = FileSyncHash.sha256(data)
            let conflictVersions: [CloudConflictVersion]
            switch readUnresolvedConflictVersions(at: url) {
            case .versions(let loaded):
                conflictVersions = loaded
            case .pendingOrUnreadable:
                return .evictedOrDownloading
            }
            guard let text = String(data: data, encoding: .utf8) else {
                return .nonUTF8(data: data, hash: hash)
            }
            return .content(data: data, text: text, hash: hash, conflictVersions: conflictVersions)
        } catch let error as NSError {
            return classifyReadError(error)
        }
    }

    private static func writeInsideCoordination(at coordinatedURL: URL, request: VerifiedWriteRequest) -> VerifiedWriteOutcome {
        let availability = inspectCloudAvailability(at: coordinatedURL, requestDownloadIfNeeded: true)
        switch availability {
        case .evictedOrDownloading:
            return .deferredCloudDownload
        case .missing where !request.allowCreatingMissingFile:
            return .missingOnDisk
        case .missing:
            return writeMissingDestination(at: coordinatedURL, request: request)
        case .availableLocal:
            break
        }

        let unresolvedVersions: [CloudConflictVersion]
        switch readUnresolvedConflictVersions(at: coordinatedURL) {
        case .versions(let loaded):
            unresolvedVersions = loaded
        case .pendingOrUnreadable:
            // Never write over or resolve conflict versions that have not fully downloaded yet.
            return .deferredCloudDownload
        }

        // Check whether any unresolved iCloud conflict version is NOT explicitly covered by `allowedResolvedCloudVersionHashes`.
        let unacknowledgedVersions = unresolvedVersions.filter {
            !request.allowedResolvedCloudVersionHashes.contains($0.hash) && $0.hash != request.newHash
        }
        if !unacknowledgedVersions.isEmpty && !request.allowReplacingWithoutBaseline {
            if let existingData = try? Data(contentsOf: coordinatedURL) {
                let diskHash = FileSyncHash.sha256(existingData)
                let diskText = String(data: existingData, encoding: .utf8)
                return .conflict(
                    diskData: existingData,
                    diskText: diskText,
                    diskHash: diskHash,
                    conflictVersions: unresolvedVersions
                )
            }
            return .deferredCloudDownload
        }

        let preReadStat = FileStatSignature.capture(at: coordinatedURL.path)
        let existingData: Data
        do {
            existingData = try Data(contentsOf: coordinatedURL)
        } catch let error as NSError {
            if isMissingFileError(error) {
                guard request.allowCreatingMissingFile else { return .missingOnDisk }
                return writeMissingDestination(at: coordinatedURL, request: request)
            }
            return .failed(error.localizedDescription)
        }

        let diskHash = FileSyncHash.sha256(existingData)

        if !request.allowReplacingWithoutBaseline {
            if diskHash == request.newHash && unresolvedVersions.isEmpty {
                return .unchanged(hash: diskHash, byteCount: existingData.count)
            }
            guard request.acceptedBaselineHashes.contains(diskHash) else {
                guard let diskText = String(data: existingData, encoding: .utf8) else {
                    return .nonUTF8Conflict(diskData: existingData, diskHash: diskHash)
                }
                return .conflict(
                    diskData: existingData,
                    diskText: diskText,
                    diskHash: diskHash,
                    conflictVersions: unresolvedVersions
                )
            }
        }

        do {
            let finalURL = try atomicReplaceExisting(
                data: request.newData,
                at: coordinatedURL,
                expectedPreReplaceStat: request.allowReplacingWithoutBaseline ? nil : preReadStat
            )
            if !request.allowedResolvedCloudVersionHashes.isEmpty {
                let allowed = request.allowedResolvedCloudVersionHashes.union([request.newHash])
                _ = resolveMatchingCloudConflicts(at: finalURL, allowedHashes: allowed)
            }
            let refreshed = refreshBookmarkIfNeeded(for: finalURL, existingBookmark: request.existingBookmark)
            return .saved(hash: request.newHash, byteCount: request.newData.count, refreshedBookmark: refreshed)
        } catch AtomicReplaceRaceError.destinationMutatedConcurrently {
            // An uncoordinated POSIX rename mutated the inode between our hash check and replacement; return conflict safely.
            if let racedData = try? Data(contentsOf: coordinatedURL) {
                let racedHash = FileSyncHash.sha256(racedData)
                if let racedText = String(data: racedData, encoding: .utf8) {
                    return .conflict(
                        diskData: racedData,
                        diskText: racedText,
                        diskHash: racedHash,
                        conflictVersions: unresolvedVersions
                    )
                }
                return .nonUTF8Conflict(diskData: racedData, diskHash: racedHash)
            }
            return .failed("Concurrent modification detected during save.")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func writeMissingDestination(at coordinatedURL: URL, request: VerifiedWriteRequest) -> VerifiedWriteOutcome {
        do {
            if request.allowReplacingWithoutBaseline {
                // Explicit user-confirmed Save As overwrite.
                try request.newData.write(to: coordinatedURL, options: .atomic)
            } else {
                // `Recreate` on a missing file must fail rather than clobber if a file appeared concurrently.
                try request.newData.write(to: coordinatedURL, options: .withoutOverwriting)
            }
            let refreshed = refreshBookmarkIfNeeded(for: coordinatedURL, existingBookmark: request.existingBookmark)
            return .saved(hash: request.newHash, byteCount: request.newData.count, refreshedBookmark: refreshed)
        } catch let error as NSError {
            if isFileExistsError(error), let racedData = try? Data(contentsOf: coordinatedURL) {
                let racedHash = FileSyncHash.sha256(racedData)
                if let racedText = String(data: racedData, encoding: .utf8) {
                    return .conflict(diskData: racedData, diskText: racedText, diskHash: racedHash, conflictVersions: [])
                }
                return .nonUTF8Conflict(diskData: racedData, diskHash: racedHash)
            }
            return .failed(error.localizedDescription)
        }
    }

    private enum AtomicReplaceRaceError: Error {
        case destinationMutatedConcurrently
    }

    @discardableResult
    private static func atomicReplaceExisting(
        data: Data,
        at destinationURL: URL,
        expectedPreReplaceStat: FileStatSignature?
    ) throws -> URL {
        let fm = FileManager.default
        if let replacementDir = try? fm.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: destinationURL,
            create: true
        ) {
            defer { try? fm.removeItem(at: replacementDir) }
            let stagedURL = replacementDir.appendingPathComponent(destinationURL.lastPathComponent)
            try data.write(to: stagedURL, options: [])

            if let expectedPreReplaceStat,
               let currentStat = FileStatSignature.capture(at: destinationURL.path),
               currentStat != expectedPreReplaceStat {
                throw AtomicReplaceRaceError.destinationMutatedConcurrently
            }

            var resultingURL: NSURL?
            try fm.replaceItem(
                at: destinationURL,
                withItemAt: stagedURL,
                backupItemName: nil,
                options: [],
                resultingItemURL: &resultingURL
            )
            return (resultingURL as URL?) ?? destinationURL
        }

        if let expectedPreReplaceStat,
           let currentStat = FileStatSignature.capture(at: destinationURL.path),
           currentStat != expectedPreReplaceStat {
            throw AtomicReplaceRaceError.destinationMutatedConcurrently
        }
        try data.write(to: destinationURL, options: .atomic)
        return destinationURL
    }

    private static func refreshBookmarkIfNeeded(for url: URL, existingBookmark: Data?) -> Data? {
        guard existingBookmark != nil else { return nil }
        return (try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )) ?? existingBookmark
    }

    private static func readUnresolvedConflictVersions(at url: URL) -> ConflictVersionReadResult {
        guard let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: url), !versions.isEmpty else {
            return .versions([])
        }
        var loaded: [CloudConflictVersion] = []
        loaded.reserveCapacity(versions.count)
        for version in versions {
            guard let data = try? Data(contentsOf: version.url) else {
                // Never silently drop an unreadable/unmaterialised iCloud conflict version.
                return .pendingOrUnreadable
            }
            loaded.append(CloudConflictVersion(
                localizedNameOfSavingComputer: version.localizedNameOfSavingComputer,
                modificationDate: version.modificationDate,
                data: data,
                text: String(data: data, encoding: .utf8),
                hash: FileSyncHash.sha256(data)
            ))
        }
        return .versions(loaded)
    }

    /// Resolves and removes ONLY `NSFileVersion` entries whose byte hash is in `allowedHashes`.
    /// Returns `true` iff no unresolved conflict versions remain afterwards.
    @discardableResult
    private static func resolveMatchingCloudConflicts(at url: URL, allowedHashes: Set<String>) -> Bool {
        guard let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: url), !versions.isEmpty else {
            return true
        }
        var allResolved = true
        for version in versions {
            guard let data = try? Data(contentsOf: version.url) else {
                allResolved = false
                continue
            }
            let hash = FileSyncHash.sha256(data)
            if allowedHashes.contains(hash) {
                version.isResolved = true
                try? version.remove()
            } else {
                allResolved = false
            }
        }
        return allResolved
    }

    private static func isMissingFileError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && (
            error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError
        ) {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isMissingFileError(underlying)
        }
        return false
    }

    private static func isFileExistsError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isFileExistsError(underlying)
        }
        return false
    }

    private static func classifyReadError(_ error: NSError) -> DiskReadOutcome {
        if isMissingFileError(error) {
            return .missing
        }
        return .unreadable(error.localizedDescription)
    }
}

private final class CoordinationGate<ResultValue>: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var aborted = false
    private var completed = false
    private var storedResult: ResultValue

    init(_ fallback: ResultValue) {
        self.storedResult = fallback
    }

    func tryBeginAccessor() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if aborted { return false }
        started = true
        return true
    }

    func abortIfNotStarted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if started { return false }
        aborted = true
        return true
    }

    func finish(_ value: ResultValue) {
        lock.lock()
        if !completed {
            storedResult = value
            completed = true
        }
        lock.unlock()
    }

    var hasResult: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }

    var result: ResultValue {
        lock.lock()
        defer { lock.unlock() }
        return storedResult
    }
}

// MARK: - Durable Conflict & Scratch Recovery Archives

struct ConflictArchiveReceipt: Equatable, Sendable {
    let directoryURL: URL
    let localSnapshotURL: URL
    let diskSnapshotURL: URL
    let cloudSnapshotURLs: [URL]
    let archivedCloudHashes: Set<String>

    var allSnapshotURLs: [URL] {
        [localSnapshotURL, diskSnapshotURL] + cloudSnapshotURLs
    }
}

final class ConflictArchive: @unchecked Sendable {
    private struct ArchiveKey: Hashable {
        let tabID: UUID
        let localHash: String
        let diskHash: String
        let cloudHashesSignature: String
    }

    private let baseDirectory: URL
    private let lock = NSLock()
    private var receiptsByKey: [ArchiveKey: ConflictArchiveReceipt] = [:]

    init(supportDirectory: URL) {
        self.baseDirectory = supportDirectory.appendingPathComponent("Conflicts", isDirectory: true)
    }

    func archiveConflict(
        tabID: UUID,
        fileName: String,
        originalURL: URL,
        localContent: String,
        diskData: Data,
        diskHash: String,
        cloudVersions: [CloudConflictVersion] = []
    ) -> ConflictArchiveReceipt? {
        let localData = Data(localContent.utf8)
        let localHash = FileSyncHash.sha256(localData)
        let cloudHashes = Set(cloudVersions.map(\.hash))
        let cloudSignature = cloudHashes.sorted().joined(separator: ",")
        let key = ArchiveKey(
            tabID: tabID,
            localHash: localHash,
            diskHash: diskHash,
            cloudHashesSignature: cloudSignature
        )

        lock.lock()
        if let existing = receiptsByKey[key],
           FileManager.default.fileExists(atPath: existing.localSnapshotURL.path),
           FileManager.default.fileExists(atPath: existing.diskSnapshotURL.path),
           existing.cloudSnapshotURLs.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let fm = FileManager.default
        let sanitized = Self.sanitizeFileName(fileName)
        let ext = (sanitized as NSString).pathExtension
        let stemRaw = (sanitized as NSString).deletingPathExtension
        let stem = stemRaw.isEmpty ? "note" : stemRaw
        let suffix = ext.isEmpty ? "" : ".\(ext)"

        let timestamp = Self.timestampString()
        let uniqueNonce = String(UUID().uuidString.prefix(8)).lowercased()
        let folderName = "\(stem)-\(timestamp)-\(uniqueNonce)"
        let folderURL = baseDirectory.appendingPathComponent(folderName, isDirectory: true)

        do {
            try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)
            let localURL = folderURL.appendingPathComponent("\(stem).local\(suffix)")
            let diskURL = folderURL.appendingPathComponent("\(stem).disk\(suffix)")
            try localData.write(to: localURL, options: .atomic)
            try diskData.write(to: diskURL, options: .atomic)

            var cloudURLs: [URL] = []
            for (index, version) in cloudVersions.enumerated() {
                let device = Self.sanitizeFileName(version.localizedNameOfSavingComputer ?? "device-\(index + 1)")
                let cloudURL = folderURL.appendingPathComponent("\(stem).icloud-\(index + 1)-\(device)\(suffix)")
                try version.data.write(to: cloudURL, options: .atomic)
                cloudURLs.append(cloudURL)
            }

            let metadata: [String: String] = [
                "originalPath": originalURL.path,
                "tabID": tabID.uuidString,
                "timestamp": timestamp,
                "localHash": localHash,
                "diskHash": diskHash,
                "cloudHashes": cloudSignature,
            ]
            if let metaData = try? JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys]) {
                try? metaData.write(to: folderURL.appendingPathComponent("conflict.json"), options: .atomic)
            }

            let receipt = ConflictArchiveReceipt(
                directoryURL: folderURL,
                localSnapshotURL: localURL,
                diskSnapshotURL: diskURL,
                cloudSnapshotURLs: cloudURLs,
                archivedCloudHashes: cloudHashes
            )
            lock.lock()
            receiptsByKey[key] = receipt
            lock.unlock()
            pruneOldArchivesIfNeeded()
            return receipt
        } catch {
            NSLog("Failed to write conflict archive: %@", error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    func archiveClosedScratchNote(tabID: UUID, name: String, content: String) -> Bool {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        let scratchDir = baseDirectory
            .deletingLastPathComponent()
            .appendingPathComponent("ClosedScratch", isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: scratchDir, withIntermediateDirectories: true)
            let stem = Self.sanitizeFileName(name.isEmpty ? "scratch" : name)
            let timestamp = Self.timestampString()
            let uniqueNonce = String(UUID().uuidString.prefix(8)).lowercased()
            let fileURL = scratchDir.appendingPathComponent("\(timestamp)-\(uniqueNonce)-\(stem).txt")
            try Data(content.utf8).write(to: fileURL, options: .atomic)

            // Prune only old entries (> 90 days) beyond 200 closed scratch notes.
            if let entries = try? fm.contentsOfDirectory(
                at: scratchDir,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
            ), entries.count > 200 {
                let cutoff = Date().addingTimeInterval(-90 * 24 * 3600)
                let sorted = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
                var remaining = entries.count
                for stale in sorted where remaining > 200 {
                    let created = (try? stale.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantFuture
                    if created < cutoff {
                        try? fm.removeItem(at: stale)
                        remaining -= 1
                    }
                }
            }
            return true
        } catch {
            NSLog("Failed to archive closed scratch note: %@", error.localizedDescription)
            return false
        }
    }

    private func pruneOldArchivesIfNeeded() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ), entries.count > 200 else { return }
        let cutoff = Date().addingTimeInterval(-90 * 24 * 3600)
        let sorted = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var remaining = entries.count
        for entry in sorted where remaining > 150 {
            let created = (try? entry.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantFuture
            if created < cutoff {
                try? fm.removeItem(at: entry)
                remaining -= 1
            }
        }
    }

    private static func sanitizeFileName(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\\0")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "note" : String(cleaned.prefix(80))
    }

    private static func timestampString() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
