import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.themePalette) private var palette

    @State private var editingProfileId: String?
    @State private var serverName: String = ""
    @State private var serverUrl: String = ""
    @State private var apiKey: String = ""
    @State private var isTesting: Bool = false
    @State private var statusMessage: String?
    @State private var isErrorStatus: Bool = false

    @State private var coverCacheSizeText: String = "计算中…"
    @State private var readerCacheSizeText: String = "计算中…"
    @State private var offlineSizeText: String = "计算中…"

    private let gridColumnOptions = [0, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
    private let preloadOptions = [0, 1, 2, 3, 5, 8]

    var body: some View {
        Form {
            appearanceSection
            librarySection
            readerSection
            serverSection
            cacheSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(palette.background.ignoresSafeArea())
        .navigationTitle("设置")
        .onAppear {
            loadActiveProfileIntoEditor()
            refreshCacheSizes()
        }
    }

    // MARK: - Appearance & Eye-Care Theme Section

    private var appearanceSection: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 155, maximum: 220), spacing: 10)], spacing: 10) {
                ForEach(AppTheme.allCases) { theme in
                    let selected = appState.librarySettings.theme == theme
                    Button {
                        appState.librarySettings.theme = theme
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                ForEach(Array(theme.palette.previewSwatches.enumerated()), id: \.offset) { _, swatch in
                                    Circle()
                                        .fill(swatch)
                                        .frame(width: 16, height: 16)
                                        .overlay(Circle().stroke(Color.primary.opacity(0.18), lineWidth: 0.75))
                                }
                                Spacer()
                                if selected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(palette.accent)
                                }
                            }

                            Text(theme.label)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.primaryText)

                            Text(theme.subtitle)
                                .font(.caption2)
                                .foregroundStyle(palette.secondaryText)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(selected ? palette.accent : palette.border, lineWidth: selected ? 2 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("护眼主题配色")
        } footer: {
            Text("也可以在主页右上角调色板按钮中随时一键切换主题。")
        }
    }

    // MARK: - Library Layout & Margins Section

    private var librarySection: some View {
        Section {
            Toggle("使用网格布局", isOn: $appState.librarySettings.gridLayout)

            Picker("网格列数", selection: $appState.librarySettings.gridColumns) {
                ForEach(gridColumnOptions, id: \.self) { count in
                    Text(count == 0 ? "自动适应窗口" : "\(count) 列").tag(count)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("主页左右留白")
                    Spacer()
                    Text("\(Int(appState.librarySettings.horizontalMargin)) pt")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $appState.librarySettings.horizontalMargin, in: 0...600, step: 8)
                HStack(spacing: 8) {
                    marginPreset("贴边 0", value: 0)
                    marginPreset("适中 64", value: 64)
                    marginPreset("宽裕 160", value: 160)
                    marginPreset("大屏 300", value: 300)
                    marginPreset("居中 480", value: 480)
                }
            }

            Toggle("封面填充裁剪", isOn: $appState.librarySettings.coverCrop)
            Toggle("隐藏已读完档案", isOn: $appState.librarySettings.hideCompleted)
        } header: {
            Text("主页排布与留白")
        } footer: {
            Text("拖动滑块即可实时调整主页两侧的留白距离，所见即所得。")
        }
    }

    private func marginPreset(_ title: String, value: Double) -> some View {
        Button(title) {
            appState.librarySettings.horizontalMargin = value
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }

    // MARK: - Reader Section

    private var readerSection: some View {
        Section("阅读器偏好") {
            Picker("默认阅读模式", selection: $appState.readerSettings.mode) {
                ForEach(ReaderMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            Picker("翻页方向", selection: $appState.readerSettings.direction) {
                ForEach(ReadingDirection.allCases) { dir in
                    Text(dir.label).tag(dir)
                }
            }

            Toggle("双页模式首页单页显示（封面偏移）", isOn: $appState.readerSettings.doublePageCoverOffset)

            Toggle("最后一页继续翻页时返回主页", isOn: $appState.readerSettings.returnHomeAfterLastPage)

            Picker("后台预加载页数", selection: $appState.readerSettings.preloadPageCount) {
                ForEach(preloadOptions, id: \.self) { count in
                    Text(count == 0 ? "关闭预加载" : "\(count) 页").tag(count)
                }
            }
        }
    }

    // MARK: - Server Section

    private var serverSection: some View {
        Section {
            if !appState.serverProfiles.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("已保存的服务器")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ForEach(appState.serverProfiles) { profile in
                        HStack(spacing: 10) {
                            Image(systemName: appState.activeServerId == profile.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(appState.activeServerId == profile.id ? palette.accent : .secondary)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.body.weight(.medium))
                                Text(profile.serverUrl)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Button("编辑") {
                                editingProfileId = profile.id
                                serverName = profile.name
                                serverUrl = profile.serverUrl
                                apiKey = profile.apiKey
                                statusMessage = nil
                            }
                            .controlSize(.small)

                            if appState.activeServerId != profile.id {
                                Button("切换") {
                                    appState.selectServer(profile.id)
                                    loadActiveProfileIntoEditor()
                                }
                                .controlSize(.small)
                            }

                            Button(role: .destructive) {
                                appState.deleteServer(profile.id)
                                loadActiveProfileIntoEditor()
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("删除服务器配置")
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            HStack {
                Text(editingProfileId == nil ? "新增服务器配置" : "编辑服务器配置")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if editingProfileId != nil {
                    Button("新建服务器") {
                        editingProfileId = nil
                        serverName = ""
                        serverUrl = ""
                        apiKey = ""
                        statusMessage = nil
                    }
                    .controlSize(.small)
                }
            }

            TextField("服务器名称（可选）", text: $serverName, prompt: Text("留空则自动使用服务器名称"))
            TextField("服务器地址", text: $serverUrl, prompt: Text("例如 http://localhost:3000"))
            SecureField("API Key（未开启密码可留空）", text: $apiKey)

            HStack(spacing: 12) {
                Button {
                    Task { await saveAndTest() }
                } label: {
                    if isTesting {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("正在连接…")
                        }
                    } else {
                        Text("验证并保存")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isTesting || serverUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(isErrorStatus ? .red : .green)
                }
            }

            if let info = appState.serverInfo {
                LabeledContent("当前连接服务器") {
                    Text("\(info.name) · v\(info.version)\(info.versionName.isEmpty ? "" : " (\(info.versionName))")")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("LANraragi 服务器")
        } footer: {
            Text("API Key 仅保存在本机 macOS 钥匙串（Keychain）中，不会写入明文配置文件。")
        }
    }

    // MARK: - Cache Section

    private var cacheSection: some View {
        Section {
            LabeledContent("封面缓存", value: coverCacheSizeText)
            LabeledContent("阅读页临时缓存", value: readerCacheSizeText)
            LabeledContent("持久化离线档案", value: offlineSizeText)

            HStack(spacing: 12) {
                Button("清空封面缓存") {
                    ImageDiskCache.shared.clearCoverCaches()
                    refreshCacheSizes()
                }
                Button("清空阅读页缓存") {
                    ImageDiskCache.shared.clearAllReaderCaches()
                    refreshCacheSizes()
                }
            }
        } header: {
            Text("缓存与存储")
        } footer: {
            Text("阅读页缓存会在退出阅读器时自动清理；清空图片缓存不会删除已下载的离线档案。")
        }
    }

    // MARK: - Helpers

    private func loadActiveProfileIntoEditor() {
        if let active = appState.activeProfile {
            editingProfileId = active.id
            serverName = active.name
            serverUrl = active.serverUrl
            apiKey = active.apiKey
        } else {
            editingProfileId = nil
            serverName = ""
            serverUrl = ""
            apiKey = ""
        }
    }

    private func saveAndTest() async {
        isTesting = true
        statusMessage = nil
        isErrorStatus = false
        defer { isTesting = false }

        let profile = ServerProfile(
            id: editingProfileId ?? UUID().uuidString,
            name: serverName,
            serverUrl: serverUrl,
            apiKey: apiKey
        )

        do {
            let info = try await appState.testAndSaveProfile(profile)
            editingProfileId = profile.id
            statusMessage = "已连接 \(info.name) (v\(info.version))"
            isErrorStatus = false
        } catch {
            statusMessage = error.localizedDescription
            isErrorStatus = true
        }
    }

    private func refreshCacheSizes() {
        let coverBytes = ImageDiskCache.shared.coverCacheBytes()
        let readerBytes = ImageDiskCache.shared.readerCacheBytes()
        let offlineBytes = OfflineArchiveStore.shared.totalOfflineBytes()
        coverCacheSizeText = ByteCountFormatter.string(fromByteCount: coverBytes, countStyle: .file)
        readerCacheSizeText = ByteCountFormatter.string(fromByteCount: readerBytes, countStyle: .file)
        offlineSizeText = ByteCountFormatter.string(fromByteCount: offlineBytes, countStyle: .file)
    }
}
