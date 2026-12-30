import Foundation
import LifePrismInfra
import LifePrismShared

public enum S3KeyStoreMigrationState: String {
    case copiedVerified = "COPIED_VERIFIED"
    case cleanupPending = "CLEANUP_PENDING"
    case done = "DONE"
}

public func migrateLegacyFileKeyStoreIfNeeded(
    stateStore: SqliteS3StateStore, staging: LocalS3FileStaging,
    keyStore: any S3KeyStorePort, crypto: any SyncCryptoPort
) throws {
    guard let state = try stateStore.getState(), let ref = state.keyRef, let vault = state.vaultId else { return }
    let db = stateStore.db
    let marker = "s3_keystore_migration_state"
    let legacy = staging.dataDirURL.appendingPathComponent(".s3-keys")
    let fm = FileManager.default
    let previous = try db.inRead { try db.getMeta(marker) }
    guard fm.fileExists(atPath: legacy.path) || previous == "CLEANUP_PENDING" || previous == "COPIED_VERIFIED" else { return }
    guard legacy.resolvingSymlinksInPath().path == staging.dataDirURL.resolvingSymlinksInPath().appendingPathComponent(".s3-keys").path else {
        throw S3KeyStoreUnavailableError(detail: "Unsafe legacy key directory")
    }
    let file = try LocalFileS3KeyStore(rootURL: legacy).fileURL(for: ref)
    let exists = fm.fileExists(atPath: file.path)
    guard exists || previous == "CLEANUP_PENDING" || previous == "COPIED_VERIFIED" else { return }
    func mark(_ phase: S3KeyStoreMigrationState) throws {
        try db.inTransaction { try db.setMeta(marker, value: phase.rawValue) }
    }
    let invalid = S3KeyStoreUnavailableError(detail: "Legacy key does not match the current vault")
    func verify(_ key: S3KeyMaterial) throws {
        guard key.vaultId == vault, key.localSlotId == state.localSlotId else { throw invalid }
        if let seed = key.deviceSeed32B {
            guard try crypto.ed25519PubkeyFromSeed(seed) == key.devicePubkey32B else { throw invalid }
        }
        func verifyRoster(_ roster: DeviceRoster) throws {
            guard roster.vaultId == vault, !roster.devices.isEmpty else { throw invalid }
            for entry in roster.devices {
                _ = try S3TrustVerifier.verifyDeviceCert(entry.cert, expectedVaultId: vault,
                    expectedAdminPubkeyBytes: key.adminPubkey32B, crypto: crypto)
            }
            if let slot = state.localSlotId {
                guard let entry = roster.deviceBySlot(slot), entry.instanceId == db.instanceId,
                      entry.role == state.localRole, key.deviceSeed32B != nil,
                      entry.cert.devicePubkeyBytes == key.devicePubkey32B else { throw invalid }
            } else {
                guard state.readOnlyRestoreOnly, key.deviceSeed32B == nil, key.devicePubkey32B == nil else { throw invalid }
            }
        }
        switch state.initState {
        case .ready:
            guard let cp = try stateStore.getRosterCheckpoint(vaultId: vault)?.checkpoint else { throw invalid }
            try verifyRoster(cp.verifiedRoster)
        case .vaultPrepared, .vaultCreated, .rosterPrepared, .rosterCreated:
            guard state.localSlotId != nil, key.deviceSeed32B != nil, let path = state.frozenInitVaultRelPath,
                  let bytes = try staging.readFrozenFile(relPath: path), crypto.sha256Hex(bytes) == state.frozenInitVaultSha256 else { throw invalid }
            let header = try VaultHeader.fromBytes(bytes)
            guard header.vaultId == vault, header.vaultAdminPubkeyBytes == key.adminPubkey32B else { throw invalid }
            if state.initState == .rosterPrepared || state.initState == .rosterCreated {
                guard let path = state.frozenInitRosterRelPath, let bytes = try staging.readFrozenFile(relPath: path),
                      crypto.sha256Hex(bytes) == state.frozenInitRosterSha256 else { throw invalid }
                let verified = try S3TrustVerifier.verifyAuthenticatedRoster(prevCheckpoint: nil, targetRosterEnvelope: bytes,
                    expectedVaultId: vault, expectedAdminPubkeyBytes: key.adminPubkey32B,
                    expectedProtocolVersion: header.protocolVersion, expectedSchemaVersion: header.schemaVersion,
                    expectedRegisteredTablesHash: header.registeredTablesHash, rdk: key.rdk32B, crypto: crypto)
                guard verified.rosterDigest == state.frozenInitRosterDigest else { throw invalid }
                try verifyRoster(verified.roster)
            }
        case .unconfigured: throw invalid
        }
    }
    if let existing = try keyStore.load(keyRef: ref) {
        try verify(existing)
    } else {
        guard exists, previous != "COPIED_VERIFIED", previous != "CLEANUP_PENDING" else { throw invalid }
        let material = try LocalFileS3KeyStore.decode(Data(contentsOf: file), migrating: true)
        try verify(material)
        try keyStore.save(keyRef: ref, material: material)
        guard try keyStore.load(keyRef: ref) == material else { throw invalid }
    }
    if previous != "CLEANUP_PENDING" {
        try mark(.copiedVerified)
        try mark(.cleanupPending)
    }
    if exists {
        let attrs = try fm.attributesOfItem(atPath: file.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular, (attrs[.referenceCount] as? NSNumber)?.intValue == 1,
              let size = (attrs[.size] as? NSNumber)?.intValue, size <= 65536 else { throw invalid }
        let handle = try FileHandle(forWritingTo: file)
        do {
            defer { try? handle.close() }
            try handle.write(contentsOf: Data(repeating: 0, count: size))
            try handle.synchronize()
        }
        try fm.removeItem(at: file)
    }
    try mark(.done)
}
