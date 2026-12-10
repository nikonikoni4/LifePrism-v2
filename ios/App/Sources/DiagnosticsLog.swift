import Combine
import Foundation

public struct LogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: String
    public let message: String
}

/// Thread-safe diagnostics log ring buffer surfaced in the iOS Logs tab for zero-Xcode troubleshooting.
public final class DiagnosticsLog: ObservableObject, @unchecked Sendable {
    @Published public private(set) var entries: [LogEntry] = []

    private let lock = NSLock()
    private var buffer: [LogEntry] = []
    private let maxEntries: Int

    public init(maxEntries: Int = 300) {
        self.maxEntries = maxEntries
    }

    public func append(_ message: String) {
        let now = Self.formatTime()
        let entry = LogEntry(timestamp: now, message: message)

        lock.lock()
        buffer.append(entry)
        if buffer.count > maxEntries {
            buffer.removeFirst(buffer.count - maxEntries)
        }
        let snapshot = buffer
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.entries = snapshot
        }
    }

    public func clear() {
        lock.lock()
        buffer.removeAll()
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.entries = []
        }
    }

    public func exportText() -> String {
        lock.lock()
        let snapshot = buffer
        lock.unlock()
        return snapshot.map { "[\($0.timestamp)] \($0.message)" }.joined(separator: "\n")
    }

    private static func formatTime() -> String {
        let now = Date()
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents([.hour, .minute, .second, .nanosecond], from: now)
        let ms = (c.nanosecond ?? 0) / 1_000_000
        return String(
            format: "%02d:%02d:%02d.%03d",
            c.hour ?? 0,
            c.minute ?? 0,
            c.second ?? 0,
            ms
        )
    }
}
