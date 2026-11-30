import Foundation
import Observation
import StackAntCore

struct LogLine: Identifiable, Sendable {
    let id: Int
    let date: Date
    let level: LogLevel
    let text: String
}

/// App-wide log shared by every window; fed by the pipeline's `LogSink`.
@MainActor @Observable
final class LogStore {
    static let shared = LogStore()
    private static let capacity = 5000

    private(set) var lines: [LogLine] = []
    private var nextID = 0

    func append(_ level: LogLevel, _ text: String) {
        for raw in text.split(whereSeparator: \.isNewline) {
            lines.append(LogLine(id: nextID, date: .now, level: level, text: String(raw)))
            nextID += 1
        }
        if lines.count > Self.capacity {
            lines.removeFirst(lines.count - Self.capacity)
        }
    }

    func clear() { lines.removeAll() }

    var asText: String {
        lines.map { line in
            let tag = line.level == .info ? "" : "[\(line.level.rawValue)] "
            return tag + line.text
        }.joined(separator: "\n")
    }

    /// Sink that is safe to hand to background pipeline code.
    nonisolated static var sink: LogSink {
        { level, text in
            Task { @MainActor in LogStore.shared.append(level, text) }
        }
    }
}
