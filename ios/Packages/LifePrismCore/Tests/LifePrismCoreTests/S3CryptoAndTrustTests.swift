import Foundation
import LifePrismAdapters
import LifePrismShared
import SyncContext
import XCTest

final class S3CryptoAndTrustTests: XCTestCase {
    private func repoRootURL(filePath: StaticString = #filePath) -> URL {
        // Tests/LifePrismCoreTests/S3CryptoAndTrustTests.swift -> repo root is 5 levels up
        URL(fileURLWithPath: "\(filePath)")
            .deletingLastPathComponent() // LifePrismCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // LifePrismCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
    }

    private func loadCryptoFixture() throws -> [String: Any] {
        let url = repoRootURL().appendingPathComponent("contracts/fixtures/s3_crypto_v2.json")
        let data = try Data(contentsOf: url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            XCTFail("Failed to decode s3_crypto_v2.json")
            return [:]
        }
        return obj
    }

    // MARK: - Swift Architecture Boundary Guard (P1-06)

    func testCArgon2TargetIsolationAndSyncContextPurity() throws {
        let pkgURL = repoRootURL().appendingPathComponent("ios/Packages/LifePrismCore/Package.swift")
        let pkgSource = try String(contentsOf: pkgURL, encoding: .utf8)
        // Only LifePrismAdapters may declare CArgon2 in dependencies.
        let occurrences = pkgSource.components(separatedBy: "\"CArgon2\"").count - 1
        // Expect exactly 2 occurrences: target name "CArgon2" and LifePrismAdapters dependency "CArgon2".
        XCTAssertEqual(occurrences, 2, "CArgon2 must ONLY be depended on by LifePrismAdapters")

        let syncCtxDir = repoRootURL().appendingPathComponent("ios/Packages/LifePrismCore/Sources/SyncContext")
        let files = try FileManager.default.contentsOfDirectory(at: syncCtxDir, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "swift" {
            let content = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(content.contains("import CryptoKit"), "\(file.lastPathComponent) must not import CryptoKit")
            XCTAssertFalse(content.contains("import CArgon2"), "\(file.lastPathComponent) must not import CArgon2")
            XCTAssertFalse(content.contains("import zlib"), "\(file.lastPathComponent) must not import zlib")
        }
    }

    // MARK: - Cross-Language Golden Vector Parity with Python

    func testCryptoGoldenVectorsMatchPythonByteForByte() throws {
        let fx = try loadCryptoFixture()
        let crypto = S3CryptoAdapter()

        // 1. Recovery key + prefix-first order + alias folding + negative checks
        let rkFx = try XCTUnwrap(fx["recovery_key"] as? [String: Any])
        let rkRaw = try hexToBytes(try XCTUnwrap(rkFx["raw_hex"] as? String))
        let rkFormatted = try XCTUnwrap(rkFx["formatted"] as? String)
        let rkAlias = try XCTUnwrap(rkFx["alias_variant"] as? String)

        XCTAssertEqual(try crypto.formatRecoveryKey(rkRaw), rkFormatted)
        XCTAssertEqual(try crypto.parseRecoveryKey(rkFormatted), rkRaw)
        XCTAssertEqual(try crypto.parseRecoveryKey(rkAlias), rkRaw)

        // Prefix LP2- must be stripped BEFORE L->1 alias folding!
        let noHyphen = "lp2" + rkFormatted.dropFirst(4).replacingOccurrences(of: "-", with: "")
        XCTAssertEqual(try crypto.parseRecoveryKey(noHyphen), rkRaw)
        XCTAssertThrowsError(try crypto.parseRecoveryKey("1P2-" + rkFormatted.dropFirst(4))) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "INVALID_RECOVERY_KEY_PREFIX")
        }
        XCTAssertThrowsError(try crypto.parseRecoveryKey("LP2-" + String(repeating: "U", count: 28))) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "INVALID_RECOVERY_KEY_CHAR")
        }
        XCTAssertThrowsError(try crypto.parseRecoveryKey("LP2-0000-0000")) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "INVALID_RECOVERY_KEY_LENGTH")
        }
        XCTAssertThrowsError(try crypto.parseRecoveryKey("LP2-" + String(repeating: "0", count: 25) + "100")) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "INVALID_RECOVERY_KEY_PADDING")
        }
        let lastChar = rkFormatted.last == "0" ? "1" : "0"
        XCTAssertThrowsError(try crypto.parseRecoveryKey(String(rkFormatted.dropLast()) + lastChar)) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "INVALID_RECOVERY_KEY_CHECKSUM")
        }

        // 2. Argon2id RFC 9106 Section 5.3 (full context with secret + ad)
        let argFx = try XCTUnwrap(fx["argon2id"] as? [String: Any])
        let rfc = try XCTUnwrap(argFx["rfc9106_section_5_3"] as? [String: Any])
        let gotRfc = try crypto.deriveArgon2idRaw(
            password: try hexToBytes(try XCTUnwrap(rfc["password_hex"] as? String)),
            salt: try hexToBytes(try XCTUnwrap(rfc["salt_hex"] as? String)),
            mKib: UInt32(try XCTUnwrap(rfc["m_kib"] as? Int)),
            t: UInt32(try XCTUnwrap(rfc["t"] as? Int)),
            p: UInt32(try XCTUnwrap(rfc["p"] as? Int)),
            dkLen: try XCTUnwrap(rfc["dk_len"] as? Int),
            secret: try hexToBytes(try XCTUnwrap(rfc["secret_hex"] as? String)),
            ad: try hexToBytes(try XCTUnwrap(rfc["ad_hex"] as? String))
        )
        XCTAssertEqual(bytesToLowerHex(gotRfc), rfc["expected_hex"] as? String)

        // Primitive pre-key + fast Argon2id vectors (empty & NFKC un-trimmed passphrase)
        for vecKey in ["pre_key_empty_passphrase", "pre_key_nfkc_untrimmed_passphrase"] {
            let v = try XCTUnwrap(argFx[vecKey] as? [String: Any])
            let pre = try S3CryptoAdapter.computeKdfPreKey(
                rk16B: try hexToBytes(try XCTUnwrap(v["rk_hex"] as? String)),
                passphrase: v["passphrase"] as? String,
                salt32B: try hexToBytes(try XCTUnwrap(v["salt_hex"] as? String))
            )
            XCTAssertEqual(bytesToLowerHex(pre), v["pre_key_hex"] as? String)
            let kek = try crypto.deriveArgon2idRaw(
                password: pre,
                salt: try hexToBytes(try XCTUnwrap(v["salt_hex"] as? String)),
                mKib: UInt32(try XCTUnwrap(v["m_kib"] as? Int)),
                t: UInt32(try XCTUnwrap(v["t"] as? Int)),
                p: UInt32(try XCTUnwrap(v["p"] as? Int)),
                dkLen: 32
            )
            XCTAssertEqual(bytesToLowerHex(kek), v["kek_hex"] as? String)
        }

        // Production 64 MiB default-param cross-platform parity & timing check!
        let prod = try XCTUnwrap(argFx["production_64mib_default"] as? [String: Any])
        let t0 = Date()
        let gotProd = try crypto.deriveVaultKek(
            rk16B: try hexToBytes(try XCTUnwrap(prod["rk_hex"] as? String)),
            passphrase: prod["passphrase"] as? String,
            salt32B: try hexToBytes(try XCTUnwrap(prod["salt_hex"] as? String)),
            mKib: Int64(try XCTUnwrap(prod["m_kib"] as? Int)),
            t: Int64(try XCTUnwrap(prod["t"] as? Int)),
            p: Int64(try XCTUnwrap(prod["p"] as? Int))
        )
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertEqual(bytesToLowerHex(gotProd), prod["kek_hex"] as? String)
        XCTAssertLessThan(elapsed, 10.0)

        // 3. Vault header unwrap golden vector
        let vFx = try XCTUnwrap(fx["vault"] as? [String: Any])
        let vaultData = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(vFx["vault_json_b64"] as? String)))
        let header = try VaultHeader.fromBytes(vaultData)
        let secrets = try crypto.unwrapVaultKeys(
            header: header,
            rk16B: try hexToBytes(try XCTUnwrap(vFx["rk_hex"] as? String)),
            passphrase: vFx["passphrase"] as? String
        )
        XCTAssertEqual(bytesToLowerHex(secrets.rdk), vFx["rdk_hex"] as? String)
        XCTAssertEqual(bytesToLowerHex(secrets.vaultAdminSeed), vFx["admin_seed_hex"] as? String)
        XCTAssertEqual(bytesToLowerHex(secrets.vaultAdminPubkey), vFx["admin_pubkey_hex"] as? String)

        // 4. LPE2 uncompressed & pre-frozen zlib golden vectors (Python -> Swift cross-decrypt!)
        let lpeFx = try XCTUnwrap(fx["lpe2"] as? [String: Any])
        for key in ["uncompressed_admin", "compressed_device_frozen_zlib"] {
            let lv = try XCTUnwrap(lpeFx[key] as? [String: Any])
            let env = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(lv["envelope_b64"] as? String)))
            let (_, plain) = try crypto.openLpe2(
                envelopeBytes: env,
                vaultId: try XCTUnwrap(lv["vault_id"] as? String),
                relKey: try XCTUnwrap(lv["rel_key"] as? String),
                expectedSignerKind: UInt8(try XCTUnwrap(lv["signer_kind"] as? Int)),
                expectedSignerSlotIdHex: try XCTUnwrap(lv["signer_slot_id_hex"] as? String),
                signerPubkey32B: try hexToBytes(try XCTUnwrap(lv["signer_pubkey_hex"] as? String)),
                rdk: try hexToBytes(try XCTUnwrap(lv["rdk_hex"] as? String))
            )
            XCTAssertEqual(plain, Data(base64Encoded: try XCTUnwrap(lv["plaintext_b64"] as? String)))
        }

        // 5. LPB2 empty 0B (64B), small single-chunk, and deterministic 2-chunk (4 MiB + 100B)
        let lpbFx = try XCTUnwrap(fx["lpb2"] as? [String: Any])
        for key in ["empty_0b", "small_single_chunk"] {
            let bv = try XCTUnwrap(lpbFx[key] as? [String: Any])
            let ct = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(bv["ciphertext_b64"] as? String)))
            let writer = DataBufferWriter()
            let res = try crypto.decryptLpb2Stream(
                reader: DataBufferReader(ct),
                writer: writer,
                vaultId: try XCTUnwrap(bv["vault_id"] as? String),
                relKey: try XCTUnwrap(bv["rel_key"] as? String),
                expectedPlainSha256: try XCTUnwrap(bv["plain_sha256"] as? String),
                expectedPlainSize: Int64(try XCTUnwrap(bv["plain_size"] as? Int)),
                expectedPartition: "media",
                rdk: try hexToBytes(try XCTUnwrap(bv["rdk_hex"] as? String))
            )
            let expectedPlain = key == "empty_0b"
                ? Data()
                : try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(bv["plaintext_b64"] as? String)))
            XCTAssertEqual(writer.buffer, expectedPlain)
            XCTAssertEqual(res.plainSize, Int64(expectedPlain.count))
        }

        // Deterministic 2-chunk (4 MiB + 100B) byte-for-byte SHA-256 parity with Python!
        let mv = try XCTUnwrap(lpbFx["multi_chunk_4mib_plus_100"] as? [String: Any])
        let multiLen = try XCTUnwrap(mv["plain_size"] as? Int)
        var multiBytes = [UInt8](repeating: 0, count: multiLen)
        for i in 0..<multiLen {
            multiBytes[i] = UInt8((i &* 131 &+ 17) & 0xFF)
        }
        let multiPlain = Data(multiBytes)
        let saltHex = try XCTUnwrap(mv["blob_salt_hex"] as? String)
        let npHex = try XCTUnwrap(mv["nonce_prefix_hex"] as? String)
        let randQueue = DeterministicBytes([try hexToBytes(saltHex), try hexToBytes(npHex)])
        let detCrypto = S3CryptoAdapter(randBytes: { n in try randQueue.next(n) })
        let rdkMulti = try hexToBytes(try XCTUnwrap(mv["rdk_hex"] as? String))
        let planM = try detCrypto.createLpb2UploadPlan(
            vaultId: try XCTUnwrap(mv["vault_id"] as? String),
            plainSha256: try XCTUnwrap(mv["plain_sha256"] as? String),
            totalPlainSize: Int64(multiLen),
            rdk: rdkMulti
        )
        XCTAssertEqual(planM.relKey, mv["rel_key"] as? String)
        let ctWriter = DataBufferWriter()
        let ctLen = try detCrypto.encryptLpb2Stream(
            plan: planM,
            reader: DataBufferReader(multiPlain),
            writer: ctWriter,
            rdk: rdkMulti
        )
        XCTAssertEqual(ctLen, Int64(try XCTUnwrap(mv["expected_ciphertext_size"] as? Int)))
        XCTAssertEqual(sha256Hex(ctWriter.buffer), mv["expected_ciphertext_sha256"] as? String)

        // Multipart Part 1 (2 chunks + 48B header) matches stream output identically!
        let part1 = try detCrypto.encryptLpb2Part(
            plan: planM,
            plainPartBytes: multiPlain,
            partNumber: 1,
            chunksPerPart: 2,
            rdk: rdkMulti
        )
        XCTAssertEqual(part1, ctWriter.buffer)

        let decWriter = DataBufferWriter()
        _ = try crypto.decryptLpb2Stream(
            reader: DataBufferReader(ctWriter.buffer),
            writer: decWriter,
            vaultId: planM.vaultId,
            relKey: planM.relKey,
            expectedPlainSha256: planM.plainSha256,
            expectedPlainSize: planM.totalPlainSize,
            expectedPartition: "media",
            rdk: rdkMulti
        )
        XCTAssertEqual(decWriter.buffer, multiPlain)
    }

    func testVaultNonceReuseSwapDuplicateKeysAndZlibBombRejected() throws {
        let fx = try loadCryptoFixture()
        let crypto = S3CryptoAdapter()
        let vFx = try XCTUnwrap(fx["vault"] as? [String: Any])
        let vaultData = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(vFx["vault_json_b64"] as? String)))
        let rk = try hexToBytes(try XCTUnwrap(vFx["rk_hex"] as? String))
        let pass = vFx["passphrase"] as? String

        // Duplicate JSON keys rejected
        XCTAssertThrowsError(try parseStrictControlJSON(Data("{\"a\":1,\"a\":2}".utf8))) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "INVALID_CONTROL_JSON")
        }

        // Duplicate nonce across wrapped_rdk & wrapped_admin_key rejected
        var jsonObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: vaultData) as? [String: Any])
        var wAdm = try XCTUnwrap(jsonObj["wrapped_admin_key"] as? [String: Any])
        let wRdk = try XCTUnwrap(jsonObj["wrapped_rdk"] as? [String: Any])
        wAdm["nonce_b64"] = wRdk["nonce_b64"]
        jsonObj["wrapped_admin_key"] = wAdm
        let dupNonceData = try JSONSerialization.data(withJSONObject: jsonObj)
        XCTAssertThrowsError(try VaultHeader.fromBytes(dupNonceData)) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "CRYPTO_NONCE_REUSE_DETECTED")
        }

        // Swapping wrapped_rdk and wrapped_admin_key fails AEAD authentication
        var swapObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: vaultData) as? [String: Any])
        let origRdk = swapObj["wrapped_rdk"]
        swapObj["wrapped_rdk"] = swapObj["wrapped_admin_key"]
        swapObj["wrapped_admin_key"] = origRdk
        let swapHeader = try VaultHeader.fromBytes(try JSONSerialization.data(withJSONObject: swapObj))
        XCTAssertThrowsError(try crypto.unwrapVaultKeys(header: swapHeader, rk16B: rk, passphrase: pass)) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "AEAD_AUTH_FAILED")
        }

        // Low-memory m_kib=1024 rejected by production VaultHeader
        var lowMemObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: vaultData) as? [String: Any])
        var kdfObj = try XCTUnwrap(lowMemObj["kdf"] as? [String: Any])
        kdfObj["m_kib"] = 1024
        lowMemObj["kdf"] = kdfObj
        XCTAssertThrowsError(try VaultHeader.fromBytes(try JSONSerialization.data(withJSONObject: lowMemObj)))

        // Zlib bomb (> 16 MiB + 64 KiB) + truncated + concatenated + trailing-byte streams rejected!
        let vaultId = String(repeating: "11", count: 16)
        let rdk = Data(repeating: 0x22, count: 32)
        let (seed, pub) = try crypto.generateEd25519Keypair()
        let slotId = String(repeating: "33", count: 16)
        let relKey = "devices/\(slotId)/manifest.lpe"

        let bombCompressed = try S3CryptoAdapter.zlibCompressRFC1950(
            Data(repeating: 0, count: S3CryptoConstants.lpe2MaxPlaintextLen + 65536)
        )
        let bombEnv = try crypto.sealLpe2Preformatted(
            bodyPayload: bombCompressed,
            flags: S3CryptoConstants.lpe2FlagZlib,
            vaultId: vaultId,
            relKey: relKey,
            signerKind: S3CryptoConstants.lpe2SignerDevice,
            signerSlotIdHex: slotId,
            signingSeed32B: seed,
            rdk: rdk
        )
        XCTAssertThrowsError(
            try crypto.openLpe2(
                envelopeBytes: bombEnv,
                vaultId: vaultId,
                relKey: relKey,
                expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
                expectedSignerSlotIdHex: slotId,
                signerPubkey32B: pub,
                rdk: rdk
            )
        ) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "LPE2_DECOMPRESS_LIMIT_EXCEEDED")
        }

        let goodZ = try S3CryptoAdapter.zlibCompressRFC1950(Data(String(repeating: "hello lifeprism ", count: 50).utf8))
        for badZ in [goodZ.dropLast(4), goodZ + goodZ, goodZ + Data([0x00])] {
            let badEnv = try crypto.sealLpe2Preformatted(
                bodyPayload: Data(badZ),
                flags: S3CryptoConstants.lpe2FlagZlib,
                vaultId: vaultId,
                relKey: relKey,
                signerKind: S3CryptoConstants.lpe2SignerDevice,
                signerSlotIdHex: slotId,
                signingSeed32B: seed,
                rdk: rdk
            )
            XCTAssertThrowsError(
                try crypto.openLpe2(
                    envelopeBytes: badEnv,
                    vaultId: vaultId,
                    relKey: relKey,
                    expectedSignerKind: S3CryptoConstants.lpe2SignerDevice,
                    expectedSignerSlotIdHex: slotId,
                    signerPubkey32B: pub,
                    rdk: rdk
                )
            ) { err in
                XCTAssertEqual((err as? SyncCoreError)?.code, "LPE2_INVALID_ZLIB_STREAM")
            }
        }
    }

    func testGenesisAndManifestEvidenceMustRemainPaired() throws {
        XCTAssertThrowsError(try CommitCheckpoint(throughSeq: 0, lastCommitId: "unexpected", lastCommitDigest: nil))
        XCTAssertThrowsError(try FrozenSlotHead(checkpoint: .genesis(), lastManifestGeneration: 1,
            lastManifestDigest: nil, deviceName: nil, proofKind: .manifestTicket, recoveryBaselineRef: nil))
        XCTAssertThrowsError(try FrozenSlotHead(checkpoint: .genesis(), lastManifestGeneration: 0,
            lastManifestDigest: String(repeating: "e", count: 64), deviceName: nil,
            proofKind: .manifestTicket, recoveryBaselineRef: nil))
    }

    func testTrustChainRosterHandoverHistoricalCommitsAndSnapshots() throws {
        let crypto = S3CryptoAdapter()
        let vaultId = String(repeating: "ab", count: 16)
        let rdk = Data(repeating: 0x77, count: 32)
        let regHash = sha256Hex(try computeRegisteredTablesHashInput(["activities", "custom_records"]))
        let (adminSeed, adminPub) = try crypto.generateEd25519Keypair()
        let (win1Seed, win1Pub) = try crypto.generateEd25519Keypair()
        let (mob1Seed, mob1Pub) = try crypto.generateEd25519Keypair()
        let (_, win2Pub) = try crypto.generateEd25519Keypair()
        let win1Slot = String(repeating: "11", count: 16)
        let mob1Slot = String(repeating: "22", count: 16)
        let win2Slot = String(repeating: "33", count: 16)

        let certWin1 = try S3TrustVerifier.issueDeviceCert(
            vaultId: vaultId,
            slotId: win1Slot,
            instanceId: "win-1",
            devicePubkeyB64: win1Pub.base64EncodedString(),
            role: .windowsPrimary,
            issuedTerm: 1,
            adminSeed32B: adminSeed,
            crypto: crypto
        )
        let r1 = try DeviceRoster(
            vaultId: vaultId,
            protocolVersion: S3CryptoConstants.syncProtocolVersion,
            schemaVersion: S3CryptoConstants.syncSchemaVersion,
            registeredTablesHash: regHash,
            rosterGeneration: 1,
            prevRosterDigest: nil,
            primaryTerm: 1,
            activePrimarySlotId: win1Slot,
            devices: [
                try RosterDeviceEntry(
                    slotId: win1Slot,
                    instanceId: "win-1",
                    role: .windowsPrimary,
                    devicePubkeyB64: win1Pub.base64EncodedString(),
                    status: .active,
                    cert: certWin1
                ),
            ]
        )
        let envR1 = try crypto.sealLpe2(
            plaintext: try r1.toCanonicalBytes(),
            vaultId: vaultId,
            relKey: S3CryptoConstants.deviceRosterRelKey,
            signerKind: S3CryptoConstants.lpe2SignerAdmin,
            signerSlotIdHex: S3CryptoConstants.lpe2AdminSlotHex,
            signingSeed32B: adminSeed,
            rdk: rdk
        )
        let vr1 = try S3TrustVerifier.verifyAuthenticatedRoster(
            prevCheckpoint: nil,
            targetRosterEnvelope: envR1,
            expectedVaultId: vaultId,
            expectedAdminPubkeyBytes: adminPub,
            expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
            expectedSchemaVersion: S3CryptoConstants.syncSchemaVersion,
            expectedRegisteredTablesHash: regHash,
            rdk: rdk,
            crypto: crypto
        )

        // Gen 2 adds mobile client
        let certMob1 = try S3TrustVerifier.issueDeviceCert(
            vaultId: vaultId,
            slotId: mob1Slot,
            instanceId: "ios-1",
            devicePubkeyB64: mob1Pub.base64EncodedString(),
            role: .mobileClient,
            issuedTerm: 1,
            adminSeed32B: adminSeed,
            crypto: crypto
        )
        let r2 = try DeviceRoster(
            vaultId: vaultId,
            protocolVersion: S3CryptoConstants.syncProtocolVersion,
            schemaVersion: S3CryptoConstants.syncSchemaVersion,
            registeredTablesHash: regHash,
            rosterGeneration: 2,
            prevRosterDigest: vr1.rosterDigest,
            primaryTerm: 1,
            activePrimarySlotId: win1Slot,
            devices: [
                r1.devices[0],
                try RosterDeviceEntry(
                    slotId: mob1Slot,
                    instanceId: "ios-1",
                    role: .mobileClient,
                    devicePubkeyB64: mob1Pub.base64EncodedString(),
                    status: .active,
                    cert: certMob1
                ),
            ]
        )
        let arc2Key = try rosterArchiveRelKey(generation: 2)
        let arc2Env = try crypto.sealLpe2(
            plaintext: try r2.toCanonicalBytes(),
            vaultId: vaultId,
            relKey: arc2Key,
            signerKind: S3CryptoConstants.lpe2SignerAdmin,
            signerSlotIdHex: S3CryptoConstants.lpe2AdminSlotHex,
            signingSeed32B: adminSeed,
            rdk: rdk
        )
        let envR2 = try crypto.sealLpe2(
            plaintext: try r2.toCanonicalBytes(),
            vaultId: vaultId,
            relKey: S3CryptoConstants.deviceRosterRelKey,
            signerKind: S3CryptoConstants.lpe2SignerAdmin,
            signerSlotIdHex: S3CryptoConstants.lpe2AdminSlotHex,
            signingSeed32B: adminSeed,
            rdk: rdk
        )
        let vr2 = try S3TrustVerifier.verifyAuthenticatedRoster(
            prevCheckpoint: vr1.checkpoint,
            targetRosterEnvelope: envR2,
            expectedVaultId: vaultId,
            expectedAdminPubkeyBytes: adminPub,
            expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
            expectedSchemaVersion: S3CryptoConstants.syncSchemaVersion,
            expectedRegisteredTablesHash: regHash,
            rdk: rdk,
            crypto: crypto
        )

        // Mobile forging snapshot MUST fail!
        let fakeLatest = try SnapshotLatestPointer(
            vaultId: vaultId,
            protocolVersion: S3CryptoConstants.syncProtocolVersion,
            schemaVersion: S3CryptoConstants.syncSchemaVersion,
            registeredTablesHash: regHash,
            primaryTerm: 1,
            snapshotId: "snap-1",
            metaDigest: sha256Hex(Data("meta".utf8))
        )
        let forgedEnv = try crypto.sealLpe2(
            plaintext: try fakeLatest.toCanonicalBytes(),
            vaultId: vaultId,
            relKey: "snapshots/terms/1/latest.lpe",
            signerKind: S3CryptoConstants.lpe2SignerDevice,
            signerSlotIdHex: mob1Slot,
            signingSeed32B: mob1Seed,
            rdk: rdk
        )
        XCTAssertThrowsError(
            try S3TrustVerifier.verifyAndAuthorizeActiveEnvelope(
                envelopeBytes: forgedEnv,
                relKey: "snapshots/terms/1/latest.lpe",
                objectKind: .snapshotLatest,
                verifiedRoster: vr2,
                rdk: rdk,
                crypto: crypto
            )
        ) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "LPE2_SIGNER_MISMATCH")
        }

        // Gen 3 handover win1 -> win2 with frozen commit + snapshot
        let c1Obj: JSONValue = .object([
            (key: "commit_id", value: .string("c1")),
            (key: "from_seq_exclusive", value: .int(0)),
            (key: "prev_commit_digest", value: .null),
            (key: "prev_commit_id", value: .null),
            (key: "primary_term", value: .int(1)),
            (key: "protocol_version", value: .int(S3CryptoConstants.syncProtocolVersion)),
            (key: "registered_tables_hash", value: .string(regHash)),
            (key: "schema_version", value: .int(S3CryptoConstants.syncSchemaVersion)),
            (key: "slot_id", value: .string(win1Slot)),
            (key: "through_seq", value: .int(7)),
            (key: "vault_id", value: .string(vaultId)),
        ])
        let c1Bytes = Data(try CanonicalJSON.encodeValue(c1Obj).utf8)
        let c1Digest = sha256Hex(c1Bytes)
        let c1Key = "devices/\(win1Slot)/segments/c1.lpe"
        let c1Env = try crypto.sealLpe2(
            plaintext: c1Bytes,
            vaultId: vaultId,
            relKey: c1Key,
            signerKind: S3CryptoConstants.lpe2SignerDevice,
            signerSlotIdHex: win1Slot,
            signingSeed32B: win1Seed,
            rdk: rdk
        )

        let p0Plain = Data("{\"part\":0}".utf8)
        let p0Key = "snapshots/terms/1/snap-t1/parts/000000.lpe"
        let p0Env = try crypto.sealLpe2(
            plaintext: p0Plain,
            vaultId: vaultId,
            relKey: p0Key,
            signerKind: S3CryptoConstants.lpe2SignerDevice,
            signerSlotIdHex: win1Slot,
            signingSeed32B: win1Seed,
            rdk: rdk
        )
        let meta = try SnapshotMeta(
            vaultId: vaultId,
            protocolVersion: S3CryptoConstants.syncProtocolVersion,
            schemaVersion: S3CryptoConstants.syncSchemaVersion,
            registeredTablesHash: regHash,
            primaryTerm: 1,
            snapshotId: "snap-t1",
            partCount: 1,
            parts: [
                try SnapshotPartRef(
                    index: 0,
                    relKey: p0Key,
                    plainSize: Int64(p0Plain.count),
                    plainSha256: sha256Hex(p0Plain),
                    ciphertextSize: Int64(p0Env.count),
                    ciphertextSha256: sha256Hex(p0Env)
                ),
            ]
        )
        let metaDigest = sha256Hex(try meta.toCanonicalBytes())
        let metaEnv = try crypto.sealLpe2(
            plaintext: try meta.toCanonicalBytes(),
            vaultId: vaultId,
            relKey: "snapshots/terms/1/snap-t1/meta.lpe",
            signerKind: S3CryptoConstants.lpe2SignerDevice,
            signerSlotIdHex: win1Slot,
            signingSeed32B: win1Seed,
            rdk: rdk
        )
        let latest = try SnapshotLatestPointer(
            vaultId: vaultId,
            protocolVersion: S3CryptoConstants.syncProtocolVersion,
            schemaVersion: S3CryptoConstants.syncSchemaVersion,
            registeredTablesHash: regHash,
            primaryTerm: 1,
            snapshotId: "snap-t1",
            metaDigest: metaDigest
        )
        let latestEnv = try crypto.sealLpe2(
            plaintext: try latest.toCanonicalBytes(),
            vaultId: vaultId,
            relKey: "snapshots/terms/1/latest.lpe",
            signerKind: S3CryptoConstants.lpe2SignerDevice,
            signerSlotIdHex: win1Slot,
            signingSeed32B: win1Seed,
            rdk: rdk
        )

        let certWin2 = try S3TrustVerifier.issueDeviceCert(
            vaultId: vaultId,
            slotId: win2Slot,
            instanceId: "win-2",
            devicePubkeyB64: win2Pub.base64EncodedString(),
            role: .windowsPrimary,
            issuedTerm: 2,
            adminSeed32B: adminSeed,
            crypto: crypto
        )
        let cpWin1 = try CommitCheckpoint(throughSeq: 7, lastCommitId: "c1", lastCommitDigest: c1Digest)
        let ho = try S3TrustVerifier.issueHandoverAuth(
            vaultId: vaultId,
            fromSlotId: win1Slot,
            toSlotId: win2Slot,
            fromTerm: 1,
            toTerm: 2,
            prevRosterDigest: vr2.rosterDigest,
            oldPrimaryStatus: .retired,
            oldPrimaryFinalCheckpoint: cpWin1,
            oldPrimaryFinalSnapshotDigest: metaDigest,
            adminSeed32B: adminSeed,
            crypto: crypto
        )
        let r3 = try DeviceRoster(
            vaultId: vaultId,
            protocolVersion: S3CryptoConstants.syncProtocolVersion,
            schemaVersion: S3CryptoConstants.syncSchemaVersion,
            registeredTablesHash: regHash,
            rosterGeneration: 3,
            prevRosterDigest: vr2.rosterDigest,
            primaryTerm: 2,
            activePrimarySlotId: win2Slot,
            devices: [
                try RosterDeviceEntry(
                    slotId: win1Slot,
                    instanceId: "win-1",
                    role: .windowsPrimary,
                    devicePubkeyB64: win1Pub.base64EncodedString(),
                    status: .retired,
                    cert: certWin1,
                    finalCheckpoint: cpWin1,
                    finalSnapshotDigest: metaDigest
                ),
                r2.devices[1],
                try RosterDeviceEntry(
                    slotId: win2Slot,
                    instanceId: "win-2",
                    role: .windowsPrimary,
                    devicePubkeyB64: win2Pub.base64EncodedString(),
                    status: .active,
                    cert: certWin2
                ),
            ],
            handoverAuth: ho
        )
        let envR3 = try crypto.sealLpe2(
            plaintext: try r3.toCanonicalBytes(),
            vaultId: vaultId,
            relKey: S3CryptoConstants.deviceRosterRelKey,
            signerKind: S3CryptoConstants.lpe2SignerAdmin,
            signerSlotIdHex: S3CryptoConstants.lpe2AdminSlotHex,
            signingSeed32B: adminSeed,
            rdk: rdk
        )

        // Skipped generation (vr1 -> r3) fails without archive, succeeds with gen-2 archive!
        XCTAssertThrowsError(
            try S3TrustVerifier.verifyAuthenticatedRoster(
                prevCheckpoint: vr1.checkpoint,
                targetRosterEnvelope: envR3,
                expectedVaultId: vaultId,
                expectedAdminPubkeyBytes: adminPub,
                expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
                expectedSchemaVersion: S3CryptoConstants.syncSchemaVersion,
                expectedRegisteredTablesHash: regHash,
                rdk: rdk,
                crypto: crypto
            )
        ) { err in
            XCTAssertEqual((err as? SyncCoreError)?.code, "ROSTER_CHAIN_BROKEN")
        }

        let vr3 = try S3TrustVerifier.verifyAuthenticatedRoster(
            prevCheckpoint: vr1.checkpoint,
            targetRosterEnvelope: envR3,
            expectedVaultId: vaultId,
            expectedAdminPubkeyBytes: adminPub,
            expectedProtocolVersion: S3CryptoConstants.syncProtocolVersion,
            expectedSchemaVersion: S3CryptoConstants.syncSchemaVersion,
            expectedRegisteredTablesHash: regHash,
            rdk: rdk,
            crypto: crypto,
            intermediateEnvelopes: [(arc2Key, arc2Env)]
        )

        // Historical commit chain & historical term-1 snapshot pass!
        let commits = try S3TrustVerifier.verifyHistoricalCommitChain(
            verifiedRoster: vr3,
            slotId: win1Slot,
            commitEnvelopesNewestToOldest: [(c1Key, c1Env)],
            rdk: rdk,
            crypto: crypto
        )
        XCTAssertEqual(commits.map(\.commitId), ["c1"])

        let snap = try S3TrustVerifier.verifyAuthenticatedSnapshot(
            verifiedRoster: vr3,
            term: 1,
            latestEnvelope: latestEnv,
            metaEnvelope: metaEnv,
            partEnvelopesByIndex: [0: p0Env],
            allowHistoricalTerm: true,
            rdk: rdk,
            crypto: crypto
        )
        XCTAssertEqual(snap.partsPlaintext, [p0Plain])
    }
}

private final class DeterministicBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data]
    init(_ chunks: [Data]) { self.chunks = chunks }
    func next(_ n: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard !chunks.isEmpty else {
            throw SyncCoreError.dataIntegrity(code: "TEST_RNG_EXHAUSTED", detail: "Ran out of deterministic bytes")
        }
        let c = chunks.removeFirst()
        precondition(c.count == n)
        return c
    }
}
