import Foundation
import SwiftUI

enum SidebarSection: Hashable, Identifiable {
    case library
    case tankoubons
    case category(String)
    case history
    case random
    case downloaded
    case downloads
    case settings
    case logs

    var id: String {
        switch self {
        case .library: return "library"
        case .tankoubons: return "tankoubons"
        case .category(let id): return "category:\(id)"
        case .history: return "history"
        case .random: return "random"
        case .downloaded: return "downloaded"
        case .downloads: return "downloads"
        case .settings: return "settings"
        case .logs: return "logs"
        }
    }
}

struct ReaderSession: Identifiable, Equatable {
    let id = UUID()
    let archive: ArchiveItem
    let fromStart: Bool
    let isOffline: Bool
    let serverUrl: String
    let apiKey: String
    /// Optional Tankoubon volume list for continuous next/previous volume reading.
    let tankoubonName: String?
    let tankoubonVolumes: [ArchiveItem]
    let tankoubonIndex: Int?
}

struct ArchiveInfoSession: Identifiable {
    let id = UUID()
    let archive: ArchiveItem
    let isOffline: Bool
    let serverUrl: String
}

@MainActor
final class AppState: ObservableObject {
    // MARK: - Navigation & Overlays
    @Published var selectedSection: SidebarSection = .library
    @Published var selectedTankoubonId: String? = nil
    @Published var activeReader: ReaderSession?
    @Published var activeInfo: ArchiveInfoSession?
    private var tankoubonReturnSection: SidebarSection? = nil

    // MARK: - Server Profiles
    @Published var serverProfiles: [ServerProfile] = []
    @Published var activeServerId: String?
    @Published var serverInfo: ServerInfo?
    @Published var serverPageSize: Int = 100

    // MARK: - Library, Categories & Bookmarks
    @Published var archives: [ArchiveItem] = []
    /// Unfiltered full-library snapshot used to back Reading History without being overwritten by category/search views.
    @Published private(set) var fullLibraryArchives: [ArchiveItem] = []
    @Published var categories: [CategoryItem] = []
    @Published var bookmarkCategoryId: String = ""
    @Published var totalCount: Int = 0
    @Published var searchText: String = ""
    @Published var isLibraryLoading: Bool = false
    @Published var isLibraryRefreshing: Bool = false
    @Published var isLoadingMore: Bool = false
    @Published var libraryError: String?
    @Published var libraryNotice: String?

    // MARK: - Tankoubons
    @Published var tankoubons: [TankoubonItem] = []
    @Published var isTankoubonsLoading: Bool = false
    @Published var tankoubonsError: String?

    // MARK: - Random State
    @Published var randomArchives: [ArchiveItem] = []
    @Published var randomCount: Int = 12
    @Published var randomCategoryId: String = ""
    @Published var isRandomLoading: Bool = false
    @Published var randomError: String?

    // MARK: - Settings
    @Published var librarySettings: LibrarySettings {
        didSet { SettingsStore.shared.saveLibrarySettings(librarySettings) }
    }
    @Published var readerSettings: ReaderSettings {
        didSet { SettingsStore.shared.saveReaderSettings(readerSettings) }
    }

    private var libraryRequestToken: Int = 0
    /// The categoryId currently loaded into `archives` ("" = full library, nil = not yet loaded).
    private var loadedCategoryId: String? = nil
    private var searchDebounceTask: Task<Void, Never>?

    var activeProfile: ServerProfile? {
        guard let activeServerId else { return serverProfiles.first }
        return serverProfiles.first { $0.id == activeServerId } ?? serverProfiles.first
    }

    var activeCategoryId: String {
        if case .category(let id) = selectedSection {
            return id
        }
        return ""
    }

    var activeCategoryName: String {
        guard !activeCategoryId.isEmpty else { return "全部档案" }
        return categories.first { $0.id == activeCategoryId }?.name ?? "分类"
    }

    var staticCategories: [CategoryItem] {
        categories.filter { !$0.isDynamic }
    }

    var bookmarkCategory: CategoryItem? {
        guard !bookmarkCategoryId.isEmpty else { return nil }
        return categories.first { $0.id == bookmarkCategoryId }
    }

    var visibleArchives: [ArchiveItem] {
        if librarySettings.hideCompleted {
            return archives.filter { $0.readingState != 2 }
        }
        return archives
    }

    var historyArchives: [ArchiveItem] {
        let source = fullLibraryArchives.isEmpty ? archives : fullLibraryArchives
        return source
            .filter { $0.lastReadTime > 0 || $0.progress > 0 }
            .sorted { lhs, rhs in
                if lhs.lastReadTime != rhs.lastReadTime {
                    return lhs.lastReadTime > rhs.lastReadTime
                }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
    }

    init() {
        self.librarySettings = SettingsStore.shared.loadLibrarySettings()
        self.readerSettings = SettingsStore.shared.loadReaderSettings()
        self.serverProfiles = SettingsStore.shared.loadServerProfiles()
        self.activeServerId = SettingsStore.shared.activeServerId ?? serverProfiles.first?.id

        if let profile = activeProfile {
            restoreCachedLibrary(for: profile.serverUrl)
            Task { await refreshLibrary(silent: true) }
        } else {
            selectedSection = .settings
        }
    }

    // MARK: - Server Management

    func makeApiClient() throws -> LanraragiApiClient {
        guard let profile = activeProfile, !profile.serverUrl.isEmpty else {
            throw LanraragiApiError.invalidServerUrl("请先在设置中配置 LANraragi 服务器")
        }
        return try LanraragiApiClient(serverUrl: profile.serverUrl, apiKey: profile.apiKey)
    }

    func testAndSaveProfile(_ profile: ServerProfile) async throws -> ServerInfo {
        let normalizedUrl = try LanraragiApiClient.normalizeServerUrl(profile.serverUrl)
        let client = try LanraragiApiClient(serverUrl: normalizedUrl, apiKey: profile.apiKey)
        let info = try await client.fetchServerInfo()

        var saved = profile
        saved.serverUrl = normalizedUrl
        if saved.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saved.name == profile.serverUrl {
            saved.name = info.name.isEmpty ? normalizedUrl : info.name
        }

        if let idx = serverProfiles.firstIndex(where: { $0.id == saved.id }) {
            serverProfiles[idx] = saved
        } else {
            serverProfiles.append(saved)
        }
        SettingsStore.shared.saveServerProfiles(serverProfiles)
        activeServerId = saved.id
        SettingsStore.shared.activeServerId = saved.id
        serverInfo = info
        if info.archivesPerPage > 0 {
            serverPageSize = info.archivesPerPage
        }

        selectedSection = .library
        await refreshLibrary(silent: false)
        return info
    }

    func selectServer(_ profileId: String) {
        guard serverProfiles.contains(where: { $0.id == profileId }) else { return }
        activeServerId = profileId
        SettingsStore.shared.activeServerId = profileId
        serverInfo = nil
        archives = []
        fullLibraryArchives = []
        loadedCategoryId = nil
        categories = []
        tankoubons = []
        bookmarkCategoryId = ""
        totalCount = 0
        if let profile = activeProfile {
            restoreCachedLibrary(for: profile.serverUrl)
            Task { await refreshLibrary(silent: false) }
        }
    }

    func deleteServer(_ profileId: String) {
        SettingsStore.shared.deleteServerProfile(id: profileId)
        serverProfiles = SettingsStore.shared.loadServerProfiles()
        activeServerId = SettingsStore.shared.activeServerId
        if activeProfile == nil {
            serverInfo = nil
            archives = []
            fullLibraryArchives = []
            loadedCategoryId = nil
            categories = []
            tankoubons = []
            bookmarkCategoryId = ""
            totalCount = 0
        } else if let profile = activeProfile {
            fullLibraryArchives = []
            loadedCategoryId = nil
            restoreCachedLibrary(for: profile.serverUrl)
            Task { await refreshLibrary(silent: true) }
        }
    }

    // MARK: - Library Loading & Pagination

    private func restoreCachedLibrary(for serverUrl: String) {
        guard let cached = ImageDiskCache.shared.loadLibraryIndex(serverUrl: serverUrl) else { return }
        archives = cached.archives
        fullLibraryArchives = cached.archives
        loadedCategoryId = ""
        categories = cached.categories
        totalCount = cached.archives.count
    }

    func selectSection(_ section: SidebarSection) {
        selectedSection = section
        tankoubonReturnSection = nil
        if section == .tankoubons {
            selectedTankoubonId = nil
        }
        switch section {
        case .library, .category:
            if loadedCategoryId != activeCategoryId {
                if section == .library && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !fullLibraryArchives.isEmpty {
                    archives = fullLibraryArchives
                    totalCount = max(totalCount, fullLibraryArchives.count)
                }
                Task { await refreshLibrary(silent: false) }
            }
        case .history:
            if fullLibraryArchives.isEmpty && activeProfile != nil {
                Task { await refreshHistorySource() }
            }
        case .tankoubons:
            if tankoubons.isEmpty && activeProfile != nil {
                Task { await loadTankoubons() }
            }
        case .random:
            if randomArchives.isEmpty && activeProfile != nil {
                Task { await loadRandomArchives() }
            }
        case .downloaded:
            DownloadManager.shared.reloadDownloaded()
        default:
            break
        }
    }

    private func refreshHistorySource() async {
        guard let profile = activeProfile else { return }
        do {
            let client = try LanraragiApiClient(serverUrl: profile.serverUrl, apiKey: profile.apiKey)
            let page = try await client.fetchArchiveIndexPage(
                start: 0,
                length: serverPageSize,
                sortBy: librarySettings.sortMode.serverKey,
                descending: !librarySettings.sortAscending,
                filter: "",
                categoryId: ""
            )
            fullLibraryArchives = page.archives
        } catch {
            AppLog.warn("history", "refresh history source failed: \(error.localizedDescription)")
        }
    }

    func scheduleSearch() {
        searchDebounceTask?.cancel()
        searchDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            await refreshLibrary(silent: true)
        }
    }

    func searchByTag(_ tag: String) {
        activeInfo = nil
        activeReader = nil
        selectedSection = .library
        searchText = tag
        Task { await refreshLibrary(silent: false) }
    }

    func refreshLibrary(silent: Bool = false) async {
        guard let profile = activeProfile else {
            libraryError = "请先在设置中配置 LANraragi 服务器"
            return
        }

        libraryRequestToken += 1
        let token = libraryRequestToken
        libraryNotice = nil
        if !silent {
            libraryError = nil
            isLibraryLoading = archives.isEmpty
        }
        isLibraryRefreshing = true

        defer {
            if token == libraryRequestToken {
                isLibraryLoading = false
                isLibraryRefreshing = false
            }
        }

        do {
            let client = try LanraragiApiClient(serverUrl: profile.serverUrl, apiKey: profile.apiKey)
            if serverInfo == nil, let info = try? await client.fetchServerInfo() {
                serverInfo = info
                if info.archivesPerPage > 0 {
                    serverPageSize = info.archivesPerPage
                }
            }

            let filter = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let categoryId = activeCategoryId

            async let pageTask = client.fetchArchiveIndexPage(
                start: 0,
                length: serverPageSize,
                sortBy: librarySettings.sortMode.serverKey,
                descending: !librarySettings.sortAscending,
                filter: filter,
                categoryId: categoryId
            )
            async let categoriesTask = try? client.fetchCategories()
            async let bookmarkTask = try? client.fetchBookmarkLink()
            async let tanksTask = try? client.fetchTankoubons()

            let firstPage = try await pageTask
            let loadedCategories = await categoriesTask
            let loadedBookmark = await bookmarkTask
            let loadedTanks = await tanksTask

            guard token == libraryRequestToken else { return }

            archives = firstPage.archives
            loadedCategoryId = categoryId
            totalCount = firstPage.total
            if let loadedCategories {
                categories = loadedCategories
            }
            if let loadedBookmark {
                bookmarkCategoryId = loadedBookmark
            }
            if let loadedTanks {
                tankoubons = loadedTanks
            }
            libraryError = nil

            if filter.isEmpty && categoryId.isEmpty {
                fullLibraryArchives = firstPage.archives
                ImageDiskCache.shared.saveLibraryIndex(
                    serverUrl: profile.serverUrl,
                    archives: firstPage.archives,
                    categories: categories
                )
            }
        } catch {
            guard token == libraryRequestToken else { return }
            AppLog.error("library", "refresh failed: \(error.localizedDescription)")
            if silent && !archives.isEmpty {
                libraryNotice = "无法连接服务器，当前显示本地缓存（\(error.localizedDescription)）"
            } else {
                libraryError = error.localizedDescription
            }
        }
    }

    func loadMoreIfNeeded(currentItem: ArchiveItem) async {
        guard !isLoadingMore,
              !isLibraryLoading,
              archives.count < totalCount,
              archives.suffix(8).contains(where: { $0.id == currentItem.id }),
              let profile = activeProfile else {
            return
        }

        let token = libraryRequestToken
        isLoadingMore = true
        defer { isLoadingMore = false }

        do {
            let client = try LanraragiApiClient(serverUrl: profile.serverUrl, apiKey: profile.apiKey)
            let filter = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let categoryId = activeCategoryId
            let page = try await client.fetchArchiveIndexPage(
                start: archives.count,
                length: serverPageSize,
                sortBy: librarySettings.sortMode.serverKey,
                descending: !librarySettings.sortAscending,
                filter: filter,
                categoryId: categoryId
            )
            guard token == libraryRequestToken else { return }
            if page.archives.isEmpty {
                totalCount = archives.count
                return
            }
            let existingIds = Set(archives.map(\.id))
            let fresh = page.archives.filter { !existingIds.contains($0.id) }
            archives.append(contentsOf: fresh)
            if filter.isEmpty && categoryId.isEmpty {
                let fullIds = Set(fullLibraryArchives.map(\.id))
                let freshFull = page.archives.filter { !fullIds.contains($0.id) }
                fullLibraryArchives.append(contentsOf: freshFull)
            }
            totalCount = max(page.total, archives.count)
        } catch {
            AppLog.warn("library", "load more failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Bookmarks & Categories CRUD

    func isBookmarked(_ archiveId: String) -> Bool {
        guard let cat = bookmarkCategory else { return false }
        return cat.archiveIds.contains(archiveId)
    }

    func isArchive(_ archiveId: String, inCategory categoryId: String) -> Bool {
        guard let cat = categories.first(where: { $0.id == categoryId }) else { return false }
        return cat.archiveIds.contains(archiveId)
    }

    func reloadCategoriesAndBookmark() async {
        guard let client = try? makeApiClient() else { return }
        if let loaded = try? await client.fetchCategories() {
            categories = loaded
        }
        if let bm = try? await client.fetchBookmarkLink() {
            bookmarkCategoryId = bm
        }
    }

    func toggleBookmark(archiveId: String) async throws {
        let client = try makeApiClient()
        var targetCatId = bookmarkCategoryId
        if targetCatId.isEmpty {
            // Auto-create a bookmark category and link it if none is configured yet
            let createdId = try await client.createCategory(name: "收藏夹", search: "", pinned: true)
            try await client.setBookmarkLink(categoryId: createdId)
            bookmarkCategoryId = createdId
            targetCatId = createdId
            await reloadCategoriesAndBookmark()
        }

        if isArchive(archiveId, inCategory: targetCatId) {
            try await client.removeArchiveFromCategory(categoryId: targetCatId, archiveId: archiveId)
        } else {
            try await client.addArchiveToCategory(categoryId: targetCatId, archiveId: archiveId)
        }
        await reloadCategoriesAndBookmark()
        if activeCategoryId == targetCatId {
            await refreshLibrary(silent: true)
        }
    }

    func toggleArchive(_ archiveId: String, inCategory categoryId: String) async throws {
        let client = try makeApiClient()
        if isArchive(archiveId, inCategory: categoryId) {
            try await client.removeArchiveFromCategory(categoryId: categoryId, archiveId: archiveId)
        } else {
            try await client.addArchiveToCategory(categoryId: categoryId, archiveId: archiveId)
        }
        await reloadCategoriesAndBookmark()
        if activeCategoryId == categoryId {
            await refreshLibrary(silent: true)
        }
    }

    func createCategory(name: String, search: String, pinned: Bool, setAsBookmark: Bool = false) async throws {
        let client = try makeApiClient()
        let newId = try await client.createCategory(name: name, search: search, pinned: pinned)
        if setAsBookmark && search.isEmpty && !newId.isEmpty {
            try await client.setBookmarkLink(categoryId: newId)
            bookmarkCategoryId = newId
        }
        await reloadCategoriesAndBookmark()
    }

    func updateCategory(id: String, name: String, search: String, pinned: Bool) async throws {
        let client = try makeApiClient()
        try await client.updateCategory(id: id, name: name, search: search, pinned: pinned)
        await reloadCategoriesAndBookmark()
    }

    func deleteCategory(id: String) async throws {
        let client = try makeApiClient()
        try await client.deleteCategory(id: id)
        if activeCategoryId == id {
            selectSection(.library)
        }
        if bookmarkCategoryId == id {
            bookmarkCategoryId = ""
        }
        await reloadCategoriesAndBookmark()
    }

    func setBookmarkCategory(_ categoryId: String?) async throws {
        let client = try makeApiClient()
        if let categoryId, !categoryId.isEmpty {
            try await client.setBookmarkLink(categoryId: categoryId)
            bookmarkCategoryId = categoryId
        } else {
            try await client.clearBookmarkLink()
            bookmarkCategoryId = ""
        }
        await reloadCategoriesAndBookmark()
    }

    // MARK: - Tankoubons

    func loadTankoubons() async {
        guard let client = try? makeApiClient() else {
            tankoubonsError = "请先配置服务器"
            return
        }
        isTankoubonsLoading = true
        tankoubonsError = nil
        defer { isTankoubonsLoading = false }

        do {
            tankoubons = try await client.fetchTankoubons()
        } catch {
            tankoubonsError = error.localizedDescription
        }
    }

    func createTankoubon(name: String) async throws -> String {
        let client = try makeApiClient()
        let newId = try await client.createTankoubon(name: name)
        await loadTankoubons()
        return newId
    }

    func updateTankoubon(id: String, name: String, summary: String, tags: String, archives: [String]? = nil) async throws {
        let client = try makeApiClient()
        try await client.updateTankoubon(id: id, name: name, summary: summary, tags: tags, archives: archives)
        await loadTankoubons()
    }

    func deleteTankoubon(id: String) async throws {
        let client = try makeApiClient()
        try await client.deleteTankoubon(id: id)
        await loadTankoubons()
    }

    func addArchiveToTankoubon(tankoubonId: String, archiveId: String) async throws {
        let client = try makeApiClient()
        try await client.addArchiveToTankoubon(tankoubonId: tankoubonId, archiveId: archiveId)
        await loadTankoubons()
    }

    func removeArchiveFromTankoubon(tankoubonId: String, archiveId: String) async throws {
        let client = try makeApiClient()
        try await client.removeArchiveFromTankoubon(tankoubonId: tankoubonId, archiveId: archiveId)
        await loadTankoubons()
    }

    // MARK: - Random Archives

    func loadRandomArchives() async {
        guard let profile = activeProfile else {
            randomError = "请先配置服务器"
            return
        }
        isRandomLoading = true
        randomError = nil
        defer { isRandomLoading = false }

        do {
            let client = try LanraragiApiClient(serverUrl: profile.serverUrl, apiKey: profile.apiKey)
            randomArchives = try await client.fetchRandomArchives(
                count: randomCount,
                categoryId: randomCategoryId,
                filter: ""
            )
        } catch {
            randomError = error.localizedDescription
        }
    }

    // MARK: - Reader & Progress

    func openTankoubonDetail(id: String) {
        if selectedSection != .tankoubons {
            tankoubonReturnSection = selectedSection
        }
        activeInfo = nil
        activeReader = nil
        selectedTankoubonId = id
        selectedSection = .tankoubons
    }

    func closeTankoubonDetail() {
        selectedTankoubonId = nil
        if let back = tankoubonReturnSection {
            tankoubonReturnSection = nil
            selectedSection = back
        }
    }

    func openReader(
        archive: ArchiveItem,
        fromStart: Bool = false,
        tankoubonName: String? = nil,
        tankoubonVolumes: [ArchiveItem] = [],
        tankoubonIndex: Int? = nil
    ) {
        if LanraragiApiClient.isTankoubonId(archive.id) {
            openTankoubonDetail(id: archive.id)
            return
        }
        guard let profile = activeProfile else { return }
        let latest = archives.first(where: { $0.id == archive.id })
            ?? fullLibraryArchives.first(where: { $0.id == archive.id })
            ?? archive
        activeReader = ReaderSession(
            archive: latest,
            fromStart: fromStart,
            isOffline: false,
            serverUrl: profile.serverUrl,
            apiKey: profile.apiKey,
            tankoubonName: tankoubonName,
            tankoubonVolumes: tankoubonVolumes,
            tankoubonIndex: tankoubonIndex
        )
    }

    func openOfflineReader(manifest: OfflineArchiveManifest, fromStart: Bool = false) {
        activeReader = ReaderSession(
            archive: manifest.archive,
            fromStart: fromStart,
            isOffline: true,
            serverUrl: manifest.serverUrl,
            apiKey: "",
            tankoubonName: nil,
            tankoubonVolumes: [],
            tankoubonIndex: nil
        )
    }

    func openArchiveInfo(_ archive: ArchiveItem, isOffline: Bool = false, serverUrl: String? = nil) {
        let resolvedServer = serverUrl ?? activeProfile?.serverUrl ?? ""
        activeInfo = ArchiveInfoSession(archive: archive, isOffline: isOffline, serverUrl: resolvedServer)
    }

    func recordProgress(archiveId: String, pageNumber: Int) {
        let now = Int(Date().timeIntervalSince1970)
        var updatedItem: ArchiveItem? = nil
        if let idx = archives.firstIndex(where: { $0.id == archiveId }) {
            let updated = archives[idx].withProgress(pageNumber, readAt: now)
            archives[idx] = updated
            updatedItem = updated
        }
        if let idx = randomArchives.firstIndex(where: { $0.id == archiveId }) {
            let updated = randomArchives[idx].withProgress(pageNumber, readAt: now)
            randomArchives[idx] = updated
            updatedItem = updatedItem ?? updated
        }
        if let idx = fullLibraryArchives.firstIndex(where: { $0.id == archiveId }) {
            fullLibraryArchives[idx] = fullLibraryArchives[idx].withProgress(pageNumber, readAt: now)
        } else if let updatedItem {
            fullLibraryArchives.append(updatedItem)
        }
    }

    func deleteArchiveOnServer(_ archiveId: String) async throws {
        guard let profile = activeProfile else { return }
        let client = try LanraragiApiClient(serverUrl: profile.serverUrl, apiKey: profile.apiKey)
        try await client.deleteArchive(archiveId: archiveId)
        archives.removeAll { $0.id == archiveId }
        fullLibraryArchives.removeAll { $0.id == archiveId }
        randomArchives.removeAll { $0.id == archiveId }
        totalCount = max(0, totalCount - 1)
        ImageDiskCache.shared.removeCover(serverUrl: profile.serverUrl, archiveId: archiveId)
        ImageDiskCache.shared.clearReaderArchive(archiveId)
        activeInfo = nil
        if activeReader?.archive.id == archiveId {
            activeReader = nil
        }
    }

    // MARK: - Batch Operations

    func batchSetBookmark(
        archiveIds: [String],
        bookmarked: Bool,
        onProgress: ((Int, Int) -> Void)? = nil
    ) async -> (succeeded: Int, failed: Int, lastError: String?) {
        guard !archiveIds.isEmpty else { return (0, 0, nil) }
        guard let client = try? makeApiClient() else {
            return (0, archiveIds.count, "请先配置服务器")
        }

        var targetCatId = bookmarkCategoryId
        if targetCatId.isEmpty {
            guard bookmarked else { return (0, 0, nil) }
            do {
                let createdId = try await client.createCategory(name: "收藏夹", search: "", pinned: true)
                try await client.setBookmarkLink(categoryId: createdId)
                bookmarkCategoryId = createdId
                targetCatId = createdId
            } catch {
                return (0, archiveIds.count, error.localizedDescription)
            }
        }

        var succeeded = 0
        var failed = 0
        var lastError: String? = nil

        for (idx, archiveId) in archiveIds.enumerated() {
            onProgress?(idx + 1, archiveIds.count)
            do {
                if bookmarked {
                    try await client.addArchiveToCategory(categoryId: targetCatId, archiveId: archiveId)
                } else {
                    try await client.removeArchiveFromCategory(categoryId: targetCatId, archiveId: archiveId)
                }
                succeeded += 1
            } catch {
                failed += 1
                lastError = error.localizedDescription
            }
        }

        await reloadCategoriesAndBookmark()
        if activeCategoryId == targetCatId {
            await refreshLibrary(silent: true)
        }
        return (succeeded, failed, lastError)
    }

    func batchModifyCategory(
        archiveIds: [String],
        categoryId: String,
        add: Bool,
        onProgress: ((Int, Int) -> Void)? = nil
    ) async -> (succeeded: Int, failed: Int, lastError: String?) {
        guard !archiveIds.isEmpty else { return (0, 0, nil) }
        guard let client = try? makeApiClient() else {
            return (0, archiveIds.count, "请先配置服务器")
        }

        var succeeded = 0
        var failed = 0
        var lastError: String? = nil

        for (idx, archiveId) in archiveIds.enumerated() {
            onProgress?(idx + 1, archiveIds.count)
            do {
                if add {
                    try await client.addArchiveToCategory(categoryId: categoryId, archiveId: archiveId)
                } else {
                    try await client.removeArchiveFromCategory(categoryId: categoryId, archiveId: archiveId)
                }
                succeeded += 1
            } catch {
                failed += 1
                lastError = error.localizedDescription
            }
        }

        await reloadCategoriesAndBookmark()
        if activeCategoryId == categoryId {
            await refreshLibrary(silent: true)
        }
        return (succeeded, failed, lastError)
    }

    func batchAddToTankoubon(
        archiveIds: [String],
        tankoubonId: String,
        onProgress: ((Int, Int) -> Void)? = nil
    ) async -> (succeeded: Int, failed: Int, skippedTanks: Int, lastError: String?) {
        let validIds = archiveIds.filter { !LanraragiApiClient.isTankoubonId($0) }
        let skippedTanks = archiveIds.count - validIds.count
        guard !validIds.isEmpty else {
            return (0, 0, skippedTanks, skippedTanks > 0 ? "合集不能再加入到合集中" : nil)
        }
        guard let client = try? makeApiClient() else {
            return (0, validIds.count, skippedTanks, "请先配置服务器")
        }

        var succeeded = 0
        var failed = 0
        var lastError: String? = nil

        for (idx, archiveId) in validIds.enumerated() {
            onProgress?(idx + 1, validIds.count)
            do {
                try await client.addArchiveToTankoubon(tankoubonId: tankoubonId, archiveId: archiveId)
                succeeded += 1
            } catch {
                failed += 1
                lastError = error.localizedDescription
            }
        }

        await loadTankoubons()
        await refreshLibrary(silent: true)
        return (succeeded, failed, skippedTanks, lastError)
    }

    func batchCreateTankoubonAndAdd(
        name: String,
        archiveIds: [String],
        onProgress: ((Int, Int) -> Void)? = nil
    ) async throws -> (succeeded: Int, failed: Int, skippedTanks: Int, lastError: String?) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LanraragiApiError.invalidResponse("请输入合集名称")
        }
        let validIds = archiveIds.filter { !LanraragiApiClient.isTankoubonId($0) }
        guard !validIds.isEmpty else {
            throw LanraragiApiError.invalidResponse("合集不能再加入到新合集中，请先选择普通档案")
        }
        let newTankId = try await createTankoubon(name: trimmed)
        return await batchAddToTankoubon(archiveIds: archiveIds, tankoubonId: newTankId, onProgress: onProgress)
    }

    func batchDeleteArchives(
        archiveIds: [String],
        onProgress: ((Int, Int) -> Void)? = nil
    ) async -> (succeeded: Int, failed: Int, lastError: String?) {
        guard !archiveIds.isEmpty, let profile = activeProfile else { return (0, 0, nil) }
        guard let client = try? LanraragiApiClient(serverUrl: profile.serverUrl, apiKey: profile.apiKey) else {
            return (0, archiveIds.count, "请先配置服务器")
        }

        var deletedIds = Set<String>()
        var failed = 0
        var lastError: String? = nil

        for (idx, archiveId) in archiveIds.enumerated() {
            onProgress?(idx + 1, archiveIds.count)
            do {
                try await client.deleteArchive(archiveId: archiveId)
                deletedIds.insert(archiveId)
                ImageDiskCache.shared.removeCover(serverUrl: profile.serverUrl, archiveId: archiveId)
                ImageDiskCache.shared.clearReaderArchive(archiveId)
            } catch {
                failed += 1
                lastError = error.localizedDescription
            }
        }

        if !deletedIds.isEmpty {
            archives.removeAll { deletedIds.contains($0.id) }
            fullLibraryArchives.removeAll { deletedIds.contains($0.id) }
            randomArchives.removeAll { deletedIds.contains($0.id) }
            totalCount = max(0, totalCount - deletedIds.count)
            if let infoId = activeInfo?.archive.id, deletedIds.contains(infoId) {
                activeInfo = nil
            }
            if let readerId = activeReader?.archive.id, deletedIds.contains(readerId) {
                activeReader = nil
            }
            await reloadCategoriesAndBookmark()
            await loadTankoubons()
        }

        return (deletedIds.count, failed, lastError)
    }
}
