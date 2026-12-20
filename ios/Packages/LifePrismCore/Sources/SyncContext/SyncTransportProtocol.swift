import Foundation

public protocol SyncTransportProtocol: Sendable {
    func hello() async throws -> SyncHello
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
