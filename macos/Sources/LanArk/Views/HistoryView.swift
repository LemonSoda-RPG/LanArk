import SwiftUI

struct HistoryView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.themePalette) private var palette
    @State private var onlyInProgress = false
    @State private var pendingDeleteArchive: ArchiveItem? = nil
    @State private var deleteErrorMessage: String? = nil

    private var gridColumns: [GridItem] {
        let fixed = appState.librarySettings.gridColumns
        if fixed >= 2 {
            return Array(repeating: GridItem(.flexible(minimum: 70), spacing: 14), count: fixed)
        }
        return [GridItem(.adaptive(minimum: 165, maximum: 220), spacing: 16)]
    }

    private var items: [ArchiveItem] {
        let base = appState.historyArchives
        if onlyInProgress {
            return base.filter { $0.readingState == 1 }
        }
        return base
    }

    var body: some View {
        GeometryReader { proxy in
            let margin = appState.librarySettings.resolvedHorizontalMargin(for: proxy.size.width)
            Group {
                if items.isEmpty {
                    ContentUnavailableView(
                        onlyInProgress ? "暂无正在阅读的档案" : "暂无阅读历史",
                        systemImage: "clock.arrow.circlepath"
                    )
                } else {
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 18) {
                            ForEach(items) { archive in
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
                                    historyContextMenu(archive)
                                }
                            }
                        }
                        .padding(.horizontal, margin)
                        .padding(.vertical, 20)
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background.ignoresSafeArea())
        .navigationTitle(appState.activeReader == nil ? "阅读历史 (\(items.count))" : "")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Toggle("仅看在读", isOn: $onlyInProgress)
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

    @ViewBuilder
    private func historyContextMenu(_ archive: ArchiveItem) -> some View {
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
