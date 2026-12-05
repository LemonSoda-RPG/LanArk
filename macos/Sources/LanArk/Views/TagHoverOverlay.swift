import AppKit
import SwiftUI

/// Non-activating floating panel that displays an archive's tags when hovering over its cover.
@MainActor
final class TagHoverPanelController {
    static let shared = TagHoverPanelController()

    private var panel: NSPanel?
    private var hostingView: NSHostingView<AnyView>?
    private var activeOwnerId: String?
    private var pendingShowTask: Task<Void, Never>?

    /// When true (e.g. while inside ReaderView), hover tag popups are completely suppressed.
    var isSuppressed: Bool = false {
        didSet {
            if isSuppressed {
                hideAll()
            }
        }
    }

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.hideAll()
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.hideAll()
            }
        }
    }

    func scheduleShow(ownerId: String, rawTags: String, anchorView: NSView) {
        guard !isSuppressed else {
            hideAll()
            return
        }
        pendingShowTask?.cancel()
        activeOwnerId = ownerId

        pendingShowTask = Task { @MainActor [weak self, weak anchorView] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled,
                  let self,
                  !self.isSuppressed,
                  self.activeOwnerId == ownerId,
                  let anchorView,
                  let window = anchorView.window,
                  window.isVisible,
                  window.attachedSheet == nil else {
                return
            }

            let rectInWindow = anchorView.convert(anchorView.bounds, to: nil)
            let screenRect = window.convertToScreen(rectInWindow)
            self.present(rawTags: rawTags, anchorScreenRect: screenRect, parentWindow: window)
        }
    }

    func hide(ownerId: String) {
        guard activeOwnerId == ownerId else { return }
        hideAll()
    }

    func hideAll() {
        pendingShowTask?.cancel()
        pendingShowTask = nil
        activeOwnerId = nil
        panel?.orderOut(nil)
    }

    private func present(rawTags: String, anchorScreenRect: CGRect, parentWindow: NSWindow) {
        let grouped = Self.parseGroupedTags(rawTags)
        let totalTagCount = grouped.reduce(0) { $0 + $1.values.count }
        let targetWidth: CGFloat
        if totalTagCount == 0 {
            targetWidth = 140
        } else if totalTagCount > 55 {
            targetWidth = 520
        } else if totalTagCount > 24 {
            targetWidth = 420
        } else {
            targetWidth = 320
        }

        let cardView = AnyView(HoverTagCardView(groupedTags: grouped, cardWidth: totalTagCount == 0 ? nil : targetWidth))

        let panel: NSPanel
        if let existing = self.panel, let host = self.hostingView {
            host.rootView = cardView
            panel = existing
        } else {
            let newPanel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: targetWidth, height: 120),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newPanel.isOpaque = false
            newPanel.backgroundColor = .clear
            newPanel.hasShadow = true
            newPanel.level = .floating
            newPanel.ignoresMouseEvents = true
            newPanel.hidesOnDeactivate = true
            newPanel.isReleasedWhenClosed = false
            newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

            let host = NSHostingView(rootView: cardView)
            newPanel.contentView = host
            self.panel = newPanel
            self.hostingView = host
            panel = newPanel
        }

        let screen = NSScreen.screens.first(where: {
            $0.frame.contains(CGPoint(x: anchorScreenRect.midX, y: anchorScreenRect.midY))
        }) ?? parentWindow.screen ?? NSScreen.main

        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let gap: CGFloat = 10
        let edgePadding: CGFloat = 12

        guard let host = self.hostingView else { return }
        host.layoutSubtreeIfNeeded()
        let fitting = host.fittingSize
        let maxAllowedHeight = max(200, visibleFrame.height - edgePadding * 2)
        let width = min(max(fitting.width, 120), visibleFrame.width - edgePadding * 2)
        let height = min(max(fitting.height, 40), maxAllowedHeight)
        let panelSize = CGSize(width: width, height: height)

        var originX = anchorScreenRect.maxX + gap
        if originX + panelSize.width > visibleFrame.maxX - edgePadding {
            let leftCandidate = anchorScreenRect.minX - panelSize.width - gap
            if leftCandidate >= visibleFrame.minX + edgePadding {
                originX = leftCandidate
            } else {
                originX = min(
                    max(anchorScreenRect.midX - panelSize.width / 2, visibleFrame.minX + edgePadding),
                    visibleFrame.maxX - panelSize.width - edgePadding
                )
            }
        }

        var originY = anchorScreenRect.maxY - panelSize.height
        originY = min(
            max(originY, visibleFrame.minY + edgePadding),
            visibleFrame.maxY - panelSize.height - edgePadding
        )

        panel.setFrame(NSRect(origin: CGPoint(x: originX, y: originY), size: panelSize), display: true)
        panel.orderFrontRegardless()
    }

    private static func parseGroupedTags(_ rawTags: String) -> [(namespace: String, values: [String])] {
        let items = rawTags
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("date_added:") }

        var order: [String] = []
        var map: [String: [String]] = [:]
        for tag in items {
            if let idx = tag.firstIndex(of: ":") {
                let ns = String(tag[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let val = String(tag[tag.index(after: idx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let key = ns.isEmpty ? "其他" : ns
                if map[key] == nil {
                    order.append(key)
                    map[key] = []
                }
                if !val.isEmpty {
                    map[key]?.append(val)
                }
            } else {
                let key = "其他"
                if map[key] == nil {
                    order.append(key)
                    map[key] = []
                }
                map[key]?.append(tag)
            }
        }
        return order.map { ($0, map[$0] ?? []) }
    }
}

/// Visual card displayed inside the floating tag hover panel.
private struct HoverTagCardView: View {
    let groupedTags: [(namespace: String, values: [String])]
    let cardWidth: CGFloat?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if groupedTags.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "tag.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("暂无标签")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(groupedTags, id: \.namespace) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.namespace)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(namespaceColor(group.namespace))

                        FlowLayout(spacing: 5) {
                            ForEach(group.values, id: \.self) { value in
                                Text(value)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(
                                        namespaceColor(group.namespace).opacity(0.16),
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule()
                                            .stroke(namespaceColor(group.namespace).opacity(0.28), lineWidth: 0.5)
                                    )
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: cardWidth, alignment: .leading)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
    }

    private func namespaceColor(_ namespace: String) -> Color {
        switch namespace.lowercased() {
        case "artist", "group", "circle":
            return .orange
        case "female":
            return .pink
        case "male":
            return .blue
        case "parody", "series":
            return .purple
        case "character":
            return .green
        case "language":
            return .teal
        default:
            return .secondary
        }
    }
}

/// Transparent pass-through NSView that tracks mouse enter/exit on a cover and triggers TagHoverPanelController.
struct CoverTagHoverTracker: NSViewRepresentable {
    let ownerId: String
    let rawTags: String

    func makeNSView(context: Context) -> TrackingNSView {
        let view = TrackingNSView()
        view.ownerId = ownerId
        view.rawTags = rawTags
        return view
    }

    func updateNSView(_ nsView: TrackingNSView, context: Context) {
        if nsView.ownerId != ownerId {
            let oldId = nsView.ownerId
            nsView.ownerId = ownerId
            Task { @MainActor in
                TagHoverPanelController.shared.hide(ownerId: oldId)
            }
        }
        nsView.rawTags = rawTags
    }

    static func dismantleNSView(_ nsView: TrackingNSView, coordinator: ()) {
        let id = nsView.ownerId
        Task { @MainActor in
            TagHoverPanelController.shared.hide(ownerId: id)
        }
    }

    final class TrackingNSView: NSView {
        var ownerId: String = ""
        var rawTags: String = ""
        private var trackingArea: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? {
            // Never intercept clicks, right-clicks, or scroll events.
            nil
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea {
                removeTrackingArea(trackingArea)
            }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            let id = ownerId
            let tags = rawTags
            Task { @MainActor [weak self] in
                guard let self else { return }
                TagHoverPanelController.shared.scheduleShow(
                    ownerId: id,
                    rawTags: tags,
                    anchorView: self
                )
            }
        }

        override func mouseExited(with event: NSEvent) {
            let id = ownerId
            Task { @MainActor in
                TagHoverPanelController.shared.hide(ownerId: id)
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                let id = ownerId
                Task { @MainActor in
                    TagHoverPanelController.shared.hide(ownerId: id)
                }
            }
        }
    }
}
