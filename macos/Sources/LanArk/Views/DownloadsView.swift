import SwiftUI

struct DownloadedArchivesView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var downloadManager = DownloadManager.shared

    var body: some View {
        Group {
            if downloadManager.downloadedArchives.isEmpty {
                ContentUnavailableView(
                    "暂无离线档案",
                    systemImage: "arrow.down.circle",
                    description: Text("在档案右键菜单或详情页点击“离线下载”即可离线阅读。")
                )
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 165, maximum: 220), spacing: 14)],
                        spacing: 16
                    ) {
                        ForEach(downloadManager.downloadedArchives) { manifest in
                            ArchiveGridCardView(
                                archive: manifest.archive,
                                serverUrl: manifest.serverUrl,
                                apiKey: "",
                                cropCover: appState.librarySettings.coverCrop
                            )
                            .onTapGesture {
                                appState.openOfflineReader(manifest: manifest)
                            }
                            .contextMenu {
                                Button("离线阅读") {
                                    appState.openOfflineReader(manifest: manifest)
                                }
                                Button("从头离线阅读") {
                                    appState.openOfflineReader(manifest: manifest, fromStart: true)
                                }
                                Button("详情") {
                                    appState.openArchiveInfo(
                                        manifest.archive,
                                        isOffline: true,
                                        serverUrl: manifest.serverUrl
                                    )
                                }
                                Divider()
                                Button("删除离线档案", role: .destructive) {
                                    downloadManager.deleteDownloaded(manifest.archive.id)
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
        .navigationTitle("已下载 (\(downloadManager.downloadedArchives.count))")
        .onAppear {
            downloadManager.reloadDownloaded()
        }
    }
}

struct DownloadManagerView: View {
    @ObservedObject private var downloadManager = DownloadManager.shared

    var body: some View {
        Group {
            if downloadManager.tasks.isEmpty {
                ContentUnavailableView(
                    "暂无下载任务",
                    systemImage: "tray"
                )
            } else {
                List(downloadManager.tasks) { task in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(task.archive.title)
                                .font(.headline)
                                .lineLimit(1)
                            Spacer()
                            Text(task.status.rawValue)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(statusColor(task.status))
                        }

                        HStack(spacing: 10) {
                            ProgressView(value: task.progressRatio)
                            Text("\(task.completedPages)/\(max(task.totalPages, task.archive.pageCount)) 页")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 72, alignment: .trailing)
                        }

                        if !task.errorMessage.isEmpty {
                            Text(task.errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        HStack {
                            Spacer()
                            if task.status == .failed {
                                Button("重试") {
                                    downloadManager.retryDownload(task.id)
                                }
                                .controlSize(.small)
                            }
                            if task.status == .downloading || task.status == .queued {
                                Button("取消") {
                                    downloadManager.cancelAndRemove(task.id)
                                }
                                .controlSize(.small)
                            } else {
                                Button("移除记录") {
                                    downloadManager.cancelAndRemove(task.id)
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("下载管理")
    }

    private func statusColor(_ status: DownloadTaskStatus) -> Color {
        switch status {
        case .queued: return .secondary
        case .downloading: return .accentColor
        case .completed: return .green
        case .failed: return .red
        }
    }
}
