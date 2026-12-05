import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.themePalette) private var palette
    @State private var showAppearancePopover = false
    @State private var pendingDeleteArchive: ArchiveItem? = nil
    @State private var deleteErrorMessage: String? = nil

    private var margin: CGFloat {
        CGFloat(max(0, appState.librarySettings.horizontalMargin))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let notice = appState.libraryNotice {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                    Text(notice)
                        .font(.caption)
                    Spacer()
                }
                .foregroundStyle(palette.secondaryText)
                .padding(.horizontal, margin)
                .padding(.vertical, 6)
                .background(palette.surfaceElevated)
            }

            contentBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background.ignoresSafeArea())
        .navigationTitle(appState.activeReader == nil ? "\(appState.activeCategoryName) (\(appState.totalCount))" : "")
        .searchable(text: $appState.searchText, prompt: "搜索标题或标签…")
        .onChange(of: appState.searchText) { _, _ in
            appState.scheduleSearch()
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Picker("排序字段", selection: $appState.librarySettings.sortMode) {
                        ForEach(LibrarySortMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    Divider()
                    Button {
                        appState.librarySettings.sortAscending = true
                        Task { await appState.refreshLibrary(silent: false) }
                    } label: {
                        Label("升序", systemImage: appState.librarySettings.sortAscending ? "checkmark" : "")
                    }
                    Button {
                        appState.librarySettings.sortAscending = false
                        Task { await appState.refreshLibrary(silent: false) }
                    } label: {
                        Label("降序", systemImage: !appState.librarySettings.sortAscending ? "checkmark" : "")
                    }
                } label: {
                    Label(
                        "\(appState.librarySettings.sortMode.label) \(appState.librarySettings.sortAscending ? "↑" : "↓")",
                        systemImage: "arrow.up.arrow.down"
                    )
                }
                .onChange(of: appState.librarySettings.sortMode) { _, newValue in
                    appState.librarySettings.sortAscending = (newValue != .dateAdded)
                    Task { await appState.refreshLibrary(silent: false) }
                }

                // Quick theme & live margin slider popover
                Button {
                    showAppearancePopover.toggle()
                } label: {
                    Label("外观与留白", systemImage: "paintpalette")
                }
                .help("实时调节护眼主题和主页左右留白")
                .popover(isPresented: $showAppearancePopover, arrowEdge: .bottom) {
                    appearancePopoverContent
                }

                Toggle(isOn: $appState.librarySettings.hideCompleted) {
                    Label("隐藏已读完", systemImage: "eye.slash")
                }
                .help("隐藏已读完的档案")

                Button {
                    appState.librarySettings.gridLayout.toggle()
                } label: {
                    Label(
                        appState.librarySettings.gridLayout ? "切换为列表" : "切换为网格",
                        systemImage: appState.librarySettings.gridLayout ? "list.bullet" : "square.grid.2x2"
                    )
                }
                .help(appState.librarySettings.gridLayout ? "切换为列表布局" : "切换为网格布局")

                Button {
                    Task { await appState.refreshLibrary(silent: false) }
                } label: {
                    if appState.isLibraryRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(appState.isLibraryRefreshing)
                .keyboardShortcut("r", modifiers: .command)
            }
        }
        .confirmationDialog(
            "确定要从 LANraragi 服务器永久删除此档案吗？",
            isPresented: Binding(
                get: { pendingDeleteArchive != nil },
                set: { if !$0 { pendingDeleteArchive = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("永久删除", role: .destructive) {
                if let target = pendingDeleteArchive {
                    pendingDeleteArchive = nil
                    Task {
                        do {
                            try await appState.deleteArchiveOnServer(target.id)
                        } catch {
                            deleteErrorMessage = error.localizedDescription
                        }
                    }
                }
            }
            Button("取消", role: .cancel) {
                pendingDeleteArchive = nil
            }
        } message: {
            Text(pendingDeleteArchive?.title ?? "")
        }
        .alert(
            "删除失败",
            isPresented: Binding(
                get: { deleteErrorMessage != nil },
                set: { if !$0 { deleteErrorMessage = nil } }
            )
        ) {
            Button("确定", role: .cancel) { deleteErrorMessage = nil }
        } message: {
            Text(deleteErrorMessage ?? "")
        }
    }

    private var appearancePopoverContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("护眼主题")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.secondaryText)

                ForEach(AppTheme.allCases) { theme in
                    let isSelected = appState.librarySettings.theme == theme
                    Button {
                        appState.librarySettings.theme = theme
                    } label: {
                        HStack(spacing: 8) {
                            HStack(spacing: 3) {
                                ForEach(Array(theme.palette.previewSwatches.enumerated()), id: \.offset) { _, swatch in
                                    Circle()
                                        .fill(swatch)
                                        .frame(width: 11, height: 11)
                                        .overlay(Circle().stroke(Color.primary.opacity(0.2), lineWidth: 0.5))
                                }
                            }
                            Text(theme.label)
                                .font(.callout)
                                .foregroundStyle(palette.primaryText)
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(palette.accent)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(isSelected ? palette.accent.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("主页左右留白")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                    Text("\(Int(appState.librarySettings.horizontalMargin)) pt")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.primaryText)
                }

                Slider(value: $appState.librarySettings.horizontalMargin, in: 0...600, step: 4)
                    .tint(palette.accent)

                HStack {
                    Text("0 pt")
                    Spacer()
                    Text("600 pt")
                }
                .font(.caption2)
                .foregroundStyle(palette.secondaryText)
            }

            Divider()

            HStack {
                Text("网格列数")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.secondaryText)
                Spacer()
                Picker("", selection: $appState.librarySettings.gridColumns) {
                    Text("自动").tag(0)
                    ForEach(2...12, id: \.self) { count in
                        Text("\(count) 列").tag(count)
                    }
                }
                .labelsHidden()
                .frame(width: 96)
            }
        }
        .padding(14)
        .frame(width: 260)
        .background(palette.surface)
    }


    @ViewBuilder
    private var contentBody: some View {
        if appState.activeProfile == nil {
            ContentUnavailableView {
                Label("尚未配置服务器", systemImage: "server.rack")
            } description: {
                Text("请前往设置页面添加 LANraragi 服务器地址和 API Key。")
            } actions: {
                Button("前往设置") {
                    appState.selectedSection = .settings
                }
                .buttonStyle(.borderedProminent)
            }
        } else if appState.isLibraryLoading && appState.visibleArchives.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在加载档案库…")
                    .foregroundStyle(palette.secondaryText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = appState.libraryError, appState.visibleArchives.isEmpty {
            ContentUnavailableView {
                Label("加载失败", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("重试") {
                    Task { await appState.refreshLibrary(silent: false) }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if appState.visibleArchives.isEmpty {
            ContentUnavailableView("暂无匹配的档案", systemImage: "books.vertical")
        } else if appState.librarySettings.gridLayout {
            gridContent
        } else {
            listContent
        }
    }

    private var gridColumns: [GridItem] {
        let fixed = appState.librarySettings.gridColumns
        if fixed >= 2 {
            return Array(repeating: GridItem(.flexible(minimum: 70), spacing: 14), count: fixed)
        }
        return [GridItem(.adaptive(minimum: 165, maximum: 220), spacing: 16)]
    }

    private var gridContent: some View {
        ScrollView {
            VStack(spacing: 16) {
                LazyVGrid(columns: gridColumns, spacing: 18) {
                    ForEach(appState.visibleArchives) { archive in
                        ArchiveGridCardView(
                            archive: archive,
                            serverUrl: appState.activeProfile?.serverUrl ?? "",
                            apiKey: appState.activeProfile?.apiKey ?? "",
                            cropCover: appState.librarySettings.coverCrop,
                            isBookmarked: appState.isBookmarked(archive.id),
                            onToggleBookmark: {
                                Task { try? await appState.toggleBookmark(archiveId: archive.id) }
                            }
                        )
                        .onTapGesture {
                            appState.openReader(archive: archive)
                        }
                        .contextMenu {
                            archiveContextMenu(archive)
                        }
                        .onAppear {
                            Task { await appState.loadMoreIfNeeded(currentItem: archive) }
                        }
                    }
                }

                if appState.isLoadingMore {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载更多…")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                    .padding(.vertical, 8)
                }
            }
            .padding(.horizontal, margin)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
    }

    private var listContent: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(appState.visibleArchives) { archive in
                    HStack(spacing: 14) {
                        ArchiveCoverView(
                            archiveId: archive.id,
                            serverUrl: appState.activeProfile?.serverUrl ?? "",
                            apiKey: appState.activeProfile?.apiKey ?? "",
                            cropToFill: appState.librarySettings.coverCrop,
                            isNew: archive.displayAsNew,
                            progressRatio: archive.progressRatio,
                            hoverTags: archive.tags
                        )
                        .frame(width: 68, height: 96)

                        VStack(alignment: .leading, spacing: 6) {
                            Text(archive.title)
                                .font(.headline)
                                .foregroundStyle(palette.primaryText)
                                .lineLimit(2)

                            if !archive.displayTags.isEmpty {
                                Text(archive.displayTags)
                                    .font(.caption)
                                    .foregroundStyle(palette.secondaryText)
                                    .lineLimit(1)
                            }

                            HStack(spacing: 10) {
                                Text("\(archive.pageCount) 页")
                                Text("·")
                                Text(archive.progressText)
                            }
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText.opacity(0.85))
                        }

                        Spacer()

                        Button {
                            Task { try? await appState.toggleBookmark(archiveId: archive.id) }
                        } label: {
                            Image(systemName: appState.isBookmarked(archive.id) ? "star.fill" : "star")
                                .foregroundStyle(appState.isBookmarked(archive.id) ? .yellow : palette.secondaryText)
                        }
                        .buttonStyle(.borderless)
                        .help(appState.isBookmarked(archive.id) ? "取消收藏" : "加入收藏")

                        Button {
                            appState.openArchiveInfo(archive)
                        } label: {
                            Image(systemName: "info.circle")
                                .foregroundStyle(palette.secondaryText)
                        }
                        .buttonStyle(.borderless)
                        .help("档案详情与标签")
                    }
                    .padding(12)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(palette.border, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        appState.openReader(archive: archive)
                    }
                    .contextMenu {
                        archiveContextMenu(archive)
                    }
                    .onAppear {
                        Task { await appState.loadMoreIfNeeded(currentItem: archive) }
                    }
                }

                if appState.isLoadingMore {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载更多…")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                    .padding(.vertical, 8)
                }
            }
            .padding(.horizontal, margin)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func archiveContextMenu(_ archive: ArchiveItem) -> some View {
        Button {
            appState.openReader(archive: archive, fromStart: false)
        } label: {
            Label(archive.progress > 0 ? "继续阅读" : "开始阅读", systemImage: "book")
        }
        if archive.progress > 0 {
            Button {
                appState.openReader(archive: archive, fromStart: true)
            } label: {
                Label("从头阅读", systemImage: "arrow.counterclockwise")
            }
        }
        Button {
            appState.openArchiveInfo(archive)
        } label: {
            Label("档案详情与标签", systemImage: "info.circle")
        }

        Divider()

        Button {
            Task { try? await appState.toggleBookmark(archiveId: archive.id) }
        } label: {
            Label(
                appState.isBookmarked(archive.id) ? "取消收藏" : "一键收藏",
                systemImage: appState.isBookmarked(archive.id) ? "star.slash" : "star"
            )
        }

        if !appState.staticCategories.isEmpty {
            Menu("加入 / 移出分类") {
                ForEach(appState.staticCategories) { cat in
                    let inCat = appState.isArchive(archive.id, inCategory: cat.id)
                    Button {
                        Task { try? await appState.toggleArchive(archive.id, inCategory: cat.id) }
                    } label: {
                        Label(cat.name, systemImage: inCat ? "checkmark" : "")
                    }
                }
            }
        }

        if !appState.tankoubons.isEmpty {
            Menu("加入合集 (Tankoubon)") {
                ForEach(appState.tankoubons) { tank in
                    let inTank = tank.archives.contains(archive.id)
                    Button {
                        Task {
                            if inTank {
                                try? await appState.removeArchiveFromTankoubon(tankoubonId: tank.id, archiveId: archive.id)
                            } else {
                                try? await appState.addArchiveToTankoubon(tankoubonId: tank.id, archiveId: archive.id)
                            }
                        }
                    } label: {
                        Label(tank.name, systemImage: inTank ? "checkmark" : "")
                    }
                }
            }
        }

        Divider()

        if let profile = appState.activeProfile {
            Button {
                DownloadManager.shared.startDownload(
                    archive: archive,
                    serverUrl: profile.serverUrl,
                    apiKey: profile.apiKey
                )
            } label: {
                Label(
                    DownloadManager.shared.isDownloaded(archive.id) ? "已离线下载" : "离线下载",
                    systemImage: "arrow.down.circle"
                )
            }
            .disabled(DownloadManager.shared.isDownloaded(archive.id))
        }

        Divider()

        Button(role: .destructive) {
            pendingDeleteArchive = archive
        } label: {
            Label("删除档案", systemImage: "trash")
        }
    }
}

struct ArchiveGridCardView: View {
    @Environment(\.themePalette) private var palette
    let archive: ArchiveItem
    let serverUrl: String
    let apiKey: String
    let cropCover: Bool
    var isBookmarked: Bool = false
    var onToggleBookmark: (() -> Void)? = nil

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                ArchiveCoverView(
                    archiveId: archive.id,
                    serverUrl: serverUrl,
                    apiKey: apiKey,
                    cropToFill: cropCover,
                    isNew: archive.displayAsNew,
                    progressRatio: archive.progressRatio,
                    hoverTags: archive.tags
                )
                .aspectRatio(0.72, contentMode: .fit)

                if let onToggleBookmark, (isBookmarked || isHovered) {
                    Button {
                        onToggleBookmark()
                    } label: {
                        Image(systemName: isBookmarked ? "star.fill" : "star")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isBookmarked ? .yellow : .white)
                            .padding(6)
                            .background(Color.black.opacity(0.55), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(6)
                    .help(isBookmarked ? "取消收藏" : "一键收藏")
                }
            }

            Text(archive.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(palette.primaryText)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                Text("\(archive.pageCount) 页 · \(archive.progressText)")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                Spacer()
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(palette.surface)
                .shadow(color: .black.opacity(isHovered ? 0.14 : 0.05), radius: isHovered ? 6 : 2, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isHovered ? palette.accent.opacity(0.75) : palette.border, lineWidth: 1)
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }
}
