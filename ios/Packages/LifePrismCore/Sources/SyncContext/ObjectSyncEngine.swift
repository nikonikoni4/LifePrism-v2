import Foundation
import LifePrismInfra
import LifePrismShared

/// S3-compatible E2EE Object Storage Sync engine (Phase 3: WAL, blobs, backup proof).
/// Mirrors Python `ObjectSyncEngine` 1:1 with strictly append-only remote history.
public final class ObjectSyncEngine: @unchecked Sendable {
    private enum AuthAction {
        case startup
        case publish
        case reconcile
        case pull
    }

    private static let maxInit404Retries = 3
    private static let maxWalPrepareRetries = 2

    public let backend: any S3EngineBackendPort
    public let store: any AppendOnlyObjectStorePort
    public let crypto: any SyncCryptoPort
    public let coordinator: SyncCoordinator
    public let keyStore: any S3KeyStorePort
    public let staging: any S3WalFileStagingPort
    public let partitionBlobs: any S3PartitionBlobStorePort
    public let reconciler: any RuntimeSideEffectReconcilerPort
    public let deviceProfile: any S3DeviceProfilePort
    public let clock: any SyncClock
    public let preMergeVerifier: (any PreMergeBackupVerifierPort)?
    public let preSyncHooks: [any S3PreSyncHookProtocol]
    public let isolatedRebuildExecutor: IsolatedDivergenceRebuildExecutor?
    public let segmentSoftBudgetBytes: Int

    public init(
        backend: any S3EngineBackendPort,
        store: any AppendOnlyObjectStorePort,
        crypto: any SyncCryptoPort,
        coordinator: SyncCoordinator,
        keyStore: any S3KeyStorePort,
        staging: any S3WalFileStagingPort,
        partitionBlobs: any S3PartitionBlobStorePort,
        reconciler: any RuntimeSideEffectReconcilerPort,
        deviceProfile: any S3DeviceProfilePort,
        clock: any SyncClock = SystemSyncClock(),
        preMergeVerifier: (any PreMergeBackupVerifierPort)? = nil,
        preSyncHooks: [any S3PreSyncHookProtocol] = [],
        isolatedRebuildExecutor: IsolatedDivergenceRebuildExecutor? = nil,
        segmentSoftBudgetBytes: Int = S3WalConstants.segmentSoftBudgetBytes
    ) {
        self.isolatedRebuildExecutor = isolatedRebuildExecutor
        self.backend = backend
        self.store = store
        self.crypto = crypto
        self.coordinator = coordinator
        self.keyStore = keyStore
        self.staging = staging
        self.partitionBlobs = partitionBlobs
        self.reconciler = reconciler
        self.deviceProfile = deviceProfile
        self.clock = clock
        self.preMergeVerifier = preMergeVerifier
        self.preSyncHooks = preSyncHooks
        self.segmentSoftBudgetBytes = segmentSoftBudgetBytes
    }

    public func registeredTablesHash() throws -> String {
        try computeRegisteredTablesHash(backend.registeredTables)
    }

    private func requireState() throws -> S3SyncStateRecord {
        guard let st = try backend.getState() else {
            throw SyncCoreError.conflict(code: "S3_NOT_CONFIGURED", detail: "S3 object storage is not configured")
        }
        return st
    }

    private func requireVaultId(_ st: S3SyncStateRecord) throws -> String {
        guard let vid = st.vaultId else {
            throw SyncCoreError.dataIntegrity(code: "S3_STATE_CORRUPT", detail: "Missing vault_id in S3 state")
        }
        return vid
    }

    private func requireBucketFp(_ st: S3SyncStateRecord) throws -> String {
        guard let fp = st.bucketFingerprint else {
            throw SyncCoreError.dataIntegrity(code: "S3_STATE_CORRUPT", detail: "Missing bucket_fingerprint in S3 state")
        }
        return fp
    }

    private func requireSlotId(_ st: S3SyncStateRecord) throws -> String {
        guard let sid = st.localSlotId else {
            throw SyncCoreError.dataIntegrity(code: "S3_STATE_CORRUPT", detail: "Missing local_slot_id in S3 state")
        }
        return sid
    }

    private func loadKeysVerified(_ st: S3SyncStateRecord) throws -> S3KeyMaterial {
        guard let keyRef = st.keyRef else {
            throw SyncCoreError.dataIntegrity(code: "KEY_MATERIAL_MISSING", detail: "Missing key_ref in S3 state")
        }
        guard let mat = try keyStore.load(keyRef: keyRef) else {
            throw SyncCoreError.dataIntegrity(code: "KEY_MATERIAL_MISSING", detail: "Key material not found for key_ref '\(keyRef)'")
        }
        if let vid = st.vaultId, mat.vaultId != vid {
            throw SyncCoreError.dataIntegrity(code: "KEY_MATERIAL_MISMATCH", detail: "Key material vault_id mismatch")
        }
        return mat
    }

    private static func slotIdFromUuid() -> String {
        String(UUIDv7Generator.shared.next().replacingOccurrences(of: "-", with: "").prefix(32)).lowercased()
    }

    private static func parseContentRangeTotal(_ contentRange: String?) -> Int64? {
        guard let raw = contentRange?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.lowercased().hasPrefix("bytes ")
        else { return nil }
        let parts = raw.dropFirst(6).split(separator: "/")
        guard parts.count == 2, let total = Int64(parts[1]) else { return nil }
        return total
    }

    private static func isPreconditionOrConflict(_ err: Error) -> Bool {
        guard let sc = err as? SyncCoreError else { return false }
        return sc.code == "S3_PRECONDITION_FAILED" || sc.code == "S3_CONDITIONAL_CONFLICT"
    }

    private static func isAmbiguousOrConflict(_ err: Error) -> Bool {
        guard let sc = err as? SyncCoreError else { return false }
        return sc.code == "S3_PRECONDITION_FAILED"
            || sc.code == "S3_CONDITIONAL_CONFLICT"
            || sc.code == "S3_AMBIGUOUS_WRITE"
    }

    private static func isNotFound(_ err: Error) -> Bool {
        guard let sc = err as? SyncCoreError else { return false }
        if case .notFound = sc { return true }
        return sc.code == "S3_NOT_FOUND"
    }

    private static func isDataIntegrityOrValidation(_ err: Error) -> Bool {
        guard let sc = err as? SyncCoreError else { return false }
        switch sc {
        case .dataIntegrity, .validation: return true
        default: return false
        }
    }

    // MARK: - Configuration & Capability Probe

    public func configureBucket(_ config: S3Config, localRole: SyncRole = .mobileClient) throws -> S3SyncStateRecord {
        try backend.configureBucket(config, localRole: localRole)
    }

    public func probeAndRecordCapabilities(config: S3Config) async throws -> (S3CapabilityReport, S3SyncStateRecord) {
        let st = try requireState()
        let fp = try computeBucketFingerprint(config)
        guard st.bucketFingerprint == fp else {
            throw SyncCoreError.conflict(code: "S3_CONFIG_MISMATCH", detail: "Bucket fingerprint does not match S3Config")
        }
        let report = await store.probeCapabilities(probeId: nil)
        let updated = try backend.recordCapabilityProbe(
            configRevision: st.configRevision,
            bucketFingerprint: fp,
            report: report
        )
        return (report, updated)
    }

    // MARK: - 6-State Atomic Vault Initialization & Crash Resume

    public func initVault(
        passphrase: String? = nil,
        rk16B: Data? = nil,
        localSlotId: String? = nil,
        mKib: Int64 = S3CryptoConstants.argon2idDefaultMKib,
        t: Int64 = S3CryptoConstants.argon2idDefaultT,
        p: Int64 = S3CryptoConstants.argon2idDefaultP
    ) async throws -> (S3SyncStateRecord, String?) {
        try await coordinator.withS3Lease(ownerId: "s3-init:\(backend.instanceId)") { _ in
            var st = try self.requireState()
            if let halt = st.remoteHaltReason {
                throw SyncCoreError.dataIntegrity(code: halt, detail: "Cannot initialize halted S3 state: \(halt)")
            }
            if st.readOnlyRestoreOnly {
                throw SyncCoreError.dataIntegrity(code: "S3_READ_ONLY_BUCKET", detail: "Bucket has not passed capability probe")
            }
            if st.localRole != .windowsPrimary {
                throw SyncCoreError.dataIntegrity(code: "PRIMARY_REQUIRED_FOR_INIT", detail: "Only windows_primary may initialize a new vault")
            }
            if st.initState == .ready {
                return (st, nil)
            }

            let rth = try self.registeredTablesHash()
            var formattedRk: String? = nil

            var transientRK = rk16B ?? Data()
            defer { transientRK.resetBytes(in: 0..<transientRK.count) }
            // Step 1: UNCONFIGURED -> VAULT_PREPARED
            if st.initState == .unconfigured {
                let rawRk: Data
                if let provided = rk16B {
                    rawRk = provided
                    formattedRk = try self.crypto.formatRecoveryKey(provided)
                } else {
                    let generated = try self.crypto.generateRecoveryKey()
                    rawRk = generated.rk16B
                    formattedRk = generated.formatted
                }
                var (header, secrets) = try self.crypto.createVaultHeader(
                    rk16B: rawRk,
                    passphrase: passphrase,
                    protocolVersion: S3CryptoConstants.syncProtocolVersion,
                    schemaVersion: S3WalConstants.s3SchemaVersion,
                    registeredTablesHash: rth,
                    mKib: mKib,
                    t: t,
                    p: p
                )
                defer { secrets.wipeAdminSeed() }
                transientRK = rawRk
                let slotId = localSlotId ?? Self.slotIdFromUuid()
                let (devSeed, devPub) = try self.crypto.generateEd25519Keypair()
                let keyRef = "vault:\(header.vaultId):slot:\(slotId)"
                let material = try S3KeyMaterial(
                    vaultId: header.vaultId,
                    rdk32B: secrets.rdk,
                    adminPubkey32B: secrets.vaultAdminPubkey,
                    localSlotId: slotId,
                    deviceSeed32B: devSeed,
                    devicePubkey32B: devPub
                )
                try self.keyStore.save(keyRef: keyRef, material: material)
                guard let verifiedMat = try self.keyStore.load(keyRef: keyRef),
                      verifiedMat.adminPubkey32B == secrets.vaultAdminPubkey,
                      verifiedMat.devicePubkey32B == devPub,
                      verifiedMat.rdk32B == secrets.rdk
                else {
                    throw SyncCoreError.dataIntegrity(code: "KEYSTORE_VERIFY_FAILED", detail: "KeyStore read-back verification failed")
                }
                let vaultRelPath = "init/\(header.vaultId)/vault.json"
                let frozenSha = try self.staging.writeFrozenFile(relPath: vaultRelPath, data: try header.toCanonicalBytes())
                st = try self.backend.saveVaultPrepared(
                    vaultId: header.vaultId,
                    localSlotId: slotId,
                    localRole: .windowsPrimary,
                    keyRef: keyRef,
                    frozenInitVaultRelPath: vaultRelPath,
                    frozenInitVaultSha256: frozenSha
                )
            }

            let vaultId = try self.requireVaultId(st)
            let localSlot = try self.requireSlotId(st)
            let keys = try self.loadKeysVerified(st)

            // Step 2: VAULT_PREPARED -> VAULT_CREATED
            if st.initState == .vaultPrepared {
                guard let relPath = st.frozenInitVaultRelPath, let expSha = st.frozenInitVaultSha256 else {
                    throw SyncCoreError.dataIntegrity(code: "INIT_STATE_CORRUPT", detail: "Missing frozen init vault pointers")
                }
                guard let frozenVault = try self.staging.readFrozenFile(relPath: relPath),
                      utf8Equal(self.crypto.sha256Hex(frozenVault), expSha)
                else {
                    try self.backend.setRemoteHalt(reason: "INIT_FROZEN_FILE_CORRUPT", haltWalId: nil)
                    throw SyncCoreError.dataIntegrity(code: "INIT_FROZEN_FILE_CORRUPT", detail: "Frozen init vault.json missing or corrupt")
                }
                _ = try await self.putInitObjectIdempotent(
                    relKey: S3WalConstants.vaultHeaderRelKey,
                    frozenBytes: frozenVault,
                    expectedSha256: expSha,
                    conflictHaltCode: "VAULT_ALREADY_EXISTS",
                    contentType: "application/json",
                    verifyRosterArgs: nil
                )
                st = try self.backend.markVaultCreated(vaultId: vaultId)
            }

            // Step 3: VAULT_CREATED -> ROSTER_PREPARED
            if st.initState == .vaultCreated {
                try await self.verifyRemoteVaultIdentity(st)
                guard transientRK.count == 16, let path = st.frozenInitVaultRelPath,
                      let bytes = try self.staging.readFrozenFile(relPath: path),
                      self.crypto.sha256Hex(bytes) == st.frozenInitVaultSha256,
                      let devPub = keys.devicePubkey32B else {
                    throw SyncCoreError.dataIntegrity(code: "KEY_MATERIAL_MISSING", detail: "Missing admin/device keys for genesis roster")
                }
                var unlocked = try self.crypto.unwrapVaultKeys(header: VaultHeader.fromBytes(bytes), rk16B: transientRK, passphrase: passphrase)
                defer { unlocked.wipeAdminSeed() }
                guard unlocked.vaultId == vaultId, unlocked.rdk == keys.rdk32B, unlocked.vaultAdminPubkey == keys.adminPubkey32B else {
                    throw SyncCoreError.dataIntegrity(code: "KEY_MATERIAL_MISMATCH", detail: "Frozen vault identity mismatch")
                }
                let cert = try S3TrustVerifier.issueDeviceCert(
                    vaultId: vaultId,
                    slotId: localSlot,
                    instanceId: self.backend.instanceId,
                    devicePubkeyB64: devPub.base64EncodedString(),
                    role: .windowsPrimary,
                    issuedTerm: 1,
                    adminSeed32B: unlocked.vaultAdminSeed,
                    crypto: self.crypto
                )
                let entry = try RosterDeviceEntry(
                    slotId: localSlot,
                    instanceId: self.backend.instanceId,
                    role: .windowsPrimary,
                    devicePubkeyB64: cert.devicePubkeyB64,
                    status: .active,
                    cert: cert
                )
                let genesis = try DeviceRoster(
                    format: S3CryptoConstants.rosterFormat,
                    vaultId: vaultId,
                    protocolVersion: S3CryptoConstants.syncProtocolVersion,
                    schemaVersion: S3WalConstants.s3SchemaVersion,
                    registeredTablesHash: rth,
                    rosterGeneration: 1,
                    prevRosterDigest: nil,
                    primaryTerm: 1,
                    activePrimarySlotId: localSlot,
                    devices: [entry]
                )
                let rosterPlain = try genesis.toCanonicalBytes()
                let rosterDigest = self.crypto.sha256Hex(rosterPlain)
                let rosterEnv = try self.crypto.sealLpe2(
                    plaintext: rosterPlain,
                    vaultId: vaultId,
                    relKey: S3CryptoConstants.deviceRosterRelKey,
                    signerKind: S3CryptoConstants.lpe2SignerAdmin,
                    signerSlotIdHex: S3CryptoConstants.lpe2AdminSlotHex,
                    signingSeed32B: unlocked.vaultAdminSeed,
                    rdk: keys.rdk32B,
                    compress: true
                )
                let rosterRelPath = "init/\(vaultId)/device_roster.lpe"
                let frozenRosterSha = try self.staging.writeFrozenFile(relPath: rosterRelPath, data: rosterEnv)
                st = try self.backend.saveRosterPrepared(
                    vaultId: vaultId,
                    frozenInitRosterRelPath: rosterRelPath,
                    frozenInitRosterSha256: frozenRosterSha,
                    frozenInitRosterDigest: rosterDigest
                )
            }

            // Step 4: ROSTER_PREPARED -> ROSTER_CREATED
            if st.initState == .rosterPrepared {
                try await self.verifyRemoteVaultIdentity(st)
                guard let relPath = st.frozenInitRosterRelPath,
                      let expSha = st.frozenInitRosterSha256,
                      let expDigest = st.frozenInitRosterDigest
                else {
                    throw SyncCoreError.dataIntegrity(code: "INIT_STATE_CORRUPT", detail: "Missing frozen init roster pointers")
                }
                guard let frozenRoster = try self.staging.readFrozenFile(relPath: relPath),
                      utf8Equal(self.crypto.sha256Hex(frozenRoster), expSha)
                else {
                    try self.backend.setRemoteHalt(reason: "INIT_FROZEN_FILE_CORRUPT", haltWalId: nil)
                    throw SyncCoreError.dataIntegrity(code: "INIT_FROZEN_FILE_CORRUPT", detail: "Frozen init roster missing or corrupt")
                }
                let rosterEtag = try await self.putInitObjectIdempotent(
                    relKey: S3CryptoConstants.deviceRosterRelKey,
                    frozenBytes: frozenRoster,
                    expectedSha256: expSha,
                    conflictHaltCode: "ROSTER_INIT_CONFLICT",
                    contentType: "application/octet-stream",
                    verifyRosterArgs: (vaultId, keys, expDigest)
                )
                st = try self.backend.markRosterCreated(vaultId: vaultId, rosterEtag: rosterEtag)
            }

            // Step 5: ROSTER_CREATED -> READY
            if st.initState == .rosterCreated {
                guard let remoteRoster = try await self.store.getObject(
                    relKey: S3CryptoConstants.deviceRosterRelKey,
                    ifNoneMatch: nil,
                    ifMatch: nil,
                    byteRange: nil,
                    maxBytes: S3WalConstants.controlMaxGetBytes
                ) else {
                    throw SyncCoreError.network(statusCode: 404, code: "ROSTER_MISSING", detail: "Remote roster vanished before READY")
                }
                let verified = try S3TrustVerifier.verifyAuthenticatedRoster(
                    prevCheckpoint: nil,
                    targetRosterEnvelope: remoteRoster.body,
                    expectedVaultId: vaultId,
                    expectedAdminPubkeyBytes: keys.adminPubkey32B,
                    expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
                    expectedSchemaVersion: S3WalConstants.s3SchemaVersion,
                    expectedRegisteredTablesHash: rth,
                    rdk: keys.rdk32B,
                    crypto: self.crypto
                )
                if let expDig = st.frozenInitRosterDigest, verified.rosterDigest != expDig {
                    try self.backend.setRemoteHalt(reason: "ROSTER_INIT_CONFLICT", haltWalId: nil)
                    throw SyncCoreError.dataIntegrity(code: "ROSTER_INIT_CONFLICT", detail: "Genesis roster digest mismatch")
                }
                st = try self.backend.completeInitReadyAtomic(
                    vaultId: vaultId,
                    checkpoint: verified.checkpoint,
                    rosterEtag: remoteRoster.etag ?? st.frozenInitRosterEtag,
                    localRole: .windowsPrimary
                )
                try self.deviceProfile.recordS3DeviceName(
                    vaultId: vaultId,
                    instanceId: self.backend.instanceId,
                    deviceName: try self.deviceProfile.getLocalDeviceName(),
                    role: .windowsPrimary
                )
                try await self.coordinator.setS3Enabled(true)
                self.staging.removeWalDir(relDir: "init/\(vaultId)")
            }

            return (st, formattedRk)
        }
    }

    private func verifyRemoteVaultIdentity(_ st: S3SyncStateRecord) async throws {
        guard let expSha = st.frozenInitVaultSha256 else {
            throw SyncCoreError.dataIntegrity(code: "INIT_STATE_CORRUPT", detail: "Missing frozen_init_vault_sha256")
        }
        guard let remote = try await store.getObject(
            relKey: S3WalConstants.vaultHeaderRelKey,
            ifNoneMatch: nil,
            ifMatch: nil,
            byteRange: nil,
            maxBytes: S3WalConstants.controlMaxGetBytes
        ) else {
            throw SyncCoreError.notFound(code: "VAULT_NOT_FOUND", detail: "Remote vault.json missing during init verification")
        }
        guard utf8Equal(crypto.sha256Hex(remote.body), expSha) else {
            try backend.setRemoteHalt(reason: "VAULT_ALREADY_EXISTS", haltWalId: nil)
            throw SyncCoreError.dataIntegrity(code: "VAULT_ALREADY_EXISTS", detail: "Remote vault.json mismatches our prepared vault")
        }
    }

    private func putInitObjectIdempotent(
        relKey: String,
        frozenBytes: Data,
        expectedSha256: String,
        conflictHaltCode: String,
        contentType: String,
        verifyRosterArgs: (vaultId: String, keys: S3KeyMaterial, expectedDigest: String)?
    ) async throws -> String {
        for attempt in 0..<Self.maxInit404Retries {
            do {
                let res = try await store.putObject(
                    relKey: relKey,
                    body: frozenBytes,
                    ifNoneMatch: "*",
                    ifMatch: nil,
                    contentType: contentType
                )
                return res.etag
            } catch {
                guard Self.isAmbiguousOrConflict(error) else { throw error }
                guard let remote = try await store.getObject(
                    relKey: relKey,
                    ifNoneMatch: nil,
                    ifMatch: nil,
                    byteRange: nil,
                    maxBytes: S3WalConstants.controlMaxGetBytes
                ) else {
                    if attempt + 1 < Self.maxInit404Retries { continue }
                    throw SyncCoreError.network(statusCode: nil, code: "INIT_TRANSIENT_CONFLICT", detail: "Conditional create of \(relKey) returned conflict then 404")
                }
                guard utf8Equal(crypto.sha256Hex(remote.body), expectedSha256) else {
                    try backend.setRemoteHalt(reason: conflictHaltCode, haltWalId: nil)
                    throw SyncCoreError.dataIntegrity(code: conflictHaltCode, detail: "Competing remote object at \(relKey)")
                }
                if let args = verifyRosterArgs {
                    let verified = try S3TrustVerifier.verifyAuthenticatedRoster(
                        prevCheckpoint: nil,
                        targetRosterEnvelope: remote.body,
                        expectedVaultId: args.vaultId,
                        expectedAdminPubkeyBytes: args.keys.adminPubkey32B,
                        expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
                        expectedSchemaVersion: S3WalConstants.s3SchemaVersion,
                        expectedRegisteredTablesHash: try registeredTablesHash(),
                        rdk: args.keys.rdk32B,
                        crypto: crypto
                    )
                    guard verified.rosterDigest == args.expectedDigest else {
                        try backend.setRemoteHalt(reason: conflictHaltCode, haltWalId: nil)
                        throw SyncCoreError.dataIntegrity(code: conflictHaltCode, detail: "Remote genesis roster digest mismatch")
                    }
                }
                return remote.etag ?? ""
            }
        }
        throw SyncCoreError.network(statusCode: nil, code: "INIT_TRANSIENT_CONFLICT", detail: "Exhausted init retries for \(relKey)")
    }

    // MARK: - Join Existing Vault / Read-Only Restore / Pre-Merge Safety Receipt

    public func joinExistingVault(
        localRole: SyncRole,
        localSlotId: String? = nil,
        deviceSeed32B: Data? = nil,
        rk16B: Data? = nil,
        passphrase: String? = nil,
        preUnwrappedRdk32B: Data? = nil,
        expectedAdminPubkey32B: Data? = nil,
        readOnlyRestoreOnly: Bool = false,
        restoreMode: Bool = false,
        preMergeReceipt: PreMergeSafetyBackupReceipt? = nil,
        invitation: S3MobileJoin? = nil
    ) async throws -> S3SyncStateRecord {
        try await coordinator.withS3Lease(ownerId: "s3-join:\(backend.instanceId)") { _ in
            let st = try self.requireState()
            if let invitation {
                guard localRole == .mobileClient, localSlotId != nil, deviceSeed32B != nil,
                      !readOnlyRestoreOnly, invitation.report.writable, !invitation.report.readOnlyRestoreOnly,
                      invitation.previous == st, st.localRole == .mobileClient,
                      st.initState == .unconfigured || (st.initState == .ready && st.vaultId != invitation.expectedVault)
                else { throw SyncCoreError.conflict(code: "S3_CHANGE_BUSY", detail: "Binding changed") }
            } else if st.initState != .unconfigured {
                throw SyncCoreError.conflict(code: "INVALID_INIT_STATE", detail: "Local S3 state must be UNCONFIGURED before join")
            }
            let curSeq = try self.backend.currentSyncSeq()
            if restoreMode && curSeq > 0 {
                throw SyncCoreError.validation(code: "RESTORE_REQUIRES_EMPTY_DB", detail: "restoreMode requires currentSyncSeq == 0")
            }
            // ALL non-empty joins (including read-only restore!) MUST pass verified pre-merge safety backup!
            if curSeq > 0 {
                guard let receipt = preMergeReceipt, let verifier = self.preMergeVerifier else {
                    throw SyncCoreError.validation(
                        code: "PRE_MERGE_SAFETY_BACKUP_REQUIRED",
                        detail: "Joining an existing vault with non-empty local data requires a verified PreMergeSafetyBackupReceipt"
                    )
                }
                try verifier.verifyReceipt(
                    receipt,
                    expectedInstanceId: self.backend.instanceId,
                    expectedSyncSeq: curSeq
                )
            }

            guard let vaultObj = try await self.store.getObject(
                relKey: S3WalConstants.vaultHeaderRelKey,
                ifNoneMatch: nil,
                ifMatch: nil,
                byteRange: nil,
                maxBytes: S3WalConstants.controlMaxGetBytes
            ) else {
                throw SyncCoreError.notFound(code: "VAULT_NOT_FOUND", detail: "Remote vault.json not found")
            }
            let header = try VaultHeader.fromBytes(vaultObj.body)
            let rth = try self.registeredTablesHash()
            guard header.protocolVersion == S3CryptoConstants.syncProtocolVersion,
                  header.schemaVersion == S3WalConstants.s3SchemaVersion,
                  header.registeredTablesHash == rth
            else {
                throw SyncCoreError.dataIntegrity(code: "VAULT_VERSION_MISMATCH", detail: "Vault protocol/schema/tables mismatch")
            }

            let rdk: Data
            let adminPub: Data
            if let rk = rk16B {
                var unwrapped = try self.crypto.unwrapVaultKeys(header: header, rk16B: rk, passphrase: passphrase)
                rdk = unwrapped.rdk
                adminPub = unwrapped.vaultAdminPubkey
                unwrapped.wipeAdminSeed()
            } else if let preRdk = preUnwrappedRdk32B, let expAdmin = expectedAdminPubkey32B {
                rdk = preRdk
                adminPub = expAdmin
                guard header.vaultAdminPubkeyBytes == adminPub else {
                    throw SyncCoreError.dataIntegrity(code: "ADMIN_PUBKEY_MISMATCH", detail: "Expected admin pubkey mismatches vault.json")
                }
            } else {
                throw SyncCoreError.validation(code: "MISSING_VAULT_CREDENTIALS", detail: "Provide rk16B or preUnwrappedRdk32B + expectedAdminPubkey32B")
            }

            guard let rosterObj = try await self.store.getObject(
                relKey: S3CryptoConstants.deviceRosterRelKey,
                ifNoneMatch: nil,
                ifMatch: nil,
                byteRange: nil,
                maxBytes: S3WalConstants.controlMaxGetBytes
            ) else {
                throw SyncCoreError.notFound(code: "ROSTER_NOT_FOUND", detail: "Remote device_roster.lpe not found")
            }

            var headVerified = try S3TrustVerifier.verifyAuthenticatedRoster(
                prevCheckpoint: nil,
                targetRosterEnvelope: rosterObj.body,
                expectedVaultId: header.vaultId,
                expectedAdminPubkeyBytes: adminPub,
                expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
                expectedSchemaVersion: S3WalConstants.s3SchemaVersion,
                expectedRegisteredTablesHash: rth,
                rdk: rdk,
                crypto: self.crypto
            )
            if headVerified.roster.rosterGeneration > 1 {
                var archives: [(String, Data)] = []
                for gen in 1..<headVerified.roster.rosterGeneration {
                    let arcKey = try rosterArchiveRelKey(generation: gen)
                    guard let arcObj = try await self.store.getObject(
                        relKey: arcKey,
                        ifNoneMatch: nil,
                        ifMatch: nil,
                        byteRange: nil,
                        maxBytes: S3WalConstants.controlMaxGetBytes
                    ) else {
                        throw SyncCoreError.dataIntegrity(code: "ROSTER_CHAIN_BROKEN", detail: "Missing genesis roster archive \(arcKey)")
                    }
                    archives.append((arcKey, arcObj.body))
                }
                headVerified = try S3TrustVerifier.verifyAuthenticatedRoster(
                    prevCheckpoint: nil,
                    targetRosterEnvelope: rosterObj.body,
                    expectedVaultId: header.vaultId,
                    expectedAdminPubkeyBytes: adminPub,
                    expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
                    expectedSchemaVersion: S3WalConstants.s3SchemaVersion,
                    expectedRegisteredTablesHash: rth,
                    rdk: rdk,
                    crypto: self.crypto,
                    intermediateEnvelopes: archives
                )
            }

            if let invitation, header.vaultId != invitation.expectedVault {
                throw SyncCoreError.dataIntegrity(code: "VAULT_MISMATCH", detail: "Unexpected vault")
            }
            let effectiveRo = readOnlyRestoreOnly || (invitation == nil && st.readOnlyRestoreOnly) || localSlotId == nil
            var devPub: Data? = nil
            if let slotId = localSlotId {
                guard let entry = headVerified.roster.deviceBySlot(slotId) else {
                    throw SyncCoreError.dataIntegrity(code: "UNKNOWN_LOCAL_SLOT", detail: "Local slot \(slotId) not in verified roster")
                }
                if let seed = deviceSeed32B {
                    devPub = try self.crypto.ed25519PubkeyFromSeed(seed)
                }
                if !effectiveRo {
                    guard entry.status == .active,
                          utf8Equal(entry.instanceId, self.backend.instanceId),
                          entry.role == localRole,
                          let dp = devPub,
                          dp.base64EncodedString() == entry.devicePubkeyB64
                    else {
                        throw SyncCoreError.dataIntegrity(code: "LOCAL_SLOT_UNAUTHORIZED", detail: "Local slot credentials/role/status not active")
                    }
                    if localRole == .windowsPrimary {
                        guard headVerified.roster.activePrimarySlotId == slotId,
                              entry.cert.issuedTerm == headVerified.roster.primaryTerm
                        else {
                            throw SyncCoreError.dataIntegrity(code: "LOCAL_SLOT_UNAUTHORIZED", detail: "Local slot is not active primary for current term")
                        }
                    }
                }
            }

            let keyRef = localSlotId.map { "vault:\(header.vaultId):slot:\($0)" } ?? "vault:\(header.vaultId):readonly"
            let material = try S3KeyMaterial(
                vaultId: header.vaultId,
                rdk32B: rdk,
                adminPubkey32B: adminPub,
                localSlotId: localSlotId,
                deviceSeed32B: deviceSeed32B,
                devicePubkey32B: devPub
            )
            try self.keyStore.save(keyRef: keyRef, material: material)
            guard try self.keyStore.load(keyRef: keyRef) != nil else {
                throw SyncCoreError.dataIntegrity(code: "KEYSTORE_VERIFY_FAILED", detail: "KeyStore read-back failed on join")
            }

            let updated = try self.backend.completeJoinReadyAtomic(
                vaultId: header.vaultId,
                localSlotId: localSlotId,
                localRole: localRole,
                primaryTerm: headVerified.roster.primaryTerm,
                keyRef: keyRef,
                readOnlyRestoreOnly: effectiveRo,
                checkpoint: headVerified.checkpoint,
                rosterEtag: rosterObj.etag,
                restoreMode: restoreMode, invitation: invitation
            )
            if !effectiveRo {
                try await self.coordinator.setS3Enabled(true)
            }
            return updated
        }
    }

    // MARK: - Roster Sync, Authorization Gate & Self-Manifest Check

    private func syncLatestRoster(_ state: S3SyncStateRecord, keys: S3KeyMaterial) async throws -> (VerifiedRoster, String?) {
        let vaultId = try requireVaultId(state)
        let bucketFp = try requireBucketFp(state)
        let rth = try registeredTablesHash()
        let cpPair = try backend.getRosterCheckpoint(vaultId: vaultId)
        let prevCp = cpPair?.checkpoint
        let prevEtag = cpPair?.etag

        guard var res = try await store.getObject(
            relKey: S3CryptoConstants.deviceRosterRelKey,
            ifNoneMatch: prevEtag,
            ifMatch: nil,
            byteRange: nil,
            maxBytes: S3WalConstants.controlMaxGetBytes
        ) else {
            try backend.setRemoteHalt(reason: "ROSTER_DISAPPEARED", haltWalId: nil)
            throw SyncCoreError.dataIntegrity(code: "ROSTER_DISAPPEARED", detail: "Remote device_roster.lpe disappeared")
        }

        if res.notModified {
            if let prev = prevCp {
                return (
                    VerifiedRoster(
                        roster: prev.verifiedRoster,
                        rosterDigest: prev.rosterDigest,
                        checkpoint: prev,
                        unchanged: true
                    ),
                    prevEtag
                )
            }
            guard let unconditional = try await store.getObject(
                relKey: S3CryptoConstants.deviceRosterRelKey,
                ifNoneMatch: nil,
                ifMatch: nil,
                byteRange: nil,
                maxBytes: S3WalConstants.controlMaxGetBytes
            ) else {
                try backend.setRemoteHalt(reason: "ROSTER_DISAPPEARED", haltWalId: nil)
                throw SyncCoreError.dataIntegrity(code: "ROSTER_DISAPPEARED", detail: "Remote device_roster.lpe disappeared")
            }
            res = unconditional
        }

        let verified: VerifiedRoster
        do {
            let peek = try S3TrustVerifier.verifyAuthenticatedRoster(
                prevCheckpoint: nil,
                targetRosterEnvelope: res.body,
                expectedVaultId: vaultId,
                expectedAdminPubkeyBytes: keys.adminPubkey32B,
                expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
                expectedSchemaVersion: S3WalConstants.s3SchemaVersion,
                expectedRegisteredTablesHash: rth,
                rdk: keys.rdk32B,
                crypto: crypto
            )
            var intermediates: [(String, Data)] = []
            if let prev = prevCp, peek.roster.rosterGeneration > prev.rosterGeneration + 1 {
                for gen in (prev.rosterGeneration + 1)..<peek.roster.rosterGeneration {
                    let arcKey = try rosterArchiveRelKey(generation: gen)
                    guard let arcObj = try await store.getObject(
                        relKey: arcKey,
                        ifNoneMatch: nil,
                        ifMatch: nil,
                        byteRange: nil,
                        maxBytes: S3WalConstants.controlMaxGetBytes
                    ) else {
                        throw SyncCoreError.dataIntegrity(code: "ROSTER_CHAIN_BROKEN", detail: "Missing intermediate archive \(arcKey)")
                    }
                    intermediates.append((arcKey, arcObj.body))
                }
            }
            verified = try S3TrustVerifier.verifyAuthenticatedRoster(
                prevCheckpoint: prevCp,
                targetRosterEnvelope: res.body,
                expectedVaultId: vaultId,
                expectedAdminPubkeyBytes: keys.adminPubkey32B,
                expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
                expectedSchemaVersion: S3WalConstants.s3SchemaVersion,
                expectedRegisteredTablesHash: rth,
                rdk: keys.rdk32B,
                crypto: crypto,
                intermediateEnvelopes: intermediates
            )
        } catch let err as SyncCoreError {
            if case .dataIntegrity(let code, _) = err {
                try backend.setRemoteHalt(reason: code, haltWalId: nil)
            }
            throw err
        }

        let newEtag = res.etag ?? prevEtag
        try backend.saveRosterCheckpoint(
            vaultId: vaultId,
            bucketFingerprint: bucketFp,
            checkpoint: verified.checkpoint,
            rosterEtag: newEtag
        )
        return (verified, newEtag)
    }

    private func isEntryActiveAuthorizedLocal(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verifiedRoster: VerifiedRoster
    ) -> (Bool, RosterDeviceEntry?) {
        guard let localSlot = state.localSlotId,
              let entry = verifiedRoster.roster.deviceBySlot(localSlot)
        else { return (false, nil) }
        guard let devPub = keys.devicePubkey32B else { return (false, entry) }
        guard entry.status == .active,
              utf8Equal(entry.instanceId, backend.instanceId),
              entry.role == state.localRole,
              entry.devicePubkeyB64 == devPub.base64EncodedString()
        else { return (false, entry) }
        if state.localRole == .windowsPrimary {
            guard verifiedRoster.roster.activePrimarySlotId == localSlot,
                  verifiedRoster.roster.primaryTerm == state.primaryTerm,
                  entry.cert.issuedTerm == state.primaryTerm
            else { return (false, entry) }
        }
        return (true, entry)
    }

    private func isWalCoveredByFinalCheckpoint(
        keys: S3KeyMaterial,
        verifiedRoster: VerifiedRoster,
        entry: RosterDeviceEntry,
        wal: S3OutboxWalRecord
    ) async throws -> Bool {
        guard wal.walKind == .data,
              let fc = entry.effectiveFinalCheckpoint,
              let targetCid = wal.targetCommitId,
              let targetDigest = wal.targetCommitDigest,
              wal.throughSeqInclusive <= fc.throughSeq
        else { return false }

        if wal.throughSeqInclusive == fc.throughSeq
            && targetCid == fc.lastCommitId
            && targetDigest == fc.lastCommitDigest
        {
            let stopCp: CommitCheckpoint? = (wal.prevCommitId != nil && wal.prevCommitDigest != nil)
                ? try CommitCheckpoint(
                    throughSeq: wal.fromSeqExclusive,
                    lastCommitId: wal.prevCommitId!,
                    lastCommitDigest: wal.prevCommitDigest!
                )
                : nil
            var envelopes: [(String, Data)] = []
            var curId: String? = fc.lastCommitId
            let stopId = stopCp?.lastCommitId
            while let cid = curId, cid != stopId {
                let k = try deviceSegmentRelKey(slotId: entry.slotId, commitId: cid)
                guard let got = try await store.getObject(
                    relKey: k,
                    ifNoneMatch: nil,
                    ifMatch: nil,
                    byteRange: nil,
                    maxBytes: S3WalConstants.segmentMaxGetBytes
                ) else { return false }
                envelopes.append((k, got.body))
                let (_, plain) = try crypto.openLpe2(
                    envelopeBytes: got.body,
                    vaultId: verifiedRoster.roster.vaultId,
                    relKey: k,
                    expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
                    expectedSignerSlotIdHex: entry.slotId,
                    signerPubkey32B: entry.cert.devicePubkeyBytes,
                    rdk: keys.rdk32B
                )
                curId = try DeviceSegmentPayload.fromBytes(plain).prevCommitId
            }
            do {
                _ = try S3TrustVerifier.verifyHistoricalCommitChain(
                    verifiedRoster: verifiedRoster,
                    slotId: entry.slotId,
                    commitEnvelopesNewestToOldest: envelopes,
                    stopAtCheckpoint: stopCp,
                    rdk: keys.rdk32B,
                    crypto: crypto
                )
                return true
            } catch {
                return false
            }
        }

        var envelopesToTarget: [(String, Data)] = []
        var curId: String? = fc.lastCommitId
        var foundTarget = false
        while let cid = curId {
            if cid == targetCid {
                foundTarget = true
                break
            }
            let k = try deviceSegmentRelKey(slotId: entry.slotId, commitId: cid)
            guard let got = try await store.getObject(
                relKey: k,
                ifNoneMatch: nil,
                ifMatch: nil,
                byteRange: nil,
                maxBytes: S3WalConstants.segmentMaxGetBytes
            ) else { return false }
            envelopesToTarget.append((k, got.body))
            let (_, plain) = try crypto.openLpe2(
                envelopeBytes: got.body,
                vaultId: verifiedRoster.roster.vaultId,
                relKey: k,
                expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
                expectedSignerSlotIdHex: entry.slotId,
                signerPubkey32B: entry.cert.devicePubkeyBytes,
                rdk: keys.rdk32B
            )
            let seg = try DeviceSegmentPayload.fromBytes(plain)
            if seg.throughSeq <= wal.throughSeqInclusive { break }
            curId = seg.prevCommitId
        }
        guard foundTarget else { return false }
        let targetCp = try CommitCheckpoint(
            throughSeq: wal.throughSeqInclusive,
            lastCommitId: targetCid,
            lastCommitDigest: targetDigest
        )
        do {
            _ = try S3TrustVerifier.verifyHistoricalCommitChain(
                verifiedRoster: verifiedRoster,
                slotId: entry.slotId,
                commitEnvelopesNewestToOldest: envelopesToTarget,
                stopAtCheckpoint: targetCp,
                rdk: keys.rdk32B,
                crypto: crypto
            )
            return true
        } catch {
            return false
        }
    }

    private func adjudicateWalForInactiveSlot(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verifiedRoster: VerifiedRoster,
        entry: RosterDeviceEntry?,
        wal: S3OutboxWalRecord,
        remoteEtagHint: String? = nil
    ) async throws -> Never {
        if let entry = entry,
           entry.effectiveFinalCheckpoint != nil,
           try await isWalCoveredByFinalCheckpoint(keys: keys, verifiedRoster: verifiedRoster, entry: entry, wal: wal)
        {
            let etag = remoteEtagHint ?? state.localManifestEtag ?? "\"retired-converged\""
            _ = try backend.confirmWalAtomic(
                wal: wal,
                remoteEtag: etag,
                haltReasonAfter: "LOCAL_SLOT_REVOKED_OR_RETIRED"
            )
            staging.removeWalDir(relDir: wal.walId)
            throw SyncCoreError.dataIntegrity(
                code: "LOCAL_SLOT_REVOKED_OR_RETIRED",
                detail: "Local slot retired/revoked; covered data WAL converged read-only and writing halted"
            )
        }
        try backend.setRemoteHalt(reason: "LOCAL_SLOT_REVOKED_OR_RETIRED", haltWalId: wal.walId)
        throw SyncCoreError.dataIntegrity(
            code: "LOCAL_SLOT_REVOKED_OR_RETIRED",
            detail: "Local slot retired/revoked and unconfirmed WAL outside final_checkpoint; halted"
        )
    }

    private func refreshAndAuthorizeLocalSlot(
        action: AuthAction,
        state: S3SyncStateRecord,
        keys: S3KeyMaterial
    ) async throws -> (VerifiedRoster, S3OutboxWalRecord?) {
        let vaultId = try requireVaultId(state)
        guard state.initState == .ready else {
            throw SyncCoreError.conflict(code: "VAULT_NOT_READY", detail: "Vault is not READY")
        }

        let activeWal: S3OutboxWalRecord? = try state.localSlotId.flatMap {
            try backend.getActiveWal(vaultId: vaultId, slotId: $0)
        }

        if action == .publish || action == .reconcile {
            if let halt = state.remoteHaltReason {
                throw SyncCoreError.dataIntegrity(code: halt, detail: "S3 writing halted: \(halt)")
            }
            if let wal = activeWal, wal.state == .halted {
                try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: nil)
                throw SyncCoreError.dataIntegrity(
                    code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                    detail: "Refusing to retry HALTED WAL automatically"
                )
            }
        }

        let (verifiedRoster, _) = try await syncLatestRoster(state, keys: keys)

        guard let localSlotId = state.localSlotId else {
            if action == .publish || action == .reconcile {
                throw SyncCoreError.dataIntegrity(code: "S3_READ_ONLY_RESTORE_ONLY", detail: "Read-only restore client cannot publish")
            }
            return (verifiedRoster, nil)
        }

        let (isActiveAuth, entry) = isEntryActiveAuthorizedLocal(state: state, keys: keys, verifiedRoster: verifiedRoster)
        if !isActiveAuth {
            if let wal = activeWal, wal.state != .halted {
                try await adjudicateWalForInactiveSlot(
                    state: state,
                    keys: keys,
                    verifiedRoster: verifiedRoster,
                    entry: entry,
                    wal: wal
                )
            }
            if action == .publish || action == .reconcile {
                try backend.setRemoteHalt(reason: "LOCAL_SLOT_REVOKED_OR_RETIRED", haltWalId: nil)
                throw SyncCoreError.dataIntegrity(code: "LOCAL_SLOT_REVOKED_OR_RETIRED", detail: "Local slot not active/authorized")
            }
            return (verifiedRoster, activeWal)
        }

        if (action == .publish || action == .reconcile) && state.readOnlyRestoreOnly {
            throw SyncCoreError.dataIntegrity(code: "S3_READ_ONLY_RESTORE_ONLY", detail: "Bucket is in read-only restore mode")
        }

        // Self-manifest genesis / consistency check when NO active WAL exists.
        if activeWal == nil {
            let manifestKey = try deviceManifestRelKey(slotId: localSlotId)
            if state.localManifestGeneration == 0 {
                let remoteM = try await store.getObject(
                    relKey: manifestKey,
                    ifNoneMatch: nil,
                    ifMatch: nil,
                    byteRange: nil,
                    maxBytes: S3WalConstants.controlMaxGetBytes
                )
                if remoteM != nil {
                    try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: nil)
                    throw SyncCoreError.dataIntegrity(
                        code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                        detail: "Remote manifest unexpectedly exists while local_manifest_generation == 0"
                    )
                }
            } else {
                guard let remoteM = try await store.getObject(
                    relKey: manifestKey,
                    ifNoneMatch: state.localManifestEtag,
                    ifMatch: nil,
                    byteRange: nil,
                    maxBytes: S3WalConstants.controlMaxGetBytes
                ) else {
                    try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: nil)
                    throw SyncCoreError.dataIntegrity(
                        code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                        detail: "Local slot's remote manifest disappeared"
                    )
                }
                if !remoteM.notModified {
                    let payload: DeviceManifestPayload
                    do {
                        let authEnv = try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(
                            envelopeBytes: remoteM.body,
                            relKey: manifestKey,
                            objectKind: .deviceManifest,
                            verifiedRoster: verifiedRoster,
                            rdk: keys.rdk32B,
                            crypto: crypto
                        )
                        payload = try DeviceManifestPayload.fromBytes(authEnv.plaintext)
                    } catch {
                        try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: nil)
                        throw SyncCoreError.dataIntegrity(
                            code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                            detail: "Local slot remote manifest failed authentication"
                        )
                    }
                    let remoteBytesSha = crypto.sha256Hex(remoteM.body)
                    if payload.manifestGeneration != state.localManifestGeneration
                        || payload.throughSeq != state.localLastPushedSeq
                        || payload.lastCommitId != state.localLastCommitId
                        || payload.lastCommitDigest != state.localLastCommitDigest
                        || remoteBytesSha != state.localManifestBytesSha256
                    {
                        try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: nil)
                        throw SyncCoreError.dataIntegrity(
                            code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED",
                            detail: "Remote manifest diverged from local checkpoint (clone/rollback)"
                        )
                    }
                }
            }
        }

        return (verifiedRoster, activeWal)
    }

    private func confirmAfterAuthorizationRecheck(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        wal: S3OutboxWalRecord,
        remoteEtag: String
    ) async throws -> S3SyncStateRecord {
        let (verifiedRoster, _) = try await syncLatestRoster(state, keys: keys)
        let (isActiveAuth, entry) = isEntryActiveAuthorizedLocal(state: state, keys: keys, verifiedRoster: verifiedRoster)
        if !isActiveAuth {
            try await adjudicateWalForInactiveSlot(
                state: state,
                keys: keys,
                verifiedRoster: verifiedRoster,
                entry: entry,
                wal: wal,
                remoteEtagHint: remoteEtag
            )
        }
        let updated = try backend.confirmWalAtomic(wal: wal, remoteEtag: remoteEtag, haltReasonAfter: nil)
        staging.removeWalDir(relDir: wal.walId)
        return updated
    }

    // MARK: - Publish Pipeline, Zero-Write-Lock WAL Freeze & 3-Branch Self-Reconcile

    public func publishLocalChanges() async throws -> S3PublishReport {
        try await coordinator.withS3Lease(ownerId: "s3-publish:\(backend.instanceId)") { _ in
            try await self.publishLocalChangesLeased()
        }
    }

    private enum PublishPermit { case regular, retirement }

    private func ensurePublishAllowed(_ permit: PublishPermit = .regular) throws {
        let state = try requireState()
        guard state.handoverFreezeState == .none ||
                (permit == .retirement && state.handoverFreezeState == .preparingRetirement) else {
            throw SyncCoreError.conflict(code: "HANDOVER_FROZEN", detail: "Publication is frozen")
        }
        let phase = try backend.getRestoreState()?.phase ?? .idle
        guard try backend.getBootstrapState() != "restoring", phase == .idle else {
            throw SyncCoreError.conflict(code: "RESTORE_IN_PROGRESS", detail: "Restore has not completed")
        }
        guard !state.readOnlyRestoreOnly, state.localSlotId != nil else {
            throw SyncCoreError.conflict(code: "READ_ONLY_RESTORE_ONLY", detail: "A writable slot is required")
        }
    }

    public func publishSnapshot() async throws -> SnapshotAuthorizedRef {
        guard try requireState().localRole == .windowsPrimary else {
            throw SyncCoreError.conflict(code: "PRIMARY_REQUIRED_FOR_SNAPSHOT", detail: "Only the Windows primary may publish snapshots")
        }
        try ensurePublishAllowed()
        throw SyncCoreError.conflict(code: "PRIMARY_REQUIRED_FOR_SNAPSHOT", detail: "Snapshot publication requires the Windows engine")
    }

    private func publishLocalChangesLeased(permit: PublishPermit = .regular) async throws -> S3PublishReport {
        try ensurePublishAllowed(permit)
        for hook in preSyncHooks {
            try hook.beforeSyncRead()
        }
        var st = try requireState()
        let keys = try loadKeysVerified(st)
        var (verifiedRoster, activeWal) = try await refreshAndAuthorizeLocalSlot(action: .publish, state: st, keys: keys)
        var vaultId = try requireVaultId(st)
        _ = try requireSlotId(st)
        _ = try requireBucketFp(st)

        var reconciledExisting = false
        if let wal = activeWal {
            let reconciledReport = try await selfReconcileWal(state: st, keys: keys, verifiedRoster: verifiedRoster, wal: wal)
            reconciledExisting = true
            st = try requireState()
            vaultId = try requireVaultId(st)
            (verifiedRoster, _) = try await refreshAndAuthorizeLocalSlot(action: .publish, state: st, keys: keys)
            if try backend.currentSyncSeq() <= st.localLastPushedSeq
                && (try deviceProfile.getLocalDeviceName()) == st.localDeviceNameSynced
            {
                return reconciledReport
            }
        }

        _ = try backend.cleanupOrphanWalStagingPins(vaultId: vaultId)

        guard let wal = try await prepareWalZeroWriteLock(state: st, keys: keys) else {
            return S3PublishReport(
                published: reconciledExisting,
                manifestGeneration: st.localManifestGeneration,
                throughSeq: st.localLastPushedSeq,
                reconciledExistingWal: reconciledExisting
            )
        }
        return try await executeWalUploadAndConfirm(
            state: st,
            keys: keys,
            verifiedRoster: verifiedRoster,
            wal: wal,
            reconciled: reconciledExisting
        )
    }

    private func prepareWalZeroWriteLock(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial
    ) async throws -> S3OutboxWalRecord? {
        let vaultId = try requireVaultId(state)
        let localSlotId = try requireSlotId(state)
        let bucketFp = try requireBucketFp(state)
        guard let devSeed = keys.deviceSeed32B else {
            throw SyncCoreError.dataIntegrity(code: "KEY_MATERIAL_MISSING", detail: "Missing device signing seed")
        }
        let rth = try registeredTablesHash()
        let priorRecent = try await loadLocalRecentCommits(state: state, keys: keys)

        for attempt in 0..<Self.maxWalPrepareRetries {
            let currentName = try deviceProfile.getLocalDeviceName()
            let snap = try backend.capturePublishSnapshot(
                vaultId: vaultId,
                sinceSeq: state.localLastPushedSeq,
                publishRole: state.localRole,
                segmentSoftBudgetBytes: segmentSoftBudgetBytes
            )
            let hasData = snap.upperSeq > state.localLastPushedSeq
            let hasRename = state.localDeviceNameSynced != currentName
            if !hasData && !hasRename {
                return nil
            }

            let walId = UUIDv7Generator.shared.next()
            let walKind: S3WalKind = hasData ? .data : .metadataOnly

            do {
                if hasData && !snap.allRequiredBlobs.isEmpty {
                    try backend.acquireWalStagingPins(vaultId: vaultId, walId: walId, blobs: snap.allRequiredBlobs)
                    var missingSource = false
                    for b in snap.allRequiredBlobs {
                        if try partitionBlobs.hasVerifiedInPartition(b.partition, sha256: b.sha256, expectedSize: b.sizeBytes) {
                            continue
                        }
                        if try backend.getUploadedBlob(
                            vaultId: vaultId,
                            bucketFingerprint: bucketFp,
                            partition: b.partition,
                            plainSha256: b.sha256
                        ) == nil {
                            missingSource = true
                            break
                        }
                    }
                    if missingSource {
                        try backend.releaseWalStagingPins(vaultId: vaultId, walId: walId)
                        if attempt + 1 < Self.maxWalPrepareRetries { continue }
                        throw SyncCoreError.validation(code: "LOCAL_BLOB_MISSING", detail: "Required local blob vanished before WAL freeze")
                    }
                }

                var walSegments: [S3WalSegmentEntry] = []
                var newSummaries: [SegmentSummaryRef] = []
                var chainPrevId = state.localLastCommitId
                var chainPrevDigest = state.localLastCommitDigest

                if hasData {
                    var slices = snap.slices
                    if slices.isEmpty {
                        let emptyBatch = try SyncChangesBatch(
                            fromInstanceId: backend.instanceId,
                            maxSeq: snap.upperSeq,
                            tables: [:]
                        )
                        let emptyPage = try SyncChangesPage(
                            batch: emptyBatch,
                            upperSeq: snap.upperSeq,
                            currentSeq: snap.upperSeq,
                            hasMore: false
                        )
                        slices = [
                            PublishSegmentSlice(
                                fromSeqExclusive: state.localLastPushedSeq,
                                throughSeq: snap.upperSeq,
                                page: emptyPage
                            ),
                        ]
                    }

                    for (idx, sl) in slices.enumerated() {
                        let segCommitId = UUIDv7Generator.shared.next()
                        let segRelKey = try deviceSegmentRelKey(slotId: localSlotId, commitId: segCommitId)
                        let segPayload = try DeviceSegmentPayload(
                            vaultId: vaultId,
                            slotId: localSlotId,
                            instanceId: backend.instanceId,
                            primaryTerm: state.localRole == .windowsPrimary ? state.primaryTerm : nil,
                            protocolVersion: S3CryptoConstants.syncProtocolVersion,
                            schemaVersion: S3WalConstants.s3SchemaVersion,
                            registeredTablesHash: rth,
                            commitId: segCommitId,
                            prevCommitId: chainPrevId,
                            prevCommitDigest: chainPrevDigest,
                            fromSeqExclusive: sl.fromSeqExclusive,
                            throughSeq: sl.throughSeq,
                            tables: sl.page.batch.tables,
                            creationProofs: sl.page.batch.creationProofs,
                            dependencyHints: sl.page.batch.dependencyHints,
                            acceptedMobileTypeCreations: state.localRole == .windowsPrimary ? sl.acceptedCreations : [],
                            requiredBlobs: sl.requiredBlobs
                        )
                        let segPlain = try segPayload.toCanonicalBytes()
                        let segCommitDigest = crypto.sha256Hex(segPlain)
                        let segEnv = try crypto.sealLpe2(
                            plaintext: segPlain,
                            vaultId: vaultId,
                            relKey: segRelKey,
                            signerKind: S3CryptoConstants.lpe2SignerDevice,
                            signerSlotIdHex: localSlotId,
                            signingSeed32B: devSeed,
                            rdk: keys.rdk32B,
                            compress: true
                        )
                        let idxStr = String(format: "%04d", idx)
                        let frozenSegPath = "\(walId)/seg-\(idxStr)-\(segCommitId).lpe"
                        let segBytesSha = try staging.writeFrozenFile(relPath: frozenSegPath, data: segEnv)
                        walSegments.append(
                            S3WalSegmentEntry(
                                commitId: segCommitId,
                                relKey: segRelKey,
                                frozenSegRelPath: frozenSegPath,
                                segBytesSha256: segBytesSha,
                                ciphertextSize: Int64(segEnv.count),
                                plainSha256: segCommitDigest,
                                plainSize: Int64(segPlain.count),
                                commitDigest: segCommitDigest,
                                fromSeqExclusive: sl.fromSeqExclusive,
                                throughSeq: sl.throughSeq,
                                prevCommitId: chainPrevId,
                                prevCommitDigest: chainPrevDigest
                            )
                        )
                        newSummaries.append(
                            try SegmentSummaryRef(
                                commitId: segCommitId,
                                relKey: segRelKey,
                                commitDigest: segCommitDigest,
                                ciphertextSha256: segBytesSha,
                                ciphertextSize: Int64(segEnv.count),
                                plainSha256: segCommitDigest,
                                plainSize: Int64(segPlain.count),
                                fromSeqExclusive: sl.fromSeqExclusive,
                                throughSeq: sl.throughSeq,
                                prevCommitId: chainPrevId,
                                prevCommitDigest: chainPrevDigest
                            )
                        )
                        chainPrevId = segCommitId
                        chainPrevDigest = segCommitDigest
                    }
                }

                let targetThroughSeq = hasData ? snap.upperSeq : state.localLastPushedSeq
                let targetCommitId = hasData ? chainPrevId : state.localLastCommitId
                let targetCommitDigest = hasData ? chainPrevDigest : state.localLastCommitDigest
                let combinedRecent = Array((priorRecent + newSummaries).suffix(S3WalConstants.manifestRecentCommitsWindow))
                let targetManifestGen = state.localManifestGeneration + 1
                let manifestKey = try deviceManifestRelKey(slotId: localSlotId)
                let manifestPayload = try DeviceManifestPayload(
                    vaultId: vaultId,
                    slotId: localSlotId,
                    instanceId: backend.instanceId,
                    primaryTerm: state.localRole == .windowsPrimary ? state.primaryTerm : nil,
                    protocolVersion: S3CryptoConstants.syncProtocolVersion,
                    schemaVersion: S3WalConstants.s3SchemaVersion,
                    registeredTablesHash: rth,
                    manifestGeneration: targetManifestGen,
                    deviceName: currentName,
                    throughSeq: targetThroughSeq,
                    lastCommitId: targetCommitId,
                    lastCommitDigest: targetCommitDigest,
                    recentCommits: combinedRecent
                )
                let manifestEnv = try crypto.sealLpe2(
                    plaintext: try manifestPayload.toCanonicalBytes(),
                    vaultId: vaultId,
                    relKey: manifestKey,
                    signerKind: S3CryptoConstants.lpe2SignerDevice,
                    signerSlotIdHex: localSlotId,
                    signingSeed32B: devSeed,
                    rdk: keys.rdk32B,
                    compress: true
                )
                let frozenManifestPath = "\(walId)/manifest.lpe"
                let frozenManifestSha = try staging.writeFrozenFile(relPath: frozenManifestPath, data: manifestEnv)

                var blindedMap: [String: String] = [:]
                for b in snap.allRequiredBlobs where blindedMap[b.sha256] == nil {
                    blindedMap[b.sha256] = try crypto.computeBlindedBlobRelKey(
                        vaultId: vaultId,
                        plainSha256: b.sha256,
                        rdk: keys.rdk32B
                    )
                }

                let nowTs = formatUtcMicros(clock.nowUtcMicros())
                let walDraft = S3OutboxWalRecord(
                    walId: walId,
                    vaultId: vaultId,
                    bucketFingerprint: bucketFp,
                    slotId: localSlotId,
                    primaryTerm: state.primaryTerm,
                    walKind: walKind,
                    isInitialManifest: state.localManifestGeneration == 0,
                    expectedManifestEtag: state.localManifestEtag,
                    expectedManifestBytesSha256: state.localManifestBytesSha256,
                    expectedManifestGeneration: state.localManifestGeneration,
                    targetManifestGeneration: targetManifestGen,
                    prevCommitId: state.localLastCommitId,
                    prevCommitDigest: state.localLastCommitDigest,
                    targetCommitId: targetCommitId,
                    targetCommitDigest: targetCommitDigest,
                    fromSeqExclusive: state.localLastPushedSeq,
                    throughSeqInclusive: targetThroughSeq,
                    frozenDeviceName: currentName,
                    frozenManifestRelPath: frozenManifestPath,
                    frozenManifestBytesSha256: frozenManifestSha,
                    segments: walSegments,
                    requiredBlobs: hasData ? snap.allRequiredBlobs : [],
                    state: .prepared,
                    createdAt: nowTs,
                    updatedAt: nowTs
                )

                return try backend.registerPreparedWalAtomic(
                    wal: walDraft,
                    blindedKeysBySha: blindedMap,
                    expectedPushedSeq: state.localLastPushedSeq,
                    expectedManifestGeneration: state.localManifestGeneration,
                    expectedManifestEtag: state.localManifestEtag
                )
            } catch {
                try? backend.releaseWalStagingPins(vaultId: vaultId, walId: walId)
                staging.removeWalDir(relDir: walId)
                throw error
            }
        }
        return nil
    }

    private func loadLocalRecentCommits(state: S3SyncStateRecord, keys: S3KeyMaterial) async throws -> [SegmentSummaryRef] {
        guard state.localManifestGeneration > 0,
              let localSlot = state.localSlotId,
              let vaultId = state.vaultId,
              let devPub = keys.devicePubkey32B
        else { return [] }
        let manifestKey = try deviceManifestRelKey(slotId: localSlot)
        guard let remote = try await store.getObject(
            relKey: manifestKey,
            ifNoneMatch: nil,
            ifMatch: nil,
            byteRange: nil,
            maxBytes: S3WalConstants.controlMaxGetBytes
        ) else { return [] }
        let (_, plain) = try crypto.openLpe2(
            envelopeBytes: remote.body,
            vaultId: vaultId,
            relKey: manifestKey,
            expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
            expectedSignerSlotIdHex: localSlot,
            signerPubkey32B: devPub,
            rdk: keys.rdk32B
        )
        return try DeviceManifestPayload.fromBytes(plain).recentCommits
    }

    private func executeWalUploadAndConfirm(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verifiedRoster: VerifiedRoster,
        wal: S3OutboxWalRecord,
        reconciled: Bool
    ) async throws -> S3PublishReport {
        // Phase A: UPLOADING_BLOBS
        var blobsUploaded = 0
        if !wal.requiredBlobs.isEmpty {
            try backend.updateWalState(walId: wal.walId, state: .uploadingBlobs)
            for b in wal.requiredBlobs {
                try Task.checkCancellation()
                if try await uploadRequiredBlob(state: state, keys: keys, blob: b) {
                    blobsUploaded += 1
                }
            }
        }

        // Phase B: UPLOADING_SEGMENTS
        var segmentsUploaded = 0
        if !wal.segments.isEmpty {
            try backend.updateWalState(walId: wal.walId, state: .uploadingSegments)
            for seg in wal.segments {
                try Task.checkCancellation()
                guard let frozenSeg = try staging.readFrozenFile(relPath: seg.frozenSegRelPath),
                      utf8Equal(crypto.sha256Hex(frozenSeg), seg.segBytesSha256)
                else {
                    try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: wal.walId)
                    throw SyncCoreError.dataIntegrity(code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", detail: "Frozen WAL segment missing or corrupt")
                }
                do {
                    _ = try await store.putObject(
                        relKey: seg.relKey,
                        body: frozenSeg,
                        ifNoneMatch: "*",
                        ifMatch: nil,
                        contentType: "application/octet-stream"
                    )
                    segmentsUploaded += 1
                } catch {
                    guard Self.isPreconditionOrConflict(error) else { throw error }
                    guard let existing = try await store.getObject(
                        relKey: seg.relKey,
                        ifNoneMatch: nil,
                        ifMatch: nil,
                        byteRange: nil,
                        maxBytes: S3WalConstants.segmentMaxGetBytes
                    ) else {
                        throw SyncCoreError.network(statusCode: 404, code: "SEGMENT_CONFLICT_VANISHED", detail: "Segment returned 412 then 404")
                    }
                    let auth = try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(
                        envelopeBytes: existing.body,
                        relKey: seg.relKey,
                        objectKind: .deviceSegment,
                        verifiedRoster: verifiedRoster,
                        rdk: keys.rdk32B,
                        crypto: crypto
                    )
                    let existingPayload = try DeviceSegmentPayload.fromBytes(auth.plaintext)
                    let existingDigest = crypto.sha256Hex(try existingPayload.toCanonicalBytes())
                    if !utf8Equal(crypto.sha256Hex(existing.body), seg.segBytesSha256)
                        || !utf8Equal(existingDigest, seg.commitDigest)
                    {
                        try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: wal.walId)
                        throw SyncCoreError.dataIntegrity(code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", detail: "Conflicting remote segment at \(seg.relKey)")
                    }
                }
            }
        }

        // Phase C: COMMITTING_MANIFEST
        try backend.updateWalState(walId: wal.walId, state: .committingManifest)
        guard let frozenManifest = try staging.readFrozenFile(relPath: wal.frozenManifestRelPath),
              utf8Equal(crypto.sha256Hex(frozenManifest), wal.frozenManifestBytesSha256)
        else {
            try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: wal.walId)
            throw SyncCoreError.dataIntegrity(code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", detail: "Frozen WAL manifest missing or corrupt")
        }

        let (freshRoster, _) = try await syncLatestRoster(state, keys: keys)
        let (isActiveAuth, entry) = isEntryActiveAuthorizedLocal(state: state, keys: keys, verifiedRoster: freshRoster)
        if !isActiveAuth {
            try await adjudicateWalForInactiveSlot(
                state: state,
                keys: keys,
                verifiedRoster: freshRoster,
                entry: entry,
                wal: wal
            )
        }

        try Task.checkCancellation()
        let manifestKey = try deviceManifestRelKey(slotId: wal.slotId)
        let putRes: S3PutResult
        do {
            if wal.isInitialManifest {
                putRes = try await store.putObject(
                    relKey: manifestKey,
                    body: frozenManifest,
                    ifNoneMatch: "*",
                    ifMatch: nil,
                    contentType: "application/octet-stream"
                )
            } else {
                guard let expEtag = wal.expectedManifestEtag else {
                    throw SyncCoreError.dataIntegrity(code: "WAL_STATE_CORRUPT", detail: "Non-initial WAL missing expectedManifestEtag")
                }
                putRes = try await store.putObject(
                    relKey: manifestKey,
                    body: frozenManifest,
                    ifNoneMatch: nil,
                    ifMatch: expEtag,
                    contentType: "application/octet-stream"
                )
            }
        } catch {
            if Self.isAmbiguousOrConflict(error) {
                return try await selfReconcileWal(state: state, keys: keys, verifiedRoster: freshRoster, wal: wal)
            }
            throw error
        }

        let updatedState = try await confirmAfterAuthorizationRecheck(
            state: state,
            keys: keys,
            wal: wal,
            remoteEtag: putRes.etag
        )
        return S3PublishReport(
            published: true,
            walId: wal.walId,
            walKind: wal.walKind,
            segmentsUploaded: segmentsUploaded,
            blobsUploaded: blobsUploaded,
            manifestGeneration: updatedState.localManifestGeneration,
            throughSeq: updatedState.localLastPushedSeq,
            reconciledExistingWal: reconciled
        )
    }

    private func selfReconcileWal(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verifiedRoster: VerifiedRoster,
        wal: S3OutboxWalRecord
    ) async throws -> S3PublishReport {
        let manifestKey = try deviceManifestRelKey(slotId: wal.slotId)
        let remote = try await store.getObject(
            relKey: manifestKey,
            ifNoneMatch: nil,
            ifMatch: nil,
            byteRange: nil,
            maxBytes: S3WalConstants.controlMaxGetBytes
        )

        if let remote = remote {
            let remoteBytesSha = crypto.sha256Hex(remote.body)
            let payload: DeviceManifestPayload
            do {
                let authEnv = try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(
                    envelopeBytes: remote.body,
                    relKey: manifestKey,
                    objectKind: .deviceManifest,
                    verifiedRoster: verifiedRoster,
                    rdk: keys.rdk32B,
                    crypto: crypto
                )
                payload = try DeviceManifestPayload.fromBytes(authEnv.plaintext)
            } catch {
                try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: wal.walId)
                throw SyncCoreError.dataIntegrity(code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", detail: "Remote manifest failed auth during Self-Reconcile")
            }

            // Branch 1: Remote matches exact target generation, chain head & frozen manifest bytes SHA-256!
            if payload.manifestGeneration == wal.targetManifestGeneration
                && payload.throughSeq == wal.throughSeqInclusive
                && payload.lastCommitId == wal.targetCommitId
                && payload.lastCommitDigest == wal.targetCommitDigest
                && utf8Equal(remoteBytesSha, wal.frozenManifestBytesSha256)
            {
                let updated = try await confirmAfterAuthorizationRecheck(
                    state: state,
                    keys: keys,
                    wal: wal,
                    remoteEtag: remote.etag ?? ""
                )
                return S3PublishReport(
                    published: true,
                    walId: wal.walId,
                    walKind: wal.walKind,
                    manifestGeneration: updated.localManifestGeneration,
                    throughSeq: updated.localLastPushedSeq,
                    reconciledExistingWal: true
                )
            }

            // Branch 2 (non-initial): Remote sits at exact predecessor -> resume original frozen WAL!
            if !wal.isInitialManifest
                && remote.etag == wal.expectedManifestEtag
                && payload.manifestGeneration == wal.expectedManifestGeneration
                && payload.throughSeq == wal.fromSeqExclusive
                && payload.lastCommitId == wal.prevCommitId
                && payload.lastCommitDigest == wal.prevCommitDigest
                && optionalUtf8Equal(remoteBytesSha, wal.expectedManifestBytesSha256)
            {
                try verifyWalFrozenFilesIntactOrHalt(wal)
                return try await executeWalUploadAndConfirm(
                    state: state,
                    keys: keys,
                    verifiedRoster: verifiedRoster,
                    wal: wal,
                    reconciled: true
                )
            }

            // Branch 3: Clone / fork / rollback -> HALT!
            try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: wal.walId)
            throw SyncCoreError.dataIntegrity(code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", detail: "Remote manifest diverged from WAL predecessor/target")
        }

        // Remote is 404: Branch 2 ONLY when isInitialManifest == true!
        if wal.isInitialManifest {
            try verifyWalFrozenFilesIntactOrHalt(wal)
            return try await executeWalUploadAndConfirm(
                state: state,
                keys: keys,
                verifiedRoster: verifiedRoster,
                wal: wal,
                reconciled: true
            )
        }

        try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: wal.walId)
        throw SyncCoreError.dataIntegrity(code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", detail: "Expected predecessor remote manifest vanished")
    }

    private func verifyWalFrozenFilesIntactOrHalt(_ wal: S3OutboxWalRecord) throws {
        guard try staging.verifyFrozenFile(relPath: wal.frozenManifestRelPath, expectedSha256: wal.frozenManifestBytesSha256) else {
            try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: wal.walId)
            throw SyncCoreError.dataIntegrity(code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", detail: "Frozen WAL manifest missing or corrupt")
        }
        for seg in wal.segments {
            guard try staging.verifyFrozenFile(relPath: seg.frozenSegRelPath, expectedSha256: seg.segBytesSha256) else {
                try backend.setRemoteHalt(reason: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", haltWalId: wal.walId)
                throw SyncCoreError.dataIntegrity(code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", detail: "Frozen WAL segment \(seg.commitId) missing or corrupt")
            }
        }
    }

    // MARK: - Consumer Pull (Active & Retired/Revoked Slots) + Pure-Rename Propagation

    public func pullRemoteChanges(
        restoreMode: Bool = false,
        downloadBlobs: Bool = true
    ) async throws -> S3PullReport {
        try await coordinator.withS3Lease(ownerId: "s3-pull:\(backend.instanceId)") { _ in
            try await self.pullRemoteChangesLeased(restoreMode: restoreMode, downloadBlobs: downloadBlobs)
        }
    }

    private func pullRemoteChangesLeased(
        restoreMode: Bool,
        downloadBlobs: Bool
    ) async throws -> S3PullReport {
        let st = try requireState()
        let keys = try loadKeysVerified(st)
        let (verifiedRoster, _) = try await refreshAndAuthorizeLocalSlot(action: .pull, state: st, keys: keys)
        _ = try requireVaultId(st)
        _ = try requireBucketFp(st)

        var segmentsApplied = 0
        var rowsMutated = 0
        var pureRenames = 0

        for entry in verifiedRoster.roster.devices {
            if let localSlot = st.localSlotId, entry.slotId == localSlot { continue }
            if entry.status == .active {
                let (applied, mutated, renamed) = try await consumeActiveSlot(
                    state: st,
                    keys: keys,
                    verifiedRoster: verifiedRoster,
                    entry: entry,
                    restoreMode: restoreMode
                )
                segmentsApplied += applied
                rowsMutated += mutated
                pureRenames += renamed
            } else {
                let (applied, mutated) = try await consumeInactiveSlot(
                    state: st,
                    keys: keys,
                    verifiedRoster: verifiedRoster,
                    entry: entry,
                    restoreMode: restoreMode
                )
                segmentsApplied += applied
                rowsMutated += mutated
            }
        }

        var blobsDownloaded = 0
        var blobsInstalled = 0
        var blobsDeferred = 0
        if downloadBlobs {
            (blobsDownloaded, blobsInstalled, blobsDeferred) = try await processDownloadTasks(state: st, keys: keys)
        }


        return S3PullReport(
            rosterGeneration: verifiedRoster.roster.rosterGeneration,
            segmentsApplied: segmentsApplied,
            rowsMutated: rowsMutated,
            blobsDownloaded: blobsDownloaded,
            blobsInstalled: blobsInstalled,
            blobsDeferred: blobsDeferred,
            pureRenamesObserved: pureRenames
        )
    }

    private func consumeActiveSlot(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verifiedRoster: VerifiedRoster,
        entry: RosterDeviceEntry,
        restoreMode: Bool
    ) async throws -> (applied: Int, mutated: Int, renamed: Int) {
        let vaultId = try requireVaultId(state)
        var cursor = try backend.getDeviceCursor(vaultId: vaultId, slotId: entry.slotId)
        let manifestKey = try deviceManifestRelKey(slotId: entry.slotId)
        let ifNoneMatch = cursor?.observedManifestEtag

        guard var res = try await store.getObject(
            relKey: manifestKey,
            ifNoneMatch: ifNoneMatch,
            ifMatch: nil,
            byteRange: nil,
            maxBytes: S3WalConstants.controlMaxGetBytes
        ) else {
            if let c = cursor, c.observedManifestGeneration > 0 {
                try backend.setRemoteHalt(reason: "REMOTE_MANIFEST_DISAPPEARED", haltWalId: nil)
                throw SyncCoreError.dataIntegrity(code: "REMOTE_MANIFEST_DISAPPEARED", detail: "Previously observed manifest disappeared")
            }
            return (0, 0, 0)
        }

        var manifest: DeviceManifestPayload? = nil
        var pureRenamed = 0
        var verifiedNewSegmentsAsc: [(DeviceSegmentPayload, String)]? = nil

        if res.notModified {
            var cachedOk = false
            if let c = cursor, let rawCache = c.cachedManifestJson, let obsDig = c.observedManifestDigest {
                do {
                    let cand = try DeviceManifestPayload.fromBytes(Data(rawCache.utf8))
                    if utf8Equal(crypto.sha256Hex(try cand.toCanonicalBytes()), obsDig) {
                        manifest = cand
                        cachedOk = true
                    }
                } catch {
                    // Catch ALL decode/validation errors so corrupt cache falls back cleanly!
                    cachedOk = false
                }
            }
            if !cachedOk {
                guard let unconditional = try await store.getObject(
                    relKey: manifestKey,
                    ifNoneMatch: nil,
                    ifMatch: nil,
                    byteRange: nil,
                    maxBytes: S3WalConstants.controlMaxGetBytes
                ) else {
                    try backend.setRemoteHalt(reason: "REMOTE_MANIFEST_DISAPPEARED", haltWalId: nil)
                    throw SyncCoreError.dataIntegrity(code: "REMOTE_MANIFEST_DISAPPEARED", detail: "Manifest disappeared on 304 fallback")
                }
                res = unconditional
            }
        }

        if !res.notModified {
            let auth = try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(
                envelopeBytes: res.body,
                relKey: manifestKey,
                objectKind: .deviceManifest,
                verifiedRoster: verifiedRoster,
                rdk: keys.rdk32B,
                crypto: crypto
            )
            let parsed = try DeviceManifestPayload.fromBytes(auth.plaintext)
            try validateManifestBindings(vaultId: vaultId, entry: entry, verifiedRoster: verifiedRoster, manifest: parsed)
            manifest = parsed
            let canonicalBytes = try parsed.toCanonicalBytes()
            let newDigest = crypto.sha256Hex(canonicalBytes)

            let obsGen = cursor?.observedManifestGeneration ?? 0
            let obsDigest = cursor?.observedManifestDigest
            let obsSeq = cursor?.observedThroughSeq ?? 0
            let obsCid = cursor?.observedCommitId
            let obsCdig = cursor?.observedCommitDigest

            if cursor?.observedHeadKind == .finalCheckpoint {
                throw SyncCoreError.dataIntegrity(code: "FINAL_CHECKPOINT_MUTATED", detail: "Frozen slot became active")
            }
            if parsed.manifestGeneration < obsGen {
                try backend.setRemoteHalt(reason: "REMOTE_MANIFEST_ROLLBACK", haltWalId: nil)
                throw SyncCoreError.dataIntegrity(code: "REMOTE_MANIFEST_ROLLBACK", detail: "Manifest generation regressed")
            } else if parsed.manifestGeneration == obsGen {
                if !optionalUtf8Equal(newDigest, obsDigest)
                    || parsed.throughSeq != obsSeq
                    || parsed.lastCommitId != obsCid
                    || parsed.lastCommitDigest != obsCdig
                {
                    try backend.setRemoteHalt(reason: "REMOTE_MANIFEST_FORK", haltWalId: nil)
                    throw SyncCoreError.dataIntegrity(code: "REMOTE_MANIFEST_FORK", detail: "Same-generation manifest fork")
                }
                let canonicalText = String(decoding: canonicalBytes, as: UTF8.self)
                let newEtag = res.etag ?? ""
                if cursor?.cachedManifestJson != canonicalText || cursor?.observedManifestEtag != newEtag {
                    cursor = try backend.saveObservedManifest(
                        vaultId: vaultId,
                        slotId: entry.slotId,
                        instanceId: entry.instanceId,
                        manifestEtag: newEtag,
                        manifestGeneration: parsed.manifestGeneration,
                        manifestDigest: newDigest,
                        throughSeq: parsed.throughSeq,
                        lastCommitId: parsed.lastCommitId,
                        lastCommitDigest: parsed.lastCommitDigest,
                        cachedManifestJson: canonicalText,
                        deviceName: parsed.deviceName
                    )
                }
            } else {
                if parsed.throughSeq < obsSeq {
                    try backend.setRemoteHalt(reason: "REMOTE_MANIFEST_ROLLBACK", haltWalId: nil)
                    throw SyncCoreError.dataIntegrity(code: "REMOTE_MANIFEST_ROLLBACK", detail: "Manifest through_seq regressed")
                }
                if parsed.throughSeq == obsSeq {
                    if parsed.lastCommitId != obsCid || parsed.lastCommitDigest != obsCdig {
                        try backend.setRemoteHalt(reason: "REMOTE_MANIFEST_FORK", haltWalId: nil)
                        throw SyncCoreError.dataIntegrity(code: "REMOTE_MANIFEST_FORK", detail: "Manifest fork at same through_seq")
                    }
                    cursor = try backend.saveObservedManifest(
                        vaultId: vaultId,
                        slotId: entry.slotId,
                        instanceId: entry.instanceId,
                        manifestEtag: res.etag ?? "",
                        manifestGeneration: parsed.manifestGeneration,
                        manifestDigest: newDigest,
                        throughSeq: parsed.throughSeq,
                        lastCommitId: parsed.lastCommitId,
                        lastCommitDigest: parsed.lastCommitDigest,
                        cachedManifestJson: String(decoding: canonicalBytes, as: UTF8.self),
                        deviceName: parsed.deviceName
                    )
                    try deviceProfile.recordS3DeviceName(
                        vaultId: vaultId,
                        instanceId: entry.instanceId,
                        deviceName: parsed.deviceName,
                        role: entry.role
                    )
                    pureRenamed = 1
                } else {
                    verifiedNewSegmentsAsc = try await fetchAndVerifyActiveChain(
                        state: state,
                        keys: keys,
                        verifiedRoster: verifiedRoster,
                        entry: entry,
                        manifest: parsed,
                        stopSeq: obsSeq,
                        stopCommitId: obsCid,
                        stopCommitDigest: obsCdig
                    )
                    cursor = try backend.saveObservedManifest(
                        vaultId: vaultId,
                        slotId: entry.slotId,
                        instanceId: entry.instanceId,
                        manifestEtag: res.etag ?? "",
                        manifestGeneration: parsed.manifestGeneration,
                        manifestDigest: newDigest,
                        throughSeq: parsed.throughSeq,
                        lastCommitId: parsed.lastCommitId,
                        lastCommitDigest: parsed.lastCommitDigest,
                        cachedManifestJson: String(decoding: canonicalBytes, as: UTF8.self),
                        deviceName: parsed.deviceName
                    )
                    try deviceProfile.recordS3DeviceName(
                        vaultId: vaultId,
                        instanceId: entry.instanceId,
                        deviceName: parsed.deviceName,
                        role: entry.role
                    )
                }
            }
        }

        guard let settledManifest = manifest else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "Expected verified manifest")
        }
        let appliedSeq = cursor?.appliedThroughSeq ?? 0
        let appliedCid = cursor?.appliedCommitId
        let appliedCdig = cursor?.appliedCommitDigest
        if settledManifest.throughSeq <= appliedSeq {
            return (0, 0, pureRenamed)
        }

        let toApply: [(DeviceSegmentPayload, String)]
        if let verifiedNew = verifiedNewSegmentsAsc,
           let first = verifiedNew.first,
           first.0.fromSeqExclusive == appliedSeq,
           first.0.prevCommitId == appliedCid
        {
            toApply = verifiedNew
        } else {
            toApply = try await fetchAndVerifyActiveChain(
                state: state,
                keys: keys,
                verifiedRoster: verifiedRoster,
                entry: entry,
                manifest: settledManifest,
                stopSeq: appliedSeq,
                stopCommitId: appliedCid,
                stopCommitDigest: appliedCdig
            )
        }

        let (appliedCount, mutatedTotal) = try applyVerifiedSegmentsForward(
            state: state,
            keys: keys,
            entry: entry,
            segmentsAsc: toApply,
            restoreMode: restoreMode
        )
        return (appliedCount, mutatedTotal, pureRenamed)
    }

    private func consumeInactiveSlot(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verifiedRoster: VerifiedRoster,
        entry: RosterDeviceEntry,
        restoreMode: Bool
    ) async throws -> (applied: Int, mutated: Int) {
        let vaultId = try requireVaultId(state)
        let cursor = try backend.getDeviceCursor(vaultId: vaultId, slotId: entry.slotId)
        let obsSeq = cursor?.observedThroughSeq ?? 0
        let obsCid = cursor?.observedCommitId
        let obsCdig = cursor?.observedCommitDigest
        let appSeq = cursor?.appliedThroughSeq ?? 0
        let appCid = cursor?.appliedCommitId
        let appCdig = cursor?.appliedCommitDigest

        guard let fc = entry.effectiveFinalCheckpoint else {
            if obsSeq > 0 || appSeq > 0 {
                try backend.setRemoteHalt(reason: "HISTORICAL_CHECKPOINT_CONFLICT", haltWalId: nil)
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHECKPOINT_CONFLICT", detail: "Revoked slot has final_checkpoint=nil but local cursor > 0")
            }
            return (0, 0)
        }

        if appSeq > fc.throughSeq || obsSeq > fc.throughSeq {
            try backend.setRemoteHalt(reason: "HISTORICAL_CHECKPOINT_EXCEEDED", haltWalId: nil)
            throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHECKPOINT_EXCEEDED", detail: "Local cursor exceeds frozen final_checkpoint")
        }
        if appSeq == fc.throughSeq && (appCid != fc.lastCommitId || appCdig != fc.lastCommitDigest) {
            try backend.setRemoteHalt(reason: "HISTORICAL_CHECKPOINT_FORK", haltWalId: nil)
            throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHECKPOINT_FORK", detail: "Equal-height commit fork at final_checkpoint")
        }
        if obsSeq == fc.throughSeq && (obsCid != fc.lastCommitId || obsCdig != fc.lastCommitDigest) {
            try backend.setRemoteHalt(reason: "HISTORICAL_CHECKPOINT_FORK", haltWalId: nil)
            throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHECKPOINT_FORK", detail: "Observed cursor forks from final_checkpoint")
        }
        if let cursor, cursor.observedHeadKind != .none {
            let frozen = cursor.observedHeadKind == .finalCheckpoint
            let old = try SnapshotCoveredCheckpoint(slotId: entry.slotId, instanceId: cursor.instanceId, role: entry.role,
                headKind: frozen ? .finalCheckpoint : .manifest,
                manifestGeneration: frozen ? (cursor.frozenManifestGeneration ?? 0) : cursor.observedManifestGeneration,
                manifestDigest: frozen ? cursor.frozenManifestDigest : cursor.observedManifestDigest,
                throughSeq: obsSeq, commitId: obsCid, commitDigest: obsCdig)
            _ = try S3TrustVerifier.verifyCheckpointDominanceStep(old: old, new: frozenCoverage(entry), rosterEntry: entry)
        }
        if appSeq == fc.throughSeq {
            _ = try backend.saveObservedFinalCheckpoint(vaultId: vaultId, slotId: entry.slotId, instanceId: entry.instanceId,
                throughSeq: fc.throughSeq, lastCommitId: fc.lastCommitId, lastCommitDigest: fc.lastCommitDigest,
                frozenManifestGeneration: entry.finalHead?.lastManifestGeneration ?? 0,
                frozenManifestDigest: entry.finalHead?.lastManifestDigest, deviceName: entry.finalHead?.deviceName)
            return (0, 0)
        }
        do {
            return try await replayFrozenSuffix(state: state, keys: keys, verifiedRoster: verifiedRoster,
                entry: entry, restoreMode: restoreMode, fc: fc, cursor: cursor)
        } catch where Self.isDataIntegrityOrValidation(error) || Self.isNotFound(error) {
            guard let ref = entry.finalHead?.recoveryBaselineRef ?? entry.finalSnapshotRef,
                  let header = try await snapshotHeader(verifiedRoster, keys: keys, expected: ref),
                  let cp = header.meta.coveredBySlot(entry.slotId), cp.throughSeq > appSeq else { throw error }
            throw SnapshotBaselineRebaseRequiredError(snapshotRef: ref, slotId: entry.slotId,
                unprovableLocalAnchor: appSeq > 0 || obsSeq > 0, detail: "Cannot establish ancestry to authorized snapshot")
        }
    }

    private func replayFrozenSuffix(state: S3SyncStateRecord, keys: S3KeyMaterial, verifiedRoster: VerifiedRoster,
        entry: RosterDeviceEntry, restoreMode: Bool, fc: CommitCheckpoint,
        cursor: S3DeviceCursorRecord?) async throws -> (applied: Int, mutated: Int) {
        let vaultId = try requireVaultId(state)
        let obsSeq = cursor?.observedThroughSeq ?? 0
        let obsCid = cursor?.observedCommitId
        let obsCdig = cursor?.observedCommitDigest
        let appSeq = cursor?.appliedThroughSeq ?? 0
        let appCid = cursor?.appliedCommitId
        let appCdig = cursor?.appliedCommitDigest
        var envelopesDesc: [(String, Data)] = []
        var curId: String? = fc.lastCommitId
        var sawObserved = (obsSeq == appSeq)
        var visited = Set<String>()
        while let cid = curId, cid != appCid {
            guard visited.insert(cid).inserted else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Cycle in frozen history")
            }
            let relKey = try deviceSegmentRelKey(slotId: entry.slotId, commitId: cid)
            guard let got = try await store.getObject(
                relKey: relKey,
                ifNoneMatch: nil,
                ifMatch: nil,
                byteRange: nil,
                maxBytes: S3WalConstants.segmentMaxGetBytes
            ) else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Missing historical segment \(relKey)")
            }
            envelopesDesc.append((relKey, got.body))
            let (_, plain) = try crypto.openLpe2(
                envelopeBytes: got.body,
                vaultId: vaultId,
                relKey: relKey,
                expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
                expectedSignerSlotIdHex: entry.slotId,
                signerPubkey32B: entry.cert.devicePubkeyBytes,
                rdk: keys.rdk32B
            )
            let segObj = try DeviceSegmentPayload.fromBytes(plain)
            let segDig = crypto.sha256Hex(try segObj.toCanonicalBytes())
            if obsSeq > appSeq && segObj.commitId == obsCid && segDig == obsCdig {
                sawObserved = true
            }
            curId = segObj.prevCommitId
        }

        if obsSeq > appSeq && !sawObserved {
            try backend.setRemoteHalt(reason: "HISTORICAL_CHECKPOINT_FORK", haltWalId: nil)
            throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHECKPOINT_FORK", detail: "Historical chain does not pass through previously observed head")
        }

        let stopCp: CommitCheckpoint? = (appSeq >= 1 && appCid != nil && appCdig != nil)
            ? try CommitCheckpoint(throughSeq: appSeq, lastCommitId: appCid!, lastCommitDigest: appCdig!)
            : nil
        let verifiedHist = try S3TrustVerifier.verifyHistoricalCommitChain(
            verifiedRoster: verifiedRoster,
            slotId: entry.slotId,
            commitEnvelopesNewestToOldest: envelopesDesc,
            stopAtCheckpoint: stopCp,
            rdk: keys.rdk32B,
            crypto: crypto
        )

        var parsedAsc: [(DeviceSegmentPayload, String)] = []
        for item in verifiedHist {
            let seg = try DeviceSegmentPayload.fromBytes(item.plaintext)
            try validateSegmentContent(vaultId: vaultId, entry: entry, verifiedRoster: verifiedRoster, seg: seg)
            parsedAsc.append((seg, item.commitDigest))
        }

        _ = try backend.saveObservedFinalCheckpoint(
            vaultId: vaultId,
            slotId: entry.slotId,
            instanceId: entry.instanceId,
            throughSeq: fc.throughSeq,
            lastCommitId: fc.lastCommitId,
            lastCommitDigest: fc.lastCommitDigest,
            frozenManifestGeneration: entry.finalHead?.lastManifestGeneration ?? 0,
            frozenManifestDigest: entry.finalHead?.lastManifestDigest,
            deviceName: entry.finalHead?.deviceName
        )
        return try applyVerifiedSegmentsForward(
            state: state,
            keys: keys,
            entry: entry,
            segmentsAsc: parsedAsc,
            restoreMode: restoreMode
        )
    }

    private func validateManifestBindings(
        vaultId: String,
        entry: RosterDeviceEntry,
        verifiedRoster: VerifiedRoster,
        manifest: DeviceManifestPayload
    ) throws {
        let rth = try registeredTablesHash()
        guard manifest.vaultId == vaultId,
              manifest.slotId == entry.slotId,
              utf8Equal(manifest.instanceId, entry.instanceId),
              manifest.protocolVersion == S3CryptoConstants.syncProtocolVersion,
              manifest.schemaVersion == S3WalConstants.s3SchemaVersion,
              manifest.registeredTablesHash == rth
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_MANIFEST", detail: "Manifest binding mismatch")
        }
        if entry.role == .windowsPrimary && manifest.primaryTerm != verifiedRoster.roster.primaryTerm {
            throw SyncCoreError.dataIntegrity(code: "PRIMARY_TERM_MISMATCH", detail: "Active primary manifest term mismatch")
        }
    }

    private func validateSegmentContent(
        vaultId: String,
        entry: RosterDeviceEntry,
        verifiedRoster: VerifiedRoster,
        seg: DeviceSegmentPayload
    ) throws {
        let rth = try registeredTablesHash()
        guard seg.vaultId == vaultId,
              seg.slotId == entry.slotId,
              utf8Equal(seg.instanceId, entry.instanceId),
              seg.protocolVersion == S3CryptoConstants.syncProtocolVersion,
              seg.schemaVersion == S3WalConstants.s3SchemaVersion,
              seg.registeredTablesHash == rth
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SEGMENT", detail: "Segment binding mismatch")
        }
        if entry.role == .windowsPrimary {
            let expectedTerm = entry.status == .active ? verifiedRoster.roster.primaryTerm : entry.cert.issuedTerm
            guard seg.primaryTerm == expectedTerm else {
                throw SyncCoreError.dataIntegrity(code: "PRIMARY_TERM_MISMATCH", detail: "Segment primary_term mismatch")
            }
        }
        if entry.role != .windowsPrimary && !seg.acceptedMobileTypeCreations.isEmpty {
            throw SyncCoreError.dataIntegrity(code: "UNAUTHORIZED_ACCEPTED_TYPE_CREATIONS", detail: "Non-primary segment cannot carry accepted_mobile_type_creations")
        }

        let regSet = Set(backend.registeredTables)
        var extracted = Set<S3RequiredBlobDecl>()
        for (tbl, rows) in seg.tables {
            guard regSet.contains(tbl) else {
                throw SyncCoreError.dataIntegrity(code: "UNKNOWN_SYNC_TABLE", detail: "Segment contains unregistered table '\(tbl)'")
            }
            for row in rows {
                for ref in try backend.extractBlobRefs(from: row) {
                    extracted.insert(ref)
                }
            }
        }
        let declared = Set(seg.requiredBlobs)
        guard extracted.isSubset(of: declared) else {
            throw SyncCoreError.dataIntegrity(code: "REQUIRED_BLOBS_MISMATCH", detail: "Segment omits required_blobs referenced by rows")
        }
    }

    private func fetchAndVerifyActiveChain(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verifiedRoster: VerifiedRoster,
        entry: RosterDeviceEntry,
        manifest: DeviceManifestPayload,
        stopSeq: Int64,
        stopCommitId: String?,
        stopCommitDigest: String?
    ) async throws -> [(DeviceSegmentPayload, String)] {
        let vaultId = try requireVaultId(state)
        let recentById = Dictionary(uniqueKeysWithValues: manifest.recentCommits.map { ($0.commitId, $0) })
        var expectedId = manifest.lastCommitId
        var expectedDigest = manifest.lastCommitDigest
        var expectedThrough = manifest.throughSeq

        var collectedDesc: [(DeviceSegmentPayload, String)] = []
        while let curId = expectedId {
            if curId == stopCommitId { break }
            if expectedThrough <= stopSeq {
                try backend.setRemoteHalt(reason: "REMOTE_SEGMENT_CHAIN_BROKEN", haltWalId: nil)
                throw SyncCoreError.dataIntegrity(code: "REMOTE_SEGMENT_CHAIN_BROKEN", detail: "Active chain overshot stop_seq")
            }
            let relKey = try deviceSegmentRelKey(slotId: entry.slotId, commitId: curId)
            guard let got = try await store.getObject(
                relKey: relKey,
                ifNoneMatch: nil,
                ifMatch: nil,
                byteRange: nil,
                maxBytes: S3WalConstants.segmentMaxGetBytes
            ) else {
                throw SyncCoreError.dataIntegrity(code: "REMOTE_SEGMENT_MISSING", detail: "Missing remote segment \(relKey)")
            }
            let auth = try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(
                envelopeBytes: got.body,
                relKey: relKey,
                objectKind: .deviceSegment,
                verifiedRoster: verifiedRoster,
                rdk: keys.rdk32B,
                crypto: crypto
            )
            let seg = try DeviceSegmentPayload.fromBytes(auth.plaintext)
            let actualDigest = crypto.sha256Hex(try seg.toCanonicalBytes())
            if seg.commitId != curId || actualDigest != expectedDigest || seg.throughSeq != expectedThrough {
                try backend.setRemoteHalt(reason: "REMOTE_SEGMENT_CHAIN_BROKEN", haltWalId: nil)
                throw SyncCoreError.dataIntegrity(code: "REMOTE_SEGMENT_CHAIN_BROKEN", detail: "Segment id/digest/through_seq mismatch")
            }
            if let summary = recentById[curId] {
                if summary.relKey != relKey
                    || summary.ciphertextSize != Int64(got.body.count)
                    || summary.ciphertextSha256 != crypto.sha256Hex(got.body)
                    || summary.plainSize != Int64(auth.plaintext.count)
                    || summary.plainSha256 != crypto.sha256Hex(auth.plaintext)
                    || summary.commitDigest != actualDigest
                    || summary.fromSeqExclusive != seg.fromSeqExclusive
                    || summary.throughSeq != seg.throughSeq
                {
                    try backend.setRemoteHalt(reason: "REMOTE_SEGMENT_CHAIN_BROKEN", haltWalId: nil)
                    throw SyncCoreError.dataIntegrity(code: "REMOTE_SEGMENT_CHAIN_BROKEN", detail: "Segment mismatches manifest recent_commits summary")
                }
            }
            try validateSegmentContent(vaultId: vaultId, entry: entry, verifiedRoster: verifiedRoster, seg: seg)
            collectedDesc.append((seg, actualDigest))

            expectedId = seg.prevCommitId
            expectedDigest = seg.prevCommitDigest
            expectedThrough = seg.fromSeqExclusive
        }

        guard expectedId == stopCommitId,
              expectedDigest == stopCommitDigest,
              expectedThrough == stopSeq
        else {
            try backend.setRemoteHalt(reason: "REMOTE_SEGMENT_CHAIN_BROKEN", haltWalId: nil)
            throw SyncCoreError.dataIntegrity(code: "REMOTE_SEGMENT_CHAIN_BROKEN", detail: "Active chain failed to close onto stop checkpoint")
        }
        return collectedDesc.reversed()
    }

    private func applyVerifiedSegmentsForward(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        entry: RosterDeviceEntry,
        segmentsAsc: [(DeviceSegmentPayload, String)],
        restoreMode: Bool
    ) throws -> (applied: Int, mutated: Int) {
        let vaultId = try requireVaultId(state)
        let bucketFp = try requireBucketFp(state)
        var appliedCount = 0
        var mutatedTotal = 0

        for (seg, commitDigest) in segmentsAsc {
            let res = try backend.applyRemoteSegmentAtomic(
                vaultId: vaultId,
                bucketFingerprint: bucketFp,
                slotId: entry.slotId,
                signerInstanceId: entry.instanceId,
                trustedRole: entry.role,
                segment: seg,
                commitDigest: commitDigest,
                blindedKeyFn: { sha in
                    try self.crypto.computeBlindedBlobRelKey(vaultId: vaultId, plainSha256: sha, rdk: keys.rdk32B)
                },
                restoreMode: restoreMode
            )
            appliedCount += 1
            mutatedTotal += res.mutated

            var changedMap = res.changedKeysByTable
            if !changedMap.isEmpty {
                let drained = try backend.drainDeferredRows(dependsOnFilter: changedMap)
                mutatedTotal += drained.mutated
                for (tbl, pks) in drained.changedKeysByTable {
                    changedMap[tbl, default: []].formUnion(pks)
                }
                _ = try reconciler.runPostSyncHooks(changedKeysByTable: changedMap)
            }
        }
        return (appliedCount, mutatedTotal)
    }

    // MARK: - Explicit-Partition Blob Upload (2-Chunk Multipart + 412 Verify) & Download

    private struct MultipartPartSpec: Codable {
        let partNumber: Int
        let plainOffset: Int64
        let plainLength: Int64
        let cipherLength: Int64
        let chunkStart: Int64
        let chunkCount: Int64

        enum CodingKeys: String, CodingKey {
            case partNumber = "part_number"
            case plainOffset = "plain_offset"
            case plainLength = "plain_length"
            case cipherLength = "cipher_length"
            case chunkStart = "chunk_start"
            case chunkCount = "chunk_count"
        }
    }

    private struct MultipartPartWire: Codable {
        let partNumber: Int
        let etag: String
        let size: Int64?

        enum CodingKeys: String, CodingKey {
            case partNumber = "part_number"
            case etag
            case size
        }
    }

    private static func buildMultipartLayout(plainSize: Int64) throws -> (specs: [MultipartPartSpec], json: String) {
        let chunkCount = try computeLpb2ChunkCount(plainSize: plainSize)
        let cipherSize = try expectedLpb2CiphertextSize(plainSize: plainSize)
        let chunksPerPart = Int64(S3WalConstants.multipartChunksPerPart)
        let pcs = Int64(S3CryptoConstants.lpb2PlainChunkSize)
        var specs: [MultipartPartSpec] = []
        var partNum = 1
        var chunkIdx: Int64 = 0
        while chunkIdx < chunkCount {
            let endChunk = min(chunkIdx + chunksPerPart, chunkCount)
            let plainStart = chunkIdx * pcs
            let plainEnd = min(plainSize, endChunk * pcs)
            let plainLen = plainEnd - plainStart
            let numChunks = endChunk - chunkIdx
            let partCipherLen = (partNum == 1 ? Int64(S3CryptoConstants.lpb2HeaderLen) : 0) + plainLen + numChunks * Int64(S3CryptoConstants.lpb2TagLen)
            specs.append(
                MultipartPartSpec(
                    partNumber: partNum,
                    plainOffset: plainStart,
                    plainLength: plainLen,
                    cipherLength: partCipherLen,
                    chunkStart: chunkIdx,
                    chunkCount: numChunks
                )
            )
            chunkIdx = endChunk
            partNum += 1
        }
        let partsVal: JSONValue = .array(specs.map { s in
            .object([
                (key: "chunk_count", value: .int(s.chunkCount)),
                (key: "chunk_start", value: .int(s.chunkStart)),
                (key: "cipher_length", value: .int(s.cipherLength)),
                (key: "part_number", value: .int(Int64(s.partNumber))),
                (key: "plain_length", value: .int(s.plainLength)),
                (key: "plain_offset", value: .int(s.plainOffset)),
            ])
        })
        let obj: JSONValue = .object([
            (key: "chunk_count", value: .int(chunkCount)),
            (key: "chunks_per_part", value: .int(chunksPerPart)),
            (key: "cipher_size", value: .int(cipherSize)),
            (key: "parts", value: partsVal),
            (key: "plain_size", value: .int(plainSize)),
        ])
        return (specs, try CanonicalJSON.encodeValue(obj))
    }

    private static func reconstructPlan(
        vaultId: String,
        relKey: String,
        plainSha256: String,
        headerB64: String
    ) throws -> LPB2UploadPlan {
        let headerBytes = try decodeStrictBase64(headerB64, field: "lpb2_header_b64", expectedLen: S3CryptoConstants.lpb2HeaderLen)
        let parsed = try parseLpb2HeaderBytes(headerBytes)
        return try LPB2UploadPlan(
            vaultId: vaultId,
            plainSha256: plainSha256,
            totalPlainSize: parsed.plainSize,
            relKey: relKey,
            plainChunkSize: parsed.plainChunkSize,
            chunkCount: try computeLpb2ChunkCount(plainSize: parsed.plainSize),
            expectedCiphertextSize: try expectedLpb2CiphertextSize(plainSize: parsed.plainSize),
            blobSalt: parsed.blobSalt,
            noncePrefix: parsed.noncePrefix,
            headerBytes: headerBytes
        )
    }

    private func uploadRequiredBlob(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        blob: S3RequiredBlobDecl
    ) async throws -> Bool {
        let vaultId = try requireVaultId(state)
        let bucketFp = try requireBucketFp(state)
        guard let task = try backend.getBlobTask(
            vaultId: vaultId,
            bucketFingerprint: bucketFp,
            direction: .upload,
            partition: blob.partition,
            plainSha256: blob.sha256
        ) else {
            throw SyncCoreError.validation(code: "BLOB_TASK_MISSING", detail: "Missing upload task for \(blob.sha256)")
        }
        if task.state == .verified { return false }

        let expectedCipherSize = try expectedLpb2CiphertextSize(plainSize: blob.sizeBytes)

        if let cachedUp = try backend.getUploadedBlob(
            vaultId: vaultId,
            bucketFingerprint: bucketFp,
            partition: blob.partition,
            plainSha256: blob.sha256
        ), cachedUp.fullVerified {
            if let head = try await store.headObject(relKey: task.blindedRelKey),
               head.etag == cachedUp.remoteEtag,
               head.contentLength == expectedCipherSize
            {
                try backend.updateBlobTask(
                    taskId: task.taskId,
                    patch: S3BlobTaskPatch(state: .verified, remoteEtag: .some(head.etag), lastError: .some(nil))
                )
                return false
            }
        }

        guard try partitionBlobs.hasVerifiedInPartition(blob.partition, sha256: blob.sha256, expectedSize: blob.sizeBytes) else {
            try backend.updateBlobTask(taskId: task.taskId, patch: S3BlobTaskPatch(state: .failed, lastError: .some("LOCAL_BLOB_MISSING")))
            throw SyncCoreError.validation(code: "LOCAL_BLOB_MISSING", detail: "Local source blob missing/corrupt")
        }

        try backend.updateBlobTask(
            taskId: task.taskId,
            patch: S3BlobTaskPatch(
                state: .inProgress,
                sourceVerifiedSha256: .some(blob.sha256),
                lastError: .some(nil)
            )
        )

        if expectedCipherSize <= S3WalConstants.singlePutBlobLimitBytes {
            return try await uploadBlobSinglePut(state: state, keys: keys, task: task, expectedCipherSize: expectedCipherSize)
        }
        return try await uploadBlobMultipart(state: state, keys: keys, task: task, expectedCipherSize: expectedCipherSize)
    }

    private func uploadBlobSinglePut(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        task: S3BlobTaskRecord,
        expectedCipherSize: Int64
    ) async throws -> Bool {
        let vaultId = try requireVaultId(state)
        let bucketFp = try requireBucketFp(state)
        let plan: LPB2UploadPlan
        if let hdr = task.lpb2HeaderB64, task.sourceVerifiedSha256 == task.plainSha256 {
            plan = try Self.reconstructPlan(vaultId: vaultId, relKey: task.blindedRelKey, plainSha256: task.plainSha256, headerB64: hdr)
        } else {
            plan = try crypto.createLpb2UploadPlan(
                vaultId: vaultId,
                plainSha256: task.plainSha256,
                totalPlainSize: task.expectedSize,
                rdk: keys.rdk32B
            )
            try backend.updateBlobTask(
                taskId: task.taskId,
                patch: S3BlobTaskPatch(
                    sourceVerifiedSha256: .some(task.plainSha256),
                    lpb2HeaderB64: .some(plan.headerBytes.base64EncodedString())
                )
            )
        }

        let tmpRel = "upload-\(task.taskId).lpb.tmp"
        guard let src = try partitionBlobs.openVerifiedSourceReader(task.partition, sha256: task.plainSha256, expectedSize: task.expectedSize) else {
            throw SyncCoreError.validation(code: "LOCAL_BLOB_MISSING", detail: "Local source missing during upload")
        }
        let cipherBytes: Data
        defer { staging.deletePartialFile(relPath: tmpRel) }
        do {
            defer { src.close() }
            let dst = try staging.openPartialWriter(relPath: tmpRel)
            defer { dst.close() }
            _ = try crypto.encryptLpb2Stream(plan: plan, reader: src, writer: dst, rdk: keys.rdk32B)
            try dst.synchronizeAndClose()
            cipherBytes = try Data(contentsOf: try staging.resolvePartialURL(relPath: tmpRel))
        }

        do {
            let res = try await store.putObject(
                relKey: task.blindedRelKey,
                body: cipherBytes,
                ifNoneMatch: "*",
                ifMatch: nil,
                contentType: "application/octet-stream"
            )
            try backend.upsertUploadedBlob(
                vaultId: vaultId,
                bucketFingerprint: bucketFp,
                partition: task.partition,
                plainSha256: task.plainSha256,
                blindedRelKey: task.blindedRelKey,
                plainSize: task.expectedSize,
                ciphertextSize: expectedCipherSize,
                remoteEtag: res.etag,
                fullVerified: false
            )
            try backend.updateBlobTask(
                taskId: task.taskId,
                patch: S3BlobTaskPatch(
                    state: .verified,
                    remoteEtag: .some(res.etag),
                    bytesTransferred: expectedCipherSize,
                    lastError: .some(nil)
                )
            )
            return true
        } catch {
            guard Self.isAmbiguousOrConflict(error) else { throw error }
            try await verifyExistingRemoteBlobOrRaise(state: state, keys: keys, task: task, expectedCipherSize: expectedCipherSize)
            return false
        }
    }

    private func uploadBlobMultipart(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        task: S3BlobTaskRecord,
        expectedCipherSize: Int64
    ) async throws -> Bool {
        let vaultId = try requireVaultId(state)
        let bucketFp = try requireBucketFp(state)
        let (partSpecs, layoutJson) = try Self.buildMultipartLayout(plainSize: task.expectedSize)

        var plan: LPB2UploadPlan? = nil
        var uploadId = task.uploadId
        var localParts: [Int: S3UploadedPart] = [:]

        if let uid = uploadId,
           let hdr = task.lpb2HeaderB64,
           task.partLayoutJson == layoutJson,
           task.sourceVerifiedSha256 == task.plainSha256
        {
            do {
                plan = try Self.reconstructPlan(vaultId: vaultId, relKey: task.blindedRelKey, plainSha256: task.plainSha256, headerB64: hdr)
                let decodedLocal = try JSONDecoder().decode([MultipartPartWire].self, from: Data(task.uploadedPartsJson.utf8))
                let localMap = Dictionary(uniqueKeysWithValues: decodedLocal.map {
                    ($0.partNumber, S3UploadedPart(partNumber: $0.partNumber, etag: $0.etag, size: $0.size))
                })
                let remoteList = try await store.listParts(relKey: task.blindedRelKey, uploadId: uid)
                let remoteMap = Dictionary(uniqueKeysWithValues: remoteList.map { ($0.partNumber, $0) })
                for spec in partSpecs {
                    if let lp = localMap[spec.partNumber],
                       let rp = remoteMap[spec.partNumber],
                       lp.etag == rp.etag,
                       (rp.size == nil || rp.size == spec.cipherLength),
                       (lp.size == nil || lp.size == spec.cipherLength)
                    {
                        localParts[spec.partNumber] = lp
                    }
                }
            } catch {
                if Self.isNotFound(error) {
                    if try await checkRemoteBlobAlreadyExistsAndVerify(state: state, keys: keys, task: task, expectedCipherSize: expectedCipherSize) {
                        return false
                    }
                    uploadId = nil
                    plan = nil
                    localParts.removeAll()
                } else {
                    try? await store.abortMultipartUpload(relKey: task.blindedRelKey, uploadId: uid)
                    uploadId = nil
                    plan = nil
                    localParts.removeAll()
                }
            }
        } else if let uid = uploadId {
            try? await store.abortMultipartUpload(relKey: task.blindedRelKey, uploadId: uid)
            uploadId = nil
        }

        if uploadId == nil || plan == nil {
            let newPlan = try crypto.createLpb2UploadPlan(
                vaultId: vaultId,
                plainSha256: task.plainSha256,
                totalPlainSize: task.expectedSize,
                rdk: keys.rdk32B
            )
            let newUid = try await store.createMultipartUpload(relKey: task.blindedRelKey, contentType: "application/octet-stream")
            plan = newPlan
            uploadId = newUid
            localParts.removeAll()
            try backend.updateBlobTask(
                taskId: task.taskId,
                patch: S3BlobTaskPatch(
                    sourceVerifiedSha256: .some(task.plainSha256),
                    uploadId: .some(newUid),
                    lpb2HeaderB64: .some(newPlan.headerBytes.base64EncodedString()),
                    partLayoutJson: .some(layoutJson),
                    uploadedPartsJson: "[]",
                    bytesTransferred: 0
                )
            )
        }

        let activePlan = plan!
        let activeUploadId = uploadId!
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        for spec in partSpecs where localParts[spec.partNumber] == nil {
            guard let plainSlice = try partitionBlobs.readVerifiedSourceSlice(
                task.partition,
                sha256: task.plainSha256,
                expectedSize: task.expectedSize,
                offset: spec.plainOffset,
                length: Int(spec.plainLength)
            ), Int64(plainSlice.count) == spec.plainLength else {
                throw SyncCoreError.validation(code: "LOCAL_BLOB_MISSING", detail: "Immutable blob source missing/short during multipart upload")
            }
            let partCipher = try crypto.encryptLpb2Part(
                plan: activePlan,
                plainPartBytes: plainSlice,
                partNumber: spec.partNumber,
                chunksPerPart: S3WalConstants.multipartChunksPerPart,
                rdk: keys.rdk32B
            )
            guard Int64(partCipher.count) == spec.cipherLength else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Multipart encrypted part length mismatch")
            }
            let up = try await store.uploadPart(
                relKey: task.blindedRelKey,
                uploadId: activeUploadId,
                partNumber: spec.partNumber,
                body: partCipher
            )
            localParts[spec.partNumber] = S3UploadedPart(partNumber: spec.partNumber, etag: up.etag, size: Int64(partCipher.count))
            let orderedWires = localParts.keys.sorted().map { k -> MultipartPartWire in
                let p = localParts[k]!
                return MultipartPartWire(partNumber: p.partNumber, etag: p.etag, size: p.size)
            }
            let totalTransferred = orderedWires.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
            try backend.updateBlobTask(
                taskId: task.taskId,
                patch: S3BlobTaskPatch(
                    uploadedPartsJson: String(decoding: try encoder.encode(orderedWires), as: UTF8.self),
                    bytesTransferred: totalTransferred
                )
            )
        }

        let orderedAll = partSpecs.map { localParts[$0.partNumber]! }
        let comp: S3PutResult
        do {
            comp = try await store.completeMultipartUpload(
                relKey: task.blindedRelKey,
                uploadId: activeUploadId,
                parts: orderedAll,
                ifNoneMatch: "*"
            )
        } catch {
            guard Self.isAmbiguousOrConflict(error) || Self.isNotFound(error) else { throw error }
            if try await checkRemoteBlobAlreadyExistsAndVerify(state: state, keys: keys, task: task, expectedCipherSize: expectedCipherSize) {
                return false
            }
            try? await store.abortMultipartUpload(relKey: task.blindedRelKey, uploadId: activeUploadId)
            try backend.updateBlobTask(
                taskId: task.taskId,
                patch: S3BlobTaskPatch(
                    state: .failed,
                    uploadId: .some(nil),
                    uploadedPartsJson: "[]",
                    lastError: .some("MULTIPART_COMPLETE_FAILED_REMOTE_ABSENT")
                )
            )
            throw error
        }

        try backend.upsertUploadedBlob(
            vaultId: vaultId,
            bucketFingerprint: bucketFp,
            partition: task.partition,
            plainSha256: task.plainSha256,
            blindedRelKey: task.blindedRelKey,
            plainSize: task.expectedSize,
            ciphertextSize: expectedCipherSize,
            remoteEtag: comp.etag,
            fullVerified: false
        )
        try backend.updateBlobTask(
            taskId: task.taskId,
            patch: S3BlobTaskPatch(
                state: .verified,
                uploadId: .some(nil),
                remoteEtag: .some(comp.etag),
                bytesTransferred: expectedCipherSize,
                lastError: .some(nil)
            )
        )
        return true
    }

    private func checkRemoteBlobAlreadyExistsAndVerify(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        task: S3BlobTaskRecord,
        expectedCipherSize: Int64
    ) async throws -> Bool {
        guard let head = try await store.headObject(relKey: task.blindedRelKey) else { return false }
        try await verifyExistingRemoteBlobOrRaise(
            state: state,
            keys: keys,
            task: task,
            expectedCipherSize: expectedCipherSize,
            headEtag: head.etag,
            headLength: head.contentLength
        )
        return true
    }

    private func verifyExistingRemoteBlobOrRaise(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        task: S3BlobTaskRecord,
        expectedCipherSize: Int64,
        headEtag: String? = nil,
        headLength: Int64? = nil
    ) async throws {
        let vaultId = try requireVaultId(state)
        let bucketFp = try requireBucketFp(state)
        let resolvedEtag: String
        let resolvedLen: Int64
        if let e = headEtag, let l = headLength {
            resolvedEtag = e
            resolvedLen = l
        } else {
            guard let head = try await store.headObject(relKey: task.blindedRelKey) else {
                throw SyncCoreError.network(statusCode: 404, code: "BLOB_CONFLICT_VANISHED", detail: "Remote blob returned 412 then vanished")
            }
            resolvedEtag = head.etag
            resolvedLen = head.contentLength
        }

        guard resolvedLen == expectedCipherSize else {
            try backend.updateBlobTask(taskId: task.taskId, patch: S3BlobTaskPatch(state: .corrupt, lastError: .some("BLOB_CONFLICT_CORRUPT_REMOTE")))
            throw SyncCoreError.dataIntegrity(code: "BLOB_CONFLICT_CORRUPT_REMOTE", detail: "Existing remote blob size mismatch")
        }

        let tmpCipher = "verify-\(task.taskId).lpb.tmp"
        let tmpPlain = "verify-\(task.taskId).plain.tmp"
        defer {
            staging.deletePartialFile(relPath: tmpCipher)
            staging.deletePartialFile(relPath: tmpPlain)
        }

        do {
            let sink = try staging.openPartialWriter(relPath: tmpCipher)
            let gotHead = try await store.getObjectStream(
                relKey: task.blindedRelKey,
                sink: sink,
                ifMatch: resolvedEtag,
                maxBytes: expectedCipherSize
            )
            try sink.synchronizeAndClose()
            guard gotHead != nil else {
                throw SyncCoreError.network(statusCode: 404, code: "BLOB_CONFLICT_VANISHED", detail: "Remote blob vanished during conflict verify")
            }
            let rdr = try staging.openPartialReader(relPath: tmpCipher)
            defer { rdr.close() }
            if task.partition == .sessionSnapshot {
                let pw = try staging.openPartialWriter(relPath: tmpPlain)
                _ = try crypto.decryptLpb2Stream(
                    reader: rdr,
                    writer: pw,
                    vaultId: vaultId,
                    relKey: task.blindedRelKey,
                    expectedPlainSha256: task.plainSha256,
                    expectedPlainSize: task.expectedSize,
                    expectedPartition: task.partition.rawValue,
                    rdk: keys.rdk32B
                )
                try pw.synchronizeAndClose()
                try partitionBlobs.validateSessionSnapshotPartial(stagedURL: try staging.resolvePartialURL(relPath: tmpPlain))
            } else {
                _ = try crypto.decryptLpb2Stream(
                    reader: rdr,
                    writer: CountingNullWriter(),
                    vaultId: vaultId,
                    relKey: task.blindedRelKey,
                    expectedPlainSha256: task.plainSha256,
                    expectedPlainSize: task.expectedSize,
                    expectedPartition: task.partition.rawValue,
                    rdk: keys.rdk32B
                )
            }
        } catch {
            if Self.isDataIntegrityOrValidation(error) {
                try backend.updateBlobTask(
                    taskId: task.taskId,
                    patch: S3BlobTaskPatch(state: .corrupt, lastError: .some("BLOB_CONFLICT_CORRUPT_REMOTE: \(error)"))
                )
                throw SyncCoreError.dataIntegrity(code: "BLOB_CONFLICT_CORRUPT_REMOTE", detail: "Existing remote blob corrupt or mismatches plaintext")
            }
            throw error
        }

        try backend.upsertUploadedBlob(
            vaultId: vaultId,
            bucketFingerprint: bucketFp,
            partition: task.partition,
            plainSha256: task.plainSha256,
            blindedRelKey: task.blindedRelKey,
            plainSize: task.expectedSize,
            ciphertextSize: expectedCipherSize,
            remoteEtag: resolvedEtag,
            fullVerified: true
        )
        try backend.updateBlobTask(
            taskId: task.taskId,
            patch: S3BlobTaskPatch(
                state: .verified,
                uploadId: .some(nil),
                remoteEtag: .some(resolvedEtag),
                bytesTransferred: expectedCipherSize,
                lastError: .some(nil)
            )
        )
    }

    private func processDownloadTasks(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial
    ) async throws -> (downloaded: Int, installed: Int, deferred: Int) {
        let vaultId = try requireVaultId(state)
        let tasks = try backend.listBlobTasks(
            vaultId: vaultId,
            direction: .download,
            states: [.pending, .inProgress, .failed, .verified]
        )
        var downloaded = 0
        var installed = 0
        var deferred = 0

        for task in tasks {
            let plainRel = "\(task.taskId).plain.part"
            if task.state != .verified {
                let ok = try await downloadAndDecryptBlob(state: state, keys: keys, task: task, plainRel: plainRel)
                if !ok { continue }
                downloaded += 1
            }

            let outcome: BlobInstallOutcome
            if try staging.statPartialFile(relPath: plainRel) == task.expectedSize {
                outcome = try partitionBlobs.installStagedPartial(
                    partition: task.partition,
                    stagedURL: try staging.resolvePartialURL(relPath: plainRel),
                    expectedSha256: task.plainSha256,
                    expectedSize: task.expectedSize,
                    refVersion: nil
                )
            } else if try partitionBlobs.hasVerifiedInPartition(task.partition, sha256: task.plainSha256, expectedSize: task.expectedSize) {
                let rep = reconciler.reconcileOnline()
                outcome = rep.deferredCount > 0 ? .deferred : .installed
            } else {
                try backend.updateBlobTask(taskId: task.taskId, patch: S3BlobTaskPatch(state: .pending, bytesTransferred: 0))
                let ok = try await downloadAndDecryptBlob(state: state, keys: keys, task: task, plainRel: plainRel)
                if !ok { continue }
                downloaded += 1
                outcome = try partitionBlobs.installStagedPartial(
                    partition: task.partition,
                    stagedURL: try staging.resolvePartialURL(relPath: plainRel),
                    expectedSha256: task.plainSha256,
                    expectedSize: task.expectedSize,
                    refVersion: nil
                )
            }

            switch outcome {
            case .installed:
                staging.deletePartialFile(relPath: plainRel)
                try backend.updateBlobTask(
                    taskId: task.taskId,
                    patch: S3BlobTaskPatch(state: .installed, stagedRelPath: .some(nil), lastError: .some(nil))
                )
                try backend.releaseDownloadPinsForBlob(vaultId: vaultId, partition: task.partition, plainSha256: task.plainSha256)
                installed += 1
            case .obsolete:
                staging.deletePartialFile(relPath: plainRel)
                try backend.updateBlobTask(
                    taskId: task.taskId,
                    patch: S3BlobTaskPatch(state: .installed, stagedRelPath: .some(nil), lastError: .some(nil))
                )
                try backend.releaseDownloadPinsForBlob(vaultId: vaultId, partition: task.partition, plainSha256: task.plainSha256)
            case .deferred:
                deferred += 1
            }
        }
        return (downloaded, installed, deferred)
    }

    private func downloadAndDecryptBlob(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        task: S3BlobTaskRecord,
        plainRel: String
    ) async throws -> Bool {
        let vaultId = try requireVaultId(state)
        let expectedCipherSize = try expectedLpb2CiphertextSize(plainSize: task.expectedSize)
        guard let head = try await store.headObject(relKey: task.blindedRelKey) else {
            try backend.updateBlobTask(taskId: task.taskId, patch: S3BlobTaskPatch(state: .failed, lastError: .some("REMOTE_BLOB_MISSING")))
            return false
        }
        guard head.contentLength == expectedCipherSize else {
            try backend.updateBlobTask(taskId: task.taskId, patch: S3BlobTaskPatch(state: .corrupt, lastError: .some("REMOTE_BLOB_SIZE_MISMATCH")))
            return false
        }

        let cipherRel = task.stagedRelPath ?? "\(task.taskId).lpb.part"
        var pinnedEtag = task.remoteEtag
        var offset = task.bytesTransferred

        if pinnedEtag != head.etag {
            staging.deletePartialFile(relPath: cipherRel)
            pinnedEtag = head.etag
            offset = 0
        } else {
            let actualDisk = try staging.statPartialFile(relPath: cipherRel)
            if actualDisk > offset {
                try staging.truncatePartialFile(relPath: cipherRel, size: offset)
            } else if actualDisk < offset {
                offset = actualDisk
            }
        }

        try backend.updateBlobTask(
            taskId: task.taskId,
            patch: S3BlobTaskPatch(
                state: .inProgress,
                remoteEtag: .some(pinnedEtag),
                stagedRelPath: .some(cipherRel),
                bytesTransferred: offset,
                lastError: .some(nil)
            )
        )

        for attempt in 0..<2 {
            do {
                while offset < expectedCipherSize {
                    let endIncl = min(offset + S3WalConstants.downloadRangeStepBytes - 1, expectedCipherSize - 1)
                    guard let rg = try await store.getObject(
                        relKey: task.blindedRelKey,
                        ifNoneMatch: nil,
                        ifMatch: pinnedEtag,
                        byteRange: (offset, endIncl),
                        maxBytes: nil
                    ) else {
                        try backend.updateBlobTask(taskId: task.taskId, patch: S3BlobTaskPatch(state: .failed, lastError: .some("REMOTE_BLOB_MISSING")))
                        return false
                    }
                    if let crTotal = Self.parseContentRangeTotal(rg.contentRange), crTotal != expectedCipherSize {
                        try backend.updateBlobTask(taskId: task.taskId, patch: S3BlobTaskPatch(state: .corrupt, lastError: .some("CONTENT_RANGE_TOTAL_MISMATCH")))
                        staging.deletePartialFile(relPath: cipherRel)
                        return false
                    }
                    offset = try staging.appendPartialBytes(relPath: cipherRel, data: rg.body)
                    try backend.updateBlobTask(taskId: task.taskId, patch: S3BlobTaskPatch(bytesTransferred: offset))
                }
                break
            } catch {
                guard let sc = error as? SyncCoreError, sc.code == "S3_PRECONDITION_FAILED" else { throw error }
                staging.deletePartialFile(relPath: cipherRel)
                if attempt == 1 {
                    try backend.updateBlobTask(
                        taskId: task.taskId,
                        patch: S3BlobTaskPatch(state: .failed, bytesTransferred: 0, lastError: .some("ETAG_CHANGED_RETRY"))
                    )
                    return false
                }
                guard let freshHead = try await store.headObject(relKey: task.blindedRelKey),
                      freshHead.contentLength == expectedCipherSize
                else {
                    try backend.updateBlobTask(
                        taskId: task.taskId,
                        patch: S3BlobTaskPatch(state: .failed, bytesTransferred: 0, lastError: .some("REMOTE_BLOB_CHANGED"))
                    )
                    return false
                }
                pinnedEtag = freshHead.etag
                offset = 0
                try backend.updateBlobTask(
                    taskId: task.taskId,
                    patch: S3BlobTaskPatch(remoteEtag: .some(pinnedEtag), bytesTransferred: 0)
                )
            }
        }

        defer { staging.deletePartialFile(relPath: cipherRel) }
        do {
            let rdr = try staging.openPartialReader(relPath: cipherRel)
            defer { rdr.close() }
            let pw = try staging.openPartialWriter(relPath: plainRel)
            defer { pw.close() }
            _ = try crypto.decryptLpb2Stream(
                reader: rdr,
                writer: pw,
                vaultId: vaultId,
                relKey: task.blindedRelKey,
                expectedPlainSha256: task.plainSha256,
                expectedPlainSize: task.expectedSize,
                expectedPartition: task.partition.rawValue,
                rdk: keys.rdk32B
            )
            try pw.synchronizeAndClose()
        } catch {
            staging.deletePartialFile(relPath: plainRel)
            try backend.updateBlobTask(
                taskId: task.taskId,
                patch: S3BlobTaskPatch(state: .corrupt, bytesTransferred: 0, lastError: .some("\(error)"))
            )
            return false
        }

        try backend.updateBlobTask(
            taskId: task.taskId,
            patch: S3BlobTaskPatch(
                state: .verified,
                stagedRelPath: .some(plainRel),
                bytesTransferred: expectedCipherSize,
                lastError: .some(nil)
            )
        )
        return true
    }

    // MARK: - Combined Sync Cycle

    public func syncOnce() async throws -> S3SyncReport {
        try await coordinator.withS3Lease(ownerId: "s3-sync:\(backend.instanceId)") { _ in
            let pullReport = try await self.pullRemoteChangesLeased(restoreMode: false, downloadBlobs: true)
            let st = try self.requireState()
            var pubReport: S3PublishReport? = nil
            if !st.readOnlyRestoreOnly && st.localSlotId != nil && st.remoteHaltReason == nil {
                pubReport = try await self.publishLocalChangesLeased()
            }
            let finalState = try self.requireState()
            return S3SyncReport(pull: pullReport, publish: pubReport, backupStatus: finalState.backupStatus)
        }
    }

    // MARK: - Full-History Bound Backup Completeness Verification

    public func verifyBackupCompleteness(mode: BackupVerifyMode = .certify) async throws -> S3BackupVerificationReport {
        try await coordinator.withS3Lease(ownerId: "s3-verify:\(backend.instanceId)") { _ in
            let st = try self.requireState()
            guard st.initState == .ready, let vaultId = st.vaultId, let bucketFp = st.bucketFingerprint else {
                throw SyncCoreError.conflict(code: "VAULT_NOT_READY", detail: "Vault is not READY for verification")
            }
            let keys = try self.loadKeysVerified(st)

            let sideEffects = self.reconciler.reconcileOnline()

            let (verifiedRoster, _) = try await self.refreshAndAuthorizeLocalSlot(action: .startup, state: st, keys: keys)
            let rosterEtag = try self.backend.getRosterCheckpoint(vaultId: vaultId)?.etag
            let roster = verifiedRoster.roster
            let startSeq = try self.backend.currentSyncSeq()
            let cursors = Dictionary(uniqueKeysWithValues: try self.backend.listDeviceCursors(vaultId: vaultId).map { ($0.slotId, $0) })

            struct SlotCpSummary {
                let role: SyncRole
                let status: RosterDeviceStatus
                let throughSeq: Int64
                let commitId: String?
                let commitDigest: String?
            }

            var slotCheckpoints: [String: SlotCpSummary] = [:]
            var unconsumedRemote = false
            var manifestEtagsBefore: [String: String?] = [:]

            for entry in roster.devices {
                if let localSlot = st.localSlotId, entry.slotId == localSlot {
                    slotCheckpoints[entry.slotId] = SlotCpSummary(
                        role: entry.role,
                        status: entry.status,
                        throughSeq: st.localLastPushedSeq,
                        commitId: st.localLastCommitId,
                        commitDigest: st.localLastCommitDigest
                    )
                    manifestEtagsBefore[entry.slotId] = st.localManifestEtag
                    continue
                }

                let cur = cursors[entry.slotId]
                if entry.status == .active {
                    let mkey = try deviceManifestRelKey(slotId: entry.slotId)
                    if let mobj = try await self.store.getObject(
                        relKey: mkey,
                        ifNoneMatch: nil,
                        ifMatch: nil,
                        byteRange: nil,
                        maxBytes: S3WalConstants.controlMaxGetBytes
                    ) {
                        manifestEtagsBefore[entry.slotId] = mobj.etag
                        let auth = try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(
                            envelopeBytes: mobj.body,
                            relKey: mkey,
                            objectKind: .deviceManifest,
                            verifiedRoster: verifiedRoster,
                            rdk: keys.rdk32B,
                            crypto: self.crypto
                        )
                        let mp = try DeviceManifestPayload.fromBytes(auth.plaintext)
                        if mp.throughSeq > 0
                            && (cur == nil
                                || cur?.appliedThroughSeq != mp.throughSeq
                                || cur?.appliedCommitId != mp.lastCommitId
                                || cur?.appliedCommitDigest != mp.lastCommitDigest)
                        {
                            unconsumedRemote = true
                        }
                        slotCheckpoints[entry.slotId] = SlotCpSummary(
                            role: entry.role,
                            status: entry.status,
                            throughSeq: mp.throughSeq,
                            commitId: mp.lastCommitId,
                            commitDigest: mp.lastCommitDigest
                        )
                    } else {
                        manifestEtagsBefore[entry.slotId] = nil
                        if let c = cur, c.observedManifestGeneration > 0 { unconsumedRemote = true }
                        slotCheckpoints[entry.slotId] = SlotCpSummary(
                            role: entry.role,
                            status: entry.status,
                            throughSeq: 0,
                            commitId: nil,
                            commitDigest: nil
                        )
                    }
                } else if let fc = entry.effectiveFinalCheckpoint {
                    if cur == nil
                        || cur?.appliedThroughSeq != fc.throughSeq
                        || cur?.appliedCommitId != fc.lastCommitId
                        || cur?.appliedCommitDigest != fc.lastCommitDigest
                    {
                        unconsumedRemote = true
                    }
                    slotCheckpoints[entry.slotId] = SlotCpSummary(
                        role: entry.role,
                        status: entry.status,
                        throughSeq: fc.throughSeq,
                        commitId: fc.lastCommitId,
                        commitDigest: fc.lastCommitDigest
                    )
                } else {
                    slotCheckpoints[entry.slotId] = SlotCpSummary(
                        role: entry.role,
                        status: entry.status,
                        throughSeq: 0,
                        commitId: nil,
                        commitDigest: nil
                    )
                }
            }

            let cpPairs: [(key: String, value: JSONValue)] = slotCheckpoints.keys.sorted(by: utf8LessThan).map { sid in
                let info = slotCheckpoints[sid]!
                return (
                    key: sid,
                    value: .object([
                        (key: "commit_digest", value: info.commitDigest.map { .string($0) } ?? .null),
                        (key: "commit_id", value: info.commitId.map { .string($0) } ?? .null),
                        (key: "role", value: .string(info.role.rawValue)),
                        (key: "status", value: .string(info.status.rawValue)),
                        (key: "through_seq", value: .int(info.throughSeq)),
                    ])
                )
            }
            let slotCheckpointsJson = try CanonicalJSON.encodeValue(.object(cpPairs))

            // 3. Verify FULL recovery history from genesis
            var historyOk = true
            var historySegmentsVerified = 0
            var failureReason: String? = nil

            if let vObj = try await self.store.getObject(
                relKey: S3WalConstants.vaultHeaderRelKey,
                ifNoneMatch: nil,
                ifMatch: nil,
                byteRange: nil,
                maxBytes: S3WalConstants.controlMaxGetBytes
            ) {
                do {
                    let vh = try VaultHeader.fromBytes(vObj.body)
                    if vh.vaultId != vaultId || vh.vaultAdminPubkeyBytes != keys.adminPubkey32B ||
                        vh.protocolVersion != roster.protocolVersion || vh.schemaVersion != roster.schemaVersion ||
                        vh.registeredTablesHash != roster.registeredTablesHash {
                        historyOk = false
                        failureReason = "VAULT_HEADER_MISMATCH"
                    }
                } catch {
                    historyOk = false
                    failureReason = "VAULT_HEADER_CORRUPT"
                }
            } else {
                historyOk = false
                failureReason = "VAULT_HEADER_MISSING"
            }

            if historyOk {
                var archives: [(String, Data)] = []
                for gen in 1..<roster.rosterGeneration {
                    let key = try rosterArchiveRelKey(generation: gen)
                    guard let object = try await self.store.getObject(relKey: key, ifNoneMatch: nil, ifMatch: nil,
                            byteRange: nil, maxBytes: S3WalConstants.controlMaxGetBytes) else {
                        historyOk = false
                        failureReason = "MISSING_ROSTER_ARCHIVE"
                        break
                    }
                    archives.append((key, object.body))
                }
                if historyOk {
                    let head = try await self.readControl(S3CryptoConstants.deviceRosterRelKey)
                    do {
                        let fresh = try S3TrustVerifier.verifyAuthenticatedRoster(prevCheckpoint: nil,
                            targetRosterEnvelope: head, expectedVaultId: vaultId, expectedAdminPubkeyBytes: keys.adminPubkey32B,
                            expectedProtocolVersion: roster.protocolVersion, expectedSchemaVersion: roster.schemaVersion,
                            expectedRegisteredTablesHash: roster.registeredTablesHash, rdk: keys.rdk32B, crypto: self.crypto,
                            intermediateEnvelopes: archives)
                        if fresh.rosterDigest != verifiedRoster.rosterDigest {
                            historyOk = false
                            failureReason = "REMOTE_STATE_CHANGED_DURING_VERIFY"
                        }
                    } catch {
                        historyOk = false
                        failureReason = "ROSTER_CHAIN_BROKEN"
                    }
                }
            }

            if historyOk {
                for entry in roster.devices {
                    guard let info = slotCheckpoints[entry.slotId],
                          info.throughSeq > 0,
                          let cid = info.commitId,
                          let cdig = info.commitDigest
                    else { continue }
                    let (segOk, count) = try await self.verifyFullSlotHistoryFromGenesis(
                        state: st,
                        keys: keys,
                        verifiedRoster: verifiedRoster,
                        entry: entry,
                        headCommitId: cid,
                        headCommitDigest: cdig,
                        headThroughSeq: info.throughSeq
                    )
                    historySegmentsVerified += count
                    if !segOk {
                        historyOk = false
                        failureReason = "MISSING_OR_CORRUPT_HISTORY_SEGMENT"
                        break
                    }
                }
            }

            // 4. Verify all required active blobs
            var proofRef: SnapshotAuthorizedRef?
            if failureReason == "MISSING_OR_CORRUPT_HISTORY_SEGMENT",
               let header = try await self.snapshotHeader(verifiedRoster, keys: keys) {
                let session = try await self.stageSnapshot(header, roster: verifiedRoster, keys: keys)
                defer { session.closeAndCleanup() }
                var valid = true
                var suffixCount = 0
                for entry in roster.devices {
                    let stop = header.meta.coveredBySlot(entry.slotId)
                    guard let info = slotCheckpoints[entry.slotId], info.throughSeq >= (stop?.throughSeq ?? 0) else {
                        valid = false
                        break
                    }
                    if info.throughSeq == 0 { continue }
                    guard let cid = info.commitId, let digest = info.commitDigest else { valid = false; break }
                    let (ok, count) = try await self.verifyFullSlotHistoryFromGenesis(state: st, keys: keys,
                        verifiedRoster: verifiedRoster, entry: entry, headCommitId: cid, headCommitDigest: digest,
                        headThroughSeq: info.throughSeq, stop: stop)
                    if !ok { valid = false; break }
                    suffixCount += count
                }
                if valid {
                    proofRef = try SnapshotAuthorizedRef(primaryTerm: header.term, snapshotId: header.snapshotId, metaDigest: header.metaDigest)
                    failureReason = nil
                    historySegmentsVerified = suffixCount
                }
            }
            let requiredRefs = try self.backend.activeBlobRefs()
            let reqDeclsVal: JSONValue = .array(requiredRefs.map { r in
                .object([
                    (key: "partition", value: .string(r.partition.rawValue)),
                    (key: "ref_version", value: .string(r.refVersion)),
                    (key: "sha256", value: .string(r.sha256)),
                    (key: "size_bytes", value: .int(r.sizeBytes)),
                ])
            })
            let frozenBlobsDigest = sha256Hex(try CanonicalJSON.encodeValue(reqDeclsVal))

            struct BlobKey: Hashable, Comparable {
                let partition: BlobPartition
                let sha256: String
                let sizeBytes: Int64
                static func < (lhs: BlobKey, rhs: BlobKey) -> Bool {
                    if lhs.partition != rhs.partition { return lhs.partition < rhs.partition }
                    if lhs.sha256 != rhs.sha256 { return utf8LessThan(lhs.sha256, rhs.sha256) }
                    return lhs.sizeBytes < rhs.sizeBytes
                }
            }
            let uniqueBlobs = Array(Set(requiredRefs.map { BlobKey(partition: $0.partition, sha256: $0.sha256, sizeBytes: $0.sizeBytes) })).sorted()

            var verifiedBlobCount = 0
            var missingBlobCount = 0
            var corruptBlobCount = 0
            var missingList: [JSONValue] = []

            for bk in uniqueBlobs {
                let relKey = try self.crypto.computeBlindedBlobRelKey(vaultId: vaultId, plainSha256: bk.sha256, rdk: keys.rdk32B)
                let expectedCipher = try expectedLpb2CiphertextSize(plainSize: bk.sizeBytes)
                guard let head = try await self.store.headObject(relKey: relKey) else {
                    missingBlobCount += 1
                    missingList.append(.object([
                        (key: "partition", value: .string(bk.partition.rawValue)),
                        (key: "reason", value: .string("missing")),
                        (key: "sha256", value: .string(bk.sha256)),
                    ]))
                    continue
                }
                if head.contentLength != expectedCipher {
                    corruptBlobCount += 1
                    missingList.append(.object([
                        (key: "partition", value: .string(bk.partition.rawValue)),
                        (key: "reason", value: .string("size_mismatch")),
                        (key: "sha256", value: .string(bk.sha256)),
                    ]))
                    continue
                }
                if mode == .patrol,
                   let cached = try self.backend.getUploadedBlob(
                       vaultId: vaultId,
                       bucketFingerprint: bucketFp,
                       partition: bk.partition,
                       plainSha256: bk.sha256
                   ),
                   cached.fullVerified,
                   cached.remoteEtag == head.etag
                {
                    verifiedBlobCount += 1
                    continue
                }
                let ok = await self.streamVerifyRemoteBlob(
                    vaultId: vaultId,
                    keys: keys,
                    partition: bk.partition,
                    plainSha256: bk.sha256,
                    plainSize: bk.sizeBytes,
                    relKey: relKey,
                    expectedEtag: head.etag,
                    expectedCipherSize: expectedCipher
                )
                if ok {
                    try self.backend.upsertUploadedBlob(
                        vaultId: vaultId,
                        bucketFingerprint: bucketFp,
                        partition: bk.partition,
                        plainSha256: bk.sha256,
                        blindedRelKey: relKey,
                        plainSize: bk.sizeBytes,
                        ciphertextSize: expectedCipher,
                        remoteEtag: head.etag,
                        fullVerified: true
                    )
                    verifiedBlobCount += 1
                } else {
                    corruptBlobCount += 1
                    missingList.append(.object([
                        (key: "partition", value: .string(bk.partition.rawValue)),
                        (key: "reason", value: .string("corrupt")),
                        (key: "sha256", value: .string(bk.sha256)),
                    ]))
                }
            }

            // 5. Post-verification remote drift re-check
            var remoteDrifted = false
            let postRoster = try await self.store.getObject(
                relKey: S3CryptoConstants.deviceRosterRelKey,
                ifNoneMatch: rosterEtag,
                ifMatch: nil,
                byteRange: nil,
                maxBytes: S3WalConstants.controlMaxGetBytes
            )
            if let pr = postRoster {
                if !pr.notModified {
                    do {
                        let postV = try S3TrustVerifier.verifyAuthenticatedRoster(
                            prevCheckpoint: nil,
                            targetRosterEnvelope: pr.body,
                            expectedVaultId: vaultId,
                            expectedAdminPubkeyBytes: keys.adminPubkey32B,
                            expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
                            expectedSchemaVersion: S3WalConstants.s3SchemaVersion,
                            expectedRegisteredTablesHash: try self.registeredTablesHash(),
                            rdk: keys.rdk32B,
                            crypto: self.crypto
                        )
                        if postV.rosterDigest != verifiedRoster.rosterDigest {
                            remoteDrifted = true
                        }
                    } catch {
                        remoteDrifted = true
                    }
                }
            } else {
                remoteDrifted = true
            }

            if !remoteDrifted {
                for entry in roster.devices where entry.status == .active {
                    let mkey = try deviceManifestRelKey(slotId: entry.slotId)
                    let beforeEtag = manifestEtagsBefore[entry.slotId] ?? nil
                    if let be = beforeEtag {
                        let recheck = try await self.store.getObject(
                            relKey: mkey,
                            ifNoneMatch: be,
                            ifMatch: nil,
                            byteRange: nil,
                            maxBytes: S3WalConstants.controlMaxGetBytes
                        )
                        if recheck == nil || recheck?.notModified != true {
                            remoteDrifted = true
                            break
                        }
                    } else if try await self.store.headObject(relKey: mkey) != nil {
                        remoteDrifted = true
                        break
                    }
                }
            }

            // 6. Final short write tx re-checking ALL local & runtime invariants
            let checkpointId = st.localLastCommitId ?? "roster-gen-\(roster.rosterGeneration)"
            let commitDigest = st.localLastCommitDigest ?? verifiedRoster.rosterDigest
            let runningNow = self.reconciler.countRunningSessions()
            let (record, newStatus) = try self.backend.finalizeBackupVerificationAtomic(
                vaultId: vaultId,
                bucketFingerprint: bucketFp,
                mode: mode,
                startSeq: startSeq,
                rosterGeneration: roster.rosterGeneration,
                rosterDigest: verifiedRoster.rosterDigest,
                activePrimarySlotId: roster.activePrimarySlotId,
                checkpointKind: proofRef == nil ? "commit" : "snapshot",
                checkpointId: proofRef?.snapshotId ?? checkpointId,
                commitDigest: proofRef?.metaDigest ?? commitDigest,
                slotCheckpointsJson: slotCheckpointsJson,
                recoveryProofKind: proofRef == nil ? .genesisChain : .snapshotBaseline,
                snapshotBaselineRefJson: try proofRef?.toCanonicalString(),
                historySegmentsVerified: historySegmentsVerified,
                historyChainComplete: historyOk,
                frozenRequiredBlobsDigest: frozenBlobsDigest,
                requiredBlobCount: uniqueBlobs.count,
                verifiedBlobCount: verifiedBlobCount,
                missingBlobCount: missingBlobCount,
                corruptBlobCount: corruptBlobCount,
                missingBlobsJson: try CanonicalJSON.encodeValue(.array(missingList)),
                unconsumedRemoteCommits: unconsumedRemote,
                remoteDriftedDuringVerify: remoteDrifted,
                sideEffectsReport: sideEffects,
                runningSessionsCount: runningNow,
                failureReason: failureReason
            )
            return S3BackupVerificationReport(
                verification: record,
                backupStatus: newStatus,
                sideEffects: sideEffects
            )
        }
    }

    private func verifyFullSlotHistoryFromGenesis(
        state: S3SyncStateRecord,
        keys: S3KeyMaterial,
        verifiedRoster: VerifiedRoster,
        entry: RosterDeviceEntry,
        headCommitId: String,
        headCommitDigest: String,
        headThroughSeq: Int64,
        stop: SnapshotCoveredCheckpoint? = nil
    ) async throws -> (Bool, Int) {
        let vaultId = try requireVaultId(state)
        var curId: String? = headCommitId
        var curDigest: String? = headCommitDigest
        var curThrough = headThroughSeq
        var count = 0

        while let cid = curId {
            if let stop, curThrough <= stop.throughSeq {
                return (curThrough == stop.throughSeq && cid == stop.commitId && curDigest == stop.commitDigest, count)
            }
            let relKey = try deviceSegmentRelKey(slotId: entry.slotId, commitId: cid)
            guard let got = try await store.getObject(
                relKey: relKey,
                ifNoneMatch: nil,
                ifMatch: nil,
                byteRange: nil,
                maxBytes: S3WalConstants.segmentMaxGetBytes
            ) else { return (false, count) }

            do {
                let (_, plain) = try crypto.openLpe2(
                    envelopeBytes: got.body,
                    vaultId: vaultId,
                    relKey: relKey,
                    expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
                    expectedSignerSlotIdHex: entry.slotId,
                    signerPubkey32B: entry.cert.devicePubkeyBytes,
                    rdk: keys.rdk32B
                )
                let seg = try DeviceSegmentPayload.fromBytes(plain)
                let actualDig = crypto.sha256Hex(try seg.toCanonicalBytes())
                guard seg.commitId == cid && actualDig == curDigest && seg.throughSeq == curThrough else {
                    return (false, count)
                }
                try validateSegmentContent(vaultId: vaultId, entry: entry, verifiedRoster: verifiedRoster, seg: seg)
                count += 1
                curId = seg.prevCommitId
                curDigest = seg.prevCommitDigest
                curThrough = seg.fromSeqExclusive
            } catch {
                return (false, count)
            }
        }
        return (curId == nil && curDigest == nil && curThrough == 0 && (stop?.throughSeq ?? 0) == 0, count)
    }

    private func streamVerifyRemoteBlob(
        vaultId: String,
        keys: S3KeyMaterial,
        partition: BlobPartition,
        plainSha256: String,
        plainSize: Int64,
        relKey: String,
        expectedEtag: String,
        expectedCipherSize: Int64
    ) async -> Bool {
        let tmpId = UUIDv7Generator.shared.next()
        let cipherRel = "bverify-\(tmpId).lpb.tmp"
        let plainRel = "bverify-\(tmpId).plain.tmp"
        defer {
            staging.deletePartialFile(relPath: cipherRel)
            staging.deletePartialFile(relPath: plainRel)
        }
        do {
            let sink = try staging.openPartialWriter(relPath: cipherRel)
            let got = try await store.getObjectStream(
                relKey: relKey,
                sink: sink,
                ifMatch: expectedEtag,
                maxBytes: expectedCipherSize
            )
            try sink.synchronizeAndClose()
            guard let head = got, head.contentLength == expectedCipherSize else { return false }
            let rdr = try staging.openPartialReader(relPath: cipherRel)
            defer { rdr.close() }
            if partition == .sessionSnapshot {
                let pw = try staging.openPartialWriter(relPath: plainRel)
                _ = try crypto.decryptLpb2Stream(
                    reader: rdr,
                    writer: pw,
                    vaultId: vaultId,
                    relKey: relKey,
                    expectedPlainSha256: plainSha256,
                    expectedPlainSize: plainSize,
                    expectedPartition: partition.rawValue,
                    rdk: keys.rdk32B
                )
                try pw.synchronizeAndClose()
                try partitionBlobs.validateSessionSnapshotPartial(stagedURL: try staging.resolvePartialURL(relPath: plainRel))
            } else {
                _ = try crypto.decryptLpb2Stream(
                    reader: rdr,
                    writer: CountingNullWriter(),
                    vaultId: vaultId,
                    relKey: relKey,
                    expectedPlainSha256: plainSha256,
                    expectedPlainSize: plainSize,
                    expectedPartition: partition.rawValue,
                    rdk: keys.rdk32B
                )
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - Explicit Manual Halt Recovery

    public func resetHaltedStateForRejoin() async throws {
        try await coordinator.withS3Lease(ownerId: "s3-reset:\(backend.instanceId)") { _ in
            let walDirs = try self.backend.resetHaltedStateForRejoin()
            for relDir in walDirs {
                self.staging.removeWalDir(relDir: relDir)
            }
            try await self.coordinator.setS3Enabled(false)
        }
    }
}

extension ObjectSyncEngine {
    private func readControl(_ key: String, limit: Int64 = S3WalConstants.controlMaxGetBytes) async throws -> Data {
        guard let got = try await store.getObject(relKey: key, ifNoneMatch: nil, ifMatch: nil, byteRange: nil, maxBytes: limit)
        else { throw SyncCoreError.dataIntegrity(code: "MISSING_REMOTE_OBJECT", detail: key) }
        return got.body
    }

    private func snapshotHeader(_ verified: VerifiedRoster, keys: S3KeyMaterial,
                                expected: SnapshotAuthorizedRef? = nil) async throws -> VerifiedSnapshotHeader? {
        let roster = verified.roster
        let term = expected?.primaryTerm ?? roster.primaryTerm
        let limit = S3CryptoConstants.snapshotMetaMaxEnvelopeBytes
        var latest: Data?
        let id: String
        if let expected {
            id = expected.snapshotId
        } else {
            let key = try snapshotLatestRelKey(term: term)
            guard let obj = try await store.getObject(relKey: key, ifNoneMatch: nil, ifMatch: nil, byteRange: nil, maxBytes: limit) else {
                let refs = roster.devices.flatMap { [$0.finalSnapshotRef, $0.finalHead?.recoveryBaselineRef].compactMap { $0 } }
                guard let ref = refs.max(by: { $0.primaryTerm < $1.primaryTerm }) else { return nil }
                return try await snapshotHeader(verified, keys: keys, expected: ref)
            }
            guard let primary = roster.deviceBySlot(roster.activePrimarySlotId) else {
                throw SyncCoreError.dataIntegrity(code: "UNKNOWN_SLOT", detail: "No primary")
            }
            latest = obj.body
            let (_, plain) = try crypto.openLpe2(envelopeBytes: obj.body, vaultId: roster.vaultId, relKey: key,
                expectedSignerKind: S3CryptoConstants.lpe2SignerDevice, expectedSignerSlotIdHex: primary.slotId,
                signerPubkey32B: primary.cert.devicePubkeyBytes, rdk: keys.rdk32B)
            id = try SnapshotLatestPointer.fromBytes(plain).snapshotId
        }
        let envelope = try await readControl(snapshotMetaRelKey(term: term, snapshotId: id), limit: limit)
        let header = try S3TrustVerifier.verifySnapshotHeader(verifiedRoster: verified, term: term, metaEnvelope: envelope,
            latestEnvelope: latest, expectedSnapshotRef: expected, allowHistoricalTerm: true, rdk: keys.rdk32B, crypto: crypto)
        let meta = header.meta
        guard meta.rosterGeneration <= roster.rosterGeneration else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_ROSTER_MISMATCH", detail: "Snapshot claims a future roster")
        }
        var historical = verified
        var atCapture = verified.roster
        if meta.rosterGeneration < roster.rosterGeneration {
            for gen in meta.rosterGeneration..<roster.rosterGeneration {
                let key = try rosterArchiveRelKey(generation: gen)
                let bytes = try await readControl(key)
                let item = try S3TrustVerifier.verifyAuthenticatedRoster(prevCheckpoint: nil, targetRosterEnvelope: bytes,
                    expectedVaultId: roster.vaultId, expectedAdminPubkeyBytes: keys.adminPubkey32B,
                    expectedProtocolVersion: roster.protocolVersion, expectedSchemaVersion: roster.schemaVersion,
                    expectedRegisteredTablesHash: roster.registeredTablesHash, rdk: keys.rdk32B, crypto: crypto, targetRelKey: key)
                guard item.roster.rosterGeneration == gen,
                      gen == meta.rosterGeneration ? item.rosterDigest == meta.rosterDigest : item.roster.prevRosterDigest == historical.rosterDigest
                else { throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_ROSTER_MISMATCH", detail: "Broken snapshot roster ancestry") }
                if gen == meta.rosterGeneration { atCapture = item.roster }
                historical = item
            }
            guard roster.prevRosterDigest == historical.rosterDigest else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_ROSTER_MISMATCH", detail: "Snapshot roster fork")
            }
        } else if meta.rosterDigest != verified.rosterDigest {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_ROSTER_MISMATCH", detail: "Snapshot roster fork")
        }
        guard atCapture.primaryTerm == term, atCapture.activePrimarySlotId == header.signerSlotId,
              Set(meta.coveredCheckpoints.map(\.slotId)) == Set(atCapture.devices.map(\.slotId)),
              meta.coveredCheckpoints.count == atCapture.devices.count else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_ROSTER_MISMATCH", detail: "Incomplete checkpoint coverage")
        }
        for cp in meta.coveredCheckpoints {
            guard let captured = atCapture.deviceBySlot(cp.slotId), captured.instanceId == cp.instanceId, captured.role == cp.role,
                  let device = roster.deviceBySlot(cp.slotId), device.instanceId == cp.instanceId, device.role == cp.role else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_SLOT_MISMATCH", detail: "Snapshot covers an unknown device")
            }
            if captured.status != .active {
                let frozen = try frozenCoverage(captured)
                guard cp.headKind == frozen.headKind, cp.commitId == frozen.commitId, cp.commitDigest == frozen.commitDigest,
                      cp.throughSeq == frozen.throughSeq, cp.manifestDigest == frozen.manifestDigest,
                      cp.manifestGeneration == frozen.manifestGeneration else {
                    throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_SLOT_MISMATCH", detail: "Snapshot altered frozen slot")
                }
            } else if cp.headKind == .finalCheckpoint {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_SLOT_MISMATCH", detail: "Active slot frozen at capture")
            }
            if device.status != .active {
                let target = try frozenCoverage(device)
                _ = try S3TrustVerifier.verifyCheckpointDominanceStep(old: cp, new: target, rosterEntry: device)
            } else if cp.headKind == .finalCheckpoint {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_SLOT_MISMATCH", detail: "Active slot has a frozen checkpoint")
            }
        }
        return header
    }

    private func frozenCoverage(_ entry: RosterDeviceEntry) throws -> SnapshotCoveredCheckpoint {
        let fc = entry.effectiveFinalCheckpoint
        return try SnapshotCoveredCheckpoint(slotId: entry.slotId, instanceId: entry.instanceId, role: entry.role,
            headKind: fc == nil ? .none : .finalCheckpoint, manifestGeneration: entry.finalHead?.lastManifestGeneration ?? 0,
            manifestDigest: entry.finalHead?.lastManifestDigest, throughSeq: fc?.throughSeq ?? 0,
            commitId: fc?.lastCommitId, commitDigest: fc?.lastCommitDigest, deviceName: entry.finalHead?.deviceName,
            proofKind: entry.finalHead?.proofKind)
    }

    private func verifiedPart(_ bytes: Data, index: Int64, header: VerifiedSnapshotHeader,
                              roster: VerifiedRoster, keys: S3KeyMaterial) throws -> SnapshotPartPayload {
        let plain = try S3TrustVerifier.verifySnapshotPart(header: header, verifiedRoster: roster, partIndex: index,
            partEnvelope: bytes, rdk: keys.rdk32B, crypto: crypto)
        return try SnapshotPartPayload.fromBytes(plain)
    }

    private func stageSnapshot(_ header: VerifiedSnapshotHeader, roster: VerifiedRoster,
                               keys: S3KeyMaterial) async throws -> any S3SnapshotRestoreVerifierSessionProtocol {
        let session = try backend.beginSnapshotRestoreVerification(vaultId: keys.vaultId, snapshotId: header.snapshotId)
        do {
            for i in 0..<header.meta.partCount {
                try Task.checkCancellation()
                let part = header.meta.parts[Int(i)]
                let bytes = try await readControl(part.relKey, limit: S3CryptoConstants.snapshotPartMaxEnvelopeBytes)
                let decoded = try verifiedPart(bytes, index: i, header: header, roster: roster, keys: keys)
                try session.recordVerifiedPart(partIndex: i, payload: decoded)
                _ = try session.stagePartCiphertext(partIndex: i, envelopeBytes: bytes)
            }
            try session.finalizeAndVerifyMeta(header.meta, registeredTables: backend.registeredTables)
            return session
        } catch {
            session.closeAndCleanup()
            throw error
        }
    }

    public func restoreFromSnapshot(allowNonEmptyCatchup: Bool = false, downloadBlobs: Bool = true) async throws -> S3SnapshotRestoreReport {
        try await coordinator.withS3Lease(ownerId: "s3-restore:\(backend.instanceId)") { _ in
            try await self.restoreLeased(allowNonEmptyCatchup: allowNonEmptyCatchup, downloadBlobs: downloadBlobs)
        }
    }

    private func restoreLeased(allowNonEmptyCatchup: Bool, downloadBlobs: Bool) async throws -> S3SnapshotRestoreReport {
        let st = try requireState()
        let vault = try requireVaultId(st)
        let fp = try requireBucketFp(st)
        let keys = try loadKeysVerified(st)
        let (verified, _) = try await refreshAndAuthorizeLocalSlot(action: .pull, state: st, keys: keys)
        let rs = try backend.getRestoreState()
        let nonEmpty = try backend.currentSyncSeq() > 0
        let blind: (String) throws -> String = { try self.crypto.computeBlindedBlobRelKey(vaultId: vault, plainSha256: $0, rdk: keys.rdk32B) }
        var applied: SnapshotAuthorizedRef?
        var count = 0
        if rs?.phase == .snapshotAppliedCatchingUp {
            if let term = rs?.snapshotTerm, let id = rs?.snapshotId, let digest = rs?.snapshotMetaDigest {
                applied = try SnapshotAuthorizedRef(primaryTerm: term, snapshotId: id, metaDigest: digest)
            }
        } else {
            guard !nonEmpty || allowNonEmptyCatchup || rs?.phase == .awaitingSnapshot else {
                throw SyncCoreError.conflict(code: "NON_EMPTY_RESTORE_NOT_ALLOWED", detail: "Non-empty database")
            }
            if rs?.phase != .awaitingSnapshot {
                _ = try backend.setRestoreStateAtomic(phase: .awaitingSnapshot, vaultId: vault, bucketFingerprint: fp, snapshotRef: nil)
            }
            let header = try await snapshotHeader(verified, keys: keys)
            if let last = try backend.getSnapshotState(vaultId: vault), let oldTerm = last.lastRestoredTerm {
                var candidate = header
                var visited = Set<String>()
                while let item = candidate, item.metaDigest != last.lastRestoredMetaDigest {
                    guard visited.insert(item.metaDigest).inserted, let previous = item.meta.prevSnapshotRef,
                          previous.primaryTerm >= oldTerm else {
                        throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_ROLLBACK", detail: "Previous snapshot not anchored")
                    }
                    if previous.primaryTerm == oldTerm, previous.snapshotId == last.lastRestoredSnapshotId,
                       previous.metaDigest == last.lastRestoredMetaDigest { break }
                    candidate = try await snapshotHeader(verified, keys: keys, expected: previous)
                }
                guard candidate != nil else {
                    throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_ROLLBACK", detail: "Snapshot disappeared")
                }
            }
            // Existing rows and local anchors must be proved by incremental replay. Never replace them with a later snapshot.
            if let header, !nonEmpty {
                let session = try await stageSnapshot(header, roster: verified, keys: keys)
                defer { session.closeAndCleanup() }
                let result = try backend.applyStagedSnapshotAtomic(vaultId: vault, bucketFingerprint: fp,
                    signerSlotId: header.signerSlotId, signerInstanceId: header.signerInstanceId, meta: header.meta,
                    metaDigest: header.metaDigest, localSlotId: st.localSlotId, decryptPartFn: { i in
                        try self.verifiedPart(session.readStagedPartCiphertext(partIndex: i), index: i, header: header, roster: verified, keys: keys)
                    }, blindedKeyFn: blind, restoreMode: true, advanceRestoreState: true)
                count = result.mutated
                applied = try SnapshotAuthorizedRef(primaryTerm: header.term, snapshotId: header.snapshotId, metaDigest: header.metaDigest)
                for cp in header.meta.coveredCheckpoints where cp.instanceId != backend.instanceId {
                    if let name = cp.deviceName {
                        try deviceProfile.recordS3DeviceName(vaultId: vault, instanceId: cp.instanceId, deviceName: name, role: cp.role)
                    }
                }
                _ = try backend.drainDeferredRows(dependsOnFilter: result.changedKeysByTable)
                _ = try reconciler.runPostSyncHooks(changedKeysByTable: result.changedKeysByTable)
            } else {
                _ = try backend.setRestoreStateAtomic(phase: .snapshotAppliedCatchingUp, vaultId: vault, bucketFingerprint: fp, snapshotRef: nil)
            }
        }
        let pull = try await pullRemoteChangesLeased(restoreMode: !allowNonEmptyCatchup, downloadBlobs: false)
        try backend.reconcileDownloadTasksWithActiveRefs(vaultId: vault, bucketFingerprint: fp, blindedKeyFn: blind)
        let downloads = downloadBlobs ? try await processDownloadTasks(state: st, keys: keys) : (0, 0, 0)
        let effects = reconciler.reconcileOnline()
        let (latest, _) = try await syncLatestRoster(st, keys: keys)
        var caught = latest.roster.rosterGeneration == pull.rosterGeneration
        for entry in latest.roster.devices where entry.slotId != st.localSlotId {
            let cursor = try backend.getDeviceCursor(vaultId: vault, slotId: entry.slotId)
            if entry.status == .active {
                let head = try await store.headObject(relKey: deviceManifestRelKey(slotId: entry.slotId))
                if head?.etag != cursor?.observedManifestEtag { caught = false }
            } else if (entry.effectiveFinalCheckpoint?.throughSeq ?? 0) != (cursor?.appliedThroughSeq ?? 0) { caught = false }
            if cursor?.observedThroughSeq != cursor?.appliedThroughSeq || cursor?.observedCommitDigest != cursor?.appliedCommitDigest { caught = false }
        }
        let completion = try backend.evaluateRestoreCompletionAtomic(vaultId: vault, bucketFingerprint: fp,
            allSlotsCaughtUp: caught, sideEffectsCompleted: effects.status == .completed && effects.remainingCount == 0,
            runningSessionsCount: reconciler.countRunningSessions(), downloadBlobsEnabled: downloadBlobs)
        return S3SnapshotRestoreReport(snapshotRef: applied, rowsApplied: count + pull.rowsMutated, deltaSegmentsApplied: pull.segmentsApplied,
            blobsDownloaded: downloads.0, blobsInstalled: downloads.1, blobsDeferred: downloads.2,
            restoreCompleted: completion.completed, incompleteReason: completion.reason)
    }
}

extension ObjectSyncEngine {
    public func prepareMobileRetirement() async throws -> DeviceRetirementTicket {
        try await coordinator.withS3Lease(ownerId: "s3-retire:\(backend.instanceId)") { _ in
            let initial = try self.requireState()
            guard initial.localRole == .mobileClient else {
                throw SyncCoreError.conflict(code: "MOBILE_REQUIRED", detail: "Mobile retirement only")
            }
            try self.ensurePublishAllowed()
            let keys = try self.loadKeysVerified(initial)
            let slot = try self.requireSlotId(initial)
            guard let seed = keys.deviceSeed32B else { throw S3KeyStoreUnavailableError(detail: "No device key") }
            _ = try self.backend.setHandoverFreezeState(.preparingRetirement, ticketJson: nil)
            do {
                let effects = self.reconciler.reconcileOnline()
                guard effects.status == .completed, effects.remainingCount == 0, self.reconciler.countRunningSessions() == 0 else {
                    throw SyncCoreError.conflict(code: "RETIREMENT_SIDE_EFFECTS_PENDING", detail: "Finish active sessions first")
                }
                _ = try await self.pullRemoteChangesLeased(restoreMode: false, downloadBlobs: true)
                _ = try await self.publishLocalChangesLeased(permit: .retirement)
                let st = try self.requireState()
                let (vr, wal) = try await self.refreshAndAuthorizeLocalSlot(action: .publish, state: st, keys: keys)
                guard wal == nil, try self.backend.countUnresolvedDeferred() == 0 else {
                    throw SyncCoreError.conflict(code: "RETIREMENT_PENDING", detail: "Unconfirmed local changes")
                }
                var digest: String?
                if st.localManifestGeneration > 0 {
                    let key = try deviceManifestRelKey(slotId: slot)
                    let bytes = try await self.readControl(key)
                    guard self.crypto.sha256Hex(bytes) == st.localManifestBytesSha256 else {
                        throw SyncCoreError.dataIntegrity(code: "REMOTE_MANIFEST_FORK", detail: "Manifest changed during retirement")
                    }
                    let auth = try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(envelopeBytes: bytes, relKey: key,
                        objectKind: .deviceManifest, verifiedRoster: vr, rdk: keys.rdk32B, crypto: self.crypto)
                    digest = self.crypto.sha256Hex(try DeviceManifestPayload.fromBytes(auth.plaintext).toCanonicalBytes())
                }
                let fc = try CommitCheckpoint(throughSeq: st.localLastPushedSeq, lastCommitId: st.localLastCommitId, lastCommitDigest: st.localLastCommitDigest)
                let ticket = try S3TrustVerifier.issueRetirementTicket(vaultId: keys.vaultId, slotId: slot,
                    instanceId: self.backend.instanceId, role: .mobileClient, primaryTerm: vr.roster.primaryTerm,
                    rosterGeneration: vr.roster.rosterGeneration, rosterDigest: vr.rosterDigest,
                    manifestGeneration: st.localManifestGeneration, manifestDigest: digest, finalCheckpoint: fc,
                    finalSnapshotRef: nil, deviceName: self.deviceProfile.getLocalDeviceName(), deviceSeed32B: seed, crypto: self.crypto)
                _ = try self.backend.setHandoverFreezeState(.frozenForRetirement,
                    ticketJson: String(decoding: ticket.toCanonicalBytes(), as: UTF8.self))
                return ticket
            } catch {
                if try self.requireState().handoverFreezeState == .preparingRetirement {
                    _ = try self.backend.setHandoverFreezeState(.none, ticketJson: nil)
                }
                throw error
            }
        }
    }

    public func cancelRetirementFreeze(rk16B: Data, passphrase: String? = nil) async throws {
        try await coordinator.withS3Lease(ownerId: "s3-cancel:\(backend.instanceId)") { _ in
            let st = try self.requireState()
            guard st.handoverFreezeState == .frozenForRetirement, let raw = st.handoverFreezeTicketJson else {
                throw SyncCoreError.conflict(code: "NOT_FROZEN", detail: "No retirement ticket")
            }
            let ticket = try DeviceRetirementTicket.fromBytes(Data(raw.utf8))
            let keys = try self.loadKeysVerified(st)
            let slot = try self.requireSlotId(st)
            guard ticket.slotId == slot, ticket.instanceId == self.backend.instanceId, ticket.vaultId == keys.vaultId,
                  ticket.role == st.localRole else { throw SyncCoreError.storage(detail: "Invalid stored retirement ticket") }
            for _ in 0..<3 {
                let (vr, etag) = try await self.syncLatestRoster(st, keys: keys)
                let roster = vr.roster
                guard self.isEntryActiveAuthorizedLocal(state: st, keys: keys, verifiedRoster: vr).0,
                      st.localRole == .mobileClient || ticket.primaryTerm == roster.primaryTerm else {
                    try self.backend.setRemoteHalt(reason: "LOCAL_SLOT_REVOKED_OR_RETIRED", haltWalId: nil)
                    throw SyncCoreError.conflict(code: "LOCAL_SLOT_REVOKED_OR_RETIRED", detail: "Cannot unfreeze inactive slot")
                }
                if roster.rosterGeneration > ticket.rosterGeneration {
                    _ = try self.backend.setHandoverFreezeState(.none, ticketJson: nil)
                    return
                }
                try S3TrustVerifier.verifyRetirementTicket(ticket, verifiedRoster: vr, expectedSlotId: slot,
                                                         expectedRole: st.localRole, crypto: self.crypto)
                guard let etag, !etag.isEmpty else { throw SyncCoreError.storage(detail: "Missing roster ETag") }
                let bytes = try await self.readControl(S3WalConstants.vaultHeaderRelKey)
                var unlocked = try self.crypto.unwrapVaultKeys(header: VaultHeader.fromBytes(bytes), rk16B: rk16B, passphrase: passphrase)
                defer { unlocked.wipeAdminSeed() }
                guard unlocked.vaultId == keys.vaultId, unlocked.rdk == keys.rdk32B,
                      unlocked.vaultAdminPubkey == keys.adminPubkey32B else { throw S3KeyStoreUnavailableError(detail: "Wrong vault") }
                let next = try DeviceRoster(format: roster.format, vaultId: roster.vaultId, protocolVersion: roster.protocolVersion,
                    schemaVersion: roster.schemaVersion, registeredTablesHash: roster.registeredTablesHash,
                    rosterGeneration: roster.rosterGeneration + 1, prevRosterDigest: vr.rosterDigest, primaryTerm: roster.primaryTerm,
                    activePrimarySlotId: roster.activePrimarySlotId, devices: roster.devices)
                do {
                    let result = try await S3TrustVerifier.publishRosterUpdateSafely(store: self.store, currentVerified: vr,
                        currentHeadEtag: etag, nextRoster: next, adminSeed32B: unlocked.vaultAdminSeed,
                        expectedAdminPubkeyBytes: keys.adminPubkey32B, rdk: keys.rdk32B, crypto: self.crypto)
                    try self.backend.saveRosterCheckpoint(vaultId: keys.vaultId, bucketFingerprint: self.requireBucketFp(st),
                        checkpoint: result.verified.checkpoint, rosterEtag: result.etag)
                    _ = try self.backend.setHandoverFreezeState(.none, ticketJson: nil)
                    return
                } catch where Self.isPreconditionOrConflict(error) { continue }
            }
            throw SyncCoreError.conflict(code: "ROSTER_CAS_CONFLICT", detail: "Retirement is still frozen")
        }
    }

    public func completeRetirementFreezeIfRetired() async throws -> Bool {
        try await coordinator.withS3Lease(ownerId: "s3-retire-check:\(backend.instanceId)") { _ in
            let st = try self.requireState()
            guard st.handoverFreezeState == .frozenForRetirement else { return false }
            let keys = try self.loadKeysVerified(st)
            let (vr, _) = try await self.syncLatestRoster(st, keys: keys)
            if self.isEntryActiveAuthorizedLocal(state: st, keys: keys, verifiedRoster: vr).0 { return false }
            try self.backend.setRemoteHalt(reason: "LOCAL_SLOT_REVOKED_OR_RETIRED", haltWalId: nil)
            return true
        }
    }
}

extension ObjectSyncEngine {
    public func rejoinAfterHistoricalDivergence(preMergeReceipt: PreMergeSafetyBackupReceipt) async throws -> S3DivergenceRejoinReport {
        try await coordinator.withS3Lease(ownerId: "s3-rebuild:\(backend.instanceId)") { _ in
            let original = try self.requireState()
            let keys = try self.loadKeysVerified(original)
            guard let executor = self.isolatedRebuildExecutor, self.reconciler.countRunningSessions() == 0 else {
                throw SyncCoreError.conflict(code: "REBUILD_NOT_READY", detail: "Rebuild unavailable or sessions active")
            }
            let report = try await self.backend.runIsolatedDivergenceRebuild(preMergeReceipt: preMergeReceipt,
                rebuildExecutor: executor, replacementSlotId: nil, replacementDeviceSeed32B: nil, replacementDevicePubkey32B: nil
            ) { cp, slot, id in
                let (vr, _) = try await self.syncLatestRoster(original, keys: keys)
                guard vr.checkpoint == cp, let entry = vr.roster.deviceBySlot(slot), entry.instanceId == id,
                      entry.role == original.localRole, entry.cert.devicePubkeyBytes == keys.devicePubkey32B else {
                    throw SyncCoreError.dataIntegrity(code: "REBUILD_IDENTITY_CHANGED", detail: "Roster or local slot changed")
                }
                guard entry.status == .active else { return (false, 0, nil, nil, 0, nil, nil, nil) }
                let wal = try self.backend.getActiveWal(vaultId: keys.vaultId, slotId: slot)
                let key = try deviceManifestRelKey(slotId: slot)
                guard let object = try await self.store.getObject(relKey: key, ifNoneMatch: nil, ifMatch: nil, byteRange: nil,
                                                                  maxBytes: S3WalConstants.controlMaxGetBytes) else {
                    guard original.localManifestGeneration == 0, wal == nil else {
                        throw SyncCoreError.dataIntegrity(code: "REMOTE_MANIFEST_DISAPPEARED", detail: "Missing own manifest")
                    }
                    return (true, 0, nil, nil, 0, nil, nil, nil)
                }
                let auth = try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(envelopeBytes: object.body, relKey: key,
                    objectKind: .deviceManifest, verifiedRoster: vr, rdk: keys.rdk32B, crypto: self.crypto)
                let mp = try DeviceManifestPayload.fromBytes(auth.plaintext)
                try self.validateManifestBindings(vaultId: keys.vaultId, entry: entry, verifiedRoster: vr, manifest: mp)
                let digest = self.crypto.sha256Hex(object.body)
                let committed = digest == original.localManifestBytesSha256 && mp.manifestGeneration == original.localManifestGeneration &&
                    mp.throughSeq == original.localLastPushedSeq && mp.lastCommitDigest == original.localLastCommitDigest &&
                    mp.lastCommitId == original.localLastCommitId
                let confirmedWal = digest == wal?.frozenManifestBytesSha256 && mp.manifestGeneration == wal?.targetManifestGeneration &&
                    mp.throughSeq == wal?.throughSeqInclusive && mp.lastCommitId == wal?.targetCommitId && mp.lastCommitDigest == wal?.targetCommitDigest
                guard object.etag != nil, committed || confirmedWal else {
                    throw SyncCoreError.dataIntegrity(code: "REMOTE_ROLLBACK_OR_CLONE_DETECTED", detail: "Unrecognized own manifest")
                }
                return (true, mp.manifestGeneration, object.etag, digest, mp.throughSeq, mp.lastCommitId, mp.lastCommitDigest, mp.deviceName)
            }
            self.coordinator.setS3EnabledImmediate(report.restoredOwnSlot)
            return report
        }
    }
}
