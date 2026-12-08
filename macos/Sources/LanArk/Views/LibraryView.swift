import AppKit
import SwiftUI

struct LibraryView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.themePalette) private var palette
    @State private var showAppearancePopover = false
    @State private var pendingDeleteArchive: ArchiveItem? = nil
    @State private var deleteErrorMessage: String? = nil

    // Multi-select & batch operations
    @State private var isSelectionMode = false
    @State private var selectedArchiveIds: Set<String> = []
    @State private var lastSelectedArchiveId: String? = nil
    @State private var isBatchOperating = false
    @State private var batchProgressText: String? = nil
    @State private var batchStatusBanner: String? = nil
    @State private var showBatchDeleteConfirm = false
    @State private var showNewTankSheet = false
    @State private var newTankName = ""

    private var selectedOrderedIds: [String] {
        let ordered = appState.visibleArchives.map(\.id).filter { selectedArchiveIds.contains($0) }
        let orderedSet = Set(ordered)
        let extras = selectedArchiveIds.filter { !orderedSet.contains($0) }
        return ordered + extras
    }

    private var allVisibleSelected: Bool {
        !appState.visibleArchives.isEmpty && appState.visibleArchives.allSatisfy { selectedArchiveIds.contains($0.id) }
    }

    private var currentStaticCategory: CategoryItem? {
        guard !appState.activeCategoryId.isEmpty else { return nil }
        return appState.staticCategories.first { $0.id == appState.activeCategoryId }
    }

    var body: some View {
        GeometryReader { proxy in
            let margin = appState.librarySettings.resolvedHorizontalMargin(for: proxy.size.width)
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

                if isSelectionMode {
                    batchActionBar(margin: margin)
                    Divider()
                }

                if let banner = batchStatusBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(palette.accent)
                        Text(banner)
                            .font(.caption)
                            .foregroundStyle(palette.primaryText)
                        Spacer()
                        Button {
                            batchStatusBanner = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundStyle(palette.secondaryText)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, max(margin, 16))
                    .padding(.vertical, 7)
                    .background(palette.surfaceElevated)
                    Divider()
                }

                contentBody(margin: margin)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background.ignoresSafeArea())
        .navigationTitle(appState.activeReader == nil ? "\(appState.activeCategoryName) (\(appState.totalCount))" : "")
        .searchable(text: $appState.searchText, prompt: "搜索标题或标签…")
        .onChange(of: appState.searchText) { _, _ in
            appState.scheduleSearch()
        }
        .onChange(of: appState.selectedSection) { _, _ in
            exitSelectionMode()
        }
        .onChange(of: appState.activeServerId) { _, _ in
            exitSelectionMode()
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    if isSelectionMode {
                        exitSelectionMode()
                    } else {
                        isSelectionMode = true
                        batchStatusBanner = nil
                    }
                } label: {
                    Label(
                        isSelectionMode ? "完成多选" : "多选",
                        systemImage: isSelectionMode ? "checkmark.circle.fill" : "checkmark.circle"
                    )
                }
                .help(isSelectionMode ? "退出批量多选模式" : "批量多选管理（也可按住 ⌘ 点击卡片）")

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
        .confirmationDialog(
            "确定要从 LANraragi 服务器永久删除选中的 \(selectedArchiveIds.count) 个项目吗？",
            isPresented: $showBatchDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("永久删除 \(selectedArchiveIds.count) 项", role: .destructive) {
                let ids = selectedOrderedIds
                Task { await performBatchDelete(ids: ids) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(batchDeletePreviewMessage)
        }
        .sheet(isPresented: $showNewTankSheet) {
            newTankoubonSheet
        }
        .alert(
            "操作提示",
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

    // MARK: - Batch Action Bar

    private func batchActionBar(margin: CGFloat) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Text("已选 \(selectedArchiveIds.count) 项")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.primaryText)

                Button(allVisibleSelected ? "取消全选" : "全选当前 (\(appState.visibleArchives.count))") {
                    if allVisibleSelected {
                        selectedArchiveIds.removeAll()
                        lastSelectedArchiveId = nil
                    } else {
                        selectedArchiveIds = Set(appState.visibleArchives.map(\.id))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBatchOperating || appState.visibleArchives.isEmpty)
            }

            Spacer()

            if isBatchOperating {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(batchProgressText ?? "正在批量处理…")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
            } else {
                // Batch Add to Tankoubon
                Menu {
                    if appState.tankoubons.isEmpty {
                        Text("暂无现有合集")
                    } else {
                        ForEach(appState.tankoubons) { tank in
                            Button {
                                let ids = selectedOrderedIds
                                Task { await performBatchAddToTankoubon(ids: ids, tank: tank) }
                            } label: {
                                Label(tank.name, systemImage: "books.vertical")
                            }
                        }
                    }
                    Divider()
                    Button {
                        newTankName = ""
                        showNewTankSheet = true
                    } label: {
                        Label("新建合集并加入…", systemImage: "plus.circle")
                    }
                } label: {
                    Label("加入合集", systemImage: "books.vertical")
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .disabled(selectedArchiveIds.isEmpty)

                // Batch Category
                Menu {
                    if let currentCat = currentStaticCategory {
                        Button {
                            let ids = selectedOrderedIds
                            Task { await performBatchCategory(ids: ids, category: currentCat, add: false) }
                        } label: {
                            Label("移出当前分类（\(currentCat.name)）", systemImage: "folder.badge.minus")
                        }
                        Divider()
                    }

                    if appState.staticCategories.isEmpty {
                        Text("暂无静态分类")
                    } else {
                        Menu("加入分类") {
                            ForEach(appState.staticCategories) { cat in
                                Button {
                                    let ids = selectedOrderedIds
                                    Task { await performBatchCategory(ids: ids, category: cat, add: true) }
                                } label: {
                                    Label(cat.name, systemImage: "folder.badge.plus")
                                }
                            }
                        }

                        Menu("移出分类") {
                            ForEach(appState.staticCategories) { cat in
                                Button {
                                    let ids = selectedOrderedIds
                                    Task { await performBatchCategory(ids: ids, category: cat, add: false) }
                                } label: {
                                    Label(cat.name, systemImage: "folder.badge.minus")
                                }
                            }
                        }
                    }
                } label: {
                    Label("分类", systemImage: "folder")
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .disabled(selectedArchiveIds.isEmpty)

                // Batch Bookmark
                Menu {
                    Button {
                        let ids = selectedOrderedIds
                        Task { await performBatchBookmark(ids: ids, bookmarked: true) }
                    } label: {
                        Label("加入收藏", systemImage: "star.fill")
                    }
                    Button {
                        let ids = selectedOrderedIds
                        Task { await performBatchBookmark(ids: ids, bookmarked: false) }
                    } label: {
                        Label("取消收藏", systemImage: "star.slash")
                    }
                } label: {
                    Label("收藏", systemImage: "star")
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .disabled(selectedArchiveIds.isEmpty)

                // Batch Delete
                Button(role: .destructive) {
                    showBatchDeleteConfirm = true
                } label: {
                    Label("删除", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)
                .disabled(selectedArchiveIds.isEmpty)

                Button("完成") {
                    exitSelectionMode()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, max(margin, 16))
        .padding(.vertical, 9)
        .background(palette.surface)
    }

    private var newTankoubonSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建合集并加入")
                .font(.headline)
            Text("将已选中的普通档案（共 \(selectedOrderedIds.filter { !LanraragiApiClient.isTankoubonId($0) }.count) 项）加入新建合集。")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("请输入合集名称", text: $newTankName)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消") {
                    showNewTankSheet = false
                }
                Button("创建并加入") {
                    let name = newTankName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let ids = selectedOrderedIds
                    showNewTankSheet = false
                    Task { await performBatchCreateTankoubon(name: name, ids: ids) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(newTankName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private var batchDeletePreviewMessage: String {
        let matched = appState.visibleArchives.filter { selectedArchiveIds.contains($0.id) }
        let previewTitles = matched.prefix(3).map(\.title)
        if matched.count > 3 {
            return previewTitles.joined(separator: "\n") + "\n…等共 \(selectedArchiveIds.count) 项，删除后无法恢复。"
        }
        return previewTitles.joined(separator: "\n")
    }

    // MARK: - Selection & Batch Actions

    private func exitSelectionMode() {
        isSelectionMode = false
        selectedArchiveIds.removeAll()
        lastSelectedArchiveId = nil
    }

    private func handleArchiveTap(_ archive: ArchiveItem) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if !isSelectionMode {
                isSelectionMode = true
                batchStatusBanner = nil
            }
            toggleSelection(archive.id)
            return
        }

        if isSelectionMode {
            if flags.contains(.shift),
               let anchorId = lastSelectedArchiveId,
               let startIdx = appState.visibleArchives.firstIndex(where: { $0.id == anchorId }),
               let endIdx = appState.visibleArchives.firstIndex(where: { $0.id == archive.id }) {
                let low = min(startIdx, endIdx)
                let high = max(startIdx, endIdx)
                for idx in low...high {
                    selectedArchiveIds.insert(appState.visibleArchives[idx].id)
                }
                lastSelectedArchiveId = archive.id
            } else {
                toggleSelection(archive.id)
            }
            return
        }

        appState.openReader(archive: archive)
    }

    private func toggleSelection(_ archiveId: String) {
        if selectedArchiveIds.contains(archiveId) {
            selectedArchiveIds.remove(archiveId)
        } else {
            selectedArchiveIds.insert(archiveId)
        }
        lastSelectedArchiveId = archiveId
    }

    private func performBatchBookmark(ids: [String], bookmarked: Bool) async {
        isBatchOperating = true
        batchStatusBanner = nil
        batchProgressText = bookmarked ? "正在加入收藏…" : "正在取消收藏…"
        let res = await appState.batchSetBookmark(archiveIds: ids, bookmarked: bookmarked) { done, total in
            batchProgressText = "\(bookmarked ? "加入收藏" : "取消收藏") \(done)/\(total)…"
        }
        isBatchOperating = false
        batchProgressText = nil

        if res.failed > 0 {
            deleteErrorMessage = "成功 \(res.succeeded) 项，失败 \(res.failed) 项。\(res.lastError ?? "")"
        } else {
            batchStatusBanner = bookmarked ? "已将 \(res.succeeded) 项加入收藏" : "已将 \(res.succeeded) 项移出收藏"
            exitSelectionMode()
        }
    }

    private func performBatchCategory(ids: [String], category: CategoryItem, add: Bool) async {
        isBatchOperating = true
        batchStatusBanner = nil
        batchProgressText = add ? "正在加入分类「\(category.name)」…" : "正在移出分类「\(category.name)」…"
        let res = await appState.batchModifyCategory(archiveIds: ids, categoryId: category.id, add: add) { done, total in
            batchProgressText = "\(add ? "加入" : "移出")「\(category.name)」 \(done)/\(total)…"
        }
        isBatchOperating = false
        batchProgressText = nil

        if res.failed > 0 {
            deleteErrorMessage = "成功 \(res.succeeded) 项，失败 \(res.failed) 项。\(res.lastError ?? "")"
        } else {
            batchStatusBanner = add
                ? "已将 \(res.succeeded) 项加入分类「\(category.name)」"
                : "已将 \(res.succeeded) 项移出分类「\(category.name)」"
            exitSelectionMode()
        }
    }

    private func performBatchAddToTankoubon(ids: [String], tank: TankoubonItem) async {
        isBatchOperating = true
        batchStatusBanner = nil
        batchProgressText = "正在加入合集「\(tank.name)」…"
        let res = await appState.batchAddToTankoubon(archiveIds: ids, tankoubonId: tank.id) { done, total in
            batchProgressText = "加入「\(tank.name)」 \(done)/\(total)…"
        }
        isBatchOperating = false
        batchProgressText = nil

        if res.succeeded == 0 && res.lastError != nil {
            deleteErrorMessage = res.lastError
        } else if res.failed > 0 {
            deleteErrorMessage = "成功加入 \(res.succeeded) 项，失败 \(res.failed) 项。\(res.lastError ?? "")"
        } else {
            let skipNote = res.skippedTanks > 0 ? "（已跳过 \(res.skippedTanks) 个合集本身）" : ""
            batchStatusBanner = "已将 \(res.succeeded) 个档案加入合集「\(tank.name)」\(skipNote)"
            exitSelectionMode()
        }
    }

    private func performBatchCreateTankoubon(name: String, ids: [String]) async {
        isBatchOperating = true
        batchStatusBanner = nil
        batchProgressText = "正在创建合集「\(name)」…"
        do {
            let res = try await appState.batchCreateTankoubonAndAdd(name: name, archiveIds: ids) { done, total in
                batchProgressText = "加入「\(name)」 \(done)/\(total)…"
            }
            isBatchOperating = false
            batchProgressText = nil
            if res.failed > 0 {
                deleteErrorMessage = "合集已创建，成功加入 \(res.succeeded) 项，失败 \(res.failed) 项。\(res.lastError ?? "")"
            } else {
                let skipNote = res.skippedTanks > 0 ? "（已跳过 \(res.skippedTanks) 个合集本身）" : ""
                batchStatusBanner = "已创建合集「\(name)」并加入 \(res.succeeded) 个档案\(skipNote)"
                exitSelectionMode()
            }
        } catch {
            isBatchOperating = false
            batchProgressText = nil
            deleteErrorMessage = error.localizedDescription
        }
    }

    private func performBatchDelete(ids: [String]) async {
        isBatchOperating = true
        batchStatusBanner = nil
        batchProgressText = "正在删除…"
        let res = await appState.batchDeleteArchives(archiveIds: ids) { done, total in
            batchProgressText = "正在删除 \(done)/\(total)…"
        }
        isBatchOperating = false
        batchProgressText = nil

        if res.failed > 0 {
            deleteErrorMessage = "已删除 \(res.succeeded) 项，失败 \(res.failed) 项。\(res.lastError ?? "")"
            selectedArchiveIds = selectedArchiveIds.filter { id in
                appState.archives.contains { $0.id == id }
            }
        } else {
            batchStatusBanner = "已永久删除 \(res.succeeded) 项"
            exitSelectionMode()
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
                    Text("\(Int(appState.librarySettings.horizontalMarginPercent))%（内容 \(appState.librarySettings.contentWidthPercent)%）")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.primaryText)
                }

                Slider(
                    value: $appState.librarySettings.horizontalMarginPercent,
                    in: LibrarySettings.minHorizontalMarginPercent...LibrarySettings.maxHorizontalMarginPercent,
                    step: 1
                )
                .tint(palette.accent)

                HStack {
                    Text("0%（满宽）")
                    Spacer()
                    Text("30%（居中）")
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
    private func contentBody(margin: CGFloat) -> some View {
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
            gridContent(margin: margin)
        } else {
            listContent(margin: margin)
        }
    }

    private var gridColumns: [GridItem] {
        let fixed = appState.librarySettings.gridColumns
        if fixed >= 2 {
            return Array(repeating: GridItem(.flexible(minimum: 70), spacing: 14), count: fixed)
        }
        return [GridItem(.adaptive(minimum: 165, maximum: 220), spacing: 16)]
    }

    private func gridContent(margin: CGFloat) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                LazyVGrid(columns: gridColumns, spacing: 18) {
                    ForEach(appState.visibleArchives) { archive in
                        let isSelected = selectedArchiveIds.contains(archive.id)
                        ArchiveGridCardView(
                            archive: archive,
                            serverUrl: appState.activeProfile?.serverUrl ?? "",
                            apiKey: appState.activeProfile?.apiKey ?? "",
                            cropCover: appState.librarySettings.coverCrop,
                            isBookmarked: appState.isBookmarked(archive.id),
                            isSelectionMode: isSelectionMode,
                            isSelected: isSelected,
                            onToggleBookmark: {
                                Task { try? await appState.toggleBookmark(archiveId: archive.id) }
                            }
                        )
                        .onTapGesture {
                            handleArchiveTap(archive)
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

    private func listContent(margin: CGFloat) -> some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(appState.visibleArchives) { archive in
                    let isSelected = selectedArchiveIds.contains(archive.id)
                    HStack(spacing: 14) {
                        if isSelectionMode {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 18))
                                .foregroundStyle(isSelected ? palette.accent : palette.secondaryText)
                        }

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

                        if !isSelectionMode {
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
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(isSelected ? palette.accent.opacity(0.10) : palette.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(isSelected ? palette.accent : palette.border, lineWidth: isSelected ? 2 : 1)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        handleArchiveTap(archive)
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
            if !isSelectionMode {
                isSelectionMode = true
                batchStatusBanner = nil
            }
            selectedArchiveIds.insert(archive.id)
            lastSelectedArchiveId = archive.id
        } label: {
            Label("多选此项", systemImage: "checkmark.circle")
        }

        Divider()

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

        if !appState.tankoubons.isEmpty && !LanraragiApiClient.isTankoubonId(archive.id) {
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
    var isSelectionMode: Bool = false
    var isSelected: Bool = false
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
                    hoverTags: isSelectionMode ? nil : archive.tags
                )
                .aspectRatio(0.72, contentMode: .fit)

                if isSelectionMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isSelected ? palette.accent : .white)
                        .background(
                            Circle()
                                .fill(isSelected ? Color.white : Color.black.opacity(0.45))
                                .padding(2)
                        )
                        .padding(6)
                } else if let onToggleBookmark, (isBookmarked || isHovered) {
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
                .fill(isSelected ? palette.accent.opacity(0.10) : palette.surface)
                .shadow(color: .black.opacity(isHovered ? 0.14 : 0.05), radius: isHovered ? 6 : 2, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(
                    isSelected ? palette.accent : (isHovered ? palette.accent.opacity(0.75) : palette.border),
                    lineWidth: isSelected ? 2.5 : 1
                )
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }
}
