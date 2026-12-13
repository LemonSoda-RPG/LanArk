import AppKit
import SwiftUI

enum ReaderSidePanel: String, Equatable {
    case toc
    case stamps
}

struct ReaderView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.themePalette) private var palette
    let session: ReaderSession

    @State private var pages: [ReaderPage] = []
    @State private var currentIndex: Int = 0
    @State private var isLoadingPages: Bool = true
    @State private var loadError: String?
    @State private var zoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var viewportSize: CGSize = .zero
    @State private var showControls: Bool = false
    @State private var isHoveringTopMenu: Bool = false
    @State private var isFullScreen: Bool = false
    @State private var hoverHideTask: Task<Void, Never>?
    @State private var syncTask: Task<Void, Never>?
    @State private var preloadTask: Task<Void, Never>?
    @State private var waterfallIndexTask: Task<Void, Never>?
    @State private var lastReportedPageNumber: Int = 0

    // Feature 3: Thumbnail Sidebar, ToC & Stamps
    @State private var showThumbnailStrip: Bool = false
    @State private var thumbnailSidebarWidth: CGFloat = 280
    @State private var dragStartSidebarWidth: CGFloat? = nil
    @State private var thumbnailGenerationRequested: Bool = false

    @State private var activePanel: ReaderSidePanel? = nil
    @State private var tocEntries: [TocEntry] = []
    @State private var newTocTitle: String = ""
    @State private var panelError: String?

    @State private var stampedPages: Set<Int> = []
    @State private var currentPageStamps: [PageStamp] = []
    @State private var newStampContent: String = ""
    @State private var editingStampId: String?
    @State private var editingStampText: String = ""
    @StateObject private var swipeMonitor = TrackpadSwipeMonitor()

    // Guided Panel Mode (漫画分镜模式)
    @State private var currentPanels: [CGRect] = []
    @State private var currentPanelIndex: Int = 0
    @State private var showFullPageInGuided: Bool = false
    @State private var pendingPanelLandingToLast: Bool = false

    private var mode: ReaderMode { appState.readerSettings.mode }
    private var direction: ReadingDirection { appState.readerSettings.direction }
    private var doublePageOffset: Bool { appState.readerSettings.doublePageCoverOffset }

    private var currentPageNumber: Int {
        guard currentIndex >= 0 && currentIndex < pages.count else { return 1 }
        return pages[currentIndex].pageNumber
    }

    private var hasPreviousVolume: Bool {
        guard let idx = session.tankoubonIndex else { return false }
        return idx > 0 && !session.tankoubonVolumes.isEmpty
    }

    private var hasNextVolume: Bool {
        guard let idx = session.tankoubonIndex else { return false }
        return idx + 1 < session.tankoubonVolumes.count
    }

    private var controlsVisible: Bool {
        showControls || isHoveringTopMenu
    }

    var body: some View {
        HStack(spacing: 0) {
            if showThumbnailStrip && !pages.isEmpty {
                thumbnailSidebar
                    .frame(width: thumbnailSidebarWidth)
                    .frame(maxHeight: .infinity)
                    .background(palette.surface)
                    .transition(.move(edge: .leading))
                sidebarResizeHandle
            }

            ZStack {
                palette.readerBackground
                    .ignoresSafeArea()

                if isLoadingPages {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在准备阅读页面…")
                            .foregroundStyle(.secondary)
                    }
                } else if let loadError {
                    ContentUnavailableView {
                        Label("无法打开档案", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(loadError)
                    } actions: {
                        HStack {
                            Button("重试") {
                                Task { await loadPageList() }
                            }
                            .buttonStyle(.borderedProminent)
                            Button("返回书库") {
                                closeReader()
                            }
                        }
                    }
                } else if pages.isEmpty {
                    ContentUnavailableView("此档案没有可显示的页面", systemImage: "doc.questionmark")
                } else {
                    readerCanvas
                }

                VStack(spacing: 0) {
                    ZStack(alignment: .top) {
                        Color.clear
                            .frame(height: 36)
                            .contentShape(Rectangle())
                            .onHover { hovering in
                                handleTopHover(hovering)
                            }

                        if controlsVisible {
                            topBar
                                .onHover { hovering in
                                    handleTopHover(hovering)
                                }
                                .transition(.opacity)
                        }
                    }

                    Spacer()

                    if controlsVisible && !pages.isEmpty {
                        bottomBar
                            .onHover { hovering in
                                handleTopHover(hovering)
                            }
                            .transition(.opacity)
                    }
                }
            }

            if let activePanel, !session.isOffline {
                Divider()
                sidePanel(activePanel)
                    .frame(width: 290)
                    .frame(maxHeight: .infinity)
                    .background(palette.surface)
                    .transition(.move(edge: .trailing))
            }
        }
        .background(palette.readerBackground.ignoresSafeArea())
        .task(id: session.id) {
            await loadPageList()
            if !session.isOffline {
                await loadMetadataAndStampsSummary()
            }
        }
        .onAppear {
            isFullScreen = NSApp.keyWindow?.styleMask.contains(.fullScreen) ?? false
            configureSwipeMonitor()
            swipeMonitor.start()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isFullScreen = false
        }
        .onChange(of: appState.readerSettings.mode) { _, newMode in
            if newMode == .guidedPanel {
                zoomScale = 1.0
                panOffset = .zero
                currentPanelIndex = 0
                showFullPageInGuided = false
                pendingPanelLandingToLast = false
            }
            configureSwipeMonitor()
        }
        .onChange(of: appState.readerSettings.direction) { _, _ in
            if mode == .guidedPanel {
                currentPanelIndex = 0
                pendingPanelLandingToLast = false
            }
        }
        .onChange(of: zoomScale) { _, _ in
            configureSwipeMonitor()
        }
        .onChange(of: currentIndex) { _, _ in
            if activePanel == .stamps && !session.isOffline {
                Task { await loadStampsForCurrentPage() }
            }
        }
        .onDisappear {
            swipeMonitor.stop()
            cleanupOnExit()
        }
    }

    // MARK: - Reader Canvas

    @ViewBuilder
    private var readerCanvas: some View {
        switch mode {
        case .singlePage:
            singlePageCanvas
        case .doublePage:
            doublePageCanvas
        case .waterfall:
            waterfallCanvas
        case .guidedPanel:
            guidedPanelCanvas
        }
    }

    private var singlePageCanvas: some View {
        GeometryReader { geo in
            ZStack {
                if currentIndex >= 0 && currentIndex < pages.count {
                    PagedImageSlot(
                        page: pages[currentIndex],
                        session: session
                    )
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
                    .scaleEffect(zoomScale, anchor: .center)
                    .offset(panOffset)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .contentShape(Rectangle())
            .onAppear { viewportSize = geo.size }
            .onChange(of: geo.size) { _, newSize in viewportSize = newSize }
            .onTapGesture { location in
                let ratio = location.x / max(geo.size.width, 1)
                if ratio < 0.25 {
                    handleHorizontalKey(isLeft: true)
                } else if ratio > 0.75 {
                    handleHorizontalKey(isLeft: false)
                } else {
                    togglePinnedControls()
                }
            }
        }
    }

    private var doublePageCanvas: some View {
        let pair = spreadIndices(for: currentIndex)
        let ordered = direction == .rightToLeft ? Array(pair.reversed()) : pair

        return GeometryReader { geo in
            ZStack {
                HStack(spacing: 0) {
                    if ordered.count == 2 {
                        let halfWidth = geo.size.width / 2
                        PagedImageSlot(page: pages[ordered[0]], session: session)
                            .frame(width: halfWidth, height: geo.size.height, alignment: .trailing)
                        PagedImageSlot(page: pages[ordered[1]], session: session)
                            .frame(width: halfWidth, height: geo.size.height, alignment: .leading)
                    } else if let solo = ordered.first {
                        PagedImageSlot(page: pages[solo], session: session)
                            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(zoomScale, anchor: .center)
                .offset(panOffset)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .contentShape(Rectangle())
            .onAppear { viewportSize = geo.size }
            .onChange(of: geo.size) { _, newSize in viewportSize = newSize }
            .onTapGesture { location in
                let ratio = location.x / max(geo.size.width, 1)
                if ratio < 0.25 {
                    handleHorizontalKey(isLeft: true)
                } else if ratio > 0.75 {
                    handleHorizontalKey(isLeft: false)
                } else {
                    togglePinnedControls()
                }
            }
        }
    }

    private var waterfallCanvas: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 8) {
                        ForEach(Array(pages.enumerated()), id: \.element.id) { idx, page in
                            WaterfallPageCell(
                                page: page,
                                session: session,
                                containerSize: geo.size,
                                zoomScale: zoomScale
                            )
                            .id(page.pageNumber)
                            .onAppear {
                                preloadAround(index: idx)
                                scheduleWaterfallIndexUpdate(idx, pageNumber: page.pageNumber)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                }
                .onTapGesture {
                    togglePinnedControls()
                }
                .onAppear {
                    if currentIndex > 0, currentIndex < pages.count {
                        proxy.scrollTo(pages[currentIndex].pageNumber, anchor: .top)
                    }
                }
            }
        }
    }

    private var guidedPanelCanvas: some View {
        GeometryReader { geo in
            ZStack {
                if currentIndex >= 0 && currentIndex < pages.count {
                    GuidedPanelPageSlot(
                        page: pages[currentIndex],
                        session: session,
                        isRTL: direction == .rightToLeft,
                        viewportSize: geo.size,
                        panels: $currentPanels,
                        currentPanelIndex: $currentPanelIndex,
                        showFullPage: $showFullPageInGuided,
                        pendingLandToLast: $pendingPanelLandingToLast,
                        onTapLeft: { handleHorizontalKey(isLeft: true) },
                        onTapRight: { handleHorizontalKey(isLeft: false) },
                        onTapCenter: { goNext() }
                    )
                    .frame(width: geo.size.width, height: geo.size.height)
                }

                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        guidedPanelHudPill
                    }
                    .padding(.trailing, 16)
                    .padding(.bottom, controlsVisible ? 64 : 18)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .onAppear { viewportSize = geo.size }
            .onChange(of: geo.size) { _, newSize in viewportSize = newSize }
        }
    }

    private var guidedPanelHudPill: some View {
        let total = currentPanels.count
        let statusText: String = {
            if showFullPageInGuided {
                return total > 1 ? "整页预览 · \(total) 格" : "整页"
            }
            if total > 1 {
                let displayIdx = min(currentPanelIndex + 1, total)
                return "第 \(displayIdx)/\(total) 格"
            }
            return "整页"
        }()

        return HStack(spacing: 8) {
            if MangaPanelDetector.isCoreMLActive {
                Text("AI")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(palette.accent, in: Capsule())
            }

            Text(statusText)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.primary)

            Divider()
                .frame(height: 12)

            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    showFullPageInGuided.toggle()
                }
            } label: {
                Label(showFullPageInGuided ? "分镜" : "整页", systemImage: showFullPageInGuided ? "rectangle.split.2x2" : "rectangle")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help(showFullPageInGuided ? "切回分镜放大" : "查看整页分镜框")

            Divider()
                .frame(height: 12)

            Button {
                appState.readerSettings.direction = (direction == .rightToLeft) ? .leftToRight : .rightToLeft
            } label: {
                Text(direction == .rightToLeft ? "从右到左" : "从左到右")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("切换分镜阅读顺序（从右到左 / 从左到右）")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }

    // MARK: - Top & Bottom HUD

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                closeReader()
            } label: {
                Label("返回", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)

            VStack(alignment: .leading, spacing: 2) {
                Text(session.archive.title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if session.isOffline {
                    Text("离线模式")
                        .font(.caption2)
                        .foregroundStyle(.green)
                } else if let tankName = session.tankoubonName, let idx = session.tankoubonIndex {
                    Text("\(tankName) · 第 \(idx + 1)/\(session.tankoubonVolumes.count) 卷")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(minWidth: 60, alignment: .leading)
            .layoutPriority(-1)

            Spacer(minLength: 8)

            // Tankoubon continuous volume controls
            if hasPreviousVolume || hasNextVolume {
                HStack(spacing: 4) {
                    Button {
                        switchTankoubonVolume(delta: -1)
                    } label: {
                        Label("上一卷", systemImage: "backward.end")
                    }
                    .disabled(!hasPreviousVolume)

                    Button {
                        switchTankoubonVolume(delta: 1)
                    } label: {
                        Label("下一卷", systemImage: "forward.end")
                    }
                    .disabled(!hasNextVolume)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            }

            Picker("阅读模式", selection: $appState.readerSettings.mode) {
                ForEach(ReaderMode.allCases) { m in
                    Text(m.label).tag(m)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .help("切换阅读模式（单页 / 双页 / 瀑布流 / 分镜）")

            // Quick Bookmark
            if !session.isOffline {
                Button {
                    Task { try? await appState.toggleBookmark(archiveId: session.archive.id) }
                } label: {
                    Image(systemName: appState.isBookmarked(session.archive.id) ? "star.fill" : "star")
                        .foregroundStyle(appState.isBookmarked(session.archive.id) ? .yellow : .primary)
                }
                .buttonStyle(.bordered)
                .help(appState.isBookmarked(session.archive.id) ? "取消收藏" : "一键收藏")
            }

            // Vertical thumbnail sidebar toggle
            Button {
                toggleThumbnailStrip()
            } label: {
                Image(systemName: "sidebar.left")
                    .foregroundStyle(showThumbnailStrip ? palette.accent : .primary)
            }
            .buttonStyle(.bordered)
            .help("侧边缩略图预览 (T)")

            // ToC & Stamps side panels
            if !session.isOffline {
                Button {
                    togglePanel(.toc)
                } label: {
                    Image(systemName: "list.bullet.indent")
                        .foregroundStyle(activePanel == .toc ? Color.accentColor : .primary)
                }
                .buttonStyle(.bordered)
                .help("章节目录 (ToC)")

                Button {
                    togglePanel(.stamps)
                } label: {
                    Image(systemName: stampedPages.contains(currentPageNumber) ? "note.text.badge.plus" : "note.text")
                        .foregroundStyle(activePanel == .stamps ? Color.accentColor : (stampedPages.contains(currentPageNumber) ? .orange : .primary))
                }
                .buttonStyle(.bordered)
                .help("页面批注 (Stamps)")
            }

            Menu {
                Picker("阅读方向", selection: $appState.readerSettings.direction) {
                    ForEach(ReadingDirection.allCases) { dir in
                        Text(dir.label).tag(dir)
                    }
                }
                if mode == .doublePage {
                    Toggle("双页封面单页偏移", isOn: $appState.readerSettings.doublePageCoverOffset)
                }
                Divider()
                Button("放大 (+)") { zoomScale = min(zoomScale + 0.25, 4.0) }
                Button("缩小 (-)") {
                    let step: CGFloat = zoomScale <= 1.0 ? 0.1 : 0.25
                    zoomScale = max(zoomScale - step, 0.25)
                }
                Button("重置缩放 (0)") {
                    zoomScale = 1.0
                    panOffset = .zero
                }
                Divider()
                Button("档案详情与标签") {
                    appState.openArchiveInfo(
                        session.archive,
                        isOffline: session.isOffline,
                        serverUrl: session.serverUrl
                    )
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .menuStyle(.borderedButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("阅读设置与缩放")
        }
        .padding(.leading, (isFullScreen || showThumbnailStrip) ? 14 : 78)
        .padding(.trailing, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var thumbnailSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("缩略图 (\(currentIndex + 1)/\(pages.count))")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showThumbnailStrip = false
                    }
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12)
            .padding(.top, isFullScreen ? 10 : 38)
            .padding(.bottom, 10)

            Divider()

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 14) {
                        ForEach(Array(pages.enumerated()), id: \.element.id) { idx, page in
                            let thumbWidth = max(thumbnailSidebarWidth - 32, 120)
                            let thumbHeight = thumbWidth * 1.38
                            ReaderThumbnailCell(
                                page: page,
                                session: session,
                                isCurrent: idx == currentIndex,
                                hasToc: tocEntries.contains { $0.page == page.pageNumber },
                                hasStamp: stampedPages.contains(page.pageNumber),
                                width: thumbWidth,
                                height: thumbHeight
                            )
                            .id(page.pageNumber)
                            .onTapGesture {
                                jumpToIndex(idx)
                            }
                        }
                    }
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                }
                .onAppear {
                    proxy.scrollTo(currentPageNumber, anchor: .center)
                }
                .onChange(of: currentIndex) { _, _ in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(currentPageNumber, anchor: .center)
                    }
                }
            }
        }
    }

    private var sidebarResizeHandle: some View {
        ZStack {
            Color.clear
            Rectangle()
                .fill(palette.border)
                .frame(width: 1)
        }
        .frame(width: 7)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartSidebarWidth == nil {
                        dragStartSidebarWidth = thumbnailSidebarWidth
                    }
                    let base = dragStartSidebarWidth ?? thumbnailSidebarWidth
                    thumbnailSidebarWidth = min(max(base + value.translation.width, 180), 680)
                }
                .onEnded { _ in
                    dragStartSidebarWidth = nil
                }
        )
    }

    private var bottomBar: some View {
        let isRTL = (direction == .rightToLeft && mode != .waterfall)
        let atStart = currentIndex <= 0
        let atEnd = currentIndex >= pages.count - 1 && !appState.readerSettings.returnHomeAfterLastPage

        return HStack(spacing: 14) {
            Button {
                if isRTL { goNext() } else { goPrevious() }
            } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.bordered)
            .disabled(isRTL ? atEnd : atStart)
            .help(isRTL ? "下一页" : "上一页")

            Text("\(currentIndex + 1) / \(pages.count)")
                .font(.callout.monospacedDigit())
                .frame(minWidth: 72)

            Slider(
                value: Binding(
                    get: { Double(currentIndex) },
                    set: { jumpToIndex(Int($0.rounded())) }
                ),
                in: 0...Double(max(pages.count - 1, 0)),
                step: 1
            )
            .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)

            Button {
                if isRTL { goPrevious() } else { goNext() }
            } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(.bordered)
            .disabled(isRTL ? atStart : atEnd)
            .help(isRTL ? "上一页" : "下一页")

            Text("\(Int(zoomScale * 100))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    // MARK: - Side Panel (ToC & Stamps)

    @ViewBuilder
    private func sidePanel(_ panel: ReaderSidePanel) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(panel == .toc ? "章节目录 (ToC)" : "页面批注 (第 \(currentPageNumber) 页)")
                    .font(.headline)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activePanel = nil
                    }
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
            }
            .padding(12)

            Divider()

            if let panelError {
                Text(panelError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }

            if panel == .toc {
                tocPanelBody
            } else {
                stampsPanelBody
            }
        }
    }

    private var tocPanelBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                TextField("将第 \(currentPageNumber) 页设为章节…", text: $newTocTitle)
                    .textFieldStyle(.roundedBorder)
                Button("添加") {
                    Task { await addCurrentPageToToc() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(newTocTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(12)

            Divider()

            if tocEntries.isEmpty {
                ContentUnavailableView(
                    "暂无章节目录",
                    systemImage: "list.bullet.indent",
                    description: Text("在上方输入章节名即可把当前页加入目录。")
                )
            } else {
                List(tocEntries) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(2)
                            Text("第 \(entry.page) 页")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            Task { await deleteTocEntry(page: entry.page) }
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        jumpToIndex(min(max(entry.page - 1, 0), max(pages.count - 1, 0)))
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private var stampsPanelBody: some View {
        VStack(spacing: 0) {
            if !stampedPages.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("有批注的页码")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(stampedPages.sorted(), id: \.self) { p in
                                Button("P.\(p)") {
                                    jumpToIndex(min(max(p - 1, 0), max(pages.count - 1, 0)))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .tint(p == currentPageNumber ? .accentColor : .orange)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
            }

            VStack(spacing: 8) {
                TextField("为第 \(currentPageNumber) 页添加批注…", text: $newStampContent, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                HStack {
                    Spacer()
                    Button("添加批注") {
                        Task { await addStampToCurrentPage() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(newStampContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12)

            Divider()

            if currentPageStamps.isEmpty {
                ContentUnavailableView(
                    "本页暂无批注",
                    systemImage: "note.text",
                    description: Text("可在上方为第 \(currentPageNumber) 页记录阅读笔记或标记。")
                )
            } else {
                List(currentPageStamps) { stamp in
                    VStack(alignment: .leading, spacing: 6) {
                        if editingStampId == stamp.id {
                            TextField("编辑批注", text: $editingStampText, axis: .vertical)
                                .textFieldStyle(.roundedBorder)
                            HStack {
                                Button("取消") { editingStampId = nil }
                                    .controlSize(.mini)
                                Spacer()
                                Button("保存") {
                                    Task { await saveEditedStamp(stamp.id) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                            }
                        } else {
                            Text(stamp.content)
                                .font(.callout)
                                .textSelection(.enabled)
                            HStack {
                                Spacer()
                                Button("编辑") {
                                    editingStampId = stamp.id
                                    editingStampText = stamp.content
                                }
                                .controlSize(.mini)
                                .buttonStyle(.borderless)

                                Button("删除", role: .destructive) {
                                    Task { await removeStamp(stamp.id) }
                                }
                                .controlSize(.mini)
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.inset)
            }
        }
    }

    // MARK: - Panel Actions

    private func toggleThumbnailStrip() {
        withAnimation(.easeInOut(duration: 0.15)) {
            showThumbnailStrip.toggle()
        }
        if showThumbnailStrip && !session.isOffline && !thumbnailGenerationRequested {
            thumbnailGenerationRequested = true
            let targetIds: [String]
            if LanraragiApiClient.isTankoubonId(session.archive.id) {
                var seen = Set<String>()
                targetIds = pages.compactMap { $0.sourceArchiveId }.filter { seen.insert($0).inserted }
            } else {
                targetIds = [session.archive.id]
            }
            Task {
                if let client = try? LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey) {
                    for id in targetIds {
                        try? await client.generatePageThumbnails(archiveId: id)
                    }
                }
            }
        }
    }

    private func togglePanel(_ target: ReaderSidePanel) {
        panelError = nil
        withAnimation(.easeInOut(duration: 0.15)) {
            activePanel = (activePanel == target) ? nil : target
        }
        if activePanel == .toc {
            Task { await loadMetadataAndStampsSummary() }
        } else if activePanel == .stamps {
            Task {
                await loadMetadataAndStampsSummary()
                await loadStampsForCurrentPage()
            }
        }
    }

    private func loadMetadataAndStampsSummary() async {
        guard let client = try? LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey) else { return }
        if let meta = try? await client.fetchArchiveMetadata(archiveId: session.archive.id) {
            tocEntries = meta.toc
        }
        if let stamped = try? await client.fetchStampedPages(archiveId: session.archive.id) {
            stampedPages = Set(stamped)
        }
    }

    private func addCurrentPageToToc() async {
        let title = newTocTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        panelError = nil
        do {
            let client = try LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey)
            try await client.addTocEntry(archiveId: session.archive.id, page: currentPageNumber, title: title)
            newTocTitle = ""
            await loadMetadataAndStampsSummary()
        } catch {
            panelError = error.localizedDescription
        }
    }

    private func deleteTocEntry(page: Int) async {
        panelError = nil
        do {
            let client = try LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey)
            try await client.removeTocEntry(archiveId: session.archive.id, page: page)
            await loadMetadataAndStampsSummary()
        } catch {
            panelError = error.localizedDescription
        }
    }

    private func loadStampsForCurrentPage() async {
        guard let client = try? LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey) else { return }
        if let stamps = try? await client.fetchStampsForPage(archiveId: session.archive.id, pageNumber: currentPageNumber) {
            currentPageStamps = stamps
        }
    }

    private func addStampToCurrentPage() async {
        let text = newStampContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        panelError = nil
        do {
            let client = try LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey)
            _ = try await client.addStamp(archiveId: session.archive.id, pageNumber: currentPageNumber, content: text)
            newStampContent = ""
            stampedPages.insert(currentPageNumber)
            await loadStampsForCurrentPage()
        } catch {
            panelError = error.localizedDescription
        }
    }

    private func saveEditedStamp(_ stampId: String) async {
        let text = editingStampText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        panelError = nil
        do {
            let client = try LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey)
            try await client.updateStamp(stampId: stampId, content: text)
            editingStampId = nil
            await loadStampsForCurrentPage()
        } catch {
            panelError = error.localizedDescription
        }
    }

    private func removeStamp(_ stampId: String) async {
        panelError = nil
        do {
            let client = try LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey)
            try await client.deleteStamp(stampId: stampId)
            await loadStampsForCurrentPage()
            if currentPageStamps.isEmpty {
                stampedPages.remove(currentPageNumber)
            }
        } catch {
            panelError = error.localizedDescription
        }
    }

    // MARK: - Tankoubon Volume Switching

    private func switchTankoubonVolume(delta: Int) {
        guard let idx = session.tankoubonIndex else { return }
        let nextIdx = idx + delta
        guard nextIdx >= 0 && nextIdx < session.tankoubonVolumes.count else { return }
        cleanupOnExit()
        appState.openReader(
            archive: session.tankoubonVolumes[nextIdx],
            fromStart: false,
            tankoubonName: session.tankoubonName,
            tankoubonVolumes: session.tankoubonVolumes,
            tankoubonIndex: nextIdx
        )
    }

    // MARK: - Navigation & Gesture Helpers

    private func spreadIndices(for index: Int) -> [Int] {
        guard !pages.isEmpty else { return [] }
        if doublePageOffset && index == 0 {
            return [0]
        }
        let start: Int
        if doublePageOffset {
            start = (index % 2 == 1) ? index : max(1, index - 1)
        } else {
            start = (index % 2 == 0) ? index : max(0, index - 1)
        }
        if start + 1 < pages.count {
            return [start, start + 1]
        }
        return [start]
    }

    private func togglePinnedControls() {
        hoverHideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.15)) {
            showControls.toggle()
            if !showControls {
                isHoveringTopMenu = false
            }
        }
    }

    private func handleTopHover(_ hovering: Bool) {
        hoverHideTask?.cancel()
        if hovering {
            withAnimation(.easeInOut(duration: 0.15)) {
                isHoveringTopMenu = true
            }
        } else {
            hoverHideTask = Task {
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isHoveringTopMenu = false
                    }
                }
            }
        }
    }

    private func clampPanOffset(_ proposed: CGSize, scale: CGFloat) -> CGSize {
        guard scale > 1.01, viewportSize.width > 0, viewportSize.height > 0 else {
            return .zero
        }
        let maxX = (viewportSize.width * (scale - 1.0)) / 2.0
        let maxY = (viewportSize.height * (scale - 1.0)) / 2.0
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }

    private func configureSwipeMonitor() {
        let isPaged = (mode != .waterfall)
        swipeMonitor.isSwipeEnabled = (isPaged && zoomScale <= 1.01)
        swipeMonitor.isPanEnabled = (isPaged && zoomScale > 1.01)
        swipeMonitor.onSwipeLeft = {
            handleHorizontalKey(isLeft: false)
        }
        swipeMonitor.onSwipeRight = {
            handleHorizontalKey(isLeft: true)
        }
        swipeMonitor.onMagnify = { delta in
            let next = zoomScale * (1.0 + delta)
            var clamped = min(max(next, 0.25), 4.0)
            if abs(clamped - 1.0) < 0.03 && delta < 0 {
                clamped = 1.0
            }
            zoomScale = clamped
            panOffset = clampPanOffset(panOffset, scale: clamped)
        }
        swipeMonitor.onPan = { delta in
            let proposed = CGSize(
                width: panOffset.width + delta.width,
                height: panOffset.height + delta.height
            )
            panOffset = clampPanOffset(proposed, scale: zoomScale)
        }
        swipeMonitor.onForceClick = {
            closeReader()
        }
        swipeMonitor.onKeyLeft = {
            handleHorizontalKey(isLeft: true)
        }
        swipeMonitor.onKeyRight = {
            handleHorizontalKey(isLeft: false)
        }
        swipeMonitor.onKeySpace = {
            goNext()
        }
        swipeMonitor.onKeyEscape = {
            closeReader()
        }
        swipeMonitor.onKeyZoomIn = {
            zoomScale = min(zoomScale + 0.25, 4.0)
        }
        swipeMonitor.onKeyZoomOut = {
            let step: CGFloat = zoomScale <= 1.0 ? 0.1 : 0.25
            zoomScale = max(zoomScale - step, 0.25)
            panOffset = clampPanOffset(panOffset, scale: zoomScale)
        }
        swipeMonitor.onKeyZoomReset = {
            zoomScale = 1.0
            panOffset = .zero
        }
        swipeMonitor.onKeyToggleThumbs = {
            toggleThumbnailStrip()
        }
    }

    private func handleHorizontalKey(isLeft: Bool) {
        if direction == .rightToLeft {
            if isLeft { goNext() } else { goPrevious() }
        } else {
            if isLeft { goPrevious() } else { goNext() }
        }
    }

    private func goNext() {
        guard !pages.isEmpty else { return }
        if mode == .guidedPanel {
            if !showFullPageInGuided && currentPanels.count > 1 && currentPanelIndex + 1 < currentPanels.count {
                currentPanelIndex += 1
                return
            }
            if currentIndex >= pages.count - 1 {
                if appState.readerSettings.returnHomeAfterLastPage {
                    closeReader()
                }
                return
            }
            pendingPanelLandingToLast = false
            currentPanelIndex = 0
            jumpToIndex(currentIndex + 1)
            return
        }
        let currentEndIndex: Int
        if mode == .doublePage {
            currentEndIndex = spreadIndices(for: currentIndex).last ?? currentIndex
        } else {
            currentEndIndex = currentIndex
        }
        if currentEndIndex >= pages.count - 1 {
            if appState.readerSettings.returnHomeAfterLastPage {
                closeReader()
            }
            return
        }
        let step = (mode == .doublePage) ? spreadIndices(for: currentIndex).count : 1
        let target = min(currentIndex + step, pages.count - 1)
        jumpToIndex(target)
    }

    private func goPrevious() {
        guard !pages.isEmpty else { return }
        if mode == .guidedPanel {
            if !showFullPageInGuided && currentPanels.count > 1 && currentPanelIndex > 0 {
                currentPanelIndex -= 1
                return
            }
            guard currentIndex > 0 else { return }
            pendingPanelLandingToLast = true
            jumpToIndex(currentIndex - 1)
            return
        }
        if mode == .doublePage {
            let currentSpread = spreadIndices(for: currentIndex)
            let prevTarget = max((currentSpread.first ?? currentIndex) - 1, 0)
            jumpToIndex(spreadIndices(for: prevTarget).first ?? prevTarget)
        } else {
            jumpToIndex(max(currentIndex - 1, 0))
        }
    }

    private func jumpToIndex(_ index: Int) {
        guard index >= 0 && index < pages.count else { return }
        if index != currentIndex {
            currentPanels = []
            if !pendingPanelLandingToLast {
                currentPanelIndex = 0
            }
        }
        currentIndex = index
        panOffset = .zero
        preloadAround(index: index)
        let visible = (mode == .doublePage) ? spreadIndices(for: index) : [index]
        let reportedPage = pages[visible.last ?? index].pageNumber
        scheduleProgressSync(pageNumber: reportedPage)
    }

    /// Debounces `currentIndex` and progress updates during rapid waterfall scrolling
    /// so scrolling never triggers full `ReaderView` + `AppState` re-renders on every frame.
    private func scheduleWaterfallIndexUpdate(_ idx: Int, pageNumber: Int) {
        lastReportedPageNumber = pageNumber
        waterfallIndexTask?.cancel()
        waterfallIndexTask = Task {
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            if currentIndex != idx {
                currentIndex = idx
            }
            scheduleProgressSync(pageNumber: pageNumber)
        }
    }

    // MARK: - Loading & Background Silent Preloading

    private func loadPageList() async {
        isLoadingPages = true
        loadError = nil
        thumbnailGenerationRequested = false

        do {
            let fetched: [ReaderPage]
            if session.isOffline {
                guard let manifest = OfflineArchiveStore.shared.loadManifest(session.archive.id) else {
                    throw LanraragiApiError.invalidResponse("找不到本地离线档案清单")
                }
                fetched = manifest.pages
            } else {
                let client = try LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey)
                fetched = try await client.fetchArchivePagesWaitingIfNeeded(archiveId: session.archive.id)
            }

            pages = fetched
            isLoadingPages = false

            guard !fetched.isEmpty else { return }

            let initialPageNumber: Int
            if session.fromStart {
                initialPageNumber = 1
            } else if session.isOffline, let offlineProg = OfflineArchiveStore.shared.loadOfflineProgress(archiveId: session.archive.id) {
                initialPageNumber = max(offlineProg, session.archive.progress)
            } else {
                initialPageNumber = session.archive.progress
            }

            let startIndex = min(max(initialPageNumber - 1, 0), fetched.count - 1)
            jumpToIndex(startIndex)
        } catch {
            loadError = error.localizedDescription
            isLoadingPages = false
        }
    }

    /// Preloads and pre-decodes upcoming pages in parallel off the Main Thread into `ImageDiskCache`
    /// while preserving any in-flight downloads that are still within the active reading window.
    private func preloadAround(index: Int) {
        let baseCount = appState.readerSettings.preloadPageCount
        let count = (mode == .waterfall) ? max(baseCount, 5) : baseCount
        guard count > 0, !pages.isEmpty else { return }

        let upcomingPages: [ReaderPage] = (1...count)
            .map { index + $0 }
            .filter { $0 >= 0 && $0 < pages.count }
            .map { pages[$0] }
        let archiveId = session.archive.id
        let isOffline = session.isOffline
        let serverUrl = session.serverUrl
        let apiKey = session.apiKey

        if isOffline {
            preloadTask?.cancel()
            preloadTask = Task.detached(priority: .utility) {
                for page in upcomingPages {
                    guard !Task.isCancelled else { return }
                    if ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: archiveId, pageNumber: page.pageNumber) != nil {
                        continue
                    }
                    _ = await OfflineArchiveStore.shared.loadPageImageAsync(archiveId: archiveId, pageNumber: page.pageNumber)
                }
            }
            return
        }

        // Keep current page, 1 page behind, and upcoming preload window alive so flipping never wastes in-flight progress.
        let low = max(0, index - 1)
        let high = min(pages.count - 1, index + count)
        let keepPageNumbers = Set((low...high).map { pages[$0].pageNumber })

        preloadTask = Task.detached(priority: .utility) {
            await ReaderPageLoader.shared.preloadPages(
                upcomingPages,
                archiveId: archiveId,
                serverUrl: serverUrl,
                apiKey: apiKey,
                keepPageNumbers: keepPageNumbers
            )
        }
    }

    private func scheduleProgressSync(pageNumber: Int) {
        lastReportedPageNumber = pageNumber
        syncTask?.cancel()
        syncTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            appState.recordProgress(archiveId: session.archive.id, pageNumber: pageNumber)
            if session.isOffline {
                OfflineArchiveStore.shared.saveOfflineProgress(archiveId: session.archive.id, pageNumber: pageNumber)
                return
            }
            do {
                let client = try LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey)
                try await client.updateArchiveProgress(archiveId: session.archive.id, oneBasedPageNumber: pageNumber)
            } catch {
                AppLog.warn("reader", "progress sync failed: \(error.localizedDescription)")
            }
        }
    }

    private func closeReader() {
        if lastReportedPageNumber > 0 {
            appState.recordProgress(archiveId: session.archive.id, pageNumber: lastReportedPageNumber)
        }
        cleanupOnExit()
        appState.activeReader = nil
    }

    private func cleanupOnExit() {
        preloadTask?.cancel()
        waterfallIndexTask?.cancel()
        let archiveId = session.archive.id
        Task.detached(priority: .utility) {
            await ReaderPageLoader.shared.cancelAll(for: archiveId)
            await MangaPanelCache.shared.clear(for: archiveId)
        }
        if !session.isOffline {
            ImageDiskCache.shared.clearReaderArchive(archiveId)
        }
    }
}

// MARK: - Isolated Self-Managed Page Views (Zero Parent Re-Render During Scrolling)

private func isRequestCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let urlError = error as? URLError, urlError.code == .cancelled { return true }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return true }
    if case LanraragiApiError.cancelled = error { return true }
    return false
}

private struct ReaderPageLoadingView: View {
    @Environment(\.themePalette) private var palette
    let pageNumber: Int
    let progress: Double?

    var body: some View {
        VStack(spacing: 10) {
            if let progress {
                let clamped = min(max(progress, 0), 1)
                ZStack {
                    Circle()
                        .stroke(Color.secondary.opacity(0.22), lineWidth: 4)
                    Circle()
                        .trim(from: 0, to: clamped)
                        .stroke(
                            palette.accent,
                            style: StrokeStyle(lineWidth: 4, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.12), value: clamped)

                    Text("\(Int((clamped * 100).rounded()))%")
                        .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(palette.primaryText)
                }
                .frame(width: 48, height: 48)

                Text(clamped >= 0.999 ? "正在解码第 \(pageNumber) 页…" : "正在加载第 \(pageNumber) 页…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.regular)
                Text("正在加载第 \(pageNumber) 页…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct PagedImageSlot: View {
    let page: ReaderPage
    let session: ReaderSession

    @State private var image: NSImage?
    @State private var loadedPageNumber: Int = 0
    @State private var errorMessage: String?
    @State private var errorPageNumber: Int = 0
    @State private var downloadProgress: Double? = nil

    private var resolvedImage: NSImage? {
        if loadedPageNumber == page.pageNumber, let image {
            return image
        }
        return ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: session.archive.id, pageNumber: page.pageNumber)
    }

    var body: some View {
        Group {
            if let resolved = resolvedImage {
                Image(nsImage: resolved)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if let errorMessage, errorPageNumber == page.pageNumber {
                VStack(spacing: 10) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("第 \(page.pageNumber) 页加载失败")
                        .font(.headline)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("重试") {
                        self.errorMessage = nil
                        self.errorPageNumber = 0
                        self.downloadProgress = nil
                        Task { await load() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ReaderPageLoadingView(pageNumber: page.pageNumber, progress: downloadProgress)
            }
        }
        .task(id: "\(session.archive.id)#\(page.pageNumber)") {
            await load()
        }
    }

    private func load() async {
        let targetArchiveId = session.archive.id
        let targetPageNumber = page.pageNumber

        errorMessage = nil
        errorPageNumber = 0
        downloadProgress = nil

        if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
            image = mem
            loadedPageNumber = targetPageNumber
            return
        }
        image = nil
        loadedPageNumber = 0

        if session.isOffline {
            if let img = await OfflineArchiveStore.shared.loadPageImageAsync(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
                guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return }
                image = img
                loadedPageNumber = targetPageNumber
            } else {
                guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return }
                errorMessage = "离线图片文件缺失"
                errorPageNumber = targetPageNumber
            }
            return
        }

        if let disk = await ImageDiskCache.shared.loadReaderPageAsync(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
            guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return }
            image = disk
            loadedPageNumber = targetPageNumber
            return
        }

        let maxAttempts = 2
        var lastError: String? = nil

        for attempt in 1...maxAttempts {
            guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return }

            if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
                image = mem
                loadedPageNumber = targetPageNumber
                errorMessage = nil
                errorPageNumber = 0
                downloadProgress = nil
                return
            }

            downloadProgress = 0

            do {
                let decoded = try await ReaderPageLoader.shared.loadPage(
                    page: page,
                    archiveId: targetArchiveId,
                    serverUrl: session.serverUrl,
                    apiKey: session.apiKey,
                    isForeground: true
                ) { fraction in
                    Task { @MainActor in
                        guard page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return }
                        if let fraction {
                            downloadProgress = fraction
                        }
                    }
                }
                guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return }

                if let decoded {
                    image = decoded
                    loadedPageNumber = targetPageNumber
                    errorMessage = nil
                    errorPageNumber = 0
                    downloadProgress = nil
                    return
                } else {
                    lastError = "服务器正在准备图片或解码失败，请稍候"
                }
            } catch {
                if Task.isCancelled || isRequestCancellation(error) {
                    return
                }
                lastError = error.localizedDescription
            }

            if attempt < maxAttempts {
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
        }

        guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return }
        if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
            image = mem
            loadedPageNumber = targetPageNumber
            downloadProgress = nil
            return
        }
        downloadProgress = nil
        errorMessage = lastError ?? "图片加载失败"
        errorPageNumber = targetPageNumber
    }
}

private struct GuidedPanelPageSlot: View {
    @Environment(\.themePalette) private var palette
    let page: ReaderPage
    let session: ReaderSession
    let isRTL: Bool
    let viewportSize: CGSize
    @Binding var panels: [CGRect]
    @Binding var currentPanelIndex: Int
    @Binding var showFullPage: Bool
    @Binding var pendingLandToLast: Bool
    let onTapLeft: () -> Void
    let onTapRight: () -> Void
    let onTapCenter: () -> Void

    @State private var image: NSImage?
    @State private var loadedPageNumber: Int = 0
    @State private var errorMessage: String?
    @State private var errorPageNumber: Int = 0
    @State private var downloadProgress: Double? = nil

    private var resolvedImage: NSImage? {
        if loadedPageNumber == page.pageNumber, let image {
            return image
        }
        return ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: session.archive.id, pageNumber: page.pageNumber)
    }

    var body: some View {
        let W = max(viewportSize.width, 1)
        let H = max(viewportSize.height, 1)

        ZStack {
            if let resolved = resolvedImage {
                let imgAspect = resolved.size.width / max(resolved.size.height, 1)
                let viewAspect = W / H
                let fitW = (imgAspect > viewAspect) ? W : (H * imgAspect)
                let fitH = (imgAspect > viewAspect) ? (W / max(imgAspect, 0.01)) : H
                let isZoomedPanel = !showFullPage && panels.count > 1 && currentPanelIndex >= 0 && currentPanelIndex < panels.count
                let activePanel: CGRect = isZoomedPanel ? panels[currentPanelIndex] : CGRect(x: 0, y: 0, width: 1, height: 1)

                let scale: CGFloat = {
                    guard isZoomedPanel else { return 1.0 }
                    let pW = max(activePanel.width * fitW, 1)
                    let pH = max(activePanel.height * fitH, 1)
                    let raw = min((W * 0.94) / pW, (H * 0.94) / pH)
                    return min(max(raw, 1.0), 5.0)
                }()
                let offsetX: CGFloat = isZoomedPanel ? -((activePanel.midX - 0.5) * fitW) * scale : 0
                let offsetY: CGFloat = isZoomedPanel ? -((activePanel.midY - 0.5) * fitH) * scale : 0

                ZStack(alignment: .topLeading) {
                    Image(nsImage: resolved)
                        .resizable()
                        .frame(width: fitW, height: fitH)

                    if isZoomedPanel {
                        let cutout = CGRect(
                            x: activePanel.minX * fitW,
                            y: activePanel.minY * fitH,
                            width: activePanel.width * fitW,
                            height: activePanel.height * fitH
                        )
                        Path { path in
                            path.addRect(CGRect(x: 0, y: 0, width: fitW, height: fitH))
                            path.addRect(cutout)
                        }
                        .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
                        .allowsHitTesting(false)
                    } else if showFullPage && panels.count > 1 {
                        ForEach(Array(panels.enumerated()), id: \.offset) { idx, rect in
                            let boxW = rect.width * fitW
                            let boxH = rect.height * fitH
                            let isCurrent = (idx == currentPanelIndex)
                            ZStack(alignment: isRTL ? .topTrailing : .topLeading) {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(isCurrent ? palette.accent.opacity(0.14) : Color.black.opacity(0.06))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4)
                                            .stroke(isCurrent ? palette.accent : Color.white.opacity(0.85), lineWidth: isCurrent ? 2.5 : 1.5)
                                    )
                                Text("\(idx + 1)")
                                    .font(.caption2.monospacedDigit().weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(isCurrent ? palette.accent : Color.black.opacity(0.72), in: Capsule())
                                    .padding(5)
                            }
                            .frame(width: boxW, height: boxH)
                            .offset(x: rect.minX * fitW, y: rect.minY * fitH)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                currentPanelIndex = idx
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    showFullPage = false
                                }
                            }
                        }
                    }
                }
                .frame(width: fitW, height: fitH)
                .scaleEffect(scale, anchor: .center)
                .offset(x: offsetX, y: offsetY)
                .animation(.easeInOut(duration: 0.28), value: currentPanelIndex)
                .animation(.easeInOut(duration: 0.24), value: showFullPage)
            } else if let errorMessage, errorPageNumber == page.pageNumber {
                VStack(spacing: 10) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("第 \(page.pageNumber) 页加载失败")
                        .font(.headline)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("重试") {
                        self.errorMessage = nil
                        self.errorPageNumber = 0
                        self.downloadProgress = nil
                        Task { await loadAndDetect() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ReaderPageLoadingView(pageNumber: page.pageNumber, progress: downloadProgress)
            }
        }
        .frame(width: W, height: H)
        .contentShape(Rectangle())
        .onTapGesture { location in
            guard !showFullPage else { return }
            let ratio = location.x / W
            if ratio < 0.25 {
                onTapLeft()
            } else if ratio > 0.75 {
                onTapRight()
            } else {
                onTapCenter()
            }
        }
        .task(id: "\(session.archive.id)#\(page.pageNumber)#\(isRTL)") {
            await loadAndDetect()
        }
    }

    private func loadAndDetect() async {
        let targetArchiveId = session.archive.id
        let targetPageNumber = page.pageNumber
        let targetRTL = isRTL

        guard let loaded = await loadImage(archiveId: targetArchiveId, pageNumber: targetPageNumber) else {
            return
        }
        guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return }

        let detected = await MangaPanelCache.shared.panels(
            for: loaded,
            archiveId: targetArchiveId,
            pageNumber: targetPageNumber,
            isRTL: targetRTL
        )
        guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId, isRTL == targetRTL else { return }

        panels = detected
        if pendingLandToLast {
            currentPanelIndex = max(detected.count - 1, 0)
            pendingLandToLast = false
        } else if currentPanelIndex >= detected.count {
            currentPanelIndex = 0
        }
    }

    private func loadImage(archiveId targetArchiveId: String, pageNumber targetPageNumber: Int) async -> NSImage? {
        errorMessage = nil
        errorPageNumber = 0
        downloadProgress = nil

        if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
            image = mem
            loadedPageNumber = targetPageNumber
            return mem
        }
        image = nil
        loadedPageNumber = 0

        if session.isOffline {
            if let img = await OfflineArchiveStore.shared.loadPageImageAsync(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
                guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return nil }
                image = img
                loadedPageNumber = targetPageNumber
                return img
            } else {
                guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return nil }
                errorMessage = "离线图片文件缺失"
                errorPageNumber = targetPageNumber
                return nil
            }
        }

        if let disk = await ImageDiskCache.shared.loadReaderPageAsync(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
            guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return nil }
            image = disk
            loadedPageNumber = targetPageNumber
            return disk
        }

        let maxAttempts = 2
        var lastError: String? = nil

        for attempt in 1...maxAttempts {
            guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return nil }

            if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
                image = mem
                loadedPageNumber = targetPageNumber
                errorMessage = nil
                errorPageNumber = 0
                downloadProgress = nil
                return mem
            }

            downloadProgress = 0

            do {
                let decoded = try await ReaderPageLoader.shared.loadPage(
                    page: page,
                    archiveId: targetArchiveId,
                    serverUrl: session.serverUrl,
                    apiKey: session.apiKey,
                    isForeground: true
                ) { fraction in
                    Task { @MainActor in
                        guard page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return }
                        if let fraction {
                            downloadProgress = fraction
                        }
                    }
                }
                guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return nil }

                if let decoded {
                    image = decoded
                    loadedPageNumber = targetPageNumber
                    errorMessage = nil
                    errorPageNumber = 0
                    downloadProgress = nil
                    return decoded
                } else {
                    lastError = "服务器正在准备图片或解码失败，请稍候"
                }
            } catch {
                if Task.isCancelled || isRequestCancellation(error) {
                    return nil
                }
                lastError = error.localizedDescription
            }

            if attempt < maxAttempts {
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
        }

        guard !Task.isCancelled, page.pageNumber == targetPageNumber, session.archive.id == targetArchiveId else { return nil }
        if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
            image = mem
            loadedPageNumber = targetPageNumber
            downloadProgress = nil
            return mem
        }
        downloadProgress = nil
        errorMessage = lastError ?? "图片加载失败"
        errorPageNumber = targetPageNumber
        return nil
    }
}

private struct WaterfallPageCell: View {
    let page: ReaderPage
    let session: ReaderSession
    let containerSize: CGSize
    let zoomScale: CGFloat

    @State private var image: NSImage?
    @State private var errorMessage: String?
    @State private var downloadProgress: Double? = nil

    var body: some View {
        let targetHeight = max(containerSize.height * 0.96, 300) * zoomScale
        let maxFitWidth = max(containerSize.width * 0.96, 200) * zoomScale
        let resolvedImage = image ?? ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: session.archive.id, pageNumber: page.pageNumber)

        Group {
            if let img = resolvedImage {
                let aspect = img.size.width / max(img.size.height, 1)
                let heightDrivenWidth = targetHeight * aspect
                let finalWidth = min(heightDrivenWidth, maxFitWidth)
                let finalHeight = finalWidth / max(aspect, 0.01)

                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: finalWidth, height: finalHeight)
            } else if let errorMessage {
                VStack(spacing: 8) {
                    Text("第 \(page.pageNumber) 页加载失败：\(errorMessage)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("重试") {
                        self.errorMessage = nil
                        self.downloadProgress = nil
                        Task { await load() }
                    }
                    .controlSize(.small)
                }
                .frame(width: min(targetHeight * 0.72, maxFitWidth), height: targetHeight * 0.6)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else {
                ReaderPageLoadingView(pageNumber: page.pageNumber, progress: downloadProgress)
                    .frame(width: min(targetHeight * 0.72, maxFitWidth), height: targetHeight)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .task(id: "\(session.archive.id)#\(page.pageNumber)") {
            await load()
        }
        .onDisappear {
            // Release per-cell strong reference when scrolled far off-screen;
            // decoded bitmap remains in ImageDiskCache NSCache (260 MB) for instant scroll-back.
            image = nil
        }
    }

    private func load() async {
        let targetArchiveId = session.archive.id
        let targetPageNumber = page.pageNumber
        errorMessage = nil
        downloadProgress = nil

        if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
            image = mem
            return
        }

        if session.isOffline {
            if let img = await OfflineArchiveStore.shared.loadPageImageAsync(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
                guard !Task.isCancelled else { return }
                image = img
            } else if !Task.isCancelled {
                errorMessage = "离线图片文件缺失"
            }
            return
        }

        if let disk = await ImageDiskCache.shared.loadReaderPageAsync(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
            guard !Task.isCancelled else { return }
            image = disk
            return
        }

        let maxAttempts = 2
        var lastError: String? = nil

        for attempt in 1...maxAttempts {
            guard !Task.isCancelled else { return }

            if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
                image = mem
                errorMessage = nil
                downloadProgress = nil
                return
            }

            downloadProgress = 0

            do {
                let decoded = try await ReaderPageLoader.shared.loadPage(
                    page: page,
                    archiveId: targetArchiveId,
                    serverUrl: session.serverUrl,
                    apiKey: session.apiKey,
                    isForeground: true
                ) { fraction in
                    Task { @MainActor in
                        if let fraction {
                            downloadProgress = fraction
                        }
                    }
                }
                guard !Task.isCancelled else { return }

                if let decoded {
                    image = decoded
                    errorMessage = nil
                    downloadProgress = nil
                    return
                } else {
                    lastError = "服务器正在准备图片或解码失败，请稍候"
                }
            } catch {
                if Task.isCancelled || isRequestCancellation(error) {
                    return
                }
                lastError = error.localizedDescription
            }

            if attempt < maxAttempts {
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
        }

        guard !Task.isCancelled else { return }
        if let mem = ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: targetArchiveId, pageNumber: targetPageNumber) {
            image = mem
            downloadProgress = nil
            return
        }
        downloadProgress = nil
        errorMessage = lastError ?? "图片加载失败"
    }
}

private struct ReaderThumbnailCell: View {
    @Environment(\.themePalette) private var palette
    let page: ReaderPage
    let session: ReaderSession
    let isCurrent: Bool
    let hasToc: Bool
    let hasStamp: Bool
    let width: CGFloat
    let height: CGFloat

    @State private var thumb: NSImage?

    private var pageNumber: Int { page.pageNumber }

    var body: some View {
        let resolved = thumb
            ?? ImageDiskCache.shared.cachedReaderThumbInMemory(archiveId: session.archive.id, pageNumber: pageNumber)
            ?? ImageDiskCache.shared.cachedReaderPageInMemory(archiveId: session.archive.id, pageNumber: pageNumber)

        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    palette.surfaceElevated
                    if let resolved {
                        Image(nsImage: resolved)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(isCurrent ? palette.accent : palette.border, lineWidth: isCurrent ? 3 : 1)
                )
                .shadow(color: .black.opacity(isCurrent ? 0.18 : 0.06), radius: isCurrent ? 5 : 2, y: 1)

                if hasToc || hasStamp {
                    HStack(spacing: 4) {
                        if hasToc {
                            Image(systemName: "bookmark.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.white)
                                .padding(4)
                                .background(palette.accent, in: Circle())
                        }
                        if hasStamp {
                            Image(systemName: "note.text")
                                .font(.system(size: 10))
                                .foregroundStyle(.white)
                                .padding(4)
                                .background(Color.orange, in: Circle())
                        }
                    }
                    .padding(6)
                }
            }

            Text("第 \(pageNumber) 页")
                .font(.caption.monospacedDigit().weight(isCurrent ? .bold : .regular))
                .foregroundStyle(isCurrent ? palette.accent : palette.secondaryText)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .task(id: "thumb|\(session.archive.id)#\(pageNumber)") {
            await loadThumb()
        }
        .onDisappear {
            thumb = nil
        }
    }

    private func loadThumb() async {
        if let mem = ImageDiskCache.shared.cachedReaderThumbInMemory(archiveId: session.archive.id, pageNumber: pageNumber) {
            thumb = mem
            return
        }
        if session.isOffline {
            thumb = await OfflineArchiveStore.shared.loadPageImageAsync(archiveId: session.archive.id, pageNumber: pageNumber, maxPixelSize: 560)
            return
        }
        guard let client = try? LanraragiApiClient(serverUrl: session.serverUrl, apiKey: session.apiKey) else { return }
        let fetchArchiveId = page.sourceArchiveId ?? session.archive.id
        let fetchPageNumber = page.sourcePageNumber ?? pageNumber

        // Retry delays (ms) when LANraragi returns HTTP 202 (thumbnail still generating in Minion).
        // Sleeping happens OUTSIDE the concurrency permit so waiting cells never block other pages.
        let retryDelaysMs: [UInt64] = [400, 600, 800, 1000, 1200, 1500, 1500, 2000, 2000, 2000, 2500]
        var data: Data? = nil

        for attempt in 0...retryDelaysMs.count {
            guard !Task.isCancelled else { return }
            do {
                let fetched: Data? = try await RequestConcurrencyLimiter.readerThumbs.withPermit {
                    try Task.checkCancellation()
                    return try await client.fetchArchiveThumbnail(archiveId: fetchArchiveId, page: fetchPageNumber)
                }
                if let fetched {
                    data = fetched
                    break
                }
            } catch is CancellationError {
                return
            } catch {
                // Transient error: allow at most 1 retry, otherwise stop.
                if attempt >= 1 {
                    return
                }
            }

            if attempt < retryDelaysMs.count {
                try? await Task.sleep(nanoseconds: retryDelaysMs[attempt] * 1_000_000)
            }
        }

        guard !Task.isCancelled, let data else { return }
        thumb = await ImageDiskCache.shared.decodeAndCacheReaderThumbAsync(data, archiveId: session.archive.id, pageNumber: pageNumber)
    }
}
