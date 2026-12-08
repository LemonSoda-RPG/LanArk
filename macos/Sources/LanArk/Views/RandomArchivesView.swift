import SwiftUI

struct RandomArchivesView: View {
    @EnvironmentObject private var appState: AppState
    @State private var pendingDeleteArchive: ArchiveItem? = nil
    @State private var deleteErrorMessage: String? = nil

    private let counts = [6, 12, 24, 48]

    var body: some View {
        GeometryReader { proxy in
            let margin = appState.librarySettings.resolvedHorizontalMargin(for: proxy.size.width)
            Group {
                if appState.isRandomLoading && appState.randomArchives.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在抽取随机档案…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = appState.randomError, appState.randomArchives.isEmpty {
                    ContentUnavailableView {
                        Label("加载失败", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("重试") {
                            Task { await appState.loadRandomArchives() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else if appState.randomArchives.isEmpty {
                    ContentUnavailableView {
                        Label("随机发现", systemImage: "shuffle")
                    } description: {
                        Text("点击右上角“换一批”从档案库中随机抽取。")
                    } actions: {
                        Button("抽一批") {
                            Task { await appState.loadRandomArchives() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 165, maximum: 220), spacing: 16)],
                            spacing: 18
                        ) {
                            ForEach(appState.randomArchives) { archive in
                                ArchiveGridCardView(
                                    archive: archive,
                                    serverUrl: appState.activeProfile?.serverUrl ?? "",
                                    apiKey: appState.activeProfile?.apiKey ?? "",
                                    cropCover: appState.librarySettings.coverCrop
                                )
                                .onTapGesture {
                                    appState.openReader(archive: archive)
                                }
                                .contextMenu {
                                    Button("打开阅读") {
                                        appState.openReader(archive: archive)
                                    }
                                    Button("档案详情与标签") {
                                        appState.openArchiveInfo(archive)
                                    }
                                    Divider()
                                    Button("删除档案", role: .destructive) {
                                        pendingDeleteArchive = archive
                                    }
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
        .navigationTitle("随机发现")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Picker("分类", selection: $appState.randomCategoryId) {
                    Text("全部分类").tag("")
                    ForEach(appState.categories) { cat in
                        Text(cat.name).tag(cat.id)
                    }
                }
                .frame(width: 140)

                Picker("数量", selection: $appState.randomCount) {
                    ForEach(counts, id: \.self) { count in
                        Text("\(count) 本").tag(count)
                    }
                }
                .frame(width: 90)

                Button {
                    Task { await appState.loadRandomArchives() }
                } label: {
                    if appState.isRandomLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("换一批", systemImage: "shuffle")
                    }
                }
                .disabled(appState.isRandomLoading)
            }
        }
        .onChange(of: appState.randomCategoryId) { _, _ in
            Task { await appState.loadRandomArchives() }
        }
        .onChange(of: appState.randomCount) { _, _ in
            Task { await appState.loadRandomArchives() }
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
}
