import AppKit
import CryptoKit
import Foundation
import ImageIO

struct CachedLibraryIndex: Codable, Sendable {
    let savedAt: Date
    let archives: [ArchiveItem]
    let categories: [CategoryItem]
}

/// Bounds concurrent cover/thumbnail fetches so rapid scrolling never floods the server.
actor RequestConcurrencyLimiter {
    static let covers = RequestConcurrencyLimiter(maxConcurrent: 6)
    static let readerThumbs = RequestConcurrencyLimiter(maxConcurrent: 6)
    static let pagePreload = RequestConcurrencyLimiter(maxConcurrent: 4)

    private let maxConcurrent: Int
    private var running: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async {
        if running < maxConcurrent {
            running += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            running = max(0, running - 1)
        }
    }
}

/// Manages cover disk cache, per-session reader page cache (auto-cleaned on exit/startup),
/// and cached library index snapshots per server.
///
/// All disk I/O and ImageIO bitmap decoding are performed off the Main Thread so scrolling
/// stays smooth at 60/120 FPS without main-thread JPEG/PNG/WebP decompression stalls.
final class ImageDiskCache: @unchecked Sendable {
    static let shared = ImageDiskCache()

    private let fileManager = FileManager.default
    private let rootCacheDir: URL
    private let readerSessionDir: URL
    private let memoryCovers = NSCache<NSString, NSImage>()
    private let memoryPages = NSCache<NSString, NSImage>()
    private let memoryThumbs = NSCache<NSString, NSImage>()

    private init() {
        let cachesBase = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.rootCacheDir = cachesBase.appendingPathComponent("com.lanark.macos", isDirectory: true)
        let sessionToken = UUID().uuidString.prefix(8)
        self.readerSessionDir = rootCacheDir
            .appendingPathComponent("reader_sessions", isDirectory: true)
            .appendingPathComponent(String(sessionToken), isDirectory: true)

        memoryCovers.countLimit = 450
        memoryCovers.totalCostLimit = 120 * 1024 * 1024 // 120 MB

        memoryPages.countLimit = 24
        memoryPages.totalCostLimit = 260 * 1024 * 1024 // 260 MB

        memoryThumbs.countLimit = 180
        memoryThumbs.totalCostLimit = 80 * 1024 * 1024 // 80 MB

        try? fileManager.createDirectory(at: rootCacheDir, withIntermediateDirectories: true)
        cleanStaleReaderSessions()
    }

    private func serverHash(_ serverUrl: String) -> String {
        let digest = SHA256.hash(data: Data(serverUrl.lowercased().utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Background ImageIO Pre-Decoding

    /// Force-decodes compressed image bytes into an eagerly cached CGImage on a background thread.
    /// Avoids lazy main-thread decompression frame drops when SwiftUI first renders the image.
    static func decodeImage(from data: Data, maxPixelSize: CGFloat? = nil) -> NSImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return NSImage(data: data)
        }

        let cgImage: CGImage?
        if let maxPixelSize, maxPixelSize > 0 {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize)
            ]
            cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
        } else {
            let decodeOptions: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true
            ]
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary)
        }

        guard let cgImage else {
            return NSImage(data: data)
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private static func estimatedCost(of image: NSImage) -> Int {
        let w = max(Int(image.size.width), 1)
        let h = max(Int(image.size.height), 1)
        return w * h * 4
    }

    // MARK: - Covers

    private func coversDir(for serverUrl: String) -> URL {
        rootCacheDir
            .appendingPathComponent("covers", isDirectory: true)
            .appendingPathComponent(serverHash(serverUrl), isDirectory: true)
    }

    private func coverFileURL(serverUrl: String, archiveId: String) -> URL {
        coversDir(for: serverUrl).appendingPathComponent("\(archiveId).img")
    }

    /// Fast O(1) memory-only lookup safe to call synchronously on MainActor.
    func cachedCoverInMemory(serverUrl: String, archiveId: String) -> NSImage? {
        let key = "\(serverUrl)|\(archiveId)" as NSString
        return memoryCovers.object(forKey: key)
    }

    func loadCoverAsync(serverUrl: String, archiveId: String) async -> NSImage? {
        let key = "\(serverUrl)|\(archiveId)" as NSString
        if let cached = memoryCovers.object(forKey: key) {
            return cached
        }
        let url = coverFileURL(serverUrl: serverUrl, archiveId: archiveId)
        return await Task.detached(priority: .userInitiated) { [weak self] in
            guard let data = try? Data(contentsOf: url),
                  let image = Self.decodeImage(from: data, maxPixelSize: 640) else {
                return nil
            }
            self?.memoryCovers.setObject(image, forKey: key, cost: Self.estimatedCost(of: image))
            return image
        }.value
    }

    func saveCoverAsync(_ data: Data, serverUrl: String, archiveId: String) async -> NSImage? {
        let dir = coversDir(for: serverUrl)
        let url = coverFileURL(serverUrl: serverUrl, archiveId: archiveId)
        let key = "\(serverUrl)|\(archiveId)" as NSString
        return await Task.detached(priority: .userInitiated) { [weak self] in
            guard let image = Self.decodeImage(from: data, maxPixelSize: 640) else {
                return nil
            }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            self?.memoryCovers.setObject(image, forKey: key, cost: Self.estimatedCost(of: image))
            return image
        }.value
    }

    func loadCover(serverUrl: String, archiveId: String) -> NSImage? {
        let key = "\(serverUrl)|\(archiveId)" as NSString
        if let cached = memoryCovers.object(forKey: key) {
            return cached
        }
        let url = coverFileURL(serverUrl: serverUrl, archiveId: archiveId)
        guard let data = try? Data(contentsOf: url),
              let image = Self.decodeImage(from: data, maxPixelSize: 640) else {
            return nil
        }
        memoryCovers.setObject(image, forKey: key, cost: Self.estimatedCost(of: image))
        return image
    }

    func saveCover(_ data: Data, serverUrl: String, archiveId: String) -> NSImage? {
        guard let image = Self.decodeImage(from: data, maxPixelSize: 640) else { return nil }
        let dir = coversDir(for: serverUrl)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = coverFileURL(serverUrl: serverUrl, archiveId: archiveId)
        try? data.write(to: url, options: .atomic)
        let key = "\(serverUrl)|\(archiveId)" as NSString
        memoryCovers.setObject(image, forKey: key, cost: Self.estimatedCost(of: image))
        return image
    }

    func removeCover(serverUrl: String, archiveId: String) {
        let key = "\(serverUrl)|\(archiveId)" as NSString
        memoryCovers.removeObject(forKey: key)
        let url = coverFileURL(serverUrl: serverUrl, archiveId: archiveId)
        try? fileManager.removeItem(at: url)
    }

    // MARK: - Reader Session Page Cache

    private func readerArchiveDir(archiveId: String) -> URL {
        readerSessionDir.appendingPathComponent(archiveId, isDirectory: true)
    }

    func cachedReaderPageInMemory(archiveId: String, pageNumber: Int) -> NSImage? {
        let key = "\(archiveId)#\(pageNumber)" as NSString
        return memoryPages.object(forKey: key)
    }

    func storeReaderPageInMemory(_ image: NSImage, archiveId: String, pageNumber: Int) {
        let key = "\(archiveId)#\(pageNumber)" as NSString
        memoryPages.setObject(image, forKey: key, cost: Self.estimatedCost(of: image))
    }

    func loadReaderPageAsync(archiveId: String, pageNumber: Int) async -> NSImage? {
        let key = "\(archiveId)#\(pageNumber)" as NSString
        if let cached = memoryPages.object(forKey: key) {
            return cached
        }
        let file = readerArchiveDir(archiveId: archiveId).appendingPathComponent("p\(pageNumber).img")
        return await Task.detached(priority: .userInitiated) { [weak self] in
            guard let data = try? Data(contentsOf: file),
                  let image = Self.decodeImage(from: data, maxPixelSize: 3200) else {
                return nil
            }
            self?.memoryPages.setObject(image, forKey: key, cost: Self.estimatedCost(of: image))
            return image
        }.value
    }

    func saveReaderPageAsync(_ data: Data, archiveId: String, pageNumber: Int) async -> NSImage? {
        let dir = readerArchiveDir(archiveId: archiveId)
        let file = dir.appendingPathComponent("p\(pageNumber).img")
        let key = "\(archiveId)#\(pageNumber)" as NSString
        return await Task.detached(priority: .userInitiated) { [weak self] in
            guard let image = Self.decodeImage(from: data, maxPixelSize: 3200) else {
                return nil
            }
            self?.memoryPages.setObject(image, forKey: key, cost: Self.estimatedCost(of: image))
            Task.detached(priority: .utility) {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
            }
            return image
        }.value
    }

    // MARK: - Reader Sidebar Thumbnails (Memory-Cached & Pre-Decoded)

    func cachedReaderThumbInMemory(archiveId: String, pageNumber: Int) -> NSImage? {
        let key = "thumb|\(archiveId)#\(pageNumber)" as NSString
        return memoryThumbs.object(forKey: key)
    }

    func decodeAndCacheReaderThumbAsync(_ data: Data, archiveId: String, pageNumber: Int) async -> NSImage? {
        let key = "thumb|\(archiveId)#\(pageNumber)" as NSString
        return await Task.detached(priority: .utility) { [weak self] in
            guard let image = Self.decodeImage(from: data, maxPixelSize: 560) else {
                return nil
            }
            self?.memoryThumbs.setObject(image, forKey: key, cost: Self.estimatedCost(of: image))
            return image
        }.value
    }

    func clearReaderArchive(_ archiveId: String) {
        memoryPages.removeAllObjects()
        memoryThumbs.removeAllObjects()
        let dir = readerArchiveDir(archiveId: archiveId)
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    func clearAllReaderCaches() {
        memoryPages.removeAllObjects()
        memoryThumbs.removeAllObjects()
        let sessionsRoot = rootCacheDir.appendingPathComponent("reader_sessions", isDirectory: true)
        let currentSession = readerSessionDir
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: sessionsRoot)
            try? FileManager.default.createDirectory(at: currentSession, withIntermediateDirectories: true)
        }
    }

    private func cleanStaleReaderSessions() {
        let sessionsRoot = rootCacheDir.appendingPathComponent("reader_sessions", isDirectory: true)
        let currentSession = readerSessionDir
        Task.detached(priority: .utility) {
            if let items = try? FileManager.default.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: nil) {
                for item in items where item != currentSession {
                    try? FileManager.default.removeItem(at: item)
                }
            }
            try? FileManager.default.createDirectory(at: currentSession, withIntermediateDirectories: true)
        }
    }

    func clearCoverCaches() {
        memoryCovers.removeAllObjects()
        let coversRoot = rootCacheDir.appendingPathComponent("covers", isDirectory: true)
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: coversRoot)
        }
    }

    // MARK: - Library Index Cache

    private func indexFileURL(for serverUrl: String) -> URL {
        rootCacheDir
            .appendingPathComponent("index", isDirectory: true)
            .appendingPathComponent("\(serverHash(serverUrl)).json")
    }

    func saveLibraryIndex(serverUrl: String, archives: [ArchiveItem], categories: [CategoryItem]) {
        let url = indexFileURL(for: serverUrl)
        let snapshot = CachedLibraryIndex(savedAt: Date(), archives: archives, categories: categories)
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func loadLibraryIndex(serverUrl: String) -> CachedLibraryIndex? {
        let url = indexFileURL(for: serverUrl)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CachedLibraryIndex.self, from: data)
    }

    // MARK: - Size Reporting

    func coverCacheBytes() -> Int64 {
        directorySize(at: rootCacheDir.appendingPathComponent("covers", isDirectory: true))
    }

    func readerCacheBytes() -> Int64 {
        directorySize(at: rootCacheDir.appendingPathComponent("reader_sessions", isDirectory: true))
    }

    func directorySize(at url: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}

/// Coordinates reader page downloads with in-flight deduplication, live progress sharing,
/// foreground priority, and true parallel preloading.
actor ReaderPageLoader {
    static let shared = ReaderPageLoader()

    private final class InFlightJob {
        let archiveId: String
        let pageNumber: Int
        var isForeground: Bool
        var latestProgress: Double?
        var listeners: [UUID: @Sendable (Double?) -> Void] = [:]
        var task: Task<NSImage?, Error>?

        init(archiveId: String, pageNumber: Int, isForeground: Bool) {
            self.archiveId = archiveId
            self.pageNumber = pageNumber
            self.isForeground = isForeground
        }
    }

    private var inFlight: [String: InFlightJob] = [:]

    private func pageKey(archiveId: String, pageNumber: Int) -> String {
        "\(archiveId)#\(pageNumber)"
    }

    /// Loads a page, reusing any in-flight download (including preloads) and forwarding live progress.
    func loadPage(
        page: ReaderPage,
        archiveId: String,
        serverUrl: String,
        apiKey: String,
        isForeground: Bool,
        onProgress: (@Sendable (Double?) -> Void)? = nil
    ) async throws -> NSImage? {
        if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: archiveId, pageNumber: page.pageNumber) {
            return mem
        }

        let key = pageKey(archiveId: archiveId, pageNumber: page.pageNumber)
        let listenerId = UUID()
        let job: InFlightJob

        if let existing = inFlight[key], existing.task != nil {
            job = existing
            if isForeground {
                job.isForeground = true
            }
            if let onProgress {
                job.listeners[listenerId] = onProgress
                if let latest = job.latestProgress {
                    onProgress(latest)
                }
            }
        } else {
            let created = InFlightJob(archiveId: archiveId, pageNumber: page.pageNumber, isForeground: isForeground)
            if let onProgress {
                created.listeners[listenerId] = onProgress
            }
            inFlight[key] = created
            job = created

            let priority: TaskPriority = isForeground ? .userInitiated : .utility
            created.task = Task.detached(priority: priority) { [weak self] in
                defer {
                    Task { await self?.finishJob(key: key, job: created) }
                }

                if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: archiveId, pageNumber: page.pageNumber) {
                    return mem
                }
                if let disk = await ImageDiskCache.shared.loadReaderPageAsync(archiveId: archiveId, pageNumber: page.pageNumber) {
                    return disk
                }

                let fetchBlock: @Sendable () async throws -> NSImage? = {
                    try Task.checkCancellation()
                    let client = try LanraragiApiClient(serverUrl: serverUrl, apiKey: apiKey)
                    guard let data = try await client.fetchArchivePage(page: page, archiveId: archiveId, onProgress: { fraction in
                        Task { await self?.broadcastProgress(key: key, job: created, fraction: fraction) }
                    }) else {
                        return nil
                    }
                    try Task.checkCancellation()
                    await self?.broadcastProgress(key: key, job: created, fraction: 1.0)
                    return await ImageDiskCache.shared.saveReaderPageAsync(data, archiveId: archiveId, pageNumber: page.pageNumber)
                }

                if isForeground {
                    return try await fetchBlock()
                } else {
                    return try await RequestConcurrencyLimiter.pagePreload.withPermit {
                        try await fetchBlock()
                    }
                }
            }
        }

        guard let task = job.task else { return nil }
        defer {
            if onProgress != nil {
                removeListener(key: key, job: job, listenerId: listenerId)
            }
        }
        return try await task.value
    }

    /// Preloads upcoming pages in parallel while preserving any still-relevant in-flight jobs.
    func preloadPages(
        _ pages: [ReaderPage],
        archiveId: String,
        serverUrl: String,
        apiKey: String,
        keepPageNumbers: Set<Int>
    ) async {
        pruneBackgroundJobs(archiveId: archiveId, keepPageNumbers: keepPageNumbers)
        guard !pages.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            for page in pages {
                if ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: archiveId, pageNumber: page.pageNumber) != nil {
                    continue
                }
                group.addTask {
                    _ = try? await self.loadPage(
                        page: page,
                        archiveId: archiveId,
                        serverUrl: serverUrl,
                        apiKey: apiKey,
                        isForeground: false,
                        onProgress: nil
                    )
                }
            }
        }
    }

    func cancelAll(for archiveId: String) {
        let keysToCancel = inFlight.compactMap { (key, job) in
            job.archiveId == archiveId ? key : nil
        }
        for key in keysToCancel {
            if let job = inFlight.removeValue(forKey: key) {
                job.listeners.removeAll()
                job.task?.cancel()
            }
        }
    }

    private func pruneBackgroundJobs(archiveId: String, keepPageNumbers: Set<Int>) {
        let keysToCancel = inFlight.compactMap { (key, job) -> String? in
            guard job.archiveId == archiveId, !job.isForeground else { return nil }
            return keepPageNumbers.contains(job.pageNumber) ? nil : key
        }
        for key in keysToCancel {
            if let job = inFlight.removeValue(forKey: key) {
                job.listeners.removeAll()
                job.task?.cancel()
            }
        }
    }

    private func broadcastProgress(key: String, job: InFlightJob, fraction: Double?) {
        guard inFlight[key] === job else { return }
        if let fraction {
            job.latestProgress = fraction
        }
        for listener in job.listeners.values {
            listener(fraction)
        }
    }

    private func removeListener(key: String, job: InFlightJob, listenerId: UUID) {
        guard inFlight[key] === job else { return }
        job.listeners.removeValue(forKey: listenerId)
    }

    private func finishJob(key: String, job: InFlightJob) {
        if inFlight[key] === job {
            inFlight.removeValue(forKey: key)
        }
    }
}
