import SwiftUI

struct ArchiveInfoView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var downloadManager = DownloadManager.shared
    let session: ArchiveInfoSession

    @State private var showDeleteConfirm = false
    @State private var isDeleting = false
    @State private var errorMessage: String?

    private var archive: ArchiveItem { session.archive }

    private var activeTask: DownloadTaskItem? {
        downloadManager.task(for: archive.id)
    }

    private var isDownloaded: Bool {
        downloadManager.isDownloaded(archive.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("档案详情")
                    .font(.headline)
                Spacer()
                Button("关闭") {
                    appState.activeInfo = nil
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 18) {
                        ArchiveCoverView(
                            archiveId: archive.id,
                            serverUrl: session.serverUrl,
                            apiKey: appState.activeProfile?.apiKey ?? "",
                            cropToFill: false,
                            isNew: archive.displayAsNew,
                            progressRatio: archive.progressRatio
                        )
                        .frame(width: 160, height: 224)

                        VStack(alignment: .leading, spacing: 10) {
                            Text(archive.title)
                                .font(.title3.weight(.semibold))
                                .textSelection(.enabled)

                            HStack(spacing: 12) {
                                Label("\(archive.pageCount) 页", systemImage: "doc.plaintext")
                                Label(archive.progressText, systemImage: "bookmark")
                                if !archive.fileExtension.isEmpty {
                                    Text(archive.fileExtension.uppercased())
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.15), in: Capsule())
                                }
                            }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                            Text("ID: \(archive.id)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)

                            Spacer(minLength: 4)

                            HStack(spacing: 10) {
                                Button {
                                    openReader(fromStart: false)
                                } label: {
                                    Label(archive.progress > 0 ? "继续阅读" : "开始阅读", systemImage: "book.fill")
                                }
                                .buttonStyle(.borderedProminent)

                                if archive.progress > 0 {
                                    Button {
                                        openReader(fromStart: true)
                                    } label: {
                                        Label("从头阅读", systemImage: "arrow.counterclockwise")
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }

                            if !session.isOffline {
                                HStack(spacing: 8) {
                                    Button {
                                        Task {
                                            do {
                                                try await appState.toggleBookmark(archiveId: archive.id)
                                            } catch {
                                                errorMessage = error.localizedDescription
                                            }
                                        }
                                    } label: {
                                        Label(
                                            appState.isBookmarked(archive.id) ? "已收藏" : "收藏",
                                            systemImage: appState.isBookmarked(archive.id) ? "star.fill" : "star"
                                        )
                                    }
                                    .buttonStyle(.bordered)

                                    if !appState.staticCategories.isEmpty {
                                        Menu {
                                            ForEach(appState.staticCategories) { cat in
                                                let inCat = appState.isArchive(archive.id, inCategory: cat.id)
                                                Button {
                                                    Task { try? await appState.toggleArchive(archive.id, inCategory: cat.id) }
                                                } label: {
                                                    Label(cat.name, systemImage: inCat ? "checkmark" : "")
                                                }
                                            }
                                        } label: {
                                            Label("分类", systemImage: "folder")
                                        }
                                    }

                                    if !appState.tankoubons.isEmpty {
                                        Menu {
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
                                        } label: {
                                            Label("合集", systemImage: "books.vertical.circle")
                                        }
                                    }
                                }

                                downloadControl
                            }
                        }
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 10) {
                        Text("标签（点击可按标签搜索）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)

                        if archive.groupedTags.isEmpty {
                            Text("暂无标签")
                                .foregroundStyle(.tertiary)
                                .font(.callout)
                        } else {
                            ForEach(archive.groupedTags, id: \.namespace) { group in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(group.namespace)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)

                                    FlowLayout(spacing: 6) {
                                        ForEach(group.values, id: \.self) { value in
                                            let fullTag = group.namespace == "其他" ? value : "\(group.namespace):\(value)"
                                            Button {
                                                appState.searchByTag(fullTag)
                                            } label: {
                                                Text(value)
                                                    .font(.caption)
                                                    .padding(.horizontal, 8)
                                                    .padding(.vertical, 4)
                                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                                            }
                                            .buttonStyle(.plain)
                                            .help("搜索标签：\(fullTag)")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Divider()

                    HStack {
                        Spacer()
                        if session.isOffline {
                            Button(role: .destructive) {
                                downloadManager.deleteDownloaded(archive.id)
                                appState.activeInfo = nil
                            } label: {
                                Label("删除本地离线档案", systemImage: "trash")
                            }
                        } else {
                            Button(role: .destructive) {
                                showDeleteConfirm = true
                            } label: {
                                Label(isDeleting ? "正在删除…" : "从服务器删除档案", systemImage: "trash")
                            }
                            .disabled(isDeleting)
                        }
                    }
                }
                .padding()
            }
        }
        .frame(width: 620, height: 550)
        .confirmationDialog(
            "确定要从 LANraragi 服务器永久删除此档案吗？",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("永久删除", role: .destructive) {
                Task {
                    isDeleting = true
                    do {
                        try await appState.deleteArchiveOnServer(archive.id)
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                    isDeleting = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(archive.title)
        }
    }

    @ViewBuilder
    private var downloadControl: some View {
        if let task = activeTask, task.status == .downloading || task.status == .queued {
            HStack(spacing: 8) {
                ProgressView(value: task.progressRatio)
                    .frame(width: 140)
                Text("\(task.completedPages)/\(max(task.totalPages, archive.pageCount))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("取消") {
                    downloadManager.cancelAndRemove(archive.id)
                }
                .controlSize(.small)
            }
        } else if isDownloaded {
            HStack(spacing: 8) {
                Label("已离线缓存", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
                Button("删除离线") {
                    downloadManager.deleteDownloaded(archive.id)
                }
                .controlSize(.small)
            }
        } else if let profile = appState.activeProfile {
            Button {
                downloadManager.startDownload(
                    archive: archive,
                    serverUrl: profile.serverUrl,
                    apiKey: profile.apiKey
                )
            } label: {
                Label("离线下载", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.bordered)
        }
    }

    private func openReader(fromStart: Bool) {
        appState.activeInfo = nil
        if session.isOffline, let manifest = OfflineArchiveStore.shared.loadManifest(archive.id) {
            appState.openOfflineReader(manifest: manifest, fromStart: fromStart)
        } else {
            appState.openReader(archive: archive, fromStart: fromStart)
        }
    }
}

/// Simple wrapping horizontal layout for tag chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 500
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth && x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX && x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
