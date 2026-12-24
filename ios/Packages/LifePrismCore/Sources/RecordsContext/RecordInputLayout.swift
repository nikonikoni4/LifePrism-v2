import Foundation
import LifePrismShared

/// The schema stays intact when the form is collapsed. Only the rows change.
public struct RecordInputLayout: Sendable {
    public let primary: [[RecordField]]
    public let additional: [[RecordField]]
    public let fields: [RecordField]

    public init(fields: [RecordField], values: [String: String]) {
        let visible = fields.filter { $0.active || values[$0.id] != nil }
        self.fields = visible
        let highlighted = visible.filter(\.highlight)
        let top: [RecordField]
        if visible.count <= 3 {
            top = visible
        } else {
            top = Array((highlighted.isEmpty ? visible : highlighted).prefix(2))
        }
        let ids = Set(top.map(\.id))
        primary = Self.rows(top, compact: true)
        additional = Self.rows(visible.filter { !ids.contains($0.id) }, compact: false)
    }

    public func filledCount(_ values: [String: String]) -> Int {
        fields.filter { !(values[$0.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    }

    public func isAdditional(_ field: RecordField) -> Bool {
        additional.contains { $0.contains(where: { $0.id == field.id }) }
    }

    private static func rows(_ fields: [RecordField], compact: Bool) -> [[RecordField]] {
        func short(_ f: RecordField) -> Bool { f.displayName.count <= 6 && f.unit.count <= 4 }
        var result: [[RecordField]] = []
        var remaining = fields[...]
        while let first = remaining.popFirst() {
            var row = [first]
            if compact, let next = remaining.first, short(first), short(next),
               (first.kind == .text) != (next.kind == .text) {
                row.append(next)
                remaining.removeFirst()
            } else if first.kind != .text, short(first) {
                while row.count < 3, let next = remaining.first, next.kind != .text, short(next) {
                    row.append(next)
                    remaining.removeFirst()
                }
            }
            result.append(row)
        }
        return result
    }
}

public extension RecordField {
    /// Used both for error focus in the editor and for the final storage validation.
    func parseInput(_ raw: String) throws -> RecordFieldValue? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        let parsed: RecordFieldValue?
        switch kind {
        case .text: parsed = .string(normalizeLF(raw))
        case .integer: parsed = Int64(text).map(RecordFieldValue.int)
        case .float: parsed = Double(text).map(RecordFieldValue.double)
        }
        guard let parsed, accepts(parsed) else {
            let expected = kind == .integer ? "整数" : "数值"
            throw SyncCoreError.validation(code: "INVALID_FIELD", detail: "「\(displayName)」需要填写有效的\(expected)。")
        }
        return parsed
    }
}

/// Field keys are unique within a type only. Keep other types' drafts out of the save request.
public struct RecordInputValues: Sendable {
    public var current: [String: String]
    private var cached: [String: [String: String]] = [:]

    public init(_ current: [String: String] = [:]) {
        self.current = current
    }

    public var hasOtherInput: Bool {
        cached.values.contains { $0.values.contains { !$0.isEmpty } }
    }

    public mutating func switchType(from previous: String, to next: String) {
        guard previous != next else { return }
        cached[previous] = current
        current = cached.removeValue(forKey: next) ?? [:]
    }
}
