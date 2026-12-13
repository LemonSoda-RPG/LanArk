import Foundation

// MARK: - Server Models

struct ServerInfo: Codable, Sendable, Equatable {
    let archivesPerPage: Int
    let debugMode: Bool
    let hasPassword: Bool
    let motd: String
    let name: String
    let nofunMode: Bool
    let serverTracksProgress: Bool
    let version: String
    let versionName: String

    enum CodingKeys: String, CodingKey {
        case archivesPerPage = "archives_per_page"
        case debugMode = "debug_mode"
        case hasPassword = "has_password"
        case motd
        case name
        case nofunMode = "nofun_mode"
        case serverTracksProgress = "server_tracks_progress"
        case version
        case versionName = "version_name"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        archivesPerPage = (try? c.decode(Int.self, forKey: .archivesPerPage)) ?? 100
        debugMode = FlexibleBool.decode(from: c, forKey: .debugMode)
        hasPassword = FlexibleBool.decode(from: c, forKey: .hasPassword)
        motd = (try? c.decode(String.self, forKey: .motd)) ?? ""
        name = try c.decode(String.self, forKey: .name)
        nofunMode = FlexibleBool.decode(from: c, forKey: .nofunMode)
        serverTracksProgress = FlexibleBool.decode(from: c, forKey: .serverTracksProgress)
        version = try c.decode(String.self, forKey: .version)
        versionName = (try? c.decode(String.self, forKey: .versionName)) ?? ""
    }
}

struct ServerProfile: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var serverUrl: String
    /// API Key is kept in macOS Keychain, not persisted in JSON.
    var apiKey: String

    enum CodingKeys: String, CodingKey {
        case id, name, serverUrl
    }

    init(id: String = UUID().uuidString, name: String = "", serverUrl: String, apiKey: String = "") {
        self.id = id
        self.serverUrl = serverUrl
        self.apiKey = apiKey
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? serverUrl : name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        serverUrl = try c.decode(String.self, forKey: .serverUrl)
        let rawName = (try? c.decode(String.self, forKey: .name)) ?? ""
        name = rawName.isEmpty ? serverUrl : rawName
        apiKey = ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(serverUrl, forKey: .serverUrl)
    }
}

// MARK: - Archive Models

struct ArchiveItem: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let fileExtension: String
    var isNew: Bool
    let tags: String
    let title: String
    let pageCount: Int
    var progress: Int
    var lastReadTime: Int
    let archiveCount: Int

    enum CodingKeys: String, CodingKey {
        case id = "arcid"
        case fileExtension = "extension"
        case isNew = "isnew"
        case tags
        case title
        case pageCount = "pagecount"
        case progress
        case lastReadTime = "lastreadtime"
        case archiveCount = "archive_count"
    }

    init(
        id: String,
        fileExtension: String = "",
        isNew: Bool = false,
        tags: String = "",
        title: String,
        pageCount: Int = 0,
        progress: Int = 0,
        lastReadTime: Int = 0,
        archiveCount: Int = 0
    ) {
        self.id = id
        self.fileExtension = fileExtension
        self.isNew = isNew
        self.tags = tags
        self.title = title
        self.pageCount = pageCount
        self.progress = progress
        self.lastReadTime = lastReadTime
        self.archiveCount = archiveCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        fileExtension = (try? c.decode(String.self, forKey: .fileExtension)) ?? ""
        isNew = FlexibleBool.decode(from: c, forKey: .isNew)
        tags = (try? c.decode(String.self, forKey: .tags)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? id
        pageCount = FlexibleInt.decode(from: c, forKey: .pageCount)
        progress = FlexibleInt.decode(from: c, forKey: .progress)
        lastReadTime = FlexibleInt.decode(from: c, forKey: .lastReadTime)
        archiveCount = FlexibleInt.decode(from: c, forKey: .archiveCount)
    }

    var progressText: String {
        if pageCount <= 0 || progress <= 0 {
            return "未读"
        }
        if progress >= pageCount {
            return "已读完"
        }
        return "\(progress)/\(pageCount)"
    }

    var progressRatio: Double {
        guard pageCount > 0, progress > 0 else { return 0 }
        return min(Double(progress) / Double(pageCount), 1.0)
    }

    /// 0 = unread, 1 = reading, 2 = completed
    var readingState: Int {
        if progress <= 0 { return 0 }
        if pageCount > 0 && progress >= pageCount { return 2 }
        return 1
    }

    var displayAsNew: Bool {
        isNew && progress <= 0
    }

    var tagList: [String] {
        guard !tags.isEmpty else { return [] }
        return tags
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var displayTags: String {
        tagList
            .filter { !$0.lowercased().hasPrefix("date_added:") }
            .prefix(3)
            .joined(separator: " · ")
    }

    var groupedTags: [(namespace: String, values: [String])] {
        var order: [String] = []
        var map: [String: [String]] = [:]
        for tag in tagList {
            if let idx = tag.firstIndex(of: ":") {
                let ns = String(tag[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let val = String(tag[tag.index(after: idx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let key = ns.isEmpty ? "其他" : ns
                if map[key] == nil {
                    order.append(key)
                    map[key] = []
                }
                map[key]?.append(val)
            } else {
                let key = "其他"
                if map[key] == nil {
                    order.append(key)
                    map[key] = []
                }
                map[key]?.append(tag)
            }
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    func withProgress(_ newProgress: Int, readAt: Int? = nil) -> ArchiveItem {
        var copy = self
        copy.progress = newProgress
        if newProgress > 0 {
            copy.isNew = false
        }
        if let readAt, readAt > copy.lastReadTime {
            copy.lastReadTime = readAt
        }
        return copy
    }
}

struct ArchiveSearchPayload: Codable, Sendable {
    let data: [ArchiveItem]
    let recordsFiltered: Int?
    let recordsTotal: Int?
}

struct ArchiveIndexPageResult: Sendable {
    let archives: [ArchiveItem]
    let total: Int
}

// MARK: - Category & Bookmark Models

struct CategoryItem: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var archiveIds: [String]
    var search: String
    var pinned: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, search, pinned
        case archiveIds = "archives"
    }

    init(id: String, name: String, archiveIds: [String] = [], search: String = "", pinned: Bool = false) {
        self.id = id
        self.name = name
        self.archiveIds = archiveIds
        self.search = search
        self.pinned = pinned
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        archiveIds = (try? c.decode([String].self, forKey: .archiveIds)) ?? []
        search = (try? c.decode(String.self, forKey: .search)) ?? ""
        pinned = FlexibleBool.decode(from: c, forKey: .pinned)
    }

    var isDynamic: Bool {
        !search.isEmpty
    }
}

struct BookmarkLinkPayload: Codable, Sendable {
    let categoryId: String?
    let success: Int?

    enum CodingKeys: String, CodingKey {
        case categoryId = "category_id"
        case success
    }
}

struct CategoryMutationPayload: Codable, Sendable {
    let categoryId: String?
    let success: Int?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case categoryId = "category_id"
        case success
        case error
    }
}

// MARK: - Tankoubon Models

struct TankoubonItem: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var summary: String
    var tags: String
    var progress: Int
    var archives: [String]
    var fullData: [ArchiveItem]?

    enum CodingKeys: String, CodingKey {
        case id, name, summary, tags, progress, archives
        case fullData = "full_data"
    }

    init(
        id: String,
        name: String,
        summary: String = "",
        tags: String = "",
        progress: Int = 0,
        archives: [String] = [],
        fullData: [ArchiveItem]? = nil
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.tags = tags
        self.progress = progress
        self.archives = archives
        self.fullData = fullData
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? id
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        tags = (try? c.decode(String.self, forKey: .tags)) ?? ""
        progress = FlexibleInt.decode(from: c, forKey: .progress)
        archives = (try? c.decode([String].self, forKey: .archives)) ?? []
        fullData = try? c.decode([ArchiveItem].self, forKey: .fullData)
    }
}

struct TankoubonListPayload: Codable, Sendable {
    let result: [TankoubonItem]
    let total: Int?
    let filtered: Int?
}

struct TankoubonFullPayload: Codable, Sendable {
    let result: TankoubonItem
    let total: Int?
    let filtered: Int?
}

struct TankoubonTagsPayload: Codable, Sendable {
    let tags: String
}

struct TankoubonCreatePayload: Codable, Sendable {
    let tankoubonId: String?
    let success: Int?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case tankoubonId = "tankoubon_id"
        case success
        case error
    }
}

// MARK: - Reader, ToC & Stamp Models

struct ArchivePagesPayload: Codable, Sendable {
    let pages: [String]?
    let job: Int?
}

struct ReaderPage: Codable, Identifiable, Hashable, Sendable {
    let path: String
    let pageNumber: Int
    /// Underlying sub-archive ID & 1-based local page when flattened from a Tankoubon.
    let sourceArchiveId: String?
    let sourcePageNumber: Int?

    var id: Int { pageNumber }

    init(
        path: String,
        pageNumber: Int,
        sourceArchiveId: String? = nil,
        sourcePageNumber: Int? = nil
    ) {
        self.path = path
        self.pageNumber = pageNumber
        self.sourceArchiveId = sourceArchiveId
        self.sourcePageNumber = sourcePageNumber
    }
}

struct ArchivePagesResult: Sendable {
    let pages: [ReaderPage]
    let jobId: Int

    var isPreparing: Bool {
        pages.isEmpty && jobId > 0
    }
}

struct MinionJobStatus: Codable, Sendable {
    let task: String?
    let state: String?
    let error: String?
}

struct TocEntry: Codable, Identifiable, Hashable, Sendable {
    let page: Int
    let name: String

    var id: Int { page }

    init(page: Int, name: String) {
        self.page = page
        self.name = name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        page = FlexibleInt.decode(from: c, forKey: .page)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
    }
}

struct ArchiveMetadataDetail: Codable, Sendable {
    let summary: String
    let toc: [TocEntry]

    init(summary: String = "", toc: [TocEntry] = []) {
        self.summary = summary
        self.toc = toc
    }

    enum CodingKeys: String, CodingKey {
        case summary, toc
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        toc = ((try? c.decode([TocEntry].self, forKey: .toc)) ?? []).sorted { $0.page < $1.page }
    }
}

struct PageStamp: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var content: String
    var position: String

    init(id: String, content: String, position: String = "") {
        self.id = id
        self.content = content
        self.position = position
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        content = (try? c.decode(String.self, forKey: .content)) ?? ""
        position = (try? c.decode(String.self, forKey: .position)) ?? ""
    }
}

struct StampedPagesPayload: Codable, Sendable {
    let result: [Int]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let ints = try? c.decode([Int].self, forKey: .result) {
            result = ints
        } else if let strings = try? c.decode([String].self, forKey: .result) {
            result = strings.compactMap { Int($0) }
        } else {
            result = []
        }
    }
}

struct PageStampsPayload: Codable, Sendable {
    let result: [PageStamp]
}

struct AddStampPayload: Codable, Sendable {
    let stampId: String?
    let success: Int?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case stampId = "stamp_id"
        case success
        case error
    }
}

// MARK: - Settings & Enums

enum LibrarySortMode: Int, CaseIterable, Codable, Identifiable, Sendable {
    case dateAdded = 0
    case title = 1
    case artist = 3
    case group = 4
    case event = 5
    case series = 6
    case character = 7
    case parody = 8

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .dateAdded: return "添加时间"
        case .title: return "标题"
        case .artist: return "艺术家"
        case .group: return "团体"
        case .event: return "活动"
        case .series: return "系列"
        case .character: return "角色"
        case .parody: return "原作"
        }
    }

    var serverKey: String {
        switch self {
        case .dateAdded: return "date_added"
        case .title: return "title"
        case .artist: return "artist"
        case .group: return "group"
        case .event: return "event"
        case .series: return "series"
        case .character: return "character"
        case .parody: return "parody"
        }
    }
}

enum ReaderMode: Int, CaseIterable, Codable, Identifiable, Sendable {
    case singlePage = 0
    case doublePage = 1
    case waterfall = 2
    case guidedPanel = 3

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .singlePage: return "单页"
        case .doublePage: return "双页"
        case .waterfall: return "瀑布流"
        case .guidedPanel: return "分镜"
        }
    }

    var systemImage: String {
        switch self {
        case .singlePage: return "doc"
        case .doublePage: return "book.pages"
        case .waterfall: return "rectangle.grid.1x2"
        case .guidedPanel: return "rectangle.split.2x2"
        }
    }
}

enum ReadingDirection: Int, CaseIterable, Codable, Identifiable, Sendable {
    case leftToRight = 0
    case rightToLeft = 1

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .leftToRight: return "从左到右 (LTR)"
        case .rightToLeft: return "从右到左 (RTL)"
        }
    }
}

struct LibrarySettings: Codable, Equatable, Sendable {
    static let minHorizontalMarginPercent: Double = 0
    static let maxHorizontalMarginPercent: Double = 30

    var sortMode: LibrarySortMode = .dateAdded
    var sortAscending: Bool = false
    var hideCompleted: Bool = false
    var gridLayout: Bool = true
    /// 0 = automatic based on window width
    var gridColumns: Int = 0
    var coverCrop: Bool = true
    /// Eye-friendly theme selection
    var theme: AppTheme = .sepia
    /// Single-side horizontal margin as a percentage of container width (0...30)
    var horizontalMarginPercent: Double = 5
    /// Maximum centered content width (pts); 0 means unlimited
    var maxContentWidth: Double = 1280

    /// Percentage of container width occupied by content (40...100)
    var contentWidthPercent: Int {
        let clamped = min(max(horizontalMarginPercent, Self.minHorizontalMarginPercent), Self.maxHorizontalMarginPercent)
        return Int((100 - clamped * 2).rounded())
    }

    /// Computes a safe horizontal margin in points for a given container width,
    /// guaranteeing the content area never shrinks below a readable minimum width.
    func resolvedHorizontalMargin(
        for containerWidth: CGFloat,
        minimumContentWidth: CGFloat = 360,
        baseInset: CGFloat = 16
    ) -> CGFloat {
        guard containerWidth > 0 else { return baseInset }
        let clampedPercent = min(max(horizontalMarginPercent, Self.minHorizontalMarginPercent), Self.maxHorizontalMarginPercent)
        let desired = containerWidth * CGFloat(clampedPercent / 100.0)
        let maxSafeMargin = max(0, (containerWidth - minimumContentWidth) / 2.0)
        let effective = min(desired, maxSafeMargin)
        return max(min(baseInset, maxSafeMargin), effective)
    }

    enum CodingKeys: String, CodingKey {
        case sortMode
        case sortAscending
        case hideCompleted
        case gridLayout
        case gridColumns
        case coverCrop
        case theme
        case horizontalMarginPercent
        case horizontalMargin // legacy pt-based key for migration
        case maxContentWidth
    }

    init(
        sortMode: LibrarySortMode = .dateAdded,
        sortAscending: Bool = false,
        hideCompleted: Bool = false,
        gridLayout: Bool = true,
        gridColumns: Int = 0,
        coverCrop: Bool = true,
        theme: AppTheme = .sepia,
        horizontalMarginPercent: Double = 5,
        maxContentWidth: Double = 1280
    ) {
        self.sortMode = sortMode
        self.sortAscending = sortAscending
        self.hideCompleted = hideCompleted
        self.gridLayout = gridLayout
        self.gridColumns = gridColumns
        self.coverCrop = coverCrop
        self.theme = theme
        self.horizontalMarginPercent = min(max(horizontalMarginPercent, Self.minHorizontalMarginPercent), Self.maxHorizontalMarginPercent)
        self.maxContentWidth = maxContentWidth
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sortMode = (try? c.decode(LibrarySortMode.self, forKey: .sortMode)) ?? .dateAdded
        sortAscending = (try? c.decode(Bool.self, forKey: .sortAscending)) ?? false
        hideCompleted = (try? c.decode(Bool.self, forKey: .hideCompleted)) ?? false
        gridLayout = (try? c.decode(Bool.self, forKey: .gridLayout)) ?? true
        gridColumns = (try? c.decode(Int.self, forKey: .gridColumns)) ?? 0
        coverCrop = (try? c.decode(Bool.self, forKey: .coverCrop)) ?? true
        theme = (try? c.decode(AppTheme.self, forKey: .theme)) ?? .sepia
        if let pct = try? c.decode(Double.self, forKey: .horizontalMarginPercent) {
            horizontalMarginPercent = min(max(pct, Self.minHorizontalMarginPercent), Self.maxHorizontalMarginPercent)
        } else if let legacyPt = try? c.decode(Double.self, forKey: .horizontalMargin) {
            let migrated = ((legacyPt / 1200.0) * 100.0).rounded()
            horizontalMarginPercent = min(max(migrated, Self.minHorizontalMarginPercent), Self.maxHorizontalMarginPercent)
        } else {
            horizontalMarginPercent = 5
        }
        maxContentWidth = (try? c.decode(Double.self, forKey: .maxContentWidth)) ?? 1280
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sortMode, forKey: .sortMode)
        try c.encode(sortAscending, forKey: .sortAscending)
        try c.encode(hideCompleted, forKey: .hideCompleted)
        try c.encode(gridLayout, forKey: .gridLayout)
        try c.encode(gridColumns, forKey: .gridColumns)
        try c.encode(coverCrop, forKey: .coverCrop)
        try c.encode(theme, forKey: .theme)
        try c.encode(horizontalMarginPercent, forKey: .horizontalMarginPercent)
        try c.encode(maxContentWidth, forKey: .maxContentWidth)
    }
}

struct ReaderSettings: Codable, Equatable, Sendable {
    var direction: ReadingDirection = .leftToRight
    var mode: ReaderMode = .singlePage
    /// When true in double-page mode, page 1 is shown solo as a cover.
    var doublePageCoverOffset: Bool = true
    var preloadPageCount: Int = 3
    var fitToWidthInWaterfall: Bool = true
    /// When true, turning past the last page returns directly to the homepage.
    var returnHomeAfterLastPage: Bool = true

    init(
        direction: ReadingDirection = .leftToRight,
        mode: ReaderMode = .singlePage,
        doublePageCoverOffset: Bool = true,
        preloadPageCount: Int = 3,
        fitToWidthInWaterfall: Bool = true,
        returnHomeAfterLastPage: Bool = true
    ) {
        self.direction = direction
        self.mode = mode
        self.doublePageCoverOffset = doublePageCoverOffset
        self.preloadPageCount = preloadPageCount
        self.fitToWidthInWaterfall = fitToWidthInWaterfall
        self.returnHomeAfterLastPage = returnHomeAfterLastPage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        direction = (try? c.decode(ReadingDirection.self, forKey: .direction)) ?? .leftToRight
        mode = (try? c.decode(ReaderMode.self, forKey: .mode)) ?? .singlePage
        doublePageCoverOffset = (try? c.decode(Bool.self, forKey: .doublePageCoverOffset)) ?? true
        preloadPageCount = (try? c.decode(Int.self, forKey: .preloadPageCount)) ?? 3
        fitToWidthInWaterfall = (try? c.decode(Bool.self, forKey: .fitToWidthInWaterfall)) ?? true
        returnHomeAfterLastPage = (try? c.decode(Bool.self, forKey: .returnHomeAfterLastPage)) ?? true
    }
}

// MARK: - Flexible JSON Decoding Helpers

private enum FlexibleBool {
    static func decode<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) -> Bool {
        if let value = try? container.decode(Bool.self, forKey: key) {
            return value
        }
        if let value = try? container.decode(Int.self, forKey: key) {
            return value != 0
        }
        if let value = try? container.decode(String.self, forKey: key) {
            let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower == "1" || lower == "true" || lower == "yes"
        }
        return false
    }
}

private enum FlexibleInt {
    static func decode<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) -> Int {
        if let value = try? container.decode(Int.self, forKey: key) {
            return value
        }
        if let value = try? container.decode(String.self, forKey: key), let parsed = Int(value) {
            return parsed
        }
        return 0
    }
}
