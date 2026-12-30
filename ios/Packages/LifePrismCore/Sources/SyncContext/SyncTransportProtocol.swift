import Foundation
import LifePrismShared

public protocol SyncTransportProtocol: Sendable {
    func hello() async throws -> SyncHello
    func acquireSession(ttlSeconds: Double) async throws -> LanSyncSessionLease?
    func heartbeatSession(
        sessionId: String,
        leaseGeneration: Int64,
        ttlSeconds: Double?
    ) async throws -> LanSyncSessionLease
    func releaseSession(sessionId: String, leaseGeneration: Int64) async throws
    func pullChanges(
        clientInstanceId: String,
        sinceSeq: Int64,
        upperSeq: Int64?,
        maxBytes: Int?
    ) async throws -> SyncChangesPage
    func pushChanges(_ batch: SyncChangesBatch) async throws -> PushAck
    func missingBlobs(_ sha256List: [String]) async throws -> [String]
    func downloadBlobChunk(sha256: String, offset: Int64, length: Int) async throws -> BlobChunk?
    func blobUploadOffset(sha256: String) async throws -> Int64
    func uploadBlobChunk(sha256: String, offset: Int64, data: Data) async throws -> Int64
    func finalizeBlobUpload(sha256: String) async throws
}

public extension SyncTransportProtocol {
    func acquireSession(ttlSeconds: Double = SyncProtocolConstants.defaultLanSessionTtlSeconds) async throws -> LanSyncSessionLease? {
        nil
    }

    func heartbeatSession(
        sessionId: String,
        leaseGeneration: Int64,
        ttlSeconds: Double? = nil
    ) async throws -> LanSyncSessionLease {
        throw SyncCoreError.notFound(code: "LAN_SESSION_UNSUPPORTED", detail: "Transport does not support explicit LAN sessions")
    }

    func releaseSession(sessionId: String, leaseGeneration: Int64) async throws {}
}
