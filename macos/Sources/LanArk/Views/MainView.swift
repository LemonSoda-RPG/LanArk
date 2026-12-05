import AppKit
import SwiftUI

struct MainView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var downloadManager = DownloadManager.shared

    @State private var showCategorySheet = false
    @State private var editingCategory: CategoryItem?

    private var currentTheme: AppTheme { appState.librarySettings.theme }
    private var palette: ThemePalette { currentTheme.palette }

    var body: some View {
        ZStack {
            NavigationSplitView {
                sidebar
                    .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 310)
            } detail: {
                detailView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.background.ignoresSafeArea())
            }
            .opacity(appState.activeReader == nil ? 1 : 0)
            .allowsHitTesting(appState.activeReader == nil)

            if let readerSession = appState.activeReader {
                ReaderView(session: readerSession)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.readerBackground.ignoresSafeArea())
                    .ignoresSafeArea(edges: .top)
                    .zIndex(10)
            }
        }
        .background(palette.background.ignoresSafeArea())
        .background(ReaderWindowConfigurator(isReading: appState.activeReader != nil))
        .onChange(of: appState.activeReader != nil) { _, isReading in
            TagHoverPanelController.shared.isSuppressed = isReading
        }
        .environment(\.themePalette, palette)
        .tint(palette.accent)
        .preferredColorScheme(currentTheme.colorScheme)
        .sheet(item: $appState.activeInfo) { infoSession in
            ArchiveInfoView(session: infoSession)
                .environmentObject(appState)
                .environment(\.themePalette, palette)
                .tint(palette.accent)
                .preferredColorScheme(currentTheme.colorScheme)
        }
        .sheet(isPresented: $showCategorySheet) {
            CategoryEditorSheet(editingCategory: editingCategory)
                .environmentObject(appState)
                .environment(\.themePalette, palette)
                .tint(palette.accent)
                .preferredColorScheme(currentTheme.colorScheme)
        }
    }

    private var sidebar: some View {
        List(selection: Binding(
            get: { appState.selectedSection },
            set: { newValue in
                if let newValue {
                    appState.selectSection(newValue)
                }
            }
        )) {
            Section("档案库") {
                Label("全部档案", systemImage: "books.vertical")
                    .tag(SidebarSection.library)

                Label("合集 (Tankoubon)", systemImage: "books.vertical.circle")
                    .badge(appState.tankoubons.count)
                    .tag(SidebarSection.tankoubons)

                Label("阅读历史", systemImage: "clock.arrow.circlepath")
                    .tag(SidebarSection.history)

                Label("随机发现", systemImage: "shuffle")
                    .tag(SidebarSection.random)
            }

            Section {
                ForEach(appState.categories) { category in
                    let isBookmark = (appState.bookmarkCategoryId == category.id)
                    Label(
                        category.name,
                        systemImage: isBookmark ? "star.fill" : (category.isDynamic ? "sparkle.magnifyingglass" : "folder")
                    )
                    .tag(SidebarSection.category(category.id))
                    .contextMenu {
                        Button("编辑分类") {
                            editingCategory = category
                            showCategorySheet = true
                        }
                        if !category.isDynamic {
                            if isBookmark {
                                Button("取消收藏夹绑定") {
                                    Task { try? await appState.setBookmarkCategory(nil) }
                                }
                            } else {
                                Button("设为收藏夹（书签）") {
                                    Task { try? await appState.setBookmarkCategory(category.id) }
                                }
                            }
                        }
                        Divider()
                        Button("删除分类", role: .destructive) {
                            Task { try? await appState.deleteCategory(id: category.id) }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("分类与收藏")
                    Spacer()
                    if appState.activeProfile != nil {
                        Button {
                            editingCategory = nil
                            showCategorySheet = true
                        } label: {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(palette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .help("新建分类")
                    }
                }
            }

            Section("离线与下载") {
                Label("已下载", systemImage: "arrow.down.circle.fill")
                    .badge(downloadManager.downloadedArchives.count)
                    .tag(SidebarSection.downloaded)

                let activeCount = downloadManager.tasks.filter { $0.status == .downloading || $0.status == .queued }.count
                Label("下载管理", systemImage: "tray.and.arrow.down")
                    .badge(activeCount)
                    .tag(SidebarSection.downloads)
            }

            Section("系统") {
                Label("设置", systemImage: "gearshape")
                    .tag(SidebarSection.settings)

                Label("诊断日志", systemImage: "terminal")
                    .tag(SidebarSection.logs)
            }
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder
    private var detailView: some View {
        switch appState.selectedSection {
        case .library, .category:
            LibraryView()
        case .tankoubons:
            TankoubonView()
        case .history:
            HistoryView()
        case .random:
            RandomArchivesView()
        case .downloaded:
            DownloadedArchivesView()
        case .downloads:
            DownloadManagerView()
        case .settings:
            SettingsView()
        case .logs:
            LogView()
        }
    }
}

/// Synchronously toggles the window toolbar and title bar visibility without animations or styleMask mutations,
/// preventing full-screen safe-area corruption on exit and titlebar flicker on entry.
private struct ReaderWindowConfigurator: NSViewRepresentable {
    let isReading: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        if let window = view.window {
            apply(to: window)
        } else {
            DispatchQueue.main.async {
                apply(to: view.window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            apply(to: window)
        }
    }

    private func apply(to window: NSWindow?) {
        TagHoverPanelController.shared.isSuppressed = isReading
        guard let window else { return }
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        if isReading {
            if window.toolbar?.isVisible != false {
                window.toolbar?.isVisible = false
            }
            if window.titleVisibility != .hidden {
                window.titleVisibility = .hidden
            }
            if !window.titlebarAppearsTransparent {
                window.titlebarAppearsTransparent = true
            }
        } else {
            if window.titlebarAppearsTransparent {
                window.titlebarAppearsTransparent = false
            }
            if window.titleVisibility != .visible {
                window.titleVisibility = .visible
            }
            if window.toolbar?.isVisible != true {
                window.toolbar?.isVisible = true
            }
        }
        NSAnimationContext.endGrouping()
    }
}
