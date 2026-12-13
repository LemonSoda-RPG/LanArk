import AppKit
import Foundation

struct GitHubReleaseInfo: Equatable {
    let tagName: String
    let displayVersion: String
    let title: String
    let notes: String
    let pageUrl: String
    let assetName: String?
    let assetDownloadUrl: String?
    let assetSizeBytes: Int64?

    var hasMacAsset: Bool {
        assetDownloadUrl != nil
    }
}

enum AppUpdateState: Equatable {
    case idle
    case checking
    case upToDate(latestTag: String, checkedAt: Date)
    case updateAvailable(GitHubReleaseInfo)
    case downloading(release: GitHubReleaseInfo, progress: Double, downloadedBytes: Int64, totalBytes: Int64)
    case installing(statusText: String)
    case failed(String)
}

@MainActor
final class AppUpdater: ObservableObject {
    static let shared = AppUpdater()

    static let defaultRepository = "LemonSoda-RPG/LanArk"
    static let macTagPrefixes = ["macos-", "mac-"]
    private static let repoDefaultsKey = "lanark.update.github_repo"

    @Published var repository: String {
        didSet {
            let trimmed = Self.normalizeRepo(repository)
            if !trimmed.isEmpty {
                UserDefaults.standard.set(trimmed, forKey: Self.repoDefaultsKey)
            }
        }
    }

    @Published var state: AppUpdateState = .idle

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    private var downloadTask: Task<Void, Never>?

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.repoDefaultsKey) ?? Self.defaultRepository
        self.repository = saved.isEmpty ? Self.defaultRepository : saved
    }

    static func normalizeRepo(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://github.com/", "http://github.com/", "github.com/"] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        if s.hasSuffix(".git") {
            s = String(s.dropLast(4))
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return s
    }

    /// Returns true if a GitHub Release tag belongs to the macOS release stream (e.g. `macos-v1.0.1` or `mac-v1.0.1`).
    static func isMacReleaseTag(_ tag: String) -> Bool {
        let lower = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return macTagPrefixes.contains(where: { lower.hasPrefix($0) })
    }

    /// Strips `macos-` / `mac-` and optional leading `v`/`V` to yield the clean version string (e.g. `1.0.1`).
    static func normalizedVersionString(from tag: String) -> String {
        var s = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = s.lowercased()
        for prefix in macTagPrefixes {
            if lower.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        return s
    }

    static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        let left = versionParts(candidate)
        let right = versionParts(current)
        guard !left.isEmpty, !right.isEmpty else { return false }
        let count = max(left.count, right.count)
        for idx in 0..<count {
            let a = idx < left.count ? left[idx] : 0
            let b = idx < right.count ? right[idx] : 0
            if a != b { return a > b }
        }
        return false
    }

    private static func versionParts(_ version: String) -> [Int] {
        let cleaned = normalizedVersionString(from: version)
        let head = cleaned.split(separator: "-", maxSplits: 1).first.map(String.init) ?? cleaned
        return head.split(separator: ".").map { Int($0) ?? 0 }
    }

    // MARK: - Check for Updates

    func checkForUpdates() async {
        let repo = Self.normalizeRepo(repository)
        guard repo.split(separator: "/").count == 2 else {
            state = .failed("GitHub 仓库格式不正确，应为 用户名/仓库名（例如 LemonSoda-RPG/LanArk）")
            return
        }
        repository = repo
        state = .checking

        do {
            guard let release = try await fetchLatestMacRelease(repo: repo) else {
                state = .upToDate(latestTag: "暂无 macOS Release（标签需以 macos-v 开头）", checkedAt: Date())
                return
            }
            if Self.isNewerVersion(release.tagName, than: currentVersion) {
                state = .updateAvailable(release)
            } else {
                state = .upToDate(latestTag: release.tagName, checkedAt: Date())
            }
        } catch {
            AppLog.warn("updater", "update check failed: \(error.localizedDescription)")
            state = .failed(error.localizedDescription)
        }
    }

    private func fetchLatestMacRelease(repo: String) async throws -> GitHubReleaseInfo? {
        guard let apiUrl = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=30") else {
            throw NSError(domain: "AppUpdater", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的仓库地址"])
        }

        var request = URLRequest(url: apiUrl)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("LanArk-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "AppUpdater", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法读取服务器响应"])
        }

        if http.statusCode == 200 {
            return try parseLatestMacRelease(from: data, repo: repo)
        }

        if http.statusCode == 403 || http.statusCode == 429 {
            return try await fetchLatestMacReleaseFromAtomFeed(repo: repo)
        }

        if http.statusCode == 404 {
            throw NSError(domain: "AppUpdater", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到该 GitHub 仓库或尚未发布任何 Release"])
        }

        throw NSError(domain: "AppUpdater", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "GitHub 返回错误 (HTTP \(http.statusCode))"])
    }

    private func parseLatestMacRelease(from data: Data, repo: String) throws -> GitHubReleaseInfo? {
        struct AssetDTO: Decodable {
            let name: String
            let browser_download_url: String
            let size: Int64?
        }
        struct ReleaseDTO: Decodable {
            let tag_name: String
            let name: String?
            let body: String?
            let html_url: String?
            let draft: Bool?
            let prerelease: Bool?
            let assets: [AssetDTO]?
        }

        let releases = try JSONDecoder().decode([ReleaseDTO].self, from: data)

        // Filter strictly to non-draft macOS releases (tag starts with `macos-` or `mac-`)
        // so HarmonyOS releases (`v1.0.3`, etc.) never interfere with macOS updates.
        let macReleases = releases.filter { dto in
            dto.draft != true && Self.isMacReleaseTag(dto.tag_name)
        }

        // Pick the highest semantic version among matching macOS releases.
        guard let best = macReleases.max(by: { lhs, rhs in
            Self.isNewerVersion(rhs.tag_name, than: lhs.tag_name)
        }) else {
            return nil
        }

        let assets = best.assets ?? []
        let dmgAsset = assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") })
        let zipAsset = assets.first(where: {
            let lower = $0.name.lowercased()
            return lower.hasSuffix(".zip") && (lower.contains("mac") || lower.contains("osx") || lower.contains("darwin") || lower.contains("lanark"))
        }) ?? assets.first(where: { $0.name.lowercased().hasSuffix(".zip") })

        let chosen = dmgAsset ?? zipAsset

        return GitHubReleaseInfo(
            tagName: best.tag_name,
            displayVersion: Self.normalizedVersionString(from: best.tag_name),
            title: (best.name?.isEmpty == false ? best.name! : best.tag_name),
            notes: (best.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            pageUrl: best.html_url ?? "https://github.com/\(repo)/releases/tag/\(best.tag_name)",
            assetName: chosen?.name,
            assetDownloadUrl: chosen?.browser_download_url,
            assetSizeBytes: chosen?.size
        )
    }

    private func fetchLatestMacReleaseFromAtomFeed(repo: String) async throws -> GitHubReleaseInfo? {
        guard let url = URL(string: "https://github.com/\(repo)/releases.atom") else {
            throw NSError(domain: "AppUpdater", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 Feed 地址"])
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/atom+xml", forHTTPHeaderField: "Accept")
        request.setValue("LanArk-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let xml = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "AppUpdater", code: -3, userInfo: [NSLocalizedDescriptionKey: "请求受限且无法读取 Releases Feed，请稍后再试"])
        }

        // Scan all <entry> blocks and find the newest macOS-tagged release
        var searchStart = xml.startIndex
        var matchingTags: [String] = []
        while let entryStart = xml.range(of: "<entry>", range: searchStart..<xml.endIndex),
              let entryEnd = xml.range(of: "</entry>", range: entryStart.upperBound..<xml.endIndex) {
            let entry = String(xml[entryStart.upperBound..<entryEnd.lowerBound])
            if let tagMarker = entry.range(of: "/releases/tag/"),
               let quoteEnd = entry.range(of: "\"", range: tagMarker.upperBound..<entry.endIndex) {
                let tag = String(entry[tagMarker.upperBound..<quoteEnd.lowerBound])
                if Self.isMacReleaseTag(tag) {
                    matchingTags.append(tag)
                }
            }
            searchStart = entryEnd.upperBound
        }

        guard let bestTag = matchingTags.max(by: { lhs, rhs in
            Self.isNewerVersion(rhs, than: lhs)
        }) else {
            return nil
        }

        return GitHubReleaseInfo(
            tagName: bestTag,
            displayVersion: Self.normalizedVersionString(from: bestTag),
            title: bestTag,
            notes: "（因 GitHub API 匿名限流，仅获取到版本号；可点击下方按钮前往网页下载）",
            pageUrl: "https://github.com/\(repo)/releases/tag/\(bestTag)",
            assetName: nil,
            assetDownloadUrl: nil,
            assetSizeBytes: nil
        )
    }

    // MARK: - Download & Install

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        if case .downloading(let release, _, _, _) = state {
            state = .updateAvailable(release)
        }
    }

    func downloadAndInstall(_ release: GitHubReleaseInfo) {
        guard let urlStr = release.assetDownloadUrl,
              let assetURL = URL(string: urlStr),
              let assetName = release.assetName else {
            state = .failed("该 Release 中未包含 macOS 安装包（.dmg 或 .zip），请点击前往 GitHub 页面手动下载。")
            return
        }

        let currentAppURL = Bundle.main.bundleURL
        guard currentAppURL.pathExtension == "app" else {
            state = .failed("当前是以命令行开发模式（swift run）运行的，无法自动替换 .app；请先打包安装 LanArk.app 后再使用应用内更新。")
            return
        }

        downloadTask?.cancel()
        downloadTask = Task {
            do {
                let totalExpected = release.assetSizeBytes ?? 0
                state = .downloading(release: release, progress: 0, downloadedBytes: 0, totalBytes: totalExpected)

                let stagingDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("LanArkUpdate-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

                let localAssetURL = stagingDir.appendingPathComponent(assetName)
                try await downloadFile(from: assetURL, to: localAssetURL) { [weak self] downloaded, expected in
                    Task { @MainActor in
                        let total = expected > 0 ? expected : totalExpected
                        let pct = total > 0 ? min(max(Double(downloaded) / Double(total), 0), 1) : 0
                        self?.state = .downloading(release: release, progress: pct, downloadedBytes: downloaded, totalBytes: total)
                    }
                }

                try Task.checkCancellation()
                state = .installing(statusText: "正在解压并校验新版应用…")

                let extractedAppURL = try await Task.detached(priority: .userInitiated) {
                    try Self.extractAppBundle(from: localAssetURL, into: stagingDir)
                }.value

                state = .installing(statusText: "正在替换应用并准备重启…")
                try launchReplacementHelper(newAppURL: extractedAppURL, targetAppURL: currentAppURL, stagingDir: stagingDir)

                NSApp.terminate(nil)
            } catch is CancellationError {
                state = .updateAvailable(release)
            } catch {
                AppLog.error("updater", "install failed: \(error.localizedDescription)")
                state = .failed("更新失败：\(error.localizedDescription)")
            }
        }
    }

    private func downloadFile(
        from url: URL,
        to destination: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 300
        request.setValue("LanArk-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (asyncBytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "AppUpdater", code: code, userInfo: [NSLocalizedDescriptionKey: "下载安装包失败 (HTTP \(code))"])
        }

        let expectedLength = response.expectedContentLength
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var downloaded: Int64 = 0
        var lastReport = Date.distantPast

        for try await byte in asyncBytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= 65_536 {
                try handle.write(contentsOf: buffer)
                downloaded += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)

                let now = Date()
                if now.timeIntervalSince(lastReport) >= 0.12 {
                    lastReport = now
                    onProgress(downloaded, expectedLength)
                }
            }
        }

        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            downloaded += Int64(buffer.count)
        }
        onProgress(downloaded, expectedLength)
    }

    private nonisolated static func extractAppBundle(from assetURL: URL, into stagingDir: URL) throws -> URL {
        let lower = assetURL.lastPathComponent.lowercased()
        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

        if lower.hasSuffix(".dmg") {
            let mountPoint = stagingDir.appendingPathComponent("mount", isDirectory: true)
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

            try runProcess("/usr/bin/hdiutil", arguments: [
                "attach", assetURL.path,
                "-nobrowse", "-readonly",
                "-mountpoint", mountPoint.path
            ])

            defer {
                _ = try? runProcess("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path, "-force"])
            }

            guard let appInDmg = findAppBundle(in: mountPoint) else {
                throw NSError(domain: "AppUpdater", code: -10, userInfo: [NSLocalizedDescriptionKey: "DMG 安装包中未找到 .app 应用"])
            }

            let copiedApp = extractDir.appendingPathComponent(appInDmg.lastPathComponent)
            try FileManager.default.copyItem(at: appInDmg, to: copiedApp)
            return copiedApp
        } else if lower.hasSuffix(".zip") {
            try runProcess("/usr/bin/ditto", arguments: ["-xk", assetURL.path, extractDir.path])
            guard let appInZip = findAppBundle(in: extractDir) else {
                throw NSError(domain: "AppUpdater", code: -11, userInfo: [NSLocalizedDescriptionKey: "ZIP 压缩包中未找到 .app 应用"])
            }
            return appInZip
        } else {
            throw NSError(domain: "AppUpdater", code: -12, userInfo: [NSLocalizedDescriptionKey: "不支持的安装包格式：\(assetURL.lastPathComponent)"])
        }
    }

    private nonisolated static func findAppBundle(in directory: URL) -> URL? {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        if let direct = items.first(where: { $0.pathExtension == "app" }) {
            return direct
        }
        for item in items {
            if let nested = findAppBundle(in: item) {
                return nested
            }
        }
        return nil
    }

    @discardableResult
    private nonisolated static func runProcess(_ launchPath: String, arguments: [String]) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        if proc.terminationStatus != 0 {
            let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "进程退出码 \(proc.terminationStatus)"
            throw NSError(domain: "AppUpdater", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return String(data: outData, encoding: .utf8) ?? ""
    }

    private func launchReplacementHelper(newAppURL: URL, targetAppURL: URL, stagingDir: URL) throws {
        let parentDir = targetAppURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            throw NSError(domain: "AppUpdater", code: -13, userInfo: [
                NSLocalizedDescriptionKey: "当前应用所在目录（\(parentDir.path)）没有写入权限，请将 LanArk.app 移动到「应用程序」或用户目录后再试。"
            ])
        }

        let scriptURL = stagingDir.appendingPathComponent("apply_update.sh")
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        #!/bin/sh
        PID="$1"
        NEW_APP="$2"
        TARGET_APP="$3"
        STAGING="$4"

        while kill -0 "$PID" 2>/dev/null; do
            sleep 0.2
        done

        BACKUP_APP="${TARGET_APP}.old_backup"
        rm -rf "$BACKUP_APP"
        if mv "$TARGET_APP" "$BACKUP_APP"; then
            if mv "$NEW_APP" "$TARGET_APP"; then
                rm -rf "$BACKUP_APP"
            else
                mv "$BACKUP_APP" "$TARGET_APP"
                exit 1
            fi
        else
            exit 1
        fi

        open -n "$TARGET_APP"
        rm -rf "$STAGING"
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [scriptURL.path, "\(pid)", newAppURL.path, targetAppURL.path, stagingDir.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }
}
