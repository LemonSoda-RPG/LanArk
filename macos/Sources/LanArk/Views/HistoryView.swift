import SwiftUI

struct HistoryView: View {
    @EnvironmentObject private var appState: AppState
    @State private var onlyInProgress = false

    private var items: [ArchiveItem] {
        let base = appState.historyArchives
        if onlyInProgress {
            return base.filter { $0.readingState == 1 }
        }
        return base
    }

    var body: some View {
        Group {
            if items.isEmpty {
                ContentUnavailableView(
                    onlyInProgress ? "暂无正在阅读的档案" : "暂无阅读历史",
                    systemImage: "clock.arrow.circlepath"
                )
            } else {
                List(items) { archive in
                    HStack(spacing: 14) {
                        ArchiveCoverView(
                            archiveId: archive.id,
                            serverUrl: appState.activeProfile?.serverUrl ?? "",
                            apiKey: appState.activeProfile?.apiKey ?? "",
                            cropToFill: appState.librarySettings.coverCrop,
                            isNew: false,
                            progressRatio: archive.progressRatio,
                            hoverTags: archive.tags
                        )
                        .frame(width: 60, height: 84)

                        VStack(alignment: .leading, spacing: 6) {
                            Text(archive.title)
                                .font(.headline)
                                .lineLimit(2)

                            HStack(spacing: 10) {
                                Text("\(archive.pageCount) 页 · \(archive.progressText)")
                                if archive.lastReadTime > 0 {
                                    Text("·")
                                    Text(formatDate(archive.lastReadTime))
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button("继续阅读") {
                            appState.openReader(archive: archive)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button {
                            appState.openArchiveInfo(archive)
                        } label: {
                            Image(systemName: "info.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        appState.openReader(archive: archive)
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("阅读历史 (\(items.count))")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Toggle("仅看在读", isOn: $onlyInProgress)
            }
        }
    }

    private func formatDate(_ epochSeconds: Int) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(epochSeconds))
        return Self.formatter.string(from: date)
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()
}
