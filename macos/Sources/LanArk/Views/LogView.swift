import AppKit
import SwiftUI

struct LogView: View {
    @ObservedObject private var log = AppLog.shared
    @State private var selectedLevel: LogLevel? = nil

    private var filteredEntries: [LogEntry] {
        guard let selectedLevel else { return log.entries }
        return log.entries.filter { $0.level == selectedLevel }
    }

    var body: some View {
        Group {
            if filteredEntries.isEmpty {
                ContentUnavailableView("暂无日志记录", systemImage: "doc.text")
            } else {
                List(filteredEntries.reversed()) { entry in
                    Text(entry.formattedLine)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(color(for: entry.level))
                        .textSelection(.enabled)
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("诊断日志 (\(filteredEntries.count))")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Picker("级别", selection: $selectedLevel) {
                    Text("全部级别").tag(LogLevel?.none)
                    ForEach(LogLevel.allCases) { level in
                        Text(level.rawValue).tag(LogLevel?.some(level))
                    }
                }
                .frame(width: 110)

                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(log.exportText(), forType: .string)
                } label: {
                    Label("复制日志", systemImage: "doc.on.doc")
                }

                Button {
                    log.clear()
                } label: {
                    Label("清空", systemImage: "trash")
                }
            }
        }
    }

    private func color(for level: LogLevel) -> Color {
        switch level {
        case .detail: return .secondary
        case .info: return .primary
        case .warn: return .orange
        case .error: return .red
        }
    }
}
