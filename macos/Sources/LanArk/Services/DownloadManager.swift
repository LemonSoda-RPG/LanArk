import Foundation

enum DownloadTaskStatus: String, Sendable {
    case queued = "排队中"
    case downloading = "下载中"
    case completed = "已完成"
    case failed = "失败"
}

struct DownloadTaskItem: Identifiable, Sendable {
    let id: String
    let archive: ArchiveItem
    let serverUrl: String
    let apiKey: String
    var totalPages: Int
    var completedPages: Int
    var status: DownloadTaskStatus
    var errorMessage: String
    var updatedAt: Date

    var progressRatio: Double {
        guard totalPages > 0 else { return 0 }
        return min(Double(completedPages) / Double(totalPages), 1.0)
    }
}

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var tasks: [DownloadTaskItem] = []
    @Published private(set) var downloadedArchives: [OfflineArchiveManifest] = []

    private var runningHandles: [String: Task<Void, Never>] = [:]

    private init() {
        reloadDownloaded()
    }

    func reloadDownloaded() {
        downloadedArchives = OfflineArchiveStore.shared.listDownloaded()
    }

    func task(for archiveId: String) -> DownloadTaskItem? {
        tasks.first { $0.id == archiveId }
    }

    func isDownloaded(_ archiveId: String) -> Bool {
        OfflineArchiveStore.shared.isDownloaded(archiveId)
    }

    func startDownload(archive: ArchiveItem, serverUrl: String, apiKey: String) {
        if let existing = tasks.first(where: { $0.id == archive.id }),
           existing.status == .queued || existing.status == .downloading {
            return
        }

        let item = DownloadTaskItem(
            id: archive.id,
            archive: archive,
            serverUrl: serverUrl,
            apiKey: apiKey,
            totalPages: archive.pageCount,
            completedPages: 0,
            status: .queued,
            errorMessage: "",
            updatedAt: Date()
        )
        if let idx = tasks.firstIndex(where: { $0.id == archive.id }) {
            tasks[idx] = item
        } else {
            tasks.insert(item, at: 0)
        }

        AppLog.info("download", "start \(archive.id) \"\(archive.title)\"")

        let handle = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runDownload(archive: archive, serverUrl: serverUrl, apiKey: apiKey)
        }
        runningHandles[archive.id] = handle
    }

    func retryDownload(_ archiveId: String) {
        guard let item = tasks.first(where: { $0.id == archiveId }) else { return }
        startDownload(archive: item.archive, serverUrl: item.serverUrl, apiKey: item.apiKey)
    }

    func cancelAndRemove(_ archiveId: String) {
        runningHandles[archiveId]?.cancel()
        runningHandles.removeValue(forKey: archiveId)
        tasks.removeAll { $0.id == archiveId }
    }

    func deleteDownloaded(_ archiveId: String) {
        cancelAndRemove(archiveId)
        OfflineArchiveStore.shared.deleteOfflineArchive(archiveId)
        reloadDownloaded()
    }

    private func runDownload(archive: ArchiveItem, serverUrl: String, apiKey: String) async {
        updateTask(archive.id) {
            $0.status = .downloading
            $0.errorMessage = ""
            $0.updatedAt = Date()
        }

        do {
            let client = try LanraragiApiClient(serverUrl: serverUrl, apiKey: apiKey)

            // Cache cover opportunistically
            if ImageDiskCache.shared.loadCover(serverUrl: serverUrl, archiveId: archive.id) == nil,
               let coverData = try? await client.fetchArchiveThumbnail(archiveId: archive.id) {
                _ = ImageDiskCache.shared.saveCover(coverData, serverUrl: serverUrl, archiveId: archive.id)
            }

            let pages = try await client.fetchArchivePagesWaitingIfNeeded(archiveId: archive.id)
            guard !pages.isEmpty else {
                throw LanraragiApiError.invalidResponse("离线档案页面列表为空")
            }

            updateTask(archive.id) {
                $0.totalPages = pages.count
            }

            let store = OfflineArchiveStore.shared
            for (index, page) in pages.enumerated() {
                try Task.checkCancellation()
                if !store.hasPage(archive.id, pageNumber: page.pageNumber) {
                    guard let data = try await client.fetchArchivePage(page: page, archiveId: archive.id) else {
                        throw LanraragiApiError.invalidResponse("下载第 \(page.pageNumber) 页失败")
                    }
                    try Task.checkCancellation()
                    try store.savePage(data, archiveId: archive.id, pageNumber: page.pageNumber)
                }
                updateTask(archive.id) {
                    $0.completedPages = index + 1
                    $0.updatedAt = Date()
                }
            }

            try Task.checkCancellation()
            try store.saveManifest(archive: archive, serverUrl: serverUrl, pages: pages)
            updateTask(archive.id) {
                $0.completedPages = pages.count
                $0.status = .completed
                $0.errorMessage = ""
                $0.updatedAt = Date()
            }
            AppLog.info("download", "completed \(archive.id): \(pages.count) pages")
            reloadDownloaded()
        } catch is CancellationError {
            AppLog.info("download", "cancelled \(archive.id)")
        } catch {
            AppLog.error("download", "failed \(archive.id): \(error.localizedDescription)")
            updateTask(archive.id) {
                $0.status = .failed
                $0.errorMessage = error.localizedDescription
                $0.updatedAt = Date()
            }
        }
        runningHandles.removeValue(forKey: archive.id)
    }

    private func updateTask(_ id: String, mutate: (inout DownloadTaskItem) -> Void) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        mutate(&tasks[idx])
    }
}
