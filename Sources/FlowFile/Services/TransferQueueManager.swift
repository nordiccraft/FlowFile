import Darwin
import Foundation
import Observation

enum TransferOperationType: String {
    case copy = "Kopiering"
    case move = "Flytting"

    var localizedTitle: String {
        switch self {
        case .copy: return tr("Kopierer", "Copying")
        case .move: return tr("Flytter", "Moving")
        }
    }

    var systemImage: String {
        switch self {
        case .copy: return "doc.on.doc.fill"
        case .move: return "arrow.right.doc.on.clipboard"
        }
    }
}

enum TransferJobStatus: Equatable {
    case queued
    case running
    case paused
    case completed
    case cancelled
    case failed(String)

    var label: String {
        switch self {
        case .queued: return tr("I kø", "Queued")
        case .running: return tr("Kjører", "Running")
        case .paused: return tr("Pauset", "Paused")
        case .completed: return tr("Fullført", "Completed")
        case .cancelled: return tr("Avbrutt", "Cancelled")
        case .failed(let msg): return tr("Feilet: \(msg)", "Failed: \(msg)")
        }
    }
}

@Observable
final class TransferJob: Identifiable {
    let id = UUID()
    let operation: TransferOperationType
    let sourceURLs: [URL]
    let destinationDirectory: URL
    let createdAt = Date()
    var startedAt: Date? = nil

    var totalItems: Int
    var completedItems: Int = 0
    var totalBytes: Int64 = 0
    var completedBytes: Int64 = 0
    var bytesPerSecond: Double = 0
    var currentFileName: String = ""
    var status: TransferJobStatus = .queued
    var createdDestinations: [URL] = []

    /// Thread-safe cancellation flag polled directly inside the Darwin `copyfile(3)` progress callback.
    @ObservationIgnored private let cancelLock = NSLock()
    @ObservationIgnored private var _cancelRequested: Bool = false

    var isCancellationRequested: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return _cancelRequested
    }

    func requestCancellation() {
        cancelLock.lock()
        _cancelRequested = true
        cancelLock.unlock()
    }

    var progress: Double {
        if status == .completed { return 1.0 }
        if totalBytes > 0 {
            return min(1.0, max(0.0, Double(completedBytes) / Double(totalBytes)))
        }
        guard totalItems > 0 else { return 1.0 }
        return min(1.0, max(0.0, Double(completedItems) / Double(totalItems)))
    }

    var estimatedSecondsRemaining: TimeInterval? {
        guard status == .running, totalBytes > 0, bytesPerSecond > 1024 else { return nil }
        let remaining = max(0, totalBytes - completedBytes)
        guard remaining > 0 else { return 0 }
        return Double(remaining) / bytesPerSecond
    }

    var formattedDetailSummary: String {
        var parts: [String] = []
        if totalBytes > 0 {
            let doneStr = ByteFormatter.string(fromByteCount: min(completedBytes, totalBytes))
            let totalStr = ByteFormatter.string(fromByteCount: totalBytes)
            parts.append("\(doneStr) / \(totalStr)")
        } else {
            parts.append("\(completedItems) / \(totalItems)")
        }
        if status == .running && bytesPerSecond > 1024 {
            let speedStr = ByteFormatter.string(fromByteCount: Int64(bytesPerSecond))
            parts.append("\(speedStr)/s")
        }
        if let eta = estimatedSecondsRemaining, eta >= 1 {
            parts.append(Self.formatETA(eta))
        }
        return parts.joined(separator: " • ")
    }

    private static func formatETA(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 {
            return tr("~\(s) sek", "~\(s)s")
        }
        let m = s / 60
        let remS = s % 60
        if m < 60 {
            return tr("~\(m) min \(remS) sek", "~\(m)m \(remS)s")
        }
        let h = m / 60
        let remM = m % 60
        return tr("~\(h) t \(remM) min", "~\(h)h \(remM)m")
    }

    init(operation: TransferOperationType, sourceURLs: [URL], destinationDirectory: URL) {
        self.operation = operation
        self.sourceURLs = sourceURLs
        self.destinationDirectory = destinationDirectory
        self.totalItems = sourceURLs.count
    }
}

/// Bridges Darwin `copyfile(3)` C status callbacks safely back to Swift with throttled UI updates.
private final class CopyFileCallbackContext {
    let isCancelled: () -> Bool
    let onProgress: (Int64, String?) -> Void
    private var lastReportTime: CFAbsoluteTime = 0

    init(isCancelled: @escaping () -> Bool, onProgress: @escaping (Int64, String?) -> Void) {
        self.isCancelled = isCancelled
        self.onProgress = onProgress
    }

    func handle(what: Int32, stage: Int32, state: copyfile_state_t?, srcPath: UnsafePointer<CChar>?) -> Int32 {
        if isCancelled() {
            return Int32(COPYFILE_QUIT)
        }
        let now = CFAbsoluteTimeGetCurrent()
        if stage == Int32(COPYFILE_PROGRESS) || stage == Int32(COPYFILE_START) || stage == Int32(COPYFILE_FINISH) {
            if stage == Int32(COPYFILE_PROGRESS) && (now - lastReportTime) < 0.08 {
                return Int32(COPYFILE_CONTINUE)
            }
            lastReportTime = now
            var copied: off_t = 0
            if let state {
                _ = copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            }
            let fileName: String? = srcPath.map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent }
            onProgress(Int64(max(0, copied)), fileName)
        }
        return Int32(COPYFILE_CONTINUE)
    }
}

private let copyFileStatusCallback: @convention(c) (
    Int32, Int32, copyfile_state_t?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?
) -> Int32 = { what, stage, state, srcPath, _, ctx in
    guard let ctx else { return Int32(COPYFILE_CONTINUE) }
    let box = Unmanaged<CopyFileCallbackContext>.fromOpaque(ctx).takeUnretainedValue()
    return box.handle(what: what, stage: stage, state: state, srcPath: srcPath)
}

@Observable
final class TransferQueueManager {
    var jobs: [TransferJob] = []
    var dropShelfItems: [URL] = []
    /// Briefly keeps the most recently finished job visible in the bottom progress bar (~2.2s) before auto-hiding.
    var recentlyCompletedJob: TransferJob? = nil
    private var hideCompletedTask: Task<Void, Never>? = nil
    private var isProcessingQueue: Bool = false

    var activeJobsCount: Int {
        jobs.filter { $0.status == .running || $0.status == .queued || $0.status == .paused }.count
    }

    /// Job displayed in the always-visible bottom transfer progress strip.
    var visibleBannerJob: TransferJob? {
        if let running = jobs.first(where: { $0.status == .running }) {
            return running
        }
        if let paused = jobs.first(where: { $0.status == .paused || $0.status == .queued }) {
            return paused
        }
        return recentlyCompletedJob
    }

    var onJobFinished: (([URL], URL) -> Void)?

    // MARK: - Drop Shelf ("Midlertidig kurv")

    func addToDropShelf(_ urls: [URL]) -> Int {
        var added = 0
        for url in urls.map(\.standardizedFileURL) {
            if !dropShelfItems.contains(url) && FileManager.default.fileExists(atPath: url.path) {
                dropShelfItems.append(url)
                added += 1
            }
        }
        return added
    }

    func removeFromDropShelf(_ url: URL) {
        dropShelfItems.removeAll(where: { $0 == url.standardizedFileURL })
    }

    func clearDropShelf() {
        dropShelfItems.removeAll()
    }

    // MARK: - Transfer Queue

    func enqueue(
        operation: TransferOperationType,
        urls: [URL],
        to destinationDirectory: URL
    ) {
        let validURLs = urls.map(\.standardizedFileURL)
        guard !validURLs.isEmpty else { return }
        let job = TransferJob(
            operation: operation,
            sourceURLs: validURLs,
            destinationDirectory: destinationDirectory.standardizedFileURL
        )
        jobs.insert(job, at: 0)
        processNextIfNeeded()
    }

    func togglePause(_ job: TransferJob) {
        if job.status == .running {
            job.status = .paused
        } else if job.status == .paused {
            job.status = .queued
            processNextIfNeeded()
        }
    }

    func cancel(_ job: TransferJob) {
        if job.status == .running || job.status == .queued || job.status == .paused {
            job.requestCancellation()
            job.status = .cancelled
        }
    }

    func clearCompletedJobs() {
        jobs.removeAll { job in
            switch job.status {
            case .completed, .cancelled, .failed:
                return true
            default:
                return false
            }
        }
        recentlyCompletedJob = nil
    }

    private func processNextIfNeeded() {
        guard !isProcessingQueue else { return }
        guard let nextJob = jobs.last(where: { $0.status == .queued }) else { return }

        isProcessingQueue = true
        nextJob.status = .running
        if nextJob.startedAt == nil {
            nextJob.startedAt = Date()
        }

        Task { @MainActor in
            await runJob(nextJob)
            self.isProcessingQueue = false
            self.processNextIfNeeded()
        }
    }

    @MainActor
    private func runJob(_ job: TransferJob) async {
        let startIdx = job.completedItems
        guard startIdx < job.sourceURLs.count else {
            finishJobSuccessfully(job)
            return
        }

        // Pre-compute total byte size once on a background thread for smooth percentage + ETA
        if job.totalBytes == 0 {
            let urlsToMeasure = job.sourceURLs
            let measured = await Task.detached(priority: .userInitiated) {
                Self.measureBytesPerItem(urlsToMeasure)
            }.value
            job.totalBytes = measured.reduce(0, +)
        }

        var completedItemBytesBase = job.completedBytes
        let transferStart = job.startedAt ?? Date()

        for idx in startIdx..<job.sourceURLs.count {
            if job.status == .cancelled || job.isCancellationRequested {
                job.status = .cancelled
                return
            }
            if job.status == .paused {
                return
            }

            let src = job.sourceURLs[idx]
            job.currentFileName = src.lastPathComponent
            let destDir = job.destinationDirectory
            let op = job.operation
            let baseBytes = completedItemBytesBase

            do {
                let (resultingURL, itemBytes) = try await Task.detached(priority: .userInitiated) { () -> (URL, Int64) in
                    let fm = FileManager.default
                    if op == .move && src.deletingLastPathComponent().standardizedFileURL == destDir.standardizedFileURL {
                        return (src, Self.measureSingleItemBytes(src))
                    }
                    // Guard against copying or moving a folder into itself or a descendant
                    var srcIsDir: ObjCBool = false
                    if fm.fileExists(atPath: src.path, isDirectory: &srcIsDir), srcIsDir.boolValue,
                       FolderSyncService.isSameOrInside(destDir, src) {
                        throw NSError(domain: "TransferQueueManager", code: 100, userInfo: [
                            NSLocalizedDescriptionKey: tr(
                                "Kan ikke kopiere eller flytte «\(src.lastPathComponent)» inn i seg selv.",
                                "Cannot copy or move “\(src.lastPathComponent)” into itself."
                            )
                        ])
                    }

                    let target = FileSystemService.uniqueDestinationURL(for: src, in: destDir)
                    let itemSize = Self.measureSingleItemBytes(src)

                    let sameVolume = Self.areOnSameVolume(src, destDir)
                    if op == .move && sameVolume {
                        try fm.moveItem(at: src, to: target)
                        return (target, itemSize)
                    }

                    // Copy to hidden temporary sibling first so mid-file cancellation never leaves a partial corrupted file
                    let tempTarget = destDir.appendingPathComponent(".flowfile-part-\(UUID().uuidString.prefix(8))-\(target.lastPathComponent)")
                    do {
                        try Self.copyWithProgress(
                            from: src,
                            to: tempTarget,
                            isCancelled: { job.isCancellationRequested },
                            onProgress: { copiedInItem, activeName in
                                let totalDone = baseBytes + min(copiedInItem, max(itemSize, copiedInItem))
                                let elapsed = max(0.05, Date().timeIntervalSince(transferStart))
                                let speed = Double(totalDone) / elapsed
                                Task { @MainActor in
                                    if job.status == .running {
                                        job.completedBytes = totalDone
                                        job.bytesPerSecond = speed
                                        if let activeName, !activeName.isEmpty {
                                            job.currentFileName = activeName
                                        }
                                    }
                                }
                            }
                        )
                        try fm.moveItem(at: tempTarget, to: target)
                    } catch {
                        try? fm.removeItem(at: tempTarget)
                        throw error
                    }

                    if op == .move {
                        try fm.removeItem(at: src)
                    }
                    return (target, itemSize)
                }.value

                completedItemBytesBase += itemBytes
                job.completedBytes = max(job.completedBytes, completedItemBytesBase)
                job.createdDestinations.append(resultingURL)
                job.completedItems = idx + 1
            } catch is CancellationError {
                job.status = .cancelled
                return
            } catch {
                if job.isCancellationRequested {
                    job.status = .cancelled
                    return
                }
                job.status = .failed(error.localizedDescription)
                return
            }
        }

        if job.status == .running {
            finishJobSuccessfully(job)
        }
    }

    @MainActor
    private func finishJobSuccessfully(_ job: TransferJob) {
        job.currentFileName = ""
        if job.totalBytes > 0 {
            job.completedBytes = job.totalBytes
        }
        job.status = .completed
        onJobFinished?(job.createdDestinations, job.destinationDirectory)

        recentlyCompletedJob = job
        hideCompletedTask?.cancel()
        hideCompletedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard let self, !Task.isCancelled else { return }
            if self.recentlyCompletedJob?.id == job.id {
                self.recentlyCompletedJob = nil
            }
        }
    }

    // MARK: - Native Darwin copyfile(3) Engine & Size Helpers

    private static func copyWithProgress(
        from src: URL,
        to dst: URL,
        isCancelled: @escaping () -> Bool,
        onProgress: @escaping (Int64, String?) -> Void
    ) throws {
        guard let state = copyfile_state_alloc() else {
            throw POSIXError(.ENOMEM)
        }
        defer { copyfile_state_free(state) }

        let contextBox = CopyFileCallbackContext(isCancelled: isCancelled, onProgress: onProgress)
        let unmanaged = Unmanaged.passRetained(contextBox)
        defer { unmanaged.release() }

        var cb = copyFileStatusCallback
        _ = copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), unmanaged.toOpaque())
        withUnsafePointer(to: &cb) { cbPtr in
            _ = copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), UnsafeRawPointer(cbPtr))
        }

        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE | COPYFILE_NOFOLLOW_SRC)
        let rc = src.path.withCString { srcC in
            dst.path.withCString { dstC in
                copyfile(srcC, dstC, state, flags)
            }
        }
        if isCancelled() {
            throw CancellationError()
        }
        if rc != 0 {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            throw POSIXError(code)
        }
    }

    private static func areOnSameVolume(_ a: URL, _ b: URL) -> Bool {
        let idA = (try? a.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        let idB = (try? b.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        guard let idA, let idB else { return false }
        return idA.isEqual(idB)
    }

    private static func measureBytesPerItem(_ urls: [URL]) -> [Int64] {
        urls.map { measureSingleItemBytes($0) }
    }

    private static func measureSingleItemBytes(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let rv = try? url.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey])
            return Int64(rv?.fileSize ?? rv?.totalFileAllocatedSize ?? 0)
        }
        var sum: Int64 = 0
        if let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [],
            errorHandler: { _, _ in true }
        ) {
            while let child = enumerator.nextObject() as? URL {
                let rv = try? child.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if rv?.isRegularFile == true {
                    sum += Int64(rv?.fileSize ?? 0)
                }
            }
        }
        return sum
    }
}
