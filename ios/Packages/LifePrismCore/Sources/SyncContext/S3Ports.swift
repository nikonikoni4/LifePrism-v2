import Foundation

public protocol BinaryReaderPort {
    func read(maxBytes: Int) throws -> Data
}

public protocol BinaryWriterPort {
    func write(_ data: Data) throws
}

public final class DataBufferReader: BinaryReaderPort {
    private let data: Data
    private var offset: Int = 0

    public init(_ data: Data) {
        self.data = data
    }

    public func read(maxBytes: Int) throws -> Data {
        guard maxBytes > 0, offset < data.count else { return Data() }
        let end = min(offset + maxBytes, data.count)
        let slice = data.subdata(in: offset..<end)
        offset = end
        return slice
    }
}

public final class DataBufferWriter: BinaryWriterPort {
    public private(set) var buffer = Data()

    public init() {}

    public func write(_ data: Data) throws {
        buffer.append(data)
    }
}

public protocol SyncCryptoPort: Sendable {
    func sha256Hex(_ data: Data) -> String
    func generateEd25519Keypair() throws -> (seed32B: Data, pubkey32B: Data)
    func ed25519PubkeyFromSeed(_ seed32B: Data) throws -> Data
    func ed25519Sign(seed32B: Data, message: Data) throws -> Data
    func ed25519Verify(pubkey32B: Data, message: Data, signature64B: Data) -> Bool

    func generateRecoveryKey() throws -> (rk16B: Data, formatted: String)
    func formatRecoveryKey(_ rk16B: Data) throws -> String
    func parseRecoveryKey(_ formatted: String) throws -> Data

    func deriveVaultKek(
        rk16B: Data,
        passphrase: String?,
        salt32B: Data,
        mKib: Int64,
        t: Int64,
        p: Int64
    ) throws -> Data

    func createVaultHeader(
        rk16B: Data,
        passphrase: String?,
        protocolVersion: Int64,
        schemaVersion: Int64,
        registeredTablesHash: String,
        mKib: Int64,
        t: Int64,
        p: Int64
    ) throws -> (VaultHeader, UnwrappedVaultSecrets)

    func unwrapVaultKeys(
        header: VaultHeader,
        rk16B: Data,
        passphrase: String?
    ) throws -> UnwrappedVaultSecrets

    func computeBlindedBlobRelKey(vaultId: String, plainSha256: String, rdk: Data) throws -> String
    func parseLpe2Header(_ envelopeBytes: Data) throws -> LPE2Header

    func sealLpe2(
        plaintext: Data,
        vaultId: String,
        relKey: String,
        signerKind: UInt8,
        signerSlotIdHex: String,
        signingSeed32B: Data,
        rdk: Data,
        compress: Bool
    ) throws -> Data

    func openLpe2(
        envelopeBytes: Data,
        vaultId: String,
        relKey: String,
        expectedSignerKind: UInt8,
        expectedSignerSlotIdHex: String,
        signerPubkey32B: Data,
        rdk: Data
    ) throws -> (LPE2Header, Data)

    func createLpb2UploadPlan(
        vaultId: String,
        plainSha256: String,
        totalPlainSize: Int64,
        rdk: Data
    ) throws -> LPB2UploadPlan

    func encryptLpb2Stream(
        plan: LPB2UploadPlan,
        reader: BinaryReaderPort,
        writer: BinaryWriterPort,
        rdk: Data
    ) throws -> Int64

    func encryptLpb2Part(
        plan: LPB2UploadPlan,
        plainPartBytes: Data,
        partNumber: Int,
        chunksPerPart: Int,
        rdk: Data
    ) throws -> Data

    func decryptLpb2Stream(
        reader: BinaryReaderPort,
        writer: BinaryWriterPort,
        vaultId: String,
        relKey: String,
        expectedPlainSha256: String,
        expectedPlainSize: Int64,
        expectedPartition: String,
        rdk: Data
    ) throws -> VerifiedBlobResult
}

/// Compile-time append-only S3 port (ZERO `deleteObject` — `ObjectSyncEngine` accepts ONLY this!).
public protocol AppendOnlyObjectStorePort: Sendable {
    func headObject(relKey: String) async throws -> S3HeadResult?
    func getObject(
        relKey: String,
        ifNoneMatch: String?,
        ifMatch: String?,
        byteRange: (Int64, Int64)?,
        maxBytes: Int64?
    ) async throws -> S3GetResult?
    func getObjectStream(
        relKey: String,
        sink: BinaryWriterPort,
        ifMatch: String?,
        maxBytes: Int64?
    ) async throws -> S3HeadResult?
    func putObject(
        relKey: String,
        body: Data,
        ifNoneMatch: String?,
        ifMatch: String?,
        contentType: String
    ) async throws -> S3PutResult
    func listObjects(
        prefix: String,
        continuationToken: String?,
        maxKeys: Int
    ) async throws -> S3ListPage
    func createMultipartUpload(relKey: String, contentType: String) async throws -> String
    func uploadPart(relKey: String, uploadId: String, partNumber: Int, body: Data) async throws -> S3UploadedPart
    func listParts(relKey: String, uploadId: String) async throws -> [S3UploadedPart]
    func completeMultipartUpload(
        relKey: String,
        uploadId: String,
        parts: [S3UploadedPart],
        ifNoneMatch: String?
    ) async throws -> S3PutResult
    func abortMultipartUpload(relKey: String, uploadId: String) async throws
    func probeCapabilities(probeId: String?) async -> S3CapabilityReport
    func close()
}

/// Full S3 object store port adding `deleteObject` solely for `S3Client` `_probes/<probe_id>/` cleanup.
public protocol ObjectStorePort: AppendOnlyObjectStorePort {
    func deleteObject(relKey: String) async throws
}

public extension AppendOnlyObjectStorePort {
    func getObject(
        relKey: String,
        ifNoneMatch: String?,
        ifMatch: String?,
        byteRange: (Int64, Int64)?
    ) async throws -> S3GetResult? {
        try await getObject(
            relKey: relKey,
            ifNoneMatch: ifNoneMatch,
            ifMatch: ifMatch,
            byteRange: byteRange,
            maxBytes: nil
        )
    }
}
