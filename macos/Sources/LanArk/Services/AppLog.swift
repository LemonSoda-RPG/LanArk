import Foundation

enum LogLevel: String, CaseIterable, Identifiable, Sendable {
    case detail = "DEBUG"
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"

    var id: String { rawValue }
}

struct LogEntry: Identifiable, Sendable {
    let id = UUID()
    let timestamp: Date
    let level: LogLevel
    let category: String
    let message: String

    var formattedLine: String {
        let time = AppLog.timeFormatter.string(from: timestamp)
        return "[\(time)] [\(level.rawValue)] [\(category)] \(message)"
    }
}

@MainActor
final class AppLog: ObservableObject {
    static let shared = AppLog()

    nonisolated static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    @Published private(set) var entries: [LogEntry] = []
    private let maxEntries = 800

    private init() {}

    nonisolated static func detail(_ category: String, _ message: String) {
        append(.detail, category, message)
    }

    nonisolated static func info(_ category: String, _ message: String) {
        append(.info, category, message)
    }

    nonisolated static func warn(_ category: String, _ message: String) {
        append(.warn, category, message)
    }

    nonisolated static func error(_ category: String, _ message: String) {
        append(.error, category, message)
    }

    private nonisolated static func append(_ level: LogLevel, _ category: String, _ message: String) {
        let entry = LogEntry(timestamp: Date(), level: level, category: category, message: message)
        Task { @MainActor in
            let store = AppLog.shared
            store.entries.append(entry)
            if store.entries.count > store.maxEntries {
                store.entries.removeFirst(store.entries.count - store.maxEntries)
            }
        }
    }

    func clear() {
        entries.removeAll()
    }

    func exportText() -> String {
        entries.map(\.formattedLine).joined(separator: "\n")
    }
}
