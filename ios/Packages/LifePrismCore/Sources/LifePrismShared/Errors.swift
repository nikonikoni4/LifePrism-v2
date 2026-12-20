import Foundation

public enum SyncCoreError: Error, LocalizedError, Sendable, Equatable {
    case validation(code: String, detail: String)
    case payloadTooLarge(
        code: String = "PAYLOAD_TOO_LARGE",
        detail: String,
        table: String? = nil,
        pk: String? = nil,
        syncSeq: Int64? = nil,
        limitBytes: Int? = nil
    )
    case conflict(code: String, detail: String)
    case staleVersion(StaleVersionContext)
    case notFound(code: String, detail: String)
    case dataIntegrity(code: String, detail: String)
    case storage(detail: String)
    case network(statusCode: Int?, code: String, detail: String)

    public var code: String {
        switch self {
        case .validation(let code, _),
             .payloadTooLarge(let code, _, _, _, _, _),
             .conflict(let code, _),
             .notFound(let code, _),
             .dataIntegrity(let code, _),
             .network(_, let code, _):
            return code
        case .staleVersion(let ctx):
            return ctx.code.rawValue
        case .storage:
            return "STORAGE_ERROR"
        }
    }

    public var detail: String {
        switch self {
        case .validation(_, let detail),
             .payloadTooLarge(_, let detail, _, _, _, _),
             .conflict(_, let detail),
             .notFound(_, let detail),
             .dataIntegrity(_, let detail),
             .storage(let detail),
             .network(_, _, let detail):
            return detail
        case .staleVersion(let ctx):
            return ctx.detail
        }
    }

    public var errorDescription: String? {
        "[\(code)] \(detail)"
    }
}
