import AppKit
import SwiftUI

struct ArchiveCoverView: View {
    let archiveId: String
    let serverUrl: String
    let apiKey: String
    var cropToFill: Bool = true
    var isNew: Bool = false
    var progressRatio: Double = 0
    /// When non-nil, hovering the mouse over the cover displays a floating tag panel.
    var hoverTags: String? = nil

    @State private var image: NSImage?
    @State private var isLoading = false
    @State private var hoverOwnerId = UUID().uuidString

    var body: some View {
        ZStack(alignment: .topTrailing) {
            GeometryReader { geo in
                ZStack {
                    Color.secondary.opacity(0.12)
                    if let image = image ?? ImageDiskCache.shared.cachedCoverInMemory(serverUrl: serverUrl, archiveId: archiveId) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: cropToFill ? .fill : .fit)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                    } else if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "book.closed")
                            .font(.system(size: 24))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            if isNew {
                Text("NEW")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 5))
                    .padding(6)
            }

            if progressRatio > 0 {
                VStack {
                    Spacer()
                    GeometryReader { barGeo in
                        ZStack(alignment: .leading) {
                            Rectangle()
                                .fill(Color.black.opacity(0.35))
                            Rectangle()
                                .fill(Color.accentColor)
                                .frame(width: barGeo.size.width * min(max(progressRatio, 0), 1))
                        }
                    }
                    .frame(height: 4)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay {
            if let hoverTags {
                CoverTagHoverTracker(ownerId: hoverOwnerId, rawTags: hoverTags)
            }
        }
        .task(id: "\(serverUrl)|\(archiveId)") {
            await loadCover()
        }
    }

    private func loadCover() async {
        if let mem = ImageDiskCache.shared.cachedCoverInMemory(serverUrl: serverUrl, archiveId: archiveId) {
            image = mem
            return
        }
        if let disk = await ImageDiskCache.shared.loadCoverAsync(serverUrl: serverUrl, archiveId: archiveId) {
            image = disk
            return
        }
        guard !serverUrl.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            let client = try LanraragiApiClient(serverUrl: serverUrl, apiKey: apiKey)
            let data: Data? = try await RequestConcurrencyLimiter.covers.withPermit {
                for attempt in 0..<2 {
                    try Task.checkCancellation()
                    if let fetched = try await client.fetchArchiveThumbnail(archiveId: archiveId) {
                        return fetched
                    }
                    if attempt == 0 {
                        try await Task.sleep(nanoseconds: 700_000_000)
                    }
                }
                return nil
            }
            guard !Task.isCancelled, let data else { return }
            if let decoded = await ImageDiskCache.shared.saveCoverAsync(data, serverUrl: serverUrl, archiveId: archiveId) {
                image = decoded
            }
        } catch {
            // Cover failure or cancellation is non-fatal
        }
    }
}
