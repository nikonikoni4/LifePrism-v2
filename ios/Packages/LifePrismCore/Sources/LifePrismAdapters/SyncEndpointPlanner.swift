import Foundation
import LifePrismShared

public func normalizeSyncBaseURL(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty
    else { return nil }
    return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
}

/// Build an ordered, deduplicated list of candidate HTTPS URLs for the paired Windows Sync Host.
/// - When an explicit manual override URL is provided, only that URL is tried.
/// - Otherwise fresh Bonjour endpoints matching `(hostInstanceId, pinnedCertFingerprint)` are tried
///   before falling back to the persisted Keychain `baseUrl`.
public func planSyncHostCandidates(
    overrideBaseURL: String?,
    discoveredHosts: [DiscoveredSyncHost],
    pairedCredential: PairedHostCredential
) -> [String] {
    if let override = normalizeSyncBaseURL(overrideBaseURL) {
        return [override]
    }
    var candidates: [String] = []
    func appendUnique(_ url: String) {
        guard !candidates.contains(where: { utf8Equal($0, url) }) else { return }
        candidates.append(url)
    }
    for host in discoveredHosts where
        utf8Equal(host.hostInstanceId, pairedCredential.hostInstanceId)
        && constantTimeUTF8Equal(host.certFingerprint, pairedCredential.pinnedCertFingerprint)
    {
        if let normalized = normalizeSyncBaseURL(host.baseURLString) {
            appendUnique(normalized)
        }
    }
    if let persisted = normalizeSyncBaseURL(pairedCredential.baseUrl) {
        appendUnique(persisted)
    }
    return candidates
}

public enum SyncFailureClassification: Sendable, Equatable {
    case credentialInvalid(userMessage: String, failFast: Bool)
    case unreachable(userMessage: String)
    case other(userMessage: String)

    public var userMessage: String {
        switch self {
        case .credentialInvalid(let msg, _), .unreachable(let msg), .other(let msg):
            return msg
        }
    }
}

public func classifySyncError(_ error: Error) -> SyncFailureClassification {
    guard let syncErr = error as? SyncCoreError else {
        return .other(userMessage: error.localizedDescription)
    }
    switch syncErr {
    case .dataIntegrity(let code, _) where code == "TLS_PIN_MISMATCH":
        // Could be regenerated cert OR DHCP IP reassigned to another host; let other candidates run first.
        return .credentialInvalid(
            userMessage: "电脑证书已变更，请重新扫码配对。",
            failFast: false
        )
    case .validation(let code, let detail):
        if code == "HTTP_401" || code == "HTTP_403" || code == "SYNC_UNAUTHORIZED"
            || code == "UNAUTHORIZED" || code == "REVOKED"
        {
            return .credentialInvalid(
                userMessage: "配对凭据已失效或已被电脑撤销，请重新扫码配对。",
                failFast: true
            )
        }
        if code == "UNSUPPORTED_SYNC_PROTOCOL" {
            return .credentialInvalid(userMessage: detail, failFast: true)
        }
        return .other(userMessage: detail)
    case .conflict(let code, let detail) where code == "PEER_INSTANCE_MISMATCH":
        return .credentialInvalid(userMessage: detail, failFast: false)
    case .network:
        return .unreachable(userMessage: "请确认手机与电脑在同一 Wi-Fi，且电脑端已开启同步服务。")
    default:
        return .other(userMessage: syncErr.localizedDescription)
    }
}
