import AppKit
import Foundation

struct OfflineArchiveManifest: Codable, Identifiable, Hashable, Sendable {
    let archive: ArchiveItem
    let serverUrl: String
    let pages: [ReaderPage]
    let downloadedAt: Date

    var id: String { archive.id }
}

/// Persistent offline storage under Application Support, unaffected by cache clears.
final class OfflineArchiveStore: @unchecked Sendable {
    static let shared = OfflineArchiveStore()

    private let fileManager = FileManager.default
    private let offlineRoot: URL
    private let progressFile: URL

    private init() {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let appDir = appSupport.appendingPathComponent("LanArk", isDirectory: true)
        self.offlineRoot = appDir.appendingPathComponent("offline_archives", isDirectory: true)
        self.progressFile = appDir.appendingPathComponent("offline_progress.json")
        try? fileManager.createDirectory(at: offlineRoot, withIntermediateDirectories: true)
    }

    private func archiveDir(_ archiveId: String) -> URL {
        offlineRoot.appendingPathComponent(archiveId, isDirectory: true)
    }

    private func manifestURL(_ archiveId: String) -> URL {
        archiveDir(archiveId).appendingPathComponent("manifest.json")
    }

    private func pageURL(_ archiveId: String, pageNumber: Int) -> URL {
        archiveDir(archiveId).appendingPathComponent("page_\(pageNumber).img")
    }

    func isDownloaded(_ archiveId: String) -> Bool {
        fileManager.fileExists(atPath: manifestURL(archiveId).path)
    }

    func hasPage(_ archiveId: String, pageNumber: Int) -> Bool {
        fileManager.fileExists(atPath: pageURL(archiveId, pageNumber: pageNumber).path)
    }

    func savePage(_ data: Data, archiveId: String, pageNumber: Int) throws {
        let dir = archiveDir(archiveId)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: pageURL(archiveId, pageNumber: pageNumber), options: .atomic)
    }

    func loadPageImage(archiveId: String, pageNumber: Int) -> NSImage? {
        guard let data = try? Data(contentsOf: pageURL(archiveId, pageNumber: pageNumber)) else {
            return nil
        }
        return ImageDiskCache.decodeImage(from: data, maxPixelSize: 3200)
    }

    func loadPageImageAsync(archiveId: String, pageNumber: Int, maxPixelSize: CGFloat = 3200) async -> NSImage? {
        if maxPixelSize >= 3000,
           let cached = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: archiveId, pageNumber: pageNumber) {
            return cached
        }
        let url = pageURL(archiveId, pageNumber: pageNumber)
        return await Task.detached(priority: .userInitiated) { () -> NSImage? in
            guard let data = try? Data(contentsOf: url),
                  let image = ImageDiskCache.decodeImage(from: data, maxPixelSize: maxPixelSize) else {
                return nil
            }
            if maxPixelSize >= 3000 {
                ImageDiskCache.shared.storeReaderPageInMemory(image, archiveId: archiveId, pageNumber: pageNumber)
            }
            return image
        }.value
    }

    func saveManifest(archive: ArchiveItem, serverUrl: String, pages: [ReaderPage]) throws {
        let dir = archiveDir(archive.id)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest = OfflineArchiveManifest(
            archive: archive,
            serverUrl: serverUrl,
            pages: pages,
            downloadedAt: Date()
        )
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: manifestURL(archive.id), options: .atomic)
    }

    func loadManifest(_ archiveId: String) -> OfflineArchiveManifest? {
        guard let data = try? Data(contentsOf: manifestURL(archiveId)) else { return nil }
        return try? JSONDecoder().decode(OfflineArchiveManifest.self, from: data)
    }

    func listDownloaded() -> [OfflineArchiveManifest] {
        guard let dirs = try? fileManager.contentsOfDirectory(
            at: offlineRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let progressMap = loadOfflineProgressMap()
        var results: [OfflineArchiveManifest] = []
        for dir in dirs {
            let manifestPath = dir.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifestPath),
                  let manifest = try? JSONDecoder().decode(OfflineArchiveManifest.self, from: data) else {
                continue
            }
            if let localProgress = progressMap[manifest.archive.id], localProgress > manifest.archive.progress {
                let updatedArchive = manifest.archive.withProgress(localProgress)
                results.append(OfflineArchiveManifest(
                    archive: updatedArchive,
                    serverUrl: manifest.serverUrl,
                    pages: manifest.pages,
                    downloadedAt: manifest.downloadedAt
                ))
            } else {
                results.append(manifest)
            }
        }
        return results.sorted { $0.downloadedAt > $1.downloadedAt }
    }

    func deleteOfflineArchive(_ archiveId: String) {
        try? fileManager.removeItem(at: archiveDir(archiveId))
    }

    func totalOfflineBytes() -> Int64 {
        ImageDiskCache.shared.directorySize(at: offlineRoot)
    }

    // MARK: - Offline Reading Progress

    func saveOfflineProgress(archiveId: String, pageNumber: Int) {
        var map = loadOfflineProgressMap()
        map[archiveId] = pageNumber
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: progressFile, options: .atomic)
        }
    }

    func loadOfflineProgress(archiveId: String) -> Int? {
        loadOfflineProgressMap()[archiveId]
    }

    private func loadOfflineProgressMap() -> [String: Int] {
        guard let data = try? Data(contentsOf: progressFile),
              let map = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return [:]
        }
        return map
    }
}
