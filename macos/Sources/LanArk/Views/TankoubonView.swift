import AppKit
import SwiftUI

struct TankoubonView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showCreateSheet = false
    @State private var newTankName = ""
    @State private var createError: String?

    var body: some View {
        Group {
            if let tankId = appState.selectedTankoubonId {
                TankoubonDetailView(tankId: tankId) {
                    appState.closeTankoubonDetail()
                }
            } else {
                listBody
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            createTankSheet
        }
    }

    @ViewBuilder
    private var listBody: some View {
        Group {
            if appState.isTankoubonsLoading && appState.tankoubons.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载合集…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = appState.tankoubonsError, appState.tankoubons.isEmpty {
                ContentUnavailableView {
                    Label("加载失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(err)
                } actions: {
                    Button("重试") {
                        Task { await appState.loadTankoubons() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if appState.tankoubons.isEmpty {
                ContentUnavailableView {
                    Label("暂无合集 (Tankoubon)", systemImage: "books.vertical.circle")
                } description: {
                    Text("点击右上角“新建合集”将系列漫画整理到一起，支持合集连读。")
                } actions: {
                    Button("新建合集") {
                        newTankName = ""
                        createError = nil
                        showCreateSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 180, maximum: 230), spacing: 14)],
                        spacing: 16
                    ) {
                        ForEach(appState.tankoubons) { tank in
                            TankoubonCardView(
                                tank: tank,
                                serverUrl: appState.activeProfile?.serverUrl ?? "",
                                apiKey: appState.activeProfile?.apiKey ?? ""
                            )
                            .onTapGesture {
                                appState.selectedTankoubonId = tank.id
                            }
                            .contextMenu {
                                Button("查看合集") {
                                    appState.selectedTankoubonId = tank.id
                                }
                                Divider()
                                Button("删除合集", role: .destructive) {
                                    Task { try? await appState.deleteTankoubon(id: tank.id) }
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
        .navigationTitle("合集 (\(appState.tankoubons.count))")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    newTankName = ""
                    createError = nil
                    showCreateSheet = true
                } label: {
                    Label("新建合集", systemImage: "plus")
                }

                Button {
                    Task { await appState.loadTankoubons() }
                } label: {
                    if appState.isTankoubonsLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(appState.isTankoubonsLoading)
            }
        }
    }

    private var createTankSheet: some View {
        VStack(spacing: 16) {
            Text("新建合集 (Tankoubon)")
                .font(.headline)

            TextField("合集名称", text: $newTankName, prompt: Text("输入系列或单行本合集名称"))
                .textFieldStyle(.roundedBorder)

            if let createError {
                Text(createError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("取消") { showCreateSheet = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("创建") {
                    Task {
                        do {
                            let createdId = try await appState.createTankoubon(
                                name: newTankName.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                            showCreateSheet = false
                            if !createdId.isEmpty {
                                appState.selectedTankoubonId = createdId
                            }
                        } catch {
                            createError = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(newTankName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

struct TankoubonCardView: View {
    let tank: TankoubonItem
    let serverUrl: String
    let apiKey: String

    @State private var coverImage: NSImage?
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                GeometryReader { geo in
                    ZStack {
                        Color.secondary.opacity(0.12)
                        if let coverImage {
                            Image(nsImage: coverImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                        } else {
                            Image(systemName: "books.vertical")
                                .font(.system(size: 28))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .aspectRatio(0.72, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                Text("\(tank.archives.count) 卷")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.68), in: Capsule())
                    .padding(6)
            }

            Text(tank.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !tank.summary.isEmpty {
                Text(tank.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: .black.opacity(isHovered ? 0.16 : 0.06), radius: isHovered ? 6 : 2, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isHovered ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.15), lineWidth: 1)
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
        .task(id: "\(serverUrl)|tank|\(tank.id)") {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        let cacheKey = "tank_\(tank.id)"
        if let mem = ImageDiskCache.shared.cachedCoverInMemory(serverUrl: serverUrl, archiveId: cacheKey) {
            coverImage = mem
            return
        }
        if let disk = await ImageDiskCache.shared.loadCoverAsync(serverUrl: serverUrl, archiveId: cacheKey) {
            coverImage = disk
            return
        }
        guard !serverUrl.isEmpty else { return }
        if let client = try? LanraragiApiClient(serverUrl: serverUrl, apiKey: apiKey),
           let data = try? await RequestConcurrencyLimiter.covers.withPermit({
               try await client.fetchTankoubonThumbnail(id: tank.id)
           }),
           !Task.isCancelled,
           let img = await ImageDiskCache.shared.saveCoverAsync(data, serverUrl: serverUrl, archiveId: cacheKey) {
            coverImage = img
        }
    }
}

struct TankoubonDetailView: View {
    @EnvironmentObject private var appState: AppState
    let tankId: String
    let onBack: () -> Void

    @State private var detail: TankoubonItem?
    @State private var aggregatedTags: [String] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    @State private var showEditSheet = false
    @State private var editName = ""
    @State private var editSummary = ""
    @State private var editTags = ""
    @State private var showDeleteConfirm = false

    private var volumes: [ArchiveItem] {
        detail?.fullData ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            if isLoading && detail == nil {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在加载合集详情…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, detail == nil {
                ContentUnavailableView {
                    Label("加载失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("重试") { Task { await loadDetail() } }
                        .buttonStyle(.borderedProminent)
                }
            } else if let detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        headerSection(detail)

                        if !aggregatedTags.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("合集标签（点击搜索）")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                FlowLayout(spacing: 6) {
                                    ForEach(aggregatedTags.prefix(40), id: \.self) { tag in
                                        Button {
                                            appState.searchByTag(tag)
                                        } label: {
                                            Text(tag)
                                                .font(.caption)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 4)
                                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 10) {
                            Text("收录卷次 (\(volumes.count))")
                                .font(.headline)

                            if volumes.isEmpty {
                                Text("该合集暂无档案。可在档案库中右键任意档案选择“加入合集”。")
                                    .foregroundStyle(.secondary)
                                    .font(.callout)
                                    .padding(.vertical, 12)
                            } else {
                                ForEach(Array(volumes.enumerated()), id: \.element.id) { idx, archive in
                                    volumeRow(archive, index: idx, tankName: detail.name)
                                }
                            }
                        }
                    }
                    .padding(18)
                }
            }
        }
        .navigationTitle(detail?.name ?? "合集详情")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    onBack()
                } label: {
                    Label("返回合集", systemImage: "chevron.left")
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if let detail {
                    Button {
                        editName = detail.name
                        editSummary = detail.summary
                        editTags = detail.tags
                        showEditSheet = true
                    } label: {
                        Label("编辑信息", systemImage: "pencil")
                    }

                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label("删除合集", systemImage: "trash")
                    }
                }
            }
        }
        .task(id: tankId) {
            await loadDetail()
        }
        .sheet(isPresented: $showEditSheet) {
            editTankSheet
        }
        .confirmationDialog("确定删除此合集吗？（不会删除里面的档案文件）", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("删除合集", role: .destructive) {
                Task {
                    try? await appState.deleteTankoubon(id: tankId)
                    onBack()
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func headerSection(_ detail: TankoubonItem) -> some View {
        HStack(alignment: .top, spacing: 18) {
            TankoubonCardView(
                tank: detail,
                serverUrl: appState.activeProfile?.serverUrl ?? "",
                apiKey: appState.activeProfile?.apiKey ?? ""
            )
            .frame(width: 150)

            VStack(alignment: .leading, spacing: 10) {
                Text(detail.name)
                    .font(.title2.weight(.bold))

                if !detail.summary.isEmpty {
                    Text(detail.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Text("共 \(volumes.count) 卷 · ID: \(detail.id)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)

                HStack(spacing: 10) {
                    if let first = volumes.first {
                        let continueIndex = volumes.firstIndex(where: { $0.readingState == 1 }) ?? 0
                        Button {
                            appState.openReader(
                                archive: volumes[continueIndex],
                                fromStart: false,
                                tankoubonName: detail.name,
                                tankoubonVolumes: volumes,
                                tankoubonIndex: continueIndex
                            )
                        } label: {
                            Label(
                                continueIndex > 0 || first.progress > 0 ? "继续连读（第 \(continueIndex + 1) 卷）" : "开始连读",
                                systemImage: "book.fill"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Button {
                        Task { await loadDetail() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private func volumeRow(_ archive: ArchiveItem, index: Int, tankName: String) -> some View {
        HStack(spacing: 14) {
            Text("#\(index + 1)")
                .font(.caption.monospacedDigit().weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 30)

            ArchiveCoverView(
                archiveId: archive.id,
                serverUrl: appState.activeProfile?.serverUrl ?? "",
                apiKey: appState.activeProfile?.apiKey ?? "",
                cropToFill: true,
                isNew: archive.displayAsNew,
                progressRatio: archive.progressRatio,
                hoverTags: archive.tags
            )
            .frame(width: 54, height: 76)

            VStack(alignment: .leading, spacing: 4) {
                Text(archive.title)
                    .font(.headline)
                    .lineLimit(2)
                Text("\(archive.pageCount) 页 · \(archive.progressText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                Button {
                    Task { await moveVolume(from: index, offset: -1) }
                } label: {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)
                .help("上移")

                Button {
                    Task { await moveVolume(from: index, offset: 1) }
                } label: {
                    Image(systemName: "arrow.down")
                }
                .buttonStyle(.borderless)
                .disabled(index >= volumes.count - 1)
                .help("下移")

                Button("阅读") {
                    appState.openReader(
                        archive: archive,
                        fromStart: false,
                        tankoubonName: tankName,
                        tankoubonVolumes: volumes,
                        tankoubonIndex: index
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(role: .destructive) {
                    Task {
                        try? await appState.removeArchiveFromTankoubon(tankoubonId: tankId, archiveId: archive.id)
                        await loadDetail()
                    }
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("移出合集")
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture {
            appState.openReader(
                archive: archive,
                fromStart: false,
                tankoubonName: tankName,
                tankoubonVolumes: volumes,
                tankoubonIndex: index
            )
        }
    }

    private var editTankSheet: some View {
        VStack(spacing: 14) {
            Text("编辑合集信息").font(.headline)
            Form {
                TextField("名称", text: $editName)
                TextField("简介", text: $editSummary)
                TextField("合集标签（逗号分隔）", text: $editTags)
            }
            .formStyle(.grouped)

            HStack {
                Button("取消") { showEditSheet = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") {
                    Task {
                        try? await appState.updateTankoubon(
                            id: tankId,
                            name: editName.trimmingCharacters(in: .whitespacesAndNewlines),
                            summary: editSummary,
                            tags: editTags
                        )
                        showEditSheet = false
                        await loadDetail()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(editName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal)
        }
        .padding(.vertical, 16)
        .frame(width: 440, height: 280)
    }

    private func moveVolume(from index: Int, offset: Int) async {
        guard let detail else { return }
        let target = index + offset
        guard target >= 0 && target < volumes.count else { return }
        var ids = volumes.map(\.id)
        let moved = ids.remove(at: index)
        ids.insert(moved, at: target)
        try? await appState.updateTankoubon(
            id: tankId,
            name: detail.name,
            summary: detail.summary,
            tags: detail.tags,
            archives: ids
        )
        await loadDetail()
    }

    private func loadDetail() async {
        guard let client = try? appState.makeApiClient() else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            async let fullTask = client.fetchTankoubonFull(id: tankId)
            async let tagsTask = try? client.fetchTankoubonTags(id: tankId)
            detail = try await fullTask
            if let rawTags = await tagsTask {
                aggregatedTags = rawTags
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("date_added:") }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
