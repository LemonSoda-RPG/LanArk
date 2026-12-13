import Foundation

enum LanraragiApiError: LocalizedError {
    case invalidServerUrl(String)
    case httpStatus(Int, String)
    case invalidResponse(String)
    case documentInsteadOfImage(String)
    case imageTooLarge
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidServerUrl(let msg):
            return msg
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "服务器返回 HTTP \(code)" : "HTTP \(code)：\(detail)"
        case .invalidResponse(let msg):
            return msg
        case .documentInsteadOfImage(let mime):
            return "服务器返回的是网页或接口数据，不是图片 (\(mime))"
        case .imageTooLarge:
            return "图片超过 64MB 大小上限"
        case .cancelled:
            return "请求已取消"
        }
    }
}

/// Native URLSession client for LANraragi OpenAPI endpoints.
final class LanraragiApiClient: Sendable {
    let baseUrl: String
    let apiKey: String

    private static let maxImageBytes = 64 * 1024 * 1024

    /// Shared connection-pooled URLSession reused across all client instances to preserve HTTP Keep-Alive.
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 240
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private var session: URLSession { Self.sharedSession }

    init(serverUrl: String, apiKey: String) throws {
        self.baseUrl = try Self.normalizeServerUrl(serverUrl)
        self.apiKey = apiKey
    }

    static func normalizeServerUrl(_ raw: String) throws -> String {
        var normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.hasPrefix("http://") || normalized.hasPrefix("https://") else {
            throw LanraragiApiError.invalidServerUrl("服务器地址必须以 http:// 或 https:// 开头")
        }
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        guard let url = URL(string: normalized), let host = url.host, !host.isEmpty else {
            throw LanraragiApiError.invalidServerUrl("请输入完整的服务器地址")
        }
        return normalized
    }

    static func isTankoubonId(_ id: String) -> Bool {
        id.hasPrefix("TANK_")
    }

    // MARK: - Server Info

    func fetchServerInfo() async throws -> ServerInfo {
        let url = try endpointURL("/api/info")
        AppLog.detail("http", "GET \(url.absoluteString)")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 15)
        try validateStatus(response, refuseHint: true)
        let info = try JSONDecoder().decode(ServerInfo.self, from: data)
        AppLog.info("http", "info ok name=\"\(info.name)\" version=\(info.version) perPage=\(info.archivesPerPage)")
        return info
    }

    // MARK: - Library Search

    func fetchArchiveIndexPage(
        start: Int,
        length: Int,
        sortBy: String,
        descending: Bool,
        filter: String,
        categoryId: String
    ) async throws -> ArchiveIndexPageResult {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "start", value: "\(start)"),
            URLQueryItem(name: "length", value: "\(length)"),
            URLQueryItem(name: "sortby", value: sortBy),
            URLQueryItem(name: "order", value: descending ? "desc" : "asc")
        ]
        if !filter.isEmpty {
            items.append(URLQueryItem(name: "filter", value: filter))
        }
        if !categoryId.isEmpty {
            items.append(URLQueryItem(name: "category", value: categoryId))
        }
        let url = try endpointURL("/api/search", queryItems: items)

        AppLog.detail("http", "GET \(url.path)?\(url.query ?? "")")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 120)
        try validateStatus(response)
        let payload = try JSONDecoder().decode(ArchiveSearchPayload.self, from: data)
        let total = payload.recordsFiltered ?? payload.recordsTotal ?? payload.data.count
        AppLog.detail("http", "search page: \(payload.data.count) at \(start), total=\(total)")
        return ArchiveIndexPageResult(archives: payload.data, total: total)
    }

    func fetchRandomArchives(count: Int, categoryId: String, filter: String) async throws -> [ArchiveItem] {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "count", value: "\(count)")
        ]
        if !categoryId.isEmpty {
            items.append(URLQueryItem(name: "category", value: categoryId))
        }
        if !filter.isEmpty {
            items.append(URLQueryItem(name: "filter", value: filter))
        }
        let url = try endpointURL("/api/search/random", queryItems: items)

        AppLog.detail("http", "GET \(url.path)?\(url.query ?? "")")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 30)
        try validateStatus(response)
        let payload = try JSONDecoder().decode(ArchiveSearchPayload.self, from: data)
        return payload.data
    }

    // MARK: - Categories & Bookmarks

    func fetchCategories() async throws -> [CategoryItem] {
        let url = try endpointURL("/api/categories")
        AppLog.detail("http", "GET /api/categories")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 30)
        try validateStatus(response)
        return try JSONDecoder().decode([CategoryItem].self, from: data)
    }

    func createCategory(name: String, search: String, pinned: Bool) async throws -> String {
        let url = try endpointURL("/api/categories", queryItems: [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "search", value: search),
            URLQueryItem(name: "pinned", value: pinned ? "true" : "false")
        ])
        AppLog.info("http", "PUT /api/categories name=\"\(name)\"")
        let (data, response) = try await performRequest(url: url, method: "PUT", accept: "application/json", timeout: 30)
        try validateStatus(response, refuseHint: true)
        let payload = try JSONDecoder().decode(CategoryMutationPayload.self, from: data)
        if let err = payload.error, !err.isEmpty {
            throw LanraragiApiError.invalidResponse(err)
        }
        return payload.categoryId ?? ""
    }

    func updateCategory(id: String, name: String, search: String, pinned: Bool) async throws {
        let encodedId = encodePath(id)
        let url = try endpointURL("/api/categories/\(encodedId)", queryItems: [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "search", value: search),
            URLQueryItem(name: "pinned", value: pinned ? "true" : "false")
        ])
        AppLog.info("http", "PUT /api/categories/\(id)")
        let (data, response) = try await performRequest(url: url, method: "PUT", accept: "application/json", timeout: 30)
        try validateStatus(response, refuseHint: true)
        if let payload = try? JSONDecoder().decode(CategoryMutationPayload.self, from: data),
           let err = payload.error, !err.isEmpty {
            throw LanraragiApiError.invalidResponse(err)
        }
    }

    func deleteCategory(id: String) async throws {
        let encodedId = encodePath(id)
        let url = try endpointURL("/api/categories/\(encodedId)")
        AppLog.warn("http", "DELETE /api/categories/\(id)")
        let (_, response) = try await performRequest(url: url, method: "DELETE", accept: "application/json", timeout: 30)
        try validateStatus(response, refuseHint: true)
    }

    func addArchiveToCategory(categoryId: String, archiveId: String) async throws {
        let url = try endpointURL("/api/categories/\(encodePath(categoryId))/\(encodePath(archiveId))")
        AppLog.detail("http", "PUT /api/categories/\(categoryId)/\(archiveId)")
        let (_, response) = try await performRequest(url: url, method: "PUT", accept: "application/json", timeout: 20)
        try validateStatus(response, refuseHint: true)
    }

    func removeArchiveFromCategory(categoryId: String, archiveId: String) async throws {
        let url = try endpointURL("/api/categories/\(encodePath(categoryId))/\(encodePath(archiveId))")
        AppLog.detail("http", "DELETE /api/categories/\(categoryId)/\(archiveId)")
        let (_, response) = try await performRequest(url: url, method: "DELETE", accept: "application/json", timeout: 20)
        try validateStatus(response, refuseHint: true)
    }

    func fetchBookmarkLink() async throws -> String {
        let url = try endpointURL("/api/categories/bookmark_link")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 15)
        try validateStatus(response)
        let payload = try JSONDecoder().decode(BookmarkLinkPayload.self, from: data)
        return payload.categoryId ?? ""
    }

    func setBookmarkLink(categoryId: String) async throws {
        let url = try endpointURL("/api/categories/bookmark_link/\(encodePath(categoryId))")
        AppLog.info("http", "PUT /api/categories/bookmark_link/\(categoryId)")
        let (_, response) = try await performRequest(url: url, method: "PUT", accept: "application/json", timeout: 15)
        try validateStatus(response, refuseHint: true)
    }

    func clearBookmarkLink() async throws {
        let url = try endpointURL("/api/categories/bookmark_link")
        AppLog.info("http", "DELETE /api/categories/bookmark_link")
        let (_, response) = try await performRequest(url: url, method: "DELETE", accept: "application/json", timeout: 15)
        try validateStatus(response, refuseHint: true)
    }

    // MARK: - Tankoubons

    func fetchTankoubons() async throws -> [TankoubonItem] {
        let url = try endpointURL("/api/tankoubons", queryItems: [URLQueryItem(name: "page", value: "-1")])
        AppLog.detail("http", "GET /api/tankoubons?page=-1")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 30)
        try validateStatus(response)
        let payload = try JSONDecoder().decode(TankoubonListPayload.self, from: data)
        return payload.result
    }

    func fetchTankoubonFull(id: String) async throws -> TankoubonItem {
        let url = try endpointURL("/api/tankoubons/\(encodePath(id))/full", queryItems: [URLQueryItem(name: "page", value: "-1")])
        AppLog.detail("http", "GET /api/tankoubons/\(id)/full")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 30)
        try validateStatus(response)
        let payload = try JSONDecoder().decode(TankoubonFullPayload.self, from: data)
        return payload.result
    }

    func fetchTankoubonTags(id: String) async throws -> String {
        let url = try endpointURL("/api/tankoubons/\(encodePath(id))/tags")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 15)
        try validateStatus(response)
        let payload = try JSONDecoder().decode(TankoubonTagsPayload.self, from: data)
        return payload.tags
    }

    func fetchTankoubonThumbnail(id: String) async throws -> Data? {
        let url = try endpointURL("/api/tankoubons/\(encodePath(id))/thumbnail", queryItems: [
            URLQueryItem(name: "no_fallback", value: "true")
        ])
        return try await fetchImage(url: url, archiveId: id, pageNumber: 0)
    }

    func createTankoubon(name: String) async throws -> String {
        let url = try endpointURL("/api/tankoubons", queryItems: [
            URLQueryItem(name: "name", value: name)
        ])
        AppLog.info("http", "PUT /api/tankoubons name=\"\(name)\"")
        let (data, response) = try await performRequest(url: url, method: "PUT", accept: "application/json", timeout: 30)
        try validateStatus(response, refuseHint: true)
        let payload = try JSONDecoder().decode(TankoubonCreatePayload.self, from: data)
        if let err = payload.error, !err.isEmpty {
            throw LanraragiApiError.invalidResponse(err)
        }
        return payload.tankoubonId ?? ""
    }

    func updateTankoubon(id: String, name: String, summary: String, tags: String, archives: [String]? = nil) async throws {
        let url = try endpointURL("/api/tankoubons/\(encodePath(id))")
        var body: [String: Any] = [
            "metadata": [
                "name": name,
                "summary": summary,
                "tags": tags
            ]
        ]
        if let archives {
            body["archives"] = archives
        }
        let jsonData = try JSONSerialization.data(withJSONObject: body)
        AppLog.info("http", "PUT /api/tankoubons/\(id)")
        let (_, response) = try await performRequest(
            url: url,
            method: "PUT",
            accept: "application/json",
            contentType: "application/json",
            body: jsonData,
            timeout: 30
        )
        try validateStatus(response, refuseHint: true)
    }

    func deleteTankoubon(id: String) async throws {
        let url = try endpointURL("/api/tankoubons/\(encodePath(id))")
        AppLog.warn("http", "DELETE /api/tankoubons/\(id)")
        let (_, response) = try await performRequest(url: url, method: "DELETE", accept: "application/json", timeout: 30)
        try validateStatus(response, refuseHint: true)
    }

    func addArchiveToTankoubon(tankoubonId: String, archiveId: String) async throws {
        let url = try endpointURL("/api/tankoubons/\(encodePath(tankoubonId))/\(encodePath(archiveId))")
        AppLog.detail("http", "PUT /api/tankoubons/\(tankoubonId)/\(archiveId)")
        let (_, response) = try await performRequest(url: url, method: "PUT", accept: "application/json", timeout: 20)
        try validateStatus(response, refuseHint: true)
    }

    func removeArchiveFromTankoubon(tankoubonId: String, archiveId: String) async throws {
        let url = try endpointURL("/api/tankoubons/\(encodePath(tankoubonId))/\(encodePath(archiveId))")
        AppLog.detail("http", "DELETE /api/tankoubons/\(tankoubonId)/\(archiveId)")
        let (_, response) = try await performRequest(url: url, method: "DELETE", accept: "application/json", timeout: 20)
        try validateStatus(response, refuseHint: true)
    }

    // MARK: - Archive Metadata, ToC, Thumbnails & Stamps

    func fetchArchiveMetadata(archiveId: String) async throws -> ArchiveMetadataDetail {
        if Self.isTankoubonId(archiveId) {
            return ArchiveMetadataDetail(summary: "", toc: [])
        }
        let url = try endpointURL("/api/archives/\(encodePath(archiveId))/metadata")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 20)
        try validateStatus(response)
        return try JSONDecoder().decode(ArchiveMetadataDetail.self, from: data)
    }

    func addTocEntry(archiveId: String, page: Int, title: String) async throws {
        let url = try endpointURL("/api/archives/\(encodePath(archiveId))/toc", queryItems: [
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "title", value: title)
        ])
        AppLog.info("http", "PUT /api/archives/\(archiveId)/toc page=\(page)")
        let (_, response) = try await performRequest(url: url, method: "PUT", accept: "application/json", timeout: 20)
        try validateStatus(response, refuseHint: true)
    }

    func removeTocEntry(archiveId: String, page: Int) async throws {
        let url = try endpointURL("/api/archives/\(encodePath(archiveId))/toc", queryItems: [
            URLQueryItem(name: "page", value: "\(page)")
        ])
        AppLog.info("http", "DELETE /api/archives/\(archiveId)/toc page=\(page)")
        let (_, response) = try await performRequest(url: url, method: "DELETE", accept: "application/json", timeout: 20)
        try validateStatus(response, refuseHint: true)
    }

    func generatePageThumbnails(archiveId: String) async throws {
        if Self.isTankoubonId(archiveId) { return }
        let url = try endpointURL("/api/archives/\(encodePath(archiveId))/files/thumbnails")
        AppLog.detail("http", "POST /api/archives/\(archiveId)/files/thumbnails")
        let (_, response) = try await performRequest(url: url, method: "POST", accept: "application/json", timeout: 30)
        try validateStatus(response)
    }

    func fetchStampedPages(archiveId: String) async throws -> [Int] {
        if Self.isTankoubonId(archiveId) { return [] }
        let url = try endpointURL("/api/archives/\(encodePath(archiveId))/stamps")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 15)
        try validateStatus(response)
        let payload = try JSONDecoder().decode(StampedPagesPayload.self, from: data)
        return payload.result.sorted()
    }

    func fetchStampsForPage(archiveId: String, pageNumber: Int) async throws -> [PageStamp] {
        let url = try endpointURL("/api/archives/\(encodePath(archiveId))/stamps/\(pageNumber)")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 15)
        try validateStatus(response)
        let payload = try JSONDecoder().decode(PageStampsPayload.self, from: data)
        return payload.result
    }

    func addStamp(archiveId: String, pageNumber: Int, content: String, position: String = "") async throws -> String {
        let url = try endpointURL("/api/archives/\(encodePath(archiveId))/stamps/\(pageNumber)", queryItems: [
            URLQueryItem(name: "content", value: content),
            URLQueryItem(name: "position", value: position)
        ])
        AppLog.info("http", "PUT /api/archives/\(archiveId)/stamps/\(pageNumber)")
        let (data, response) = try await performRequest(url: url, method: "PUT", accept: "application/json", timeout: 20)
        try validateStatus(response, refuseHint: true)
        let payload = try JSONDecoder().decode(AddStampPayload.self, from: data)
        if let err = payload.error, !err.isEmpty {
            throw LanraragiApiError.invalidResponse(err)
        }
        return payload.stampId ?? ""
    }

    func updateStamp(stampId: String, content: String, position: String? = nil) async throws {
        var items = [URLQueryItem(name: "content", value: content)]
        if let position {
            items.append(URLQueryItem(name: "position", value: position))
        }
        let url = try endpointURL("/api/stamps/\(encodePath(stampId))", queryItems: items)
        AppLog.info("http", "PUT /api/stamps/\(stampId)")
        let (_, response) = try await performRequest(url: url, method: "PUT", accept: "application/json", timeout: 20)
        try validateStatus(response, refuseHint: true)
    }

    func deleteStamp(stampId: String) async throws {
        let url = try endpointURL("/api/stamps/\(encodePath(stampId))")
        AppLog.info("http", "DELETE /api/stamps/\(stampId)")
        let (_, response) = try await performRequest(url: url, method: "DELETE", accept: "application/json", timeout: 20)
        try validateStatus(response, refuseHint: true)
    }

    // MARK: - Archive Pages & Minion Job

    func fetchArchivePagesResult(archiveId: String) async throws -> ArchivePagesResult {
        try await fetchArchivePagesResultAt(archiveId: archiveId, depth: 0)
    }

    private func fetchArchivePagesResultAt(archiveId: String, depth: Int) async throws -> ArchivePagesResult {
        if Self.isTankoubonId(archiveId) {
            return try await fetchTankoubonPagesResult(tankId: archiveId, depth: depth)
        }
        let url = try endpointURL("/api/archives/\(encodePath(archiveId))/files")
        AppLog.detail("http", "GET /api/archives/\(archiveId)/files")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 120)
        try validateStatus(response)
        let payload = try JSONDecoder().decode(ArchivePagesPayload.self, from: data)
        let pages = (payload.pages ?? []).enumerated().map { idx, path in
            ReaderPage(path: path, pageNumber: idx + 1)
        }
        let jobId = payload.job ?? 0
        AppLog.detail("http", "pages ok: \(pages.count) pages, job=\(jobId)")
        return ArchivePagesResult(pages: pages, jobId: jobId)
    }

    private func fetchTankoubonPagesResult(tankId: String, depth: Int) async throws -> ArchivePagesResult {
        guard depth < 3 else {
            throw LanraragiApiError.invalidResponse("单行本嵌套层级过深")
        }
        let tank = try await fetchTankoubonFull(id: tankId)
        let subIds = tank.archives
        guard !subIds.isEmpty else {
            throw LanraragiApiError.invalidResponse("单行本不包含任何档案")
        }

        var subResults = Array<ArchivePagesResult?>(repeating: nil, count: subIds.count)
        try await withThrowingTaskGroup(of: (Int, ArchivePagesResult).self) { group in
            for (idx, subId) in subIds.enumerated() {
                group.addTask { [self] in
                    let res = try await self.fetchArchivePagesResultAt(archiveId: subId, depth: depth + 1)
                    return (idx, res)
                }
            }
            for try await (idx, res) in group {
                subResults[idx] = res
            }
        }

        if let preparing = subResults.compactMap({ $0 }).first(where: { $0.isPreparing }) {
            return ArchivePagesResult(pages: [], jobId: preparing.jobId)
        }

        var allPages: [ReaderPage] = []
        for (idx, res) in subResults.enumerated() {
            guard let res else { continue }
            let subId = subIds[idx]
            for p in res.pages {
                allPages.append(ReaderPage(
                    path: p.path,
                    pageNumber: allPages.count + 1,
                    sourceArchiveId: p.sourceArchiveId ?? subId,
                    sourcePageNumber: p.sourcePageNumber ?? p.pageNumber
                ))
            }
        }
        AppLog.detail("http", "tank pages ok: \(allPages.count) pages from \(subIds.count) archives")
        return ArchivePagesResult(pages: allPages, jobId: 0)
    }

    func fetchMinionJobStatus(jobId: Int) async throws -> MinionJobStatus {
        let url = try endpointURL("/api/minion/\(jobId)")
        let (data, response) = try await performRequest(url: url, method: "GET", accept: "application/json", timeout: 15)
        try validateStatus(response)
        return try JSONDecoder().decode(MinionJobStatus.self, from: data)
    }

    /// Fetches pages, automatically polling Minion extraction job if LANraragi needs to extract first.
    func fetchArchivePagesWaitingIfNeeded(archiveId: String) async throws -> [ReaderPage] {
        var result = try await fetchArchivePagesResult(archiveId: archiveId)
        if !result.isPreparing {
            return result.pages
        }

        let jobId = result.jobId
        AppLog.info("http", "Archive \(archiveId) extracting in Minion job #\(jobId)")
        for _ in 0..<60 {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 500_000_000)
            if let jobStatus = try? await fetchMinionJobStatus(jobId: jobId) {
                if jobStatus.state == "failed" {
                    throw LanraragiApiError.invalidResponse(jobStatus.error ?? "服务端解压档案失败")
                }
                if jobStatus.state == "finished" {
                    break
                }
            }
        }
        result = try await fetchArchivePagesResult(archiveId: archiveId)
        return result.pages
    }

    // MARK: - Images (Thumbnail & Page)

    func fetchArchiveThumbnail(archiveId: String, page: Int = 0) async throws -> Data? {
        if Self.isTankoubonId(archiveId) {
            return try await fetchTankoubonThumbnail(id: archiveId)
        }
        let url = try endpointURL("/api/archives/\(encodePath(archiveId))/thumbnail", queryItems: [
            URLQueryItem(name: "no_fallback", value: "true"),
            URLQueryItem(name: "page", value: "\(page)")
        ])
        return try await fetchImage(url: url, archiveId: archiveId, pageNumber: page)
    }

    func fetchArchivePage(
        page: ReaderPage,
        archiveId: String,
        onProgress: (@Sendable (Double?) -> Void)? = nil
    ) async throws -> Data? {
        let url = try resolveArchivePageUrl(page.path)
        return try await fetchImage(
            url: url,
            archiveId: archiveId,
            pageNumber: page.pageNumber,
            onProgress: onProgress
        )
    }

    private func fetchImage(
        url: URL,
        archiveId: String,
        pageNumber: Int,
        onProgress: (@Sendable (Double?) -> Void)? = nil
    ) async throws -> Data? {
        let sameOrigin = isSameOrigin(url)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = "GET"
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        if sameOrigin {
            if let auth = authorizationHeader() {
                request.setValue(auth, forHTTPHeaderField: "Authorization")
            }
            if !archiveId.isEmpty {
                request.setValue(archiveId, forHTTPHeaderField: "X-Archive-Id")
                request.setValue("\(pageNumber)", forHTTPHeaderField: "X-Page-Number")
            }
        }

        let (data, response): (Data, URLResponse)
        if let onProgress {
            let delegate = ImageDownloadProgressDelegate(onProgress: onProgress)
            (data, response) = try await session.data(for: request, delegate: delegate)
        } else {
            (data, response) = try await session.data(for: request)
        }

        guard let http = response as? HTTPURLResponse else {
            throw LanraragiApiError.invalidResponse("无法识别服务器响应")
        }
        if http.statusCode == 202 {
            AppLog.detail("http", "\(url.path) -> HTTP 202 (generating)")
            return nil
        }
        guard (200...299).contains(http.statusCode) else {
            throw LanraragiApiError.httpStatus(http.statusCode, "图片加载失败")
        }
        if data.count > Self.maxImageBytes {
            throw LanraragiApiError.imageTooLarge
        }
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if isDocumentContentType(contentType) {
            throw LanraragiApiError.documentInsteadOfImage(contentType)
        }
        onProgress?(1.0)
        return data.isEmpty ? nil : data
    }

    // MARK: - Progress & Mutations

    func updateArchiveProgress(archiveId: String, oneBasedPageNumber: Int) async throws {
        let resource = Self.isTankoubonId(archiveId) ? "tankoubons" : "archives"
        let url = try endpointURL("/api/\(resource)/\(encodePath(archiveId))/progress/\(oneBasedPageNumber)")
        let (_, response) = try await performRequest(url: url, method: "PUT", accept: nil, timeout: 15)
        try validateStatus(response)
        AppLog.detail("http", "progress PUT \(resource)/\(archiveId.prefix(8))/\(oneBasedPageNumber) ok")
    }

    func deleteArchive(archiveId: String) async throws {
        let resource = Self.isTankoubonId(archiveId) ? "tankoubons" : "archives"
        let url = try endpointURL("/api/\(resource)/\(encodePath(archiveId))")
        AppLog.warn("http", "DELETE /api/\(resource)/\(archiveId)")
        let (_, response) = try await performRequest(url: url, method: "DELETE", accept: "application/json", timeout: 60)
        try validateStatus(response, refuseHint: true)
        AppLog.warn("http", "DELETE \(resource)/\(archiveId) succeeded")
    }

    // MARK: - Helpers

    private func encodePath(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }

    private func endpointURL(_ path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(string: baseUrl + path) else {
            throw LanraragiApiError.invalidServerUrl("无效的接口路径：\(path)")
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw LanraragiApiError.invalidServerUrl("无法构造请求地址：\(path)")
        }
        return url
    }

    private func performRequest(
        url: URL,
        method: String,
        accept: String?,
        contentType: String? = nil,
        body: Data? = nil,
        timeout: TimeInterval
    ) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        if let accept, !accept.isEmpty {
            request.setValue(accept, forHTTPHeaderField: "Accept")
        }
        if let contentType, !contentType.isEmpty {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        request.httpBody = body
        if let auth = authorizationHeader() {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        return try await session.data(for: request)
    }

    private func validateStatus(_ response: URLResponse, refuseHint: Bool = false) throws {
        guard let http = response as? HTTPURLResponse else {
            throw LanraragiApiError.invalidResponse("无法识别服务器响应")
        }
        guard (200...299).contains(http.statusCode) else {
            if refuseHint && (http.statusCode == 401 || http.statusCode == 403) {
                throw LanraragiApiError.httpStatus(http.statusCode, "API Key 不正确或无权限")
            }
            throw LanraragiApiError.httpStatus(http.statusCode, "")
        }
    }

    private func authorizationHeader() -> String? {
        guard !apiKey.isEmpty else { return nil }
        let encoded = Data(apiKey.utf8).base64EncodedString()
        return "Bearer \(encoded)"
    }

    private func resolveArchivePageUrl(_ pagePath: String) throws -> URL {
        let trimmed = pagePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://"),
           let url = URL(string: trimmed) {
            return url
        }
        if trimmed.hasPrefix("/"), let origin = serverOrigin(), let url = URL(string: origin + trimmed) {
            return url
        }
        let cleaned = trimmed.hasPrefix("./") ? String(trimmed.dropFirst(2)) : trimmed
        let combined = cleaned.hasPrefix("/") ? (baseUrl + cleaned) : "\(baseUrl)/\(cleaned)"
        guard let url = URL(string: combined) else {
            throw LanraragiApiError.invalidServerUrl("无法解析页面地址：\(pagePath)")
        }
        return url
    }

    private func serverOrigin() -> String? {
        guard let url = URL(string: baseUrl), let scheme = url.scheme, let host = url.host else {
            return nil
        }
        if let port = url.port {
            return "\(scheme.lowercased())://\(host.lowercased()):\(port)"
        }
        return "\(scheme.lowercased())://\(host.lowercased())"
    }

    private func isSameOrigin(_ url: URL) -> Bool {
        guard let targetScheme = url.scheme?.lowercased(),
              let targetHost = url.host?.lowercased(),
              let base = URL(string: baseUrl),
              let baseScheme = base.scheme?.lowercased(),
              let baseHost = base.host?.lowercased() else {
            return false
        }
        return targetScheme == baseScheme && targetHost == baseHost && url.port == base.port
    }

    private func isDocumentContentType(_ contentType: String) -> Bool {
        if contentType.isEmpty || contentType.hasPrefix("image/") {
            return false
        }
        if contentType.hasPrefix("text/") || contentType.hasPrefix("application/json") {
            return true
        }
        return contentType.hasPrefix("application/") && contentType.hasSuffix("+xml")
    }
}

private final class ImageDownloadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double?) -> Void
    private var observation: NSKeyValueObservation?
    private let lock = NSLock()
    private var lastReported: Double = -1
    private var lastReportTime: TimeInterval = 0

    init(onProgress: @escaping @Sendable (Double?) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let obs = task.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
            guard let self else { return }
            let total = progress.totalUnitCount
            let completed = progress.completedUnitCount
            guard total > 0 else { return }

            let fraction = min(max(Double(completed) / Double(total), 0), 1)
            let now = CFAbsoluteTimeGetCurrent()

            self.lock.lock()
            let shouldEmit = (fraction >= 1.0)
                || (self.lastReported < 0)
                || (fraction - self.lastReported >= 0.02 && now - self.lastReportTime >= 0.04)
            if shouldEmit {
                self.lastReported = fraction
                self.lastReportTime = now
            }
            self.lock.unlock()

            if shouldEmit {
                self.onProgress(fraction)
            }
        }
        lock.lock()
        observation = obs
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        observation?.invalidate()
        observation = nil
        lock.unlock()
    }
}
