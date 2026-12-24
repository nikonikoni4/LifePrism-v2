import Foundation
import LifePrismShared

public extension RecordFieldValue {
    var displayText: String {
        switch self {
        case .string(let s): return s
        case .int(let n): return String(n)
        case .double(let n):
            let text = String(n)
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        }
    }

    var numericValue: Double? {
        switch self {
        case .string: return nil
        case .int(let n): return Double(n)
        case .double(let n): return n
        }
    }
}

public struct RecordInterval: Equatable, Sendable {
    public private(set) var start: String?
    public private(set) var end: String?

    public init(day: String? = nil) {
        start = day
        end = day
    }

    public mutating func select(_ day: String) {
        if let first = start, end == nil {
            start = min(first, day)
            end = max(first, day)
        } else {
            start = day
            end = nil
        }
    }

    public func includes(_ day: String) -> Bool {
        guard let start, let end else { return true }
        return start <= day && day <= end
    }
}

public enum RecordAggregation: String, CaseIterable, Sendable {
    case points = "按数据点"
    case mean = "按天平均"
    case sum = "按天求和"
}

public struct RecordPoint: Sendable, Equatable {
    public let date: Date
    public let value: Double

    public init(date: Date, value: Double) {
        self.date = date
        self.value = value
    }

    public static func series(_ input: [RecordPoint], mode: RecordAggregation,
                              timeZone: TimeZone = .autoupdatingCurrent) -> [RecordPoint] {
        let points = input.sorted { $0.date < $1.date }
        guard mode != .points else { return points }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let groups = Dictionary(grouping: points) { calendar.startOfDay(for: $0.date) }
        return groups.keys.sorted().compactMap { date in
            guard let group = groups[date] else { return nil }
            let sum = group.reduce(0.0) { $0 + $1.value }
            let value = mode == .sum ? sum : sum / Double(group.count)
            return value.isFinite ? RecordPoint(date: date, value: value) : nil
        }
    }
}
