import Foundation
import LifePrismShared

public struct VerifiedDeviceCert: Sendable, Equatable {
    public let cert: DeviceCert
}

public struct VerifiedRoster: Sendable, Equatable {
    public let roster: DeviceRoster
    public let rosterDigest: String
    public let checkpoint: RosterCheckpoint
    public let unchanged: Bool

    public init(
        roster: DeviceRoster,
        rosterDigest: String,
        checkpoint: RosterCheckpoint,
        unchanged: Bool
    ) {
        self.roster = roster
        self.rosterDigest = rosterDigest
        self.checkpoint = checkpoint
        self.unchanged = unchanged
    }
}

public struct AuthorizedEnvelopePayload: Sendable, Equatable {
    public let objectKind: S3ObjectKind
    public let relKey: String
    public let plaintext: Data
    public let signerSlotId: String
    public let signerInstanceId: String
    public let trustedRole: SyncRole
    public let primaryTerm: Int64
    public let envelopeSha256: String
}

public struct AuthorizedHistoricalCommit: Sendable, Equatable {
    public let relKey: String
    public let commitId: String
    public let commitDigest: String
    public let fromSeqExclusive: Int64
    public let throughSeq: Int64
    public let prevCommitId: String?
    public let prevCommitDigest: String?
    public let signerSlotId: String
    public let signerInstanceId: String
    public let trustedRole: SyncRole
    public let payload: [String: StrictJSONValue]
    public let plaintext: Data
}

public struct VerifiedSnapshotHeader: Sendable, Equatable {
    public let term: Int64
    public let snapshotId: String
    public let signerSlotId: String
    public let signerInstanceId: String
    public let latest: SnapshotLatestPointer?
    public let meta: SnapshotMeta
    public let metaDigest: String
}

public struct VerifiedSnapshot: Sendable, Equatable {
    public let term: Int64
    public let snapshotId: String
    public let signerSlotId: String
    public let signerInstanceId: String
    public let latest: SnapshotLatestPointer?
    public let meta: SnapshotMeta
    public let metaDigest: String
    public let partsPlaintext: [Data]
}

public struct CheckpointDominanceOutcome: Sendable, Equatable {
    public let needsAncestryProof: Bool
    public let ancestryStopCheckpoint: CommitCheckpoint?

    public init(needsAncestryProof: Bool, ancestryStopCheckpoint: CommitCheckpoint? = nil) {
        self.needsAncestryProof = needsAncestryProof
        self.ancestryStopCheckpoint = ancestryStopCheckpoint
    }
}

// MARK: - Issuance Helpers (pure domain + injected SyncCryptoPort)

public enum S3TrustVerifier {
    public static func issueDeviceCert(
        vaultId: String,
        slotId: String,
        instanceId: String,
        devicePubkeyB64: String,
        role: SyncRole,
        issuedTerm: Int64,
        adminSeed32B: Data,
        crypto: SyncCryptoPort
    ) throws -> DeviceCert {
        let dummySig = Data(repeating: 0, count: 64).base64EncodedString()
        let draft = try DeviceCert(
            certVersion: S3CryptoConstants.certVersion,
            vaultId: vaultId,
            slotId: slotId,
            instanceId: instanceId,
            devicePubkeyB64: devicePubkeyB64,
            role: role,
            issuedTerm: issuedTerm,
            signatureB64: dummySig
        )
        let sig = try crypto.ed25519Sign(seed32B: adminSeed32B, message: try draft.signingMessage())
        return try DeviceCert(
            certVersion: draft.certVersion,
            vaultId: draft.vaultId,
            slotId: draft.slotId,
            instanceId: draft.instanceId,
            devicePubkeyB64: draft.devicePubkeyB64,
            role: draft.role,
            issuedTerm: draft.issuedTerm,
            signatureB64: sig.base64EncodedString()
        )
    }

    public static func issueHandoverAuth(
        vaultId: String,
        fromSlotId: String,
        toSlotId: String,
        fromTerm: Int64,
        toTerm: Int64,
        prevRosterDigest: String,
        oldPrimaryStatus: RosterDeviceStatus,
        oldPrimaryFinalCheckpoint: CommitCheckpoint?,
        oldPrimaryFinalSnapshotDigest: String?,
        adminSeed32B: Data,
        crypto: SyncCryptoPort
    ) throws -> HandoverAuth {
        let dummySig = Data(repeating: 0, count: 64).base64EncodedString()
        let draft = try HandoverAuth(
            vaultId: vaultId,
            fromSlotId: fromSlotId,
            toSlotId: toSlotId,
            fromTerm: fromTerm,
            toTerm: toTerm,
            prevRosterDigest: prevRosterDigest,
            oldPrimaryStatus: oldPrimaryStatus,
            oldPrimaryFinalCheckpoint: oldPrimaryFinalCheckpoint,
            oldPrimaryFinalSnapshotDigest: oldPrimaryFinalSnapshotDigest,
            signatureB64: dummySig
        )
        let sig = try crypto.ed25519Sign(seed32B: adminSeed32B, message: try draft.signingMessage())
        return try HandoverAuth(
            vaultId: draft.vaultId,
            fromSlotId: draft.fromSlotId,
            toSlotId: draft.toSlotId,
            fromTerm: draft.fromTerm,
            toTerm: draft.toTerm,
            prevRosterDigest: draft.prevRosterDigest,
            oldPrimaryStatus: draft.oldPrimaryStatus,
            oldPrimaryFinalCheckpoint: draft.oldPrimaryFinalCheckpoint,
            oldPrimaryFinalSnapshotDigest: draft.oldPrimaryFinalSnapshotDigest,
            signatureB64: sig.base64EncodedString()
        )
    }

    public static func issueHandoverAuthV2(
        vaultId: String,
        fromSlotId: String,
        toSlotId: String,
        fromTerm: Int64,
        toTerm: Int64,
        prevRosterDigest: String,
        oldPrimaryStatus: RosterDeviceStatus,
        oldPrimaryFinalHead: FrozenSlotHead?,
        oldPrimaryFinalSnapshotRef: SnapshotAuthorizedRef?,
        adminSeed32B: Data,
        crypto: SyncCryptoPort
    ) throws -> HandoverAuth {
        let dummySig = Data(repeating: 0, count: 64).base64EncodedString()
        let draft = try HandoverAuth(
            authVersion: 2,
            vaultId: vaultId,
            fromSlotId: fromSlotId,
            toSlotId: toSlotId,
            fromTerm: fromTerm,
            toTerm: toTerm,
            prevRosterDigest: prevRosterDigest,
            oldPrimaryStatus: oldPrimaryStatus,
            oldPrimaryFinalCheckpoint: oldPrimaryFinalHead?.checkpoint,
            oldPrimaryFinalSnapshotDigest: nil,
            oldPrimaryFinalHead: oldPrimaryFinalHead,
            oldPrimaryFinalSnapshotRef: oldPrimaryFinalSnapshotRef,
            signatureB64: dummySig
        )
        let sig = try crypto.ed25519Sign(seed32B: adminSeed32B, message: try draft.signingMessage())
        return try HandoverAuth(
            authVersion: 2,
            vaultId: draft.vaultId,
            fromSlotId: draft.fromSlotId,
            toSlotId: draft.toSlotId,
            fromTerm: draft.fromTerm,
            toTerm: draft.toTerm,
            prevRosterDigest: draft.prevRosterDigest,
            oldPrimaryStatus: draft.oldPrimaryStatus,
            oldPrimaryFinalCheckpoint: draft.oldPrimaryFinalCheckpoint,
            oldPrimaryFinalSnapshotDigest: nil,
            oldPrimaryFinalHead: draft.oldPrimaryFinalHead,
            oldPrimaryFinalSnapshotRef: draft.oldPrimaryFinalSnapshotRef,
            signatureB64: sig.base64EncodedString()
        )
    }

    public static func issueRetirementTicket(
        vaultId: String,
        slotId: String,
        instanceId: String,
        role: SyncRole,
        primaryTerm: Int64,
        rosterGeneration: Int64,
        rosterDigest: String,
        manifestGeneration: Int64,
        manifestDigest: String?,
        finalCheckpoint: CommitCheckpoint,
        finalSnapshotRef: SnapshotAuthorizedRef?,
        deviceName: String,
        deviceSeed32B: Data,
        crypto: SyncCryptoPort
    ) throws -> DeviceRetirementTicket {
        let dummySig = Data(repeating: 0, count: 64).base64EncodedString()
        let draft = try DeviceRetirementTicket(
            vaultId: vaultId,
            slotId: slotId,
            instanceId: instanceId,
            role: role,
            primaryTerm: primaryTerm,
            rosterGeneration: rosterGeneration,
            rosterDigest: rosterDigest,
            manifestGeneration: manifestGeneration,
            manifestDigest: manifestDigest,
            finalCheckpoint: finalCheckpoint,
            finalSnapshotRef: finalSnapshotRef,
            deviceName: deviceName,
            signatureB64: dummySig
        )
        let sig = try crypto.ed25519Sign(seed32B: deviceSeed32B, message: try draft.signingMessage())
        return try DeviceRetirementTicket(
            vaultId: draft.vaultId,
            slotId: draft.slotId,
            instanceId: draft.instanceId,
            role: draft.role,
            primaryTerm: draft.primaryTerm,
            rosterGeneration: draft.rosterGeneration,
            rosterDigest: draft.rosterDigest,
            manifestGeneration: draft.manifestGeneration,
            manifestDigest: draft.manifestDigest,
            finalCheckpoint: draft.finalCheckpoint,
            finalSnapshotRef: draft.finalSnapshotRef,
            deviceName: draft.deviceName,
            signatureB64: sig.base64EncodedString()
        )
    }

    public static func verifyRetirementTicket(
        _ ticket: DeviceRetirementTicket,
        verifiedRoster: VerifiedRoster,
        expectedSlotId: String,
        expectedRole: SyncRole,
        crypto: SyncCryptoPort
    ) throws {
        let roster = verifiedRoster.roster
        guard ticket.vaultId == roster.vaultId,
              ticket.slotId == expectedSlotId,
              ticket.role == expectedRole,
              ticket.primaryTerm == roster.primaryTerm,
              ticket.rosterGeneration == roster.rosterGeneration,
              ticket.rosterDigest == verifiedRoster.rosterDigest
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "Retirement ticket roster/slot binding mismatch")
        }
        guard let entry = roster.deviceBySlot(expectedSlotId),
              entry.status == .active,
              entry.role == expectedRole,
              entry.instanceId == ticket.instanceId
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "Retirement ticket slot is not active or mismatched")
        }
        if expectedRole == .windowsPrimary {
            guard roster.activePrimarySlotId == expectedSlotId else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_RETIRE_TICKET", detail: "Ticket slot is not active windows_primary")
            }
        }
        guard crypto.ed25519Verify(
            pubkey32B: entry.cert.devicePubkeyBytes,
            message: try ticket.signingMessage(),
            signature64B: ticket.signatureBytes
        ) else {
            throw SyncCoreError.dataIntegrity(code: "RETIRE_TICKET_SIG_INVALID", detail: "Retirement ticket signature invalid")
        }
    }

    // MARK: - Unified Verification Entry Points

    @discardableResult
    public static func verifyDeviceCert(
        _ cert: DeviceCert,
        expectedVaultId: String,
        expectedAdminPubkeyBytes: Data,
        crypto: SyncCryptoPort
    ) throws -> VerifiedDeviceCert {
        guard cert.vaultId == expectedVaultId else {
            throw SyncCoreError.dataIntegrity(code: "CERT_VAULT_MISMATCH", detail: "DeviceCert vault_id mismatch")
        }
        guard crypto.ed25519Verify(
            pubkey32B: expectedAdminPubkeyBytes,
            message: try cert.signingMessage(),
            signature64B: cert.signatureBytes
        ) else {
            throw SyncCoreError.dataIntegrity(code: "CERT_SIGNATURE_INVALID", detail: "DeviceCert signature invalid")
        }
        return VerifiedDeviceCert(cert: cert)
    }

    private static func openAndValidateSingleRoster(
        _ envelopeBytes: Data,
        relKey: String,
        expectedVaultId: String,
        expectedAdminPubkeyBytes: Data,
        expectedProtocolVersion: Int64,
        expectedSchemaVersion: Int64,
        expectedRegisteredTablesHash: String,
        rdk: Data,
        crypto: SyncCryptoPort
    ) throws -> (DeviceRoster, String) {
        let (_, plaintext) = try crypto.openLpe2(
            envelopeBytes: envelopeBytes,
            vaultId: expectedVaultId,
            relKey: relKey,
            expectedSignerKind: S3CryptoConstants.lpe2SignerAdmin,
            expectedSignerSlotIdHex: S3CryptoConstants.lpe2AdminSlotHex,
            signerPubkey32B: expectedAdminPubkeyBytes,
            rdk: rdk
        )
        let roster = try DeviceRoster.fromBytes(plaintext)
        if relKey != S3CryptoConstants.deviceRosterRelKey {
            let expectedArchiveKey = try rosterArchiveRelKey(generation: roster.rosterGeneration)
            guard relKey == expectedArchiveKey else {
                throw SyncCoreError.dataIntegrity(
                    code: "ROSTER_ARCHIVE_MISMATCH",
                    detail: "Archive path '\(relKey)' mismatches payload generation \(roster.rosterGeneration)"
                )
            }
        }
        guard roster.vaultId == expectedVaultId else {
            throw SyncCoreError.dataIntegrity(code: "ROSTER_VAULT_MISMATCH", detail: "Roster vault_id mismatch")
        }
        guard roster.protocolVersion == expectedProtocolVersion,
              roster.schemaVersion == expectedSchemaVersion
        else {
            throw SyncCoreError.dataIntegrity(code: "ROSTER_VERSION_MISMATCH", detail: "Roster version mismatch")
        }
        guard roster.registeredTablesHash == expectedRegisteredTablesHash else {
            throw SyncCoreError.dataIntegrity(code: "ROSTER_TABLES_MISMATCH", detail: "Roster registered_tables_hash mismatch")
        }
        for entry in roster.devices {
            try verifyDeviceCert(
                entry.cert,
                expectedVaultId: expectedVaultId,
                expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
                crypto: crypto
            )
        }
        if let ho = roster.handoverAuth {
            guard ho.vaultId == expectedVaultId else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_HANDOVER", detail: "HandoverAuth vault_id mismatch")
            }
            guard crypto.ed25519Verify(
                pubkey32B: expectedAdminPubkeyBytes,
                message: try ho.signingMessage(),
                signature64B: ho.signatureBytes
            ) else {
                throw SyncCoreError.dataIntegrity(code: "HANDOVER_SIGNATURE_INVALID", detail: "HandoverAuth signature invalid")
            }
        }
        let digest = crypto.sha256Hex(try roster.toCanonicalBytes())
        return (roster, digest)
    }

    private static func verifyRosterStep(
        prevRoster: DeviceRoster,
        prevDigest: String,
        nextRoster: DeviceRoster,
        expectedAdminPubkeyBytes: Data,
        crypto: SyncCryptoPort
    ) throws {
        guard nextRoster.rosterGeneration == prevRoster.rosterGeneration + 1 else {
            throw SyncCoreError.dataIntegrity(code: "ROSTER_CHAIN_BROKEN", detail: "Non-contiguous roster generation")
        }
        guard nextRoster.prevRosterDigest == prevDigest else {
            throw SyncCoreError.dataIntegrity(code: "ROSTER_CHAIN_BROKEN", detail: "Roster prev_roster_digest mismatch")
        }
        if prevRoster.isV3 && !nextRoster.isV3 {
            throw SyncCoreError.dataIntegrity(code: "ROSTER_DOWNGRADE_FORBIDDEN", detail: "Roster downgrade v3 -> v2 is forbidden")
        }
        let isUpgradeV2ToV3 = !prevRoster.isV3 && nextRoster.isV3

        var nextBySlot: [String: RosterDeviceEntry] = [:]
        for d in nextRoster.devices { nextBySlot[d.slotId] = d }

        for oldEntry in prevRoster.devices {
            guard let newEntry = nextBySlot[oldEntry.slotId] else {
                throw SyncCoreError.dataIntegrity(code: "ROSTER_SLOT_MUTATION_FORBIDDEN", detail: "Existing slot cannot be deleted")
            }
            guard newEntry.instanceId == oldEntry.instanceId,
                  newEntry.role == oldEntry.role,
                  newEntry.devicePubkeyB64 == oldEntry.devicePubkeyB64,
                  newEntry.cert == oldEntry.cert
            else {
                throw SyncCoreError.dataIntegrity(code: "ROSTER_SLOT_MUTATION_FORBIDDEN", detail: "Existing slot identity/cert mutated")
            }
            if oldEntry.status == .retired || oldEntry.status == .revoked {
                guard newEntry.status == oldEntry.status else {
                    let code = oldEntry.status == .retired ? "ROSTER_RETIRED_SLOT_MUTATED" : "ROSTER_REVOKED_SLOT_MUTATED"
                    throw SyncCoreError.dataIntegrity(code: code, detail: "Terminal slot status cannot change")
                }
                if isUpgradeV2ToV3 {
                    // Legal v2 -> v3 upgrade of an already-terminal v2 slot using proof_kind='legacy_v2' & legacy_v2_final_snapshot_digest!
                    if let oldCp = oldEntry.finalCheckpoint {
                        guard let newFh = newEntry.finalHead,
                              newFh.proofKind == .legacyV2,
                              newFh.checkpoint == oldCp,
                              newFh.lastManifestGeneration == 0,
                              newFh.lastManifestDigest == nil,
                              newFh.deviceName == nil,
                              newFh.recoveryBaselineRef == nil
                        else {
                            throw SyncCoreError.dataIntegrity(code: "ROSTER_LEGACY_UPGRADE_MISMATCH", detail: "v2->v3 upgrade of terminal slot must bind exact legacy_v2 checkpoint")
                        }
                    } else {
                        guard newEntry.finalHead == nil else {
                            throw SyncCoreError.dataIntegrity(code: "ROSTER_LEGACY_UPGRADE_MISMATCH", detail: "v2->v3 upgrade cannot fabricate final_head for nil checkpoint")
                        }
                    }
                    guard newEntry.finalSnapshotRef == nil,
                          newEntry.legacyV2FinalSnapshotDigest == oldEntry.finalSnapshotDigest
                    else {
                        throw SyncCoreError.dataIntegrity(code: "ROSTER_LEGACY_UPGRADE_MISMATCH", detail: "v2->v3 upgrade must preserve legacy_v2_final_snapshot_digest verbatim")
                    }
                } else if prevRoster.isV3 {
                    guard newEntry.finalHead == oldEntry.finalHead,
                          newEntry.finalSnapshotRef == oldEntry.finalSnapshotRef,
                          newEntry.legacyV2FinalSnapshotDigest == oldEntry.legacyV2FinalSnapshotDigest
                    else {
                        let code = oldEntry.status == .retired ? "ROSTER_RETIRED_SLOT_MUTATED" : "ROSTER_REVOKED_SLOT_MUTATED"
                        throw SyncCoreError.dataIntegrity(code: code, detail: "Terminal v3 slot fields are permanently frozen")
                    }
                } else {
                    guard newEntry.finalCheckpoint == oldEntry.finalCheckpoint,
                          newEntry.finalSnapshotDigest == oldEntry.finalSnapshotDigest
                    else {
                        let code = oldEntry.status == .retired ? "ROSTER_RETIRED_SLOT_MUTATED" : "ROSTER_REVOKED_SLOT_MUTATED"
                        throw SyncCoreError.dataIntegrity(code: code, detail: "Terminal v2 slot fields are permanently frozen")
                    }
                }
            } else if nextRoster.isV3 && newEntry.status != .active {
                // Any slot transitioning out of active into v3 MUST NOT use legacy_v2 or legacy_v2_final_snapshot_digest!
                if let fh = newEntry.finalHead, fh.proofKind == .legacyV2 {
                    throw SyncCoreError.dataIntegrity(code: "ROSTER_LEGACY_PROOF_FORBIDDEN", detail: "Newly retired/revoked v3 slot must not use proof_kind='legacy_v2'")
                }
                guard newEntry.legacyV2FinalSnapshotDigest == nil else {
                    throw SyncCoreError.dataIntegrity(code: "ROSTER_LEGACY_PROOF_FORBIDDEN", detail: "Newly retired/revoked v3 slot must not carry legacy_v2_final_snapshot_digest")
                }
                if let fh = newEntry.finalHead, let rref = fh.recoveryBaselineRef {
                    guard rref.primaryTerm <= nextRoster.primaryTerm else {
                        throw SyncCoreError.dataIntegrity(code: "INVALID_FROZEN_HEAD", detail: "recovery_baseline_ref.primary_term exceeds roster primary_term")
                    }
                }
            }
        }

        // Any newly added slot in nextRoster must be active and never carry legacy_v2 fields.
        let prevSlots = Set(prevRoster.devices.map(\.slotId))
        for d in nextRoster.devices where !prevSlots.contains(d.slotId) {
            guard d.status == .active else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER", detail: "Newly added slot must start active")
            }
        }

        if nextRoster.activePrimarySlotId == prevRoster.activePrimarySlotId {
            guard nextRoster.primaryTerm == prevRoster.primaryTerm else {
                throw SyncCoreError.dataIntegrity(code: "PRIMARY_TERM_MISMATCH", detail: "primary_term changed without handover")
            }
            guard nextRoster.handoverAuth == nil else {
                throw SyncCoreError.dataIntegrity(code: "UNEXPECTED_HANDOVER_AUTH", detail: "Unexpected handover_auth without primary change")
            }
        } else {
            guard nextRoster.primaryTerm == prevRoster.primaryTerm + 1 else {
                throw SyncCoreError.dataIntegrity(code: "PRIMARY_TERM_INVALID_HANDOVER", detail: "Handover requires strict primary_term + 1")
            }
            guard let ho = nextRoster.handoverAuth else {
                throw SyncCoreError.dataIntegrity(code: "HANDOVER_AUTH_REQUIRED", detail: "Primary handover requires admin-signed handover_auth")
            }
            guard crypto.ed25519Verify(
                pubkey32B: expectedAdminPubkeyBytes,
                message: try ho.signingMessage(),
                signature64B: ho.signatureBytes
            ) else {
                throw SyncCoreError.dataIntegrity(code: "HANDOVER_SIGNATURE_INVALID", detail: "HandoverAuth signature invalid")
            }
            guard ho.vaultId == nextRoster.vaultId,
                  ho.fromSlotId == prevRoster.activePrimarySlotId,
                  ho.toSlotId == nextRoster.activePrimarySlotId,
                  ho.fromTerm == prevRoster.primaryTerm,
                  ho.toTerm == nextRoster.primaryTerm,
                  ho.prevRosterDigest == prevDigest
            else {
                throw SyncCoreError.dataIntegrity(code: "HANDOVER_AUTH_MISMATCH", detail: "handover_auth fields mismatch transition")
            }
            guard let oldPrimary = nextBySlot[prevRoster.activePrimarySlotId],
                  oldPrimary.status == ho.oldPrimaryStatus
            else {
                throw SyncCoreError.dataIntegrity(code: "HANDOVER_OLD_PRIMARY_MISMATCH", detail: "Old primary status mismatches handover_auth")
            }
            if nextRoster.isV3 {
                guard ho.authVersion == 2,
                      oldPrimary.finalHead == ho.oldPrimaryFinalHead,
                      oldPrimary.finalSnapshotRef == ho.oldPrimaryFinalSnapshotRef
                else {
                    throw SyncCoreError.dataIntegrity(code: "HANDOVER_OLD_PRIMARY_MISMATCH", detail: "Old primary v3 freeze fields mismatch handover_auth v2")
                }
            } else {
                guard ho.authVersion == 1,
                      oldPrimary.finalCheckpoint == ho.oldPrimaryFinalCheckpoint,
                      oldPrimary.finalSnapshotDigest == ho.oldPrimaryFinalSnapshotDigest
                else {
                    throw SyncCoreError.dataIntegrity(code: "HANDOVER_OLD_PRIMARY_MISMATCH", detail: "Old primary v2 freeze fields mismatch handover_auth v1")
                }
            }
            guard let newPrimary = nextBySlot[nextRoster.activePrimarySlotId],
                  newPrimary.status == .active,
                  newPrimary.role == .windowsPrimary,
                  newPrimary.cert.issuedTerm == nextRoster.primaryTerm
            else {
                throw SyncCoreError.dataIntegrity(code: "HANDOVER_NEW_PRIMARY_INVALID", detail: "New primary slot invalid")
            }
        }
    }

    public static func verifyAuthenticatedRoster(
        prevCheckpoint: RosterCheckpoint?,
        targetRosterEnvelope: Data,
        expectedVaultId: String,
        expectedAdminPubkeyBytes: Data,
        expectedProtocolVersion: Int64,
        expectedSchemaVersion: Int64,
        expectedRegisteredTablesHash: String,
        rdk: Data,
        crypto: SyncCryptoPort,
        targetRelKey: String = S3CryptoConstants.deviceRosterRelKey,
        intermediateEnvelopes: [(String, Data)] = []
    ) throws -> VerifiedRoster {
        let (targetRoster, targetDigest) = try openAndValidateSingleRoster(
            targetRosterEnvelope,
            relKey: targetRelKey,
            expectedVaultId: expectedVaultId,
            expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
            expectedProtocolVersion: expectedProtocolVersion,
            expectedSchemaVersion: expectedSchemaVersion,
            expectedRegisteredTablesHash: expectedRegisteredTablesHash,
            rdk: rdk,
            crypto: crypto
        )

        guard let prev = prevCheckpoint else {
            if !intermediateEnvelopes.isEmpty {
                var cur: (DeviceRoster, String)?
                for (offset, item) in intermediateEnvelopes.enumerated() {
                    let expectedKey = try rosterArchiveRelKey(generation: Int64(offset + 1))
                    guard item.0 == expectedKey else {
                        throw SyncCoreError.dataIntegrity(code: "ROSTER_CHAIN_BROKEN", detail: "Archive sequence mismatch")
                    }
                    let step = try openAndValidateSingleRoster(
                        item.1,
                        relKey: item.0,
                        expectedVaultId: expectedVaultId,
                        expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
                        expectedProtocolVersion: expectedProtocolVersion,
                        expectedSchemaVersion: expectedSchemaVersion,
                        expectedRegisteredTablesHash: expectedRegisteredTablesHash,
                        rdk: rdk,
                        crypto: crypto
                    )
                    if let c = cur {
                        try verifyRosterStep(
                            prevRoster: c.0,
                            prevDigest: c.1,
                            nextRoster: step.0,
                            expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
                            crypto: crypto
                        )
                    }
                    cur = step
                }
                if let c = cur {
                    try verifyRosterStep(
                        prevRoster: c.0,
                        prevDigest: c.1,
                        nextRoster: targetRoster,
                        expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
                        crypto: crypto
                    )
                }
            }
            let cp = try RosterCheckpoint(
                vaultId: targetRoster.vaultId,
                rosterGeneration: targetRoster.rosterGeneration,
                rosterDigest: targetDigest,
                primaryTerm: targetRoster.primaryTerm,
                activePrimarySlotId: targetRoster.activePrimarySlotId,
                verifiedRoster: targetRoster
            )
            return VerifiedRoster(roster: targetRoster, rosterDigest: targetDigest, checkpoint: cp, unchanged: false)
        }

        guard prev.vaultId == expectedVaultId else {
            throw SyncCoreError.dataIntegrity(code: "ROSTER_VAULT_MISMATCH", detail: "Local checkpoint vault_id mismatch")
        }
        let recomputedPrev = crypto.sha256Hex(try prev.verifiedRoster.toCanonicalBytes())
        guard recomputedPrev == prev.rosterDigest else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_ROSTER_CHECKPOINT", detail: "Local RosterCheckpoint digest mismatch")
        }
        if targetRoster.rosterGeneration < prev.rosterGeneration {
            throw SyncCoreError.dataIntegrity(code: "ROSTER_ROLLBACK_DETECTED", detail: "Remote roster generation rolled back")
        }
        if targetRoster.rosterGeneration == prev.rosterGeneration {
            if targetDigest == prev.rosterDigest {
                return VerifiedRoster(
                    roster: prev.verifiedRoster,
                    rosterDigest: prev.rosterDigest,
                    checkpoint: prev,
                    unchanged: true
                )
            }
            throw SyncCoreError.dataIntegrity(code: "ROSTER_FORK_DETECTED", detail: "Same roster generation with different digest")
        }

        let needed = Int(targetRoster.rosterGeneration - prev.rosterGeneration - 1)
        guard intermediateEnvelopes.count == needed else {
            throw SyncCoreError.dataIntegrity(code: "ROSTER_CHAIN_BROKEN", detail: "Missing intermediate archive rosters")
        }
        var curRoster = prev.verifiedRoster
        var curDigest = prev.rosterDigest
        for (idx, item) in intermediateEnvelopes.enumerated() {
            let expectedGen = prev.rosterGeneration + Int64(idx + 1)
            let expectedKey = try rosterArchiveRelKey(generation: expectedGen)
            guard item.0 == expectedKey else {
                throw SyncCoreError.dataIntegrity(code: "ROSTER_CHAIN_BROKEN", detail: "Expected archive \(expectedKey)")
            }
            let (stepRoster, stepDigest) = try openAndValidateSingleRoster(
                item.1,
                relKey: item.0,
                expectedVaultId: expectedVaultId,
                expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
                expectedProtocolVersion: expectedProtocolVersion,
                expectedSchemaVersion: expectedSchemaVersion,
                expectedRegisteredTablesHash: expectedRegisteredTablesHash,
                rdk: rdk,
                crypto: crypto
            )
            try verifyRosterStep(
                prevRoster: curRoster,
                prevDigest: curDigest,
                nextRoster: stepRoster,
                expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
                crypto: crypto
            )
            curRoster = stepRoster
            curDigest = stepDigest
        }
        try verifyRosterStep(
            prevRoster: curRoster,
            prevDigest: curDigest,
            nextRoster: targetRoster,
            expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
            crypto: crypto
        )
        let newCp = try RosterCheckpoint(
            vaultId: targetRoster.vaultId,
            rosterGeneration: targetRoster.rosterGeneration,
            rosterDigest: targetDigest,
            primaryTerm: targetRoster.primaryTerm,
            activePrimarySlotId: targetRoster.activePrimarySlotId,
            verifiedRoster: targetRoster
        )
        return VerifiedRoster(roster: targetRoster, rosterDigest: targetDigest, checkpoint: newCp, unchanged: false)
    }

    public static func publishRosterUpdateSafely(
        store: any AppendOnlyObjectStorePort,
        currentVerified: VerifiedRoster,
        currentHeadEtag: String,
        nextRoster: DeviceRoster,
        adminSeed32B: Data,
        expectedAdminPubkeyBytes: Data,
        rdk: Data,
        crypto: SyncCryptoPort
    ) async throws -> (etag: String, verified: VerifiedRoster) {
        try verifyRosterStep(
            prevRoster: currentVerified.roster,
            prevDigest: currentVerified.rosterDigest,
            nextRoster: nextRoster,
            expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
            crypto: crypto
        )
        // Step 1: Archive already-committed generation g first!
        let archiveKey = try rosterArchiveRelKey(generation: currentVerified.roster.rosterGeneration)
        let archiveEnv = try crypto.sealLpe2(
            plaintext: try currentVerified.roster.toCanonicalBytes(),
            vaultId: currentVerified.roster.vaultId,
            relKey: archiveKey,
            signerKind: S3CryptoConstants.lpe2SignerAdmin,
            signerSlotIdHex: S3CryptoConstants.lpe2AdminSlotHex,
            signingSeed32B: adminSeed32B,
            rdk: rdk,
            compress: true
        )
        do {
            _ = try await store.putObject(
                relKey: archiveKey,
                body: archiveEnv,
                ifNoneMatch: "*",
                ifMatch: nil,
                contentType: "application/octet-stream"
            )
        } catch let err as SyncCoreError where err.code == "S3_PRECONDITION_FAILED" {
            guard let existing = try await store.getObject(
                relKey: archiveKey,
                ifNoneMatch: nil,
                ifMatch: nil,
                byteRange: nil
            ) else {
                throw SyncCoreError.dataIntegrity(code: "ROSTER_ARCHIVE_CONFLICT", detail: "Archive vanished after 412")
            }
            let (exRoster, exDigest) = try openAndValidateSingleRoster(
                existing.body,
                relKey: archiveKey,
                expectedVaultId: currentVerified.roster.vaultId,
                expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
                expectedProtocolVersion: currentVerified.roster.protocolVersion,
                expectedSchemaVersion: currentVerified.roster.schemaVersion,
                expectedRegisteredTablesHash: currentVerified.roster.registeredTablesHash,
                rdk: rdk,
                crypto: crypto
            )
            guard exRoster.rosterGeneration == currentVerified.roster.rosterGeneration,
                  exDigest == currentVerified.rosterDigest
            else {
                throw SyncCoreError.dataIntegrity(code: "ROSTER_ARCHIVE_CONFLICT", detail: "Existing archive digest mismatch")
            }
        }
        // Step 2: Conditionally advance head pointer with If-Match.
        let nextEnv = try crypto.sealLpe2(
            plaintext: try nextRoster.toCanonicalBytes(),
            vaultId: nextRoster.vaultId,
            relKey: S3CryptoConstants.deviceRosterRelKey,
            signerKind: S3CryptoConstants.lpe2SignerAdmin,
            signerSlotIdHex: S3CryptoConstants.lpe2AdminSlotHex,
            signingSeed32B: adminSeed32B,
            rdk: rdk,
            compress: true
        )
        let putRes = try await store.putObject(
            relKey: S3CryptoConstants.deviceRosterRelKey,
            body: nextEnv,
            ifNoneMatch: nil,
            ifMatch: currentHeadEtag,
            contentType: "application/octet-stream"
        )
        let verified = try verifyAuthenticatedRoster(
            prevCheckpoint: currentVerified.checkpoint,
            targetRosterEnvelope: nextEnv,
            expectedVaultId: nextRoster.vaultId,
            expectedAdminPubkeyBytes: expectedAdminPubkeyBytes,
            expectedProtocolVersion: nextRoster.protocolVersion,
            expectedSchemaVersion: nextRoster.schemaVersion,
            expectedRegisteredTablesHash: nextRoster.registeredTablesHash,
            rdk: rdk,
            crypto: crypto
        )
        return (putRes.etag, verified)
    }

    public static func verifyAndAuthorizeActiveEnvelope(
        envelopeBytes: Data,
        relKey: String,
        objectKind: S3ObjectKind,
        verifiedRoster: VerifiedRoster,
        rdk: Data,
        crypto: SyncCryptoPort,
        expectedLatest: SnapshotLatestPointer? = nil,
        expectedPartRef: SnapshotPartRef? = nil
    ) throws -> AuthorizedEnvelopePayload {
        let roster = verifiedRoster.roster
        let parts = relKey.split(separator: "/").map(String.init)
        let entry: RosterDeviceEntry
        var expectedTerm = roster.primaryTerm

        switch objectKind {
        case .deviceRoster, .rosterArchive:
            throw SyncCoreError.dataIntegrity(code: "WRONG_VERIFICATION_ENTRY", detail: "Use verifyAuthenticatedRoster")
        case .deviceManifest:
            guard parts.count == 3, parts[0] == "devices", parts[2] == "manifest.lpe" else {
                throw SyncCoreError.validation(code: "INVALID_REL_KEY", detail: "Invalid manifest key")
            }
            let slotId = try requireHex32(parts[1], field: "slot_id")
            guard let found = roster.deviceBySlot(slotId), found.status == .active else {
                throw SyncCoreError.dataIntegrity(code: "SIGNER_NOT_ACTIVE", detail: "Slot is not active")
            }
            if found.role == .windowsPrimary && found.slotId != roster.activePrimarySlotId {
                throw SyncCoreError.dataIntegrity(code: "SIGNER_NOT_ACTIVE_PRIMARY", detail: "Not active primary")
            }
            entry = found
        case .deviceSegment:
            guard parts.count == 4, parts[0] == "devices", parts[2] == "segments", parts[3].hasSuffix(".lpe") else {
                throw SyncCoreError.validation(code: "INVALID_REL_KEY", detail: "Invalid segment key")
            }
            let slotId = try requireHex32(parts[1], field: "slot_id")
            guard let found = roster.deviceBySlot(slotId), found.status == .active else {
                throw SyncCoreError.dataIntegrity(code: "SIGNER_NOT_ACTIVE", detail: "Retired/revoked segments must use verifyHistoricalCommitChain")
            }
            if found.role == .windowsPrimary && found.slotId != roster.activePrimarySlotId {
                throw SyncCoreError.dataIntegrity(code: "SIGNER_NOT_ACTIVE_PRIMARY", detail: "Not active primary")
            }
            entry = found
        case .snapshotLatest:
            guard parts.count == 4, parts[0] == "snapshots", parts[1] == "terms", parts[3] == "latest.lpe",
                  let term = Int64(parts[2]), term == roster.primaryTerm
            else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_TERM_MISMATCH", detail: "Invalid active snapshot latest key/term")
            }
            guard let found = roster.deviceBySlot(roster.activePrimarySlotId),
                  found.status == .active, found.role == .windowsPrimary
            else {
                throw SyncCoreError.dataIntegrity(code: "SIGNER_UNAUTHORIZED", detail: "No active primary")
            }
            entry = found
            expectedTerm = term
        case .snapshotMeta:
            guard parts.count == 5, parts[0] == "snapshots", parts[1] == "terms", parts[4] == "meta.lpe",
                  let term = Int64(parts[2]), term == roster.primaryTerm
            else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_TERM_MISMATCH", detail: "Invalid active snapshot meta key/term")
            }
            guard let latest = expectedLatest, latest.primaryTerm == term, latest.snapshotId == parts[3] else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_LATEST_REQUIRED", detail: "Authenticated expectedLatest required")
            }
            guard let found = roster.deviceBySlot(roster.activePrimarySlotId),
                  found.status == .active, found.role == .windowsPrimary
            else {
                throw SyncCoreError.dataIntegrity(code: "SIGNER_UNAUTHORIZED", detail: "No active primary")
            }
            entry = found
            expectedTerm = term
        case .snapshotPart:
            guard parts.count == 6, parts[0] == "snapshots", parts[1] == "terms", parts[4] == "parts", parts[5].hasSuffix(".lpe"),
                  let term = Int64(parts[2]), term == roster.primaryTerm
            else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_TERM_MISMATCH", detail: "Invalid active snapshot part key/term")
            }
            guard let partRef = expectedPartRef else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_META_REQUIRED", detail: "Authenticated SnapshotPartRef required")
            }
            guard partRef.relKey == relKey,
                  Int64(envelopeBytes.count) == partRef.ciphertextSize,
                  crypto.sha256Hex(envelopeBytes) == partRef.ciphertextSha256
            else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_PART_MISMATCH", detail: "Snapshot part ciphertext mismatch")
            }
            guard let found = roster.deviceBySlot(roster.activePrimarySlotId),
                  found.status == .active, found.role == .windowsPrimary
            else {
                throw SyncCoreError.dataIntegrity(code: "SIGNER_UNAUTHORIZED", detail: "No active primary")
            }
            entry = found
            expectedTerm = term
        }

        let (_, plaintext) = try crypto.openLpe2(
            envelopeBytes: envelopeBytes,
            vaultId: roster.vaultId,
            relKey: relKey,
            expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
            expectedSignerSlotIdHex: entry.slotId,
            signerPubkey32B: entry.cert.devicePubkeyBytes,
            rdk: rdk
        )

        if objectKind == .snapshotMeta, let latest = expectedLatest {
            let meta = try SnapshotMeta.fromBytes(plaintext)
            let actualDigest = crypto.sha256Hex(try meta.toCanonicalBytes())
            guard actualDigest == latest.metaDigest,
                  meta.vaultId == roster.vaultId,
                  meta.protocolVersion == roster.protocolVersion,
                  meta.schemaVersion == roster.schemaVersion,
                  meta.registeredTablesHash == roster.registeredTablesHash
            else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_META_MISMATCH", detail: "SnapshotMeta mismatch")
            }
        } else if objectKind == .snapshotPart, let partRef = expectedPartRef {
            guard Int64(plaintext.count) == partRef.plainSize,
                  crypto.sha256Hex(plaintext) == partRef.plainSha256
            else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_PART_MISMATCH", detail: "Snapshot part plaintext mismatch")
            }
        } else if (objectKind == .deviceManifest || objectKind == .deviceSegment) && entry.role == .windowsPrimary {
            let obj = try parseStrictControlJSON(plaintext)
            if let ptVal = obj["primary_term"] {
                guard case .int(let pt) = ptVal, pt == roster.primaryTerm else {
                    throw SyncCoreError.dataIntegrity(code: "PRIMARY_TERM_MISMATCH", detail: "Primary payload term mismatch")
                }
            }
        }

        return AuthorizedEnvelopePayload(
            objectKind: objectKind,
            relKey: relKey,
            plaintext: plaintext,
            signerSlotId: entry.slotId,
            signerInstanceId: entry.instanceId,
            trustedRole: entry.role,
            primaryTerm: expectedTerm,
            envelopeSha256: crypto.sha256Hex(envelopeBytes)
        )
    }

    public static func verifyHistoricalCommitChain(
        verifiedRoster: VerifiedRoster,
        slotId: String,
        commitEnvelopesNewestToOldest: [(String, Data)],
        stopAtCheckpoint: CommitCheckpoint? = nil,
        rdk: Data,
        crypto: SyncCryptoPort
    ) throws -> [AuthorizedHistoricalCommit] {
        let checkedSlot = try requireHex32(slotId, field: "slot_id")
        let roster = verifiedRoster.roster
        guard let entry = roster.deviceBySlot(checkedSlot) else {
            throw SyncCoreError.dataIntegrity(code: "UNKNOWN_SLOT", detail: "Unknown slot \(checkedSlot)")
        }
        guard entry.status == .retired || entry.status == .revoked else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_HISTORICAL_SLOT", detail: "Slot is not retired/revoked")
        }
        guard let finalCp = entry.effectiveFinalCheckpoint else {
            throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Missing frozen final_checkpoint")
        }
        if finalCp.isGenesis {
            guard commitEnvelopesNewestToOldest.isEmpty else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Unexpected commits for genesis final_checkpoint")
            }
            return []
        }

        var expectedId: String? = finalCp.lastCommitId
        var expectedDigest: String? = finalCp.lastCommitDigest
        var expectedThroughSeq: Int64 = finalCp.throughSeq

        if let stop = stopAtCheckpoint,
           stop.throughSeq == expectedThroughSeq,
           stop.lastCommitId == expectedId,
           stop.lastCommitDigest == expectedDigest
        {
            guard commitEnvelopesNewestToOldest.isEmpty else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Unexpected commits after stop checkpoint")
            }
            return []
        }

        var verifiedNewestToOldest: [AuthorizedHistoricalCommit] = []
        for (relKey, envBytes) in commitEnvelopesNewestToOldest {
            guard let expId = expectedId, let expDigest = expectedDigest else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Extra commits after genesis")
            }
            let expectedRelKey = "devices/\(checkedSlot)/segments/\(expId).lpe"
            guard relKey == expectedRelKey else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Segment rel_key mismatch")
            }
            let (_, plaintext) = try crypto.openLpe2(
                envelopeBytes: envBytes,
                vaultId: roster.vaultId,
                relKey: relKey,
                expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
                expectedSignerSlotIdHex: entry.slotId,
                signerPubkey32B: entry.cert.devicePubkeyBytes,
                rdk: rdk
            )
            let payload = try parseStrictControlJSON(plaintext)
            let canonicalBytes = Data(try CanonicalJSON.encodeValue(StrictJSONValue.object(payload).toJSONValue()).utf8)
            let actualDigest = crypto.sha256Hex(canonicalBytes)
            guard actualDigest == expDigest else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Commit digest mismatch")
            }
            guard case .string(let vid) = payload["vault_id"], vid == roster.vaultId,
                  case .string(let sid) = payload["slot_id"], sid == entry.slotId,
                  case .int(let pv) = payload["protocol_version"], pv == roster.protocolVersion,
                  case .int(let sv) = payload["schema_version"], sv == roster.schemaVersion,
                  case .string(let rth) = payload["registered_tables_hash"], rth == roster.registeredTablesHash,
                  case .string(let cid) = payload["commit_id"], cid == expId
            else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Commit binding mismatch")
            }
            if entry.role == .windowsPrimary {
                guard case .int(let pt) = payload["primary_term"], pt == entry.cert.issuedTerm else {
                    throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Historical primary term mismatch")
                }
            }
            guard case .int(let fromSeq) = payload["from_seq_exclusive"],
                  case .int(let throughSeq) = payload["through_seq"],
                  throughSeq == expectedThroughSeq,
                  fromSeq >= 0 && fromSeq < throughSeq
            else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Non-contiguous commit seq coverage")
            }
            let prevIdVal = payload["prev_commit_id"] ?? .null
            let prevDigVal = payload["prev_commit_digest"] ?? .null
            let prevCid: String?
            let prevDig: String?
            switch (prevIdVal, prevDigVal) {
            case (.null, .null):
                prevCid = nil
                prevDig = nil
            case (.string(let pid), .string(let pd)):
                prevCid = try requireIdentifier(pid, label: "prev_commit_id")
                prevDig = try validateSha256(pd, code: "HISTORICAL_CHAIN_INVALID")
            default:
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Inconsistent prev_commit fields")
            }
            verifiedNewestToOldest.append(
                AuthorizedHistoricalCommit(
                    relKey: relKey,
                    commitId: cid,
                    commitDigest: actualDigest,
                    fromSeqExclusive: fromSeq,
                    throughSeq: throughSeq,
                    prevCommitId: prevCid,
                    prevCommitDigest: prevDig,
                    signerSlotId: entry.slotId,
                    signerInstanceId: entry.instanceId,
                    trustedRole: entry.role,
                    payload: payload,
                    plaintext: plaintext
                )
            )
            expectedId = prevCid
            expectedDigest = prevDig
            expectedThroughSeq = fromSeq
        }

        if let stop = stopAtCheckpoint {
            guard expectedId == stop.lastCommitId,
                  expectedDigest == stop.lastCommitDigest,
                  expectedThroughSeq == stop.throughSeq
            else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Chain did not close onto stopAtCheckpoint")
            }
        } else {
            guard expectedId == nil, expectedDigest == nil, expectedThroughSeq == 0 else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_CHAIN_INVALID", detail: "Chain did not close at genesis")
            }
        }
        return verifiedNewestToOldest.reversed()
    }

    public static func verifySnapshotHeader(
        verifiedRoster: VerifiedRoster,
        term: Int64,
        metaEnvelope: Data,
        latestEnvelope: Data? = nil,
        expectedSnapshotRef: SnapshotAuthorizedRef? = nil,
        allowHistoricalTerm: Bool = false,
        rdk: Data,
        crypto: SyncCryptoPort
    ) throws -> VerifiedSnapshotHeader {
        guard term >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_TERM", detail: "Snapshot term must be >= 1")
        }
        guard Int64(metaEnvelope.count) <= S3CryptoConstants.snapshotMetaMaxEnvelopeBytes else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_TOO_LARGE", detail: "Snapshot meta envelope exceeds 4 MiB")
        }
        let roster = verifiedRoster.roster
        let signer: RosterDeviceEntry
        let isHistorical: Bool

        if term == roster.primaryTerm {
            guard let active = roster.deviceBySlot(roster.activePrimarySlotId),
                  active.status == .active, active.role == .windowsPrimary, active.cert.issuedTerm == term
            else {
                throw SyncCoreError.dataIntegrity(code: "SIGNER_UNAUTHORIZED", detail: "No active primary for term")
            }
            signer = active
            isHistorical = false
        } else if term < roster.primaryTerm && allowHistoricalTerm {
            let matches = roster.devices.filter { $0.role == .windowsPrimary && $0.cert.issuedTerm == term }
            guard matches.count == 1 else {
                throw SyncCoreError.dataIntegrity(code: "SIGNER_UNAUTHORIZED", detail: "Cannot uniquely identify historical primary")
            }
            let cand = matches[0]
            guard (cand.status == .retired || cand.status == .revoked),
                  (expectedSnapshotRef != nil || cand.effectiveFinalSnapshotDigest != nil)
            else {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_SNAPSHOT_UNTRUSTED", detail: "Historical primary has no authorized snapshot ref/digest")
            }
            signer = cand
            isHistorical = true
        } else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_TERM_UNAUTHORIZED", detail: "Snapshot term \(term) not authorized")
        }

        let targetSnapshotId: String
        let expectedMetaDigest: String
        var parsedLatest: SnapshotLatestPointer? = nil

        if let expectedRef = expectedSnapshotRef {
            guard expectedRef.primaryTerm == term else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_TERM_MISMATCH", detail: "expectedSnapshotRef.primaryTerm != term")
            }
            if isHistorical {
                let authorizedByFinalRef = (signer.finalSnapshotRef == expectedRef)
                let authorizedByLegacy = (signer.finalSnapshotRef == nil && signer.effectiveFinalSnapshotDigest == expectedRef.metaDigest)
                let authorizedByRecoveryBaseline = roster.devices.contains { d in
                    d.finalHead?.recoveryBaselineRef == expectedRef
                }
                guard authorizedByFinalRef || authorizedByLegacy || authorizedByRecoveryBaseline else {
                    throw SyncCoreError.dataIntegrity(code: "HISTORICAL_SNAPSHOT_MISMATCH", detail: "Historical snapshot ref is not authorized by roster")
                }
            }
            targetSnapshotId = expectedRef.snapshotId
            expectedMetaDigest = expectedRef.metaDigest
        } else {
            guard let latestEnv = latestEnvelope else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_LATEST_REQUIRED", detail: "Either latestEnvelope or expectedSnapshotRef is required")
            }
            guard Int64(latestEnv.count) <= S3CryptoConstants.snapshotMetaMaxEnvelopeBytes else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_TOO_LARGE", detail: "Snapshot latest envelope exceeds 4 MiB")
            }
            let latestKey = try snapshotLatestRelKey(term: term)
            let (_, latestPlain) = try crypto.openLpe2(
                envelopeBytes: latestEnv,
                vaultId: roster.vaultId,
                relKey: latestKey,
                expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
                expectedSignerSlotIdHex: signer.slotId,
                signerPubkey32B: signer.cert.devicePubkeyBytes,
                rdk: rdk
            )
            let latest = try SnapshotLatestPointer.fromBytes(latestPlain)
            guard latest.vaultId == roster.vaultId,
                  latest.protocolVersion == roster.protocolVersion,
                  latest.schemaVersion == roster.schemaVersion,
                  latest.registeredTablesHash == roster.registeredTablesHash,
                  latest.primaryTerm == term
            else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_SNAPSHOT_LATEST", detail: "Latest binding mismatch")
            }
            if isHistorical, let expDig = signer.effectiveFinalSnapshotDigest, latest.metaDigest != expDig {
                throw SyncCoreError.dataIntegrity(code: "HISTORICAL_SNAPSHOT_MISMATCH", detail: "Historical latest.meta_digest mismatch")
            }
            parsedLatest = latest
            targetSnapshotId = latest.snapshotId
            expectedMetaDigest = latest.metaDigest
        }

        let metaKey = try snapshotMetaRelKey(term: term, snapshotId: targetSnapshotId)
        let (_, metaPlain) = try crypto.openLpe2(
            envelopeBytes: metaEnvelope,
            vaultId: roster.vaultId,
            relKey: metaKey,
            expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
            expectedSignerSlotIdHex: signer.slotId,
            signerPubkey32B: signer.cert.devicePubkeyBytes,
            rdk: rdk
        )
        let meta = try SnapshotMeta.fromBytes(metaPlain)
        let actualMetaDigest = crypto.sha256Hex(try meta.toCanonicalBytes())
        guard actualMetaDigest == expectedMetaDigest else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_META_MISMATCH", detail: "Meta digest mismatch")
        }
        guard meta.vaultId == roster.vaultId,
              meta.protocolVersion == roster.protocolVersion,
              meta.schemaVersion == roster.schemaVersion,
              meta.registeredTablesHash == roster.registeredTablesHash,
              meta.primaryTerm == term,
              meta.snapshotId == targetSnapshotId
        else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_META_MISMATCH", detail: "Meta binding mismatch")
        }
        if meta.createdBySlotId != S3CryptoConstants.lpe2AdminSlotHex {
            guard meta.createdBySlotId == signer.slotId && meta.createdByInstanceId == signer.instanceId else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_SIGNER_MISMATCH", detail: "SnapshotMeta creator mismatches signer")
            }
        }
        return VerifiedSnapshotHeader(
            term: term,
            snapshotId: targetSnapshotId,
            signerSlotId: signer.slotId,
            signerInstanceId: signer.instanceId,
            latest: parsedLatest,
            meta: meta,
            metaDigest: actualMetaDigest
        )
    }

    public static func verifySnapshotPart(
        header: VerifiedSnapshotHeader,
        verifiedRoster: VerifiedRoster,
        partIndex: Int64,
        partEnvelope: Data,
        rdk: Data,
        crypto: SyncCryptoPort
    ) throws -> Data {
        guard partIndex >= 0 && partIndex < header.meta.partCount else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_PART_MISMATCH", detail: "Snapshot part index out of bounds")
        }
        let partRef = header.meta.parts[Int(partIndex)]
        guard Int64(partEnvelope.count) <= S3CryptoConstants.snapshotPartMaxEnvelopeBytes,
              Int64(partEnvelope.count) == partRef.ciphertextSize,
              crypto.sha256Hex(partEnvelope) == partRef.ciphertextSha256
        else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_PART_MISMATCH", detail: "Snapshot part \(partIndex) ciphertext mismatch")
        }
        guard let signer = verifiedRoster.roster.deviceBySlot(header.signerSlotId) else {
            throw SyncCoreError.dataIntegrity(code: "SIGNER_UNAUTHORIZED", detail: "Snapshot signer absent from roster")
        }
        let (_, plain) = try crypto.openLpe2(
            envelopeBytes: partEnvelope,
            vaultId: header.meta.vaultId,
            relKey: partRef.relKey,
            expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
            expectedSignerSlotIdHex: signer.slotId,
            signerPubkey32B: signer.cert.devicePubkeyBytes,
            rdk: rdk
        )
        guard Int64(plain.count) <= S3CryptoConstants.snapshotPartMaxPlainBytes,
              Int64(plain.count) == partRef.plainSize,
              crypto.sha256Hex(plain) == partRef.plainSha256
        else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_PART_MISMATCH", detail: "Snapshot part \(partIndex) plaintext mismatch")
        }
        return plain
    }

    public static func verifyAuthenticatedSnapshot(
        verifiedRoster: VerifiedRoster,
        term: Int64,
        latestEnvelope: Data?,
        metaEnvelope: Data,
        partEnvelopesByIndex: [Int64: Data],
        expectedSnapshotRef: SnapshotAuthorizedRef? = nil,
        allowHistoricalTerm: Bool = false,
        rdk: Data,
        crypto: SyncCryptoPort
    ) throws -> VerifiedSnapshot {
        let header = try verifySnapshotHeader(
            verifiedRoster: verifiedRoster,
            term: term,
            metaEnvelope: metaEnvelope,
            latestEnvelope: latestEnvelope,
            expectedSnapshotRef: expectedSnapshotRef,
            allowHistoricalTerm: allowHistoricalTerm,
            rdk: rdk,
            crypto: crypto
        )
        let expectedKeys = Set(0..<header.meta.partCount)
        guard Set(partEnvelopesByIndex.keys) == expectedKeys else {
            throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_PARTS_INCOMPLETE", detail: "Snapshot parts incomplete or extra")
        }
        var partsOut: [Data] = []
        partsOut.reserveCapacity(header.meta.parts.count)
        for partRef in header.meta.parts {
            guard let env = partEnvelopesByIndex[partRef.index] else {
                throw SyncCoreError.dataIntegrity(code: "SNAPSHOT_PARTS_INCOMPLETE", detail: "Missing part \(partRef.index)")
            }
            let plain = try verifySnapshotPart(
                header: header,
                verifiedRoster: verifiedRoster,
                partIndex: partRef.index,
                partEnvelope: env,
                rdk: rdk,
                crypto: crypto
            )
            partsOut.append(plain)
        }
        return VerifiedSnapshot(
            term: header.term,
            snapshotId: header.snapshotId,
            signerSlotId: header.signerSlotId,
            signerInstanceId: header.signerInstanceId,
            latest: header.latest,
            meta: header.meta,
            metaDigest: header.metaDigest,
            partsPlaintext: partsOut
        )
    }

    /// Pure-domain checkpoint dominance verifier enforcing P0-03 Rules 0, 1, 2 & head-kind transitions.
    public static func verifyCheckpointDominanceStep(
        old oldCp: SnapshotCoveredCheckpoint,
        new newCp: SnapshotCoveredCheckpoint,
        rosterEntry: RosterDeviceEntry
    ) throws -> CheckpointDominanceOutcome {
        guard oldCp.slotId == newCp.slotId && oldCp.slotId == rosterEntry.slotId else {
            throw SyncCoreError.dataIntegrity(code: "DOMINANCE_SLOT_MISMATCH", detail: "Dominance slot_id mismatch")
        }
        // Rule 0 (Universal Non-Regression FIRST): seq can NEVER regress!
        guard newCp.throughSeq >= oldCp.throughSeq else {
            throw SyncCoreError.dataIntegrity(
                code: "CHECKPOINT_SEQ_REGRESSION",
                detail: "Checkpoint through_seq regressed (\(oldCp.throughSeq) -> \(newCp.throughSeq))"
            )
        }
        // Rule 1 (Universal Equal-Height Non-Fork): equal through_seq MUST match commit_id & commit_digest!
        if newCp.throughSeq == oldCp.throughSeq {
            guard newCp.commitId == oldCp.commitId && newCp.commitDigest == oldCp.commitDigest else {
                throw SyncCoreError.dataIntegrity(
                    code: "CHECKPOINT_EQUAL_HEIGHT_FORK",
                    detail: "Equal-height commit fork at seq \(oldCp.throughSeq)"
                )
            }
        }
        // Rule 2 (Manifest Generation Monotonicity when both carry genuine manifest evidence >= 1)
        if oldCp.manifestGeneration >= 1 && newCp.manifestGeneration >= 1 {
            guard newCp.manifestGeneration >= oldCp.manifestGeneration else {
                throw SyncCoreError.dataIntegrity(
                    code: "MANIFEST_GEN_REGRESSION",
                    detail: "manifest_generation regressed (\(oldCp.manifestGeneration) -> \(newCp.manifestGeneration))"
                )
            }
            if newCp.manifestGeneration == oldCp.manifestGeneration {
                guard newCp.manifestDigest == oldCp.manifestDigest && newCp.throughSeq == oldCp.throughSeq else {
                    throw SyncCoreError.dataIntegrity(
                        code: "MANIFEST_GEN_FORK",
                        detail: "Same manifest_generation \(oldCp.manifestGeneration) with divergent digest/seq"
                    )
                }
            }
            if newCp.throughSeq > oldCp.throughSeq {
                guard newCp.manifestGeneration > oldCp.manifestGeneration else {
                    throw SyncCoreError.dataIntegrity(
                        code: "MANIFEST_GEN_STALLED",
                        detail: "through_seq advanced without advancing manifest_generation"
                    )
                }
            }
        }

        // Head-kind transition matrix
        switch (oldCp.headKind, newCp.headKind) {
        case (.none, .none):
            return CheckpointDominanceOutcome(needsAncestryProof: false)
        case (.none, .manifest), (.none, .finalCheckpoint):
            if newCp.headKind == .finalCheckpoint {
                guard rosterEntry.status != .active else {
                    throw SyncCoreError.dataIntegrity(code: "INVALID_DOMINANCE_TRANSITION", detail: "Active slot cannot transition to final_checkpoint")
                }
            }
            return CheckpointDominanceOutcome(
                needsAncestryProof: newCp.throughSeq >= 1,
                ancestryStopCheckpoint: CommitCheckpoint.genesis()
            )
        case (.manifest, .none):
            throw SyncCoreError.dataIntegrity(code: "INVALID_DOMINANCE_TRANSITION", detail: "manifest -> none forbidden")
        case (.manifest, .manifest):
            if newCp.throughSeq > oldCp.throughSeq {
                let stop = try CommitCheckpoint(
                    throughSeq: oldCp.throughSeq,
                    lastCommitId: oldCp.commitId,
                    lastCommitDigest: oldCp.commitDigest
                )
                return CheckpointDominanceOutcome(needsAncestryProof: true, ancestryStopCheckpoint: stop)
            }
            return CheckpointDominanceOutcome(needsAncestryProof: false)
        case (.manifest, .finalCheckpoint):
            guard rosterEntry.status != .active else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_DOMINANCE_TRANSITION", detail: "Active slot cannot have final_checkpoint")
            }
            if let fc = rosterEntry.effectiveFinalCheckpoint {
                guard newCp.throughSeq == fc.throughSeq,
                      newCp.commitId == fc.lastCommitId,
                      newCp.commitDigest == fc.lastCommitDigest
                else {
                    throw SyncCoreError.dataIntegrity(code: "FINAL_CHECKPOINT_MISMATCH", detail: "new final_checkpoint mismatches roster")
                }
            }
            if newCp.throughSeq > oldCp.throughSeq {
                let stop = try CommitCheckpoint(
                    throughSeq: oldCp.throughSeq,
                    lastCommitId: oldCp.commitId,
                    lastCommitDigest: oldCp.commitDigest
                )
                return CheckpointDominanceOutcome(needsAncestryProof: true, ancestryStopCheckpoint: stop)
            }
            return CheckpointDominanceOutcome(needsAncestryProof: false)
        case (.finalCheckpoint, .finalCheckpoint):
            guard newCp.throughSeq == oldCp.throughSeq,
                  newCp.commitId == oldCp.commitId,
                  newCp.commitDigest == oldCp.commitDigest,
                  newCp.manifestGeneration == oldCp.manifestGeneration,
                  newCp.manifestDigest == oldCp.manifestDigest
            else {
                throw SyncCoreError.dataIntegrity(code: "FINAL_CHECKPOINT_MUTATED", detail: "Frozen final_checkpoint mutated")
            }
            return CheckpointDominanceOutcome(needsAncestryProof: false)
        case (.finalCheckpoint, .manifest), (.finalCheckpoint, .none):
            throw SyncCoreError.dataIntegrity(code: "INVALID_DOMINANCE_TRANSITION", detail: "final_checkpoint cannot regress to manifest/none")
        }
    }
}
