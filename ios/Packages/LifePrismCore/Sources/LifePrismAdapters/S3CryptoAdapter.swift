import CArgon2
import CryptoKit
import Foundation
import LifePrismShared
import Security
import SyncContext
import zlib

#if canImport(Darwin)
import Darwin
#endif

public final class S3CryptoAdapter: SyncCryptoPort, @unchecked Sendable {
    private let argon2Lock = NSLock()
    private let randBytes: @Sendable (Int) throws -> Data

    public init(randBytes: (@Sendable (Int) throws -> Data)? = nil) {
        self.randBytes = randBytes ?? { try Self.systemRandomBytes($0) }
    }

    public static func systemRandomBytes(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw SyncCoreError.dataIntegrity(
                code: "CSPRNG_FAILED",
                detail: "SecRandomCopyBytes failed with OSStatus \(status)"
            )
        }
        return Data(bytes)
    }

    public func sha256Hex(_ data: Data) -> String {
        LifePrismShared.sha256Hex(data)
    }

    // MARK: - Ed25519

    public func generateEd25519Keypair() throws -> (seed32B: Data, pubkey32B: Data) {
        let seed = try randBytes(32)
        let pub = try ed25519PubkeyFromSeed(seed)
        return (seed, pub)
    }

    public func ed25519PubkeyFromSeed(_ seed32B: Data) throws -> Data {
        guard seed32B.count == 32 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_LENGTH", detail: "Ed25519 seed must be 32 bytes")
        }
        do {
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed32B)
            return key.publicKey.rawRepresentation
        } catch {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY", detail: "Invalid Ed25519 seed")
        }
    }

    public func ed25519Sign(seed32B: Data, message: Data) throws -> Data {
        guard seed32B.count == 32 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_LENGTH", detail: "Ed25519 seed must be 32 bytes")
        }
        do {
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed32B)
            return try key.signature(for: message)
        } catch {
            throw SyncCoreError.dataIntegrity(code: "ED25519_SIGN_FAILED", detail: "Ed25519 sign failed")
        }
    }

    public func ed25519Verify(pubkey32B: Data, message: Data, signature64B: Data) -> Bool {
        guard pubkey32B.count == 32, signature64B.count == 64 else { return false }
        guard let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: pubkey32B) else {
            return false
        }
        return pub.isValidSignature(signature64B, for: message)
    }

    // MARK: - Recovery Key (128-bit Crockford Base32 + 2 deterministic check chars)

    private static let rkAlphabet: [UInt8] = Array(S3CryptoConstants.recoveryKeyAlphabet.utf8)
    private static let rkIndex: [UInt8: UInt8] = {
        var map: [UInt8: UInt8] = [:]
        for (i, ch) in rkAlphabet.enumerated() {
            map[ch] = UInt8(i)
        }
        return map
    }()

    private static func rkCheckChars(_ rk16B: Data) -> [UInt8] {
        var msg = S3CryptoConstants.recoveryKeyCheckDomain
        msg.append(rk16B)
        let digest = Array(SHA256.hash(data: msg))
        let c0 = rkAlphabet[Int(digest[0] >> 3)]
        let c1 = rkAlphabet[Int(((digest[0] & 0x07) << 2) | (digest[1] >> 6))]
        return [c0, c1]
    }

    public func generateRecoveryKey() throws -> (rk16B: Data, formatted: String) {
        let rk = try randBytes(S3CryptoConstants.recoveryKeyBytes)
        return (rk, try formatRecoveryKey(rk))
    }

    public func formatRecoveryKey(_ rk16B: Data) throws -> String {
        guard rk16B.count == S3CryptoConstants.recoveryKeyBytes else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RECOVERY_KEY", detail: "Recovery key must be 16 bytes")
        }
        // Extract 26 x 5-bit symbols from 128-bit big-endian integer shifted left by 2 bits (130 bits).
        let raw = Array(rk16B)
        var chars: [UInt8] = []
        chars.reserveCapacity(28)
        for symbolIdx in 0..<26 {
            let bitStart = symbolIdx * 5
            var val: UInt8 = 0
            for b in 0..<5 {
                let bitPos = bitStart + b
                let bit: UInt8
                if bitPos < 128 {
                    let byteIdx = bitPos / 8
                    let bitInByte = 7 - (bitPos % 8)
                    bit = (raw[byteIdx] >> bitInByte) & 1
                } else {
                    bit = 0 // low 2 zero padding bits
                }
                val = (val << 1) | bit
            }
            chars.append(Self.rkAlphabet[Int(val)])
        }
        chars.append(contentsOf: Self.rkCheckChars(rk16B))
        var formatted = S3CryptoConstants.recoveryKeyPrefix
        for g in 0..<7 {
            if g > 0 { formatted.append("-") }
            let start = g * 4
            formatted.append(String(decoding: chars[start..<(start + 4)], as: UTF8.self))
        }
        return formatted
    }

    public func parseRecoveryKey(_ formatted: String) throws -> Data {
        let rawBytes = Array(formatted.utf8)
        guard rawBytes.allSatisfy({ $0 < 128 }) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RECOVERY_KEY", detail: "Recovery key must be ASCII")
        }
        // Step 1: Strip ONLY allowed ASCII whitespace separators and uppercase ASCII.
        var stripped: [UInt8] = []
        stripped.reserveCapacity(rawBytes.count)
        for b in rawBytes {
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { continue }
            if b >= 97 && b <= 122 {
                stripped.append(b - 32)
            } else {
                stripped.append(b)
            }
        }
        let upper = String(decoding: stripped, as: UTF8.self)
        // Step 2: Strip mandatory LP2- / LP2 prefix BEFORE Crockford L->1 alias folding!
        let body: Substring
        if upper.hasPrefix("LP2-") {
            body = upper.dropFirst(4)
        } else if upper.hasPrefix("LP2") {
            body = upper.dropFirst(3)
        } else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RECOVERY_KEY_PREFIX", detail: "Missing LP2- prefix")
        }
        // Step 3: Strip ASCII hyphens only.
        var net: [UInt8] = []
        for b in body.utf8 {
            if b == 0x2D { continue } // '-'
            net.append(b)
        }
        guard net.count == S3CryptoConstants.recoveryKeyNetChars else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RECOVERY_KEY_LENGTH", detail: "Recovery key net length must be 28")
        }
        // Step 4: Fold I/L -> 1, O -> 0; reject U and illegal characters.
        var folded: [UInt8] = []
        folded.reserveCapacity(28)
        var values: [UInt8] = []
        values.reserveCapacity(28)
        for b in net {
            let mapped: UInt8
            if b == 0x49 || b == 0x4C { // 'I', 'L'
                mapped = 0x31 // '1'
            } else if b == 0x4F { // 'O'
                mapped = 0x30 // '0'
            } else {
                mapped = b
            }
            guard let idx = Self.rkIndex[mapped] else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_RECOVERY_KEY_CHAR", detail: "Illegal character in recovery key")
            }
            folded.append(mapped)
            values.append(idx)
        }
        // Step 5: Decode 26 symbols (130 bits), verify lowest 2 bits == 00.
        guard (values[25] & 0x03) == 0 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RECOVERY_KEY_PADDING", detail: "Trailing 2 padding bits must be zero")
        }
        var outBytes = [UInt8](repeating: 0, count: 16)
        for symbolIdx in 0..<26 {
            let v = values[symbolIdx]
            let bitStart = symbolIdx * 5
            for b in 0..<5 {
                let bitPos = bitStart + b
                if bitPos < 128 {
                    let bit = (v >> (4 - b)) & 1
                    let byteIdx = bitPos / 8
                    let bitInByte = 7 - (bitPos % 8)
                    outBytes[byteIdx] |= (bit << bitInByte)
                }
            }
        }
        let rk = Data(outBytes)
        let expectedChk = Self.rkCheckChars(rk)
        let actualChk = String(decoding: folded[26..<28], as: UTF8.self)
        let expectedChkStr = String(decoding: expectedChk, as: UTF8.self)
        guard constantTimeUTF8Equal(actualChk, expectedChkStr) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RECOVERY_KEY_CHECKSUM", detail: "Recovery key checksum mismatch")
        }
        return rk
    }

    // MARK: - KDF (NFKC un-trimmed passphrase -> raw HMAC-SHA256 -> Argon2id v0x13 via CArgon2)

    public static func computeKdfPreKey(rk16B: Data, passphrase: String?, salt32B: Data) throws -> Data {
        guard rk16B.count == S3CryptoConstants.recoveryKeyBytes else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_RECOVERY_KEY", detail: "rk16B must be 16 bytes")
        }
        guard salt32B.count == S3CryptoConstants.argon2idSaltLen else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_SALT", detail: "salt32B must be 32 bytes")
        }
        let passUtf8: Data
        if let p = passphrase, !p.isEmpty {
            // NFKC without auto-trimming whitespace!
            let normalized = p.precomposedStringWithCompatibilityMapping
            passUtf8 = Data(normalized.utf8)
            guard passUtf8.count <= S3CryptoConstants.maxPassphraseUtf8Bytes else {
                throw SyncCoreError.dataIntegrity(code: "PASSPHRASE_TOO_LONG", detail: "Passphrase exceeds 1024 UTF-8 bytes")
            }
        } else {
            passUtf8 = Data()
        }
        var msg = Data()
        msg.reserveCapacity(16 + 4 + passUtf8.count)
        msg.append(rk16B)
        var lenBE = UInt32(passUtf8.count).bigEndian
        withUnsafeBytes(of: &lenBE) { msg.append(contentsOf: $0) }
        msg.append(passUtf8)
        // Explicit raw HMAC-SHA256 (NOT HKDF.deriveKey!).
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: salt32B))
        return Data(mac)
    }

    /// Full-context RFC 9106 v0x13 Argon2id wrapper supporting optional `secret` and `ad` (serialized 1-at-a-time).
    public func deriveArgon2idRaw(
        password: Data,
        salt: Data,
        mKib: UInt32,
        t: UInt32,
        p: UInt32,
        dkLen: Int = 32,
        secret: Data? = nil,
        ad: Data? = nil
    ) throws -> Data {
        guard dkLen > 0 else {
            throw SyncCoreError.dataIntegrity(code: "KDF_PARAMS_OUT_OF_RANGE", detail: "dkLen must be > 0")
        }
        argon2Lock.lock()
        defer { argon2Lock.unlock() }

        #if os(iOS)
        let neededBytes = UInt64(mKib) * 1024
        let availBytes = UInt64(os_proc_available_memory())
        // Fail safely instead of letting jetsam kill the app or downgrading KDF params.
        if availBytes > 0 && neededBytes + (16 * 1024 * 1024) > availBytes {
            throw SyncCoreError.dataIntegrity(
                code: "S3_CRYPTO_INSUFFICIENT_MEMORY",
                detail: "Available memory (\(availBytes)) insufficient for Argon2id m_kib=\(mKib)"
            )
        }
        #endif

        var out = [UInt8](repeating: 0, count: dkLen)
        var pwdBuf = Array(password)
        var saltBuf = Array(salt)
        var secBuf = secret.map(Array.init) ?? []
        var adBuf = ad.map(Array.init) ?? []

        let rc: Int32 = out.withUnsafeMutableBytes { outRaw in
            pwdBuf.withUnsafeMutableBytes { pwdRaw in
                saltBuf.withUnsafeMutableBytes { saltRaw in
                    secBuf.withUnsafeMutableBytes { secRaw in
                        adBuf.withUnsafeMutableBytes { adRaw in
                            var ctx = argon2_context(
                                out: outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                outlen: UInt32(dkLen),
                                pwd: pwdRaw.isEmpty ? nil : pwdRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                pwdlen: UInt32(pwdRaw.count),
                                salt: saltRaw.isEmpty ? nil : saltRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                saltlen: UInt32(saltRaw.count),
                                secret: secRaw.isEmpty ? nil : secRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                secretlen: UInt32(secRaw.count),
                                ad: adRaw.isEmpty ? nil : adRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                adlen: UInt32(adRaw.count),
                                t_cost: t,
                                m_cost: mKib,
                                lanes: p,
                                threads: p,
                                version: UInt32(ARGON2_VERSION_13.rawValue),
                                allocate_cbk: nil,
                                free_cbk: nil,
                                flags: 0 // ARGON2_DEFAULT_FLAGS == UINT32_C(0)
                            )
                            return argon2_ctx(&ctx, Argon2_id)
                        }
                    }
                }
            }
        }
        // Best-effort scrub temporary password copy.
        for i in 0..<pwdBuf.count { pwdBuf[i] = 0 }

        if rc == ARGON2_MEMORY_ALLOCATION_ERROR.rawValue {
            throw SyncCoreError.dataIntegrity(
                code: "S3_CRYPTO_INSUFFICIENT_MEMORY",
                detail: "Argon2id memory allocation failed for m_kib=\(mKib)"
            )
        }
        guard rc == ARGON2_OK.rawValue else {
            throw SyncCoreError.dataIntegrity(
                code: "ARGON2ID_FAILED",
                detail: "Argon2id failed with code \(rc)"
            )
        }
        return Data(out)
    }

    public func deriveVaultKek(
        rk16B: Data,
        passphrase: String?,
        salt32B: Data,
        mKib: Int64,
        t: Int64,
        p: Int64
    ) throws -> Data {
        guard (S3CryptoConstants.argon2idMinMKib...S3CryptoConstants.argon2idMaxMKib).contains(mKib),
              (S3CryptoConstants.argon2idMinT...S3CryptoConstants.argon2idMaxT).contains(t),
              (S3CryptoConstants.argon2idMinP...S3CryptoConstants.argon2idMaxP).contains(p)
        else {
            throw SyncCoreError.dataIntegrity(code: "KDF_PARAMS_OUT_OF_RANGE", detail: "Argon2id params outside production whitelist")
        }
        let preKey = try Self.computeKdfPreKey(rk16B: rk16B, passphrase: passphrase, salt32B: salt32B)
        return try deriveArgon2idRaw(
            password: preKey,
            salt: salt32B,
            mKib: UInt32(mKib),
            t: UInt32(t),
            p: UInt32(p),
            dkLen: Int(S3CryptoConstants.argon2idDkLen)
        )
    }

    // MARK: - HKDF & AES-256-GCM Helpers

    private static func hkdfSha256(ikm: Data, salt: Data, info: Data, length: Int = 32) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: info,
            outputByteCount: length
        )
        return key.withUnsafeBytes { Data($0) }
    }

    private static func aesGcmEncryptSplit(
        key32B: Data,
        nonce12B: Data,
        plaintext: Data,
        aad: Data
    ) throws -> (ciphertext: Data, tag: Data) {
        guard key32B.count == 32, nonce12B.count == 12 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_LENGTH", detail: "AES-256-GCM requires 32B key and 12B nonce")
        }
        do {
            let nonce = try AES.GCM.Nonce(data: nonce12B)
            let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key32B), nonce: nonce, authenticating: aad)
            return (sealed.ciphertext, sealed.tag)
        } catch {
            throw SyncCoreError.dataIntegrity(code: "AEAD_ENCRYPT_FAILED", detail: "AES-256-GCM encrypt failed")
        }
    }

    private static func aesGcmDecryptSplit(
        key32B: Data,
        nonce12B: Data,
        ciphertext: Data,
        tag16B: Data,
        aad: Data
    ) throws -> Data {
        guard key32B.count == 32, nonce12B.count == 12, tag16B.count == 16 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_AEAD_INPUT", detail: "Invalid AES-256-GCM input lengths")
        }
        do {
            let nonce = try AES.GCM.Nonce(data: nonce12B)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag16B)
            return try AES.GCM.open(box, using: SymmetricKey(data: key32B), authenticating: aad)
        } catch {
            throw SyncCoreError.dataIntegrity(code: "AEAD_AUTH_FAILED", detail: "AES-256-GCM authentication tag verification failed")
        }
    }

    // MARK: - Vault Header Creation & Unwrapping

    public func createVaultHeader(
        rk16B: Data,
        passphrase: String?,
        protocolVersion: Int64,
        schemaVersion: Int64,
        registeredTablesHash: String,
        mKib: Int64 = S3CryptoConstants.argon2idDefaultMKib,
        t: Int64 = S3CryptoConstants.argon2idDefaultT,
        p: Int64 = S3CryptoConstants.argon2idDefaultP
    ) throws -> (VaultHeader, UnwrappedVaultSecrets) {
        var vidBytes = try randBytes(16)
        while vidBytes == Data(repeating: 0, count: 16) {
            vidBytes = try randBytes(16)
        }
        let vaultId = bytesToLowerHex(vidBytes)
        let vaultSalt = try randBytes(S3CryptoConstants.argon2idSaltLen)
        let rdk = try randBytes(32)
        let (adminSeed, adminPub) = try generateEd25519Keypair()

        let kdf = try KdfParams(
            mKib: mKib,
            t: t,
            p: p,
            saltB64: vaultSalt.base64EncodedString()
        )
        let kek = try deriveVaultKek(
            rk16B: rk16B,
            passphrase: passphrase,
            salt32B: vaultSalt,
            mKib: kdf.mKib,
            t: kdf.t,
            p: kdf.p
        )

        let dummyRdk = try WrappedKey(
            nonceB64: Data(repeating: 1, count: 12).base64EncodedString(),
            ciphertextB64: Data(repeating: 0, count: 32).base64EncodedString(),
            tagB64: Data(repeating: 0, count: 16).base64EncodedString()
        )
        let dummyAdm = try WrappedKey(
            nonceB64: Data(repeating: 2, count: 12).base64EncodedString(),
            ciphertextB64: Data(repeating: 0, count: 32).base64EncodedString(),
            tagB64: Data(repeating: 0, count: 16).base64EncodedString()
        )
        let draft = try VaultHeader(
            format: S3CryptoConstants.vaultFormat,
            vaultId: vaultId,
            protocolVersion: protocolVersion,
            schemaVersion: schemaVersion,
            registeredTablesHash: registeredTablesHash,
            vaultAdminPubkeyB64: adminPub.base64EncodedString(),
            kdf: kdf,
            wrappedRdk: dummyRdk,
            wrappedAdminKey: dummyAdm
        )
        let headerJcs = try draft.immutableHeaderJcsBytes()

        let nonceRdk = try randBytes(S3CryptoConstants.wrapNonceLen)
        var nonceAdmin = try randBytes(S3CryptoConstants.wrapNonceLen)
        while nonceAdmin == nonceRdk {
            nonceAdmin = try randBytes(S3CryptoConstants.wrapNonceLen)
        }

        var aadRdk = S3CryptoConstants.wrapAadRdkPrefix
        aadRdk.append(headerJcs)
        let (rdkCt, rdkTag) = try Self.aesGcmEncryptSplit(key32B: kek, nonce12B: nonceRdk, plaintext: rdk, aad: aadRdk)

        var aadAdm = S3CryptoConstants.wrapAadAdminPrefix
        aadAdm.append(headerJcs)
        let (admCt, admTag) = try Self.aesGcmEncryptSplit(key32B: kek, nonce12B: nonceAdmin, plaintext: adminSeed, aad: aadAdm)

        let header = try VaultHeader(
            format: draft.format,
            vaultId: draft.vaultId,
            protocolVersion: draft.protocolVersion,
            schemaVersion: draft.schemaVersion,
            registeredTablesHash: draft.registeredTablesHash,
            vaultAdminPubkeyB64: draft.vaultAdminPubkeyB64,
            kdf: draft.kdf,
            wrappedRdk: try WrappedKey(
                nonceB64: nonceRdk.base64EncodedString(),
                ciphertextB64: rdkCt.base64EncodedString(),
                tagB64: rdkTag.base64EncodedString()
            ),
            wrappedAdminKey: try WrappedKey(
                nonceB64: nonceAdmin.base64EncodedString(),
                ciphertextB64: admCt.base64EncodedString(),
                tagB64: admTag.base64EncodedString()
            )
        )
        let secrets = try UnwrappedVaultSecrets(
            vaultId: vaultId,
            rdk: rdk,
            vaultAdminSeed: adminSeed,
            vaultAdminPubkey: adminPub
        )
        return (header, secrets)
    }

    public func unwrapVaultKeys(
        header: VaultHeader,
        rk16B: Data,
        passphrase: String?
    ) throws -> UnwrappedVaultSecrets {
        guard header.wrappedRdk.nonceBytes != header.wrappedAdminKey.nonceBytes else {
            throw SyncCoreError.dataIntegrity(code: "CRYPTO_NONCE_REUSE_DETECTED", detail: "Duplicate wrap nonces")
        }
        let kek = try deriveVaultKek(
            rk16B: rk16B,
            passphrase: passphrase,
            salt32B: header.kdf.saltBytes,
            mKib: header.kdf.mKib,
            t: header.kdf.t,
            p: header.kdf.p
        )
        let headerJcs = try header.immutableHeaderJcsBytes()
        var aadRdk = S3CryptoConstants.wrapAadRdkPrefix
        aadRdk.append(headerJcs)
        let rdk = try Self.aesGcmDecryptSplit(
            key32B: kek,
            nonce12B: header.wrappedRdk.nonceBytes,
            ciphertext: header.wrappedRdk.ciphertextBytes,
            tag16B: header.wrappedRdk.tagBytes,
            aad: aadRdk
        )
        var aadAdm = S3CryptoConstants.wrapAadAdminPrefix
        aadAdm.append(headerJcs)
        let adminSeed = try Self.aesGcmDecryptSplit(
            key32B: kek,
            nonce12B: header.wrappedAdminKey.nonceBytes,
            ciphertext: header.wrappedAdminKey.ciphertextBytes,
            tag16B: header.wrappedAdminKey.tagBytes,
            aad: aadAdm
        )
        let derivedPub = try ed25519PubkeyFromSeed(adminSeed)
        guard constantTimeBytesEqual(derivedPub, header.vaultAdminPubkeyBytes) else {
            throw SyncCoreError.dataIntegrity(code: "VAULT_ADMIN_PUBKEY_MISMATCH", detail: "Unwrapped admin key mismatches vault header")
        }
        return try UnwrappedVaultSecrets(
            vaultId: header.vaultId,
            rdk: rdk,
            vaultAdminSeed: adminSeed,
            vaultAdminPubkey: derivedPub
        )
    }

    // MARK: - RFC 1950 Streaming zlib via system libz (strict Z_STREAM_END + avail_in == 0 + hard cap)

    public static func zlibCompressRFC1950(_ input: Data) throws -> Data {
        var stream = z_stream()
        let initRc = deflateInit_(&stream, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRc == Z_OK else {
            throw SyncCoreError.dataIntegrity(code: "ZLIB_COMPRESS_FAILED", detail: "deflateInit failed (\(initRc))")
        }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var outBuf = [UInt8](repeating: 0, count: chunkSize)
        var inBytes = Array(input)

        let status: Int32 = inBytes.withUnsafeMutableBytes { inRaw in
            stream.next_in = inRaw.baseAddress?.assumingMemoryBound(to: Bytef.self)
            stream.avail_in = uInt(inRaw.count)
            var rc: Int32 = Z_OK
            repeat {
                rc = outBuf.withUnsafeMutableBytes { outRaw in
                    stream.next_out = outRaw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                    stream.avail_out = uInt(chunkSize)
                    let r = deflate(&stream, Z_FINISH)
                    let produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        output.append(outRaw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: produced)
                    }
                    return r
                }
            } while rc == Z_OK || rc == Z_BUF_ERROR
            return rc
        }
        guard status == Z_STREAM_END else {
            throw SyncCoreError.dataIntegrity(code: "ZLIB_COMPRESS_FAILED", detail: "deflate did not reach Z_STREAM_END (\(status))")
        }
        return output
    }

    public static func zlibDecompressBoundedRFC1950(_ compressed: Data, maxOutputBytes: Int) throws -> Data {
        guard !compressed.isEmpty else {
            throw SyncCoreError.dataIntegrity(code: "LPE2_INVALID_ZLIB_STREAM", detail: "Empty zlib stream")
        }
        var stream = z_stream()
        let initRc = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRc == Z_OK else {
            throw SyncCoreError.dataIntegrity(code: "LPE2_INVALID_ZLIB_STREAM", detail: "inflateInit failed (\(initRc))")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var outBuf = [UInt8](repeating: 0, count: chunkSize)
        var inBytes = Array(compressed)

        var reachedEnd = false
        var remainingIn: uInt = 0
        var lastRc: Int32 = Z_OK
        var limitExceeded = false

        inBytes.withUnsafeMutableBytes { inRaw in
            stream.next_in = inRaw.baseAddress?.assumingMemoryBound(to: Bytef.self)
            stream.avail_in = uInt(inRaw.count)

            while true {
                let remainingAllowance = maxOutputBytes - output.count
                // Allow reading at most remainingAllowance + 1 bytes so we immediately detect overflow!
                let stepOut = min(chunkSize, remainingAllowance + 1)
                let rc: Int32 = outBuf.withUnsafeMutableBytes { outRaw in
                    stream.next_out = outRaw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                    stream.avail_out = uInt(stepOut)
                    let r = inflate(&stream, Z_NO_FLUSH)
                    let produced = stepOut - Int(stream.avail_out)
                    if produced > 0 {
                        if output.count + produced > maxOutputBytes {
                            limitExceeded = true
                        } else {
                            output.append(outRaw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: produced)
                        }
                    }
                    return r
                }
                lastRc = rc
                if limitExceeded {
                    break
                }
                if rc == Z_STREAM_END {
                    reachedEnd = true
                    remainingIn = stream.avail_in
                    break
                }
                if rc == Z_NEED_DICT || rc != Z_OK {
                    break
                }
                if stream.avail_in == 0 && stream.avail_out > 0 {
                    // Truncated stream (neither Z_STREAM_END nor more input).
                    break
                }
            }
        }

        if limitExceeded {
            throw SyncCoreError.dataIntegrity(
                code: "LPE2_DECOMPRESS_LIMIT_EXCEEDED",
                detail: "LPE2 decompressed payload exceeds hard limit \(maxOutputBytes)"
            )
        }
        guard reachedEnd, lastRc == Z_STREAM_END, remainingIn == 0, stream.total_in == uLong(compressed.count) else {
            throw SyncCoreError.dataIntegrity(
                code: "LPE2_INVALID_ZLIB_STREAM",
                detail: "Truncated, concatenated, or trailing-byte RFC 1950 zlib stream"
            )
        }
        return output
    }

    // MARK: - Blinded Blob Key & LPE2 Envelope

    public func computeBlindedBlobRelKey(vaultId: String, plainSha256: String, rdk: Data) throws -> String {
        let vidHex = try requireHex32(vaultId, field: "vault_id")
        let checkedSha = try validateSha256(plainSha256, code: "INVALID_SHA256")
        guard rdk.count == 32 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_LENGTH", detail: "rdk must be 32 bytes")
        }
        let macKey = Self.hkdfSha256(
            ikm: rdk,
            salt: try hexToBytes(vidHex),
            info: S3CryptoConstants.hkdfInfoBlobPathMac,
            length: 32
        )
        let mac = HMAC<SHA256>.authenticationCode(for: Data(checkedSha.utf8), using: SymmetricKey(data: macKey))
        return "blobs/\(bytesToLowerHex(Data(mac))).lpb"
    }

    public func parseLpe2Header(_ envelopeBytes: Data) throws -> LPE2Header {
        let total = envelopeBytes.count
        guard total >= S3CryptoConstants.lpe2MinEnvelopeLen && total <= S3CryptoConstants.lpe2MaxEnvelopeLen else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPE2_LENGTH", detail: "LPE2 envelope length \(total) out of bounds")
        }
        let rawHeader = envelopeBytes.subdata(in: 0..<S3CryptoConstants.lpe2HeaderLen)
        guard rawHeader.subdata(in: 0..<4) == S3CryptoConstants.lpe2Magic else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPE2", detail: "Invalid LPE2 magic")
        }
        let flags = rawHeader[4]
        let signerKind = rawHeader[5]
        let slotHex = bytesToLowerHex(rawHeader.subdata(in: 6..<22))
        let objSalt = rawHeader.subdata(in: 22..<38)
        let nonce = rawHeader.subdata(in: 38..<50)
        return try LPE2Header(
            flags: flags,
            signerKind: signerKind,
            signerSlotIdHex: slotHex,
            objSalt: objSalt,
            nonce: nonce,
            rawHeader: rawHeader
        )
    }

    private static func lpe2Aad(vaultId16B: Data, relKeyUtf8: Data, header50B: Data) -> Data {
        var out = S3CryptoConstants.lpe2AadPrefix
        out.append(vaultId16B)
        var lenBE = UInt16(relKeyUtf8.count).bigEndian
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        out.append(relKeyUtf8)
        out.append(header50B)
        return out
    }

    private static func lpe2SigMsg(vaultId16B: Data, relKeyUtf8: Data, bodyWithoutSig: Data) -> Data {
        var out = S3CryptoConstants.lpe2SigPrefix
        out.append(vaultId16B)
        var lenBE = UInt16(relKeyUtf8.count).bigEndian
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        out.append(relKeyUtf8)
        out.append(contentsOf: SHA256.hash(data: bodyWithoutSig))
        return out
    }

    public func sealLpe2Preformatted(
        bodyPayload: Data,
        flags: UInt8,
        vaultId: String,
        relKey: String,
        signerKind: UInt8,
        signerSlotIdHex: String,
        signingSeed32B: Data,
        rdk: Data
    ) throws -> Data {
        let vidHex = try requireHex32(vaultId, field: "vault_id")
        let relKeyUtf8 = try validateS3RelKey(relKey)
        guard rdk.count == 32 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_LENGTH", detail: "rdk must be 32 bytes")
        }
        guard flags == S3CryptoConstants.lpe2FlagNone || flags == S3CryptoConstants.lpe2FlagZlib else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPE2", detail: "Unsupported LPE2 flags")
        }
        guard bodyPayload.count <= S3CryptoConstants.lpe2MaxPlaintextLen else {
            throw SyncCoreError.dataIntegrity(code: "LPE2_PAYLOAD_TOO_LARGE", detail: "LPE2 payload exceeds max ceiling")
        }
        let slotBytes: Data
        if signerKind == S3CryptoConstants.lpe2SignerAdmin {
            guard signerSlotIdHex == S3CryptoConstants.lpe2AdminSlotHex else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_LPE2", detail: "Admin LPE2 requires all-zero slot")
            }
            slotBytes = Data(repeating: 0, count: 16)
        } else if signerKind == S3CryptoConstants.lpe2SignerDevice {
            slotBytes = try hexToBytes(try requireHex32(signerSlotIdHex, field: "signer_slot_id"))
        } else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPE2", detail: "Unsupported signer_kind")
        }

        let objSalt = try randBytes(16)
        let nonce = try randBytes(12)
        var header50B = S3CryptoConstants.lpe2Magic
        header50B.append(flags)
        header50B.append(signerKind)
        header50B.append(slotBytes)
        header50B.append(objSalt)
        header50B.append(nonce)

        let vaultId16B = try hexToBytes(vidHex)
        let objKey = Self.hkdfSha256(ikm: rdk, salt: objSalt, info: S3CryptoConstants.hkdfInfoObjAead, length: 32)
        let aad = Self.lpe2Aad(vaultId16B: vaultId16B, relKeyUtf8: relKeyUtf8, header50B: header50B)
        let (ct, tag) = try Self.aesGcmEncryptSplit(key32B: objKey, nonce12B: nonce, plaintext: bodyPayload, aad: aad)
        var withoutSig = header50B
        withoutSig.append(ct)
        withoutSig.append(tag)
        let sig = try ed25519Sign(
            seed32B: signingSeed32B,
            message: Self.lpe2SigMsg(vaultId16B: vaultId16B, relKeyUtf8: relKeyUtf8, bodyWithoutSig: withoutSig)
        )
        var envelope = withoutSig
        envelope.append(sig)
        guard envelope.count <= S3CryptoConstants.lpe2MaxEnvelopeLen else {
            throw SyncCoreError.dataIntegrity(code: "LPE2_PAYLOAD_TOO_LARGE", detail: "Sealed LPE2 exceeds max ceiling")
        }
        return envelope
    }

    public func sealLpe2(
        plaintext: Data,
        vaultId: String,
        relKey: String,
        signerKind: UInt8,
        signerSlotIdHex: String,
        signingSeed32B: Data,
        rdk: Data,
        compress: Bool = true
    ) throws -> Data {
        guard plaintext.count <= S3CryptoConstants.lpe2MaxPlaintextLen else {
            throw SyncCoreError.dataIntegrity(code: "LPE2_PAYLOAD_TOO_LARGE", detail: "Plaintext exceeds LPE2 limit")
        }
        var flags = S3CryptoConstants.lpe2FlagNone
        var payload = plaintext
        if compress && !plaintext.isEmpty {
            let compressed = try Self.zlibCompressRFC1950(plaintext)
            if compressed.count < plaintext.count && compressed.count <= S3CryptoConstants.lpe2MaxPlaintextLen {
                flags = S3CryptoConstants.lpe2FlagZlib
                payload = compressed
            }
        }
        return try sealLpe2Preformatted(
            bodyPayload: payload,
            flags: flags,
            vaultId: vaultId,
            relKey: relKey,
            signerKind: signerKind,
            signerSlotIdHex: signerSlotIdHex,
            signingSeed32B: signingSeed32B,
            rdk: rdk
        )
    }

    public func openLpe2(
        envelopeBytes: Data,
        vaultId: String,
        relKey: String,
        expectedSignerKind: UInt8,
        expectedSignerSlotIdHex: String,
        signerPubkey32B: Data,
        rdk: Data
    ) throws -> (LPE2Header, Data) {
        let vidHex = try requireHex32(vaultId, field: "vault_id")
        let relKeyUtf8 = try validateS3RelKey(relKey)
        guard rdk.count == 32 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_LENGTH", detail: "rdk must be 32 bytes")
        }
        let header = try parseLpe2Header(envelopeBytes)
        guard header.signerKind == expectedSignerKind,
              header.signerSlotIdHex == expectedSignerSlotIdHex
        else {
            throw SyncCoreError.dataIntegrity(code: "LPE2_SIGNER_MISMATCH", detail: "LPE2 signer mismatch")
        }

        let vaultId16B = try hexToBytes(vidHex)
        let sigStart = envelopeBytes.count - S3CryptoConstants.lpe2SigLen
        let withoutSig = envelopeBytes.subdata(in: 0..<sigStart)
        let sig = envelopeBytes.subdata(in: sigStart..<envelopeBytes.count)

        // Verify Ed25519 signature FIRST before AEAD decrypt or zlib decompress!
        let sigMsg = Self.lpe2SigMsg(vaultId16B: vaultId16B, relKeyUtf8: relKeyUtf8, bodyWithoutSig: withoutSig)
        guard ed25519Verify(pubkey32B: signerPubkey32B, message: sigMsg, signature64B: sig) else {
            throw SyncCoreError.dataIntegrity(code: "LPE2_SIG_INVALID", detail: "LPE2 Ed25519 signature invalid")
        }

        let tagStart = withoutSig.count - S3CryptoConstants.lpe2TagLen
        let ct = withoutSig.subdata(in: S3CryptoConstants.lpe2HeaderLen..<tagStart)
        let tag = withoutSig.subdata(in: tagStart..<withoutSig.count)
        guard ct.count <= S3CryptoConstants.lpe2MaxPlaintextLen else {
            throw SyncCoreError.dataIntegrity(code: "LPE2_PAYLOAD_TOO_LARGE", detail: "LPE2 ciphertext too large")
        }
        let objKey = Self.hkdfSha256(ikm: rdk, salt: header.objSalt, info: S3CryptoConstants.hkdfInfoObjAead, length: 32)
        let aad = Self.lpe2Aad(vaultId16B: vaultId16B, relKeyUtf8: relKeyUtf8, header50B: header.rawHeader)
        let rawPayload = try Self.aesGcmDecryptSplit(key32B: objKey, nonce12B: header.nonce, ciphertext: ct, tag16B: tag, aad: aad)

        let plaintext: Data
        if header.isCompressed {
            plaintext = try Self.zlibDecompressBoundedRFC1950(rawPayload, maxOutputBytes: S3CryptoConstants.lpe2MaxPlaintextLen)
        } else {
            guard rawPayload.count <= S3CryptoConstants.lpe2MaxPlaintextLen else {
                throw SyncCoreError.dataIntegrity(code: "LPE2_PAYLOAD_TOO_LARGE", detail: "LPE2 plaintext exceeds ceiling")
            }
            plaintext = rawPayload
        }
        return (header, plaintext)
    }

    // MARK: - LPB2 Streaming Blob Encryption & Decryption

    private static func lpb2HeaderBytes(
        plainChunkSize: UInt32,
        totalPlainSize: UInt64,
        blobSalt16B: Data,
        noncePrefix8B: Data
    ) -> Data {
        var out = S3CryptoConstants.lpb2Magic
        var pcsBE = plainChunkSize.bigEndian
        var tpsBE = totalPlainSize.bigEndian
        withUnsafeBytes(of: &pcsBE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &tpsBE) { out.append(contentsOf: $0) }
        out.append(blobSalt16B)
        out.append(noncePrefix8B)
        out.append(S3CryptoConstants.lpb2ReservedBytes)
        return out
    }

    private static func lpb2ChunkAad(
        vaultId16B: Data,
        relKeyUtf8: Data,
        header48B: Data,
        chunkIndex: UInt32,
        isFinal: Bool
    ) -> Data {
        var out = S3CryptoConstants.lpb2AadPrefix
        out.append(vaultId16B)
        var lenBE = UInt16(relKeyUtf8.count).bigEndian
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        out.append(relKeyUtf8)
        out.append(header48B)
        var idxBE = chunkIndex.bigEndian
        withUnsafeBytes(of: &idxBE) { out.append(contentsOf: $0) }
        out.append(isFinal ? 1 : 0)
        return out
    }

    public func createLpb2UploadPlan(
        vaultId: String,
        plainSha256: String,
        totalPlainSize: Int64,
        rdk: Data
    ) throws -> LPB2UploadPlan {
        guard totalPlainSize >= 0 && totalPlainSize <= S3CryptoConstants.lpb2MaxBlobBytes else {
            throw SyncCoreError.dataIntegrity(code: "LPB2_SIZE_LIMIT", detail: "Blob size exceeds 512 MiB")
        }
        let relKey = try computeBlindedBlobRelKey(vaultId: vaultId, plainSha256: plainSha256, rdk: rdk)
        let blobSalt = try randBytes(16)
        let noncePrefix = try randBytes(8)
        let pcs = Int64(S3CryptoConstants.lpb2PlainChunkSize)
        let chunkCount: Int64 = totalPlainSize == 0 ? 1 : (totalPlainSize + pcs - 1) / pcs
        let headerBytes = Self.lpb2HeaderBytes(
            plainChunkSize: S3CryptoConstants.lpb2PlainChunkSize,
            totalPlainSize: UInt64(totalPlainSize),
            blobSalt16B: blobSalt,
            noncePrefix8B: noncePrefix
        )
        return try LPB2UploadPlan(
            vaultId: vaultId,
            plainSha256: plainSha256,
            totalPlainSize: totalPlainSize,
            relKey: relKey,
            plainChunkSize: S3CryptoConstants.lpb2PlainChunkSize,
            chunkCount: chunkCount,
            expectedCiphertextSize: Int64(S3CryptoConstants.lpb2HeaderLen) + totalPlainSize + Int64(S3CryptoConstants.lpb2TagLen) * chunkCount,
            blobSalt: blobSalt,
            noncePrefix: noncePrefix,
            headerBytes: headerBytes
        )
    }

    private func encryptLpb2Chunk(
        plan: LPB2UploadPlan,
        blobKey: Data,
        chunkIndex: UInt32,
        plainChunk: Data
    ) throws -> Data {
        let isFinal = Int64(chunkIndex) == plan.chunkCount - 1
        var nonce12B = plan.noncePrefix
        var idxBE = chunkIndex.bigEndian
        withUnsafeBytes(of: &idxBE) { nonce12B.append(contentsOf: $0) }
        let aad = Self.lpb2ChunkAad(
            vaultId16B: try hexToBytes(plan.vaultId),
            relKeyUtf8: Data(plan.relKey.utf8),
            header48B: plan.headerBytes,
            chunkIndex: chunkIndex,
            isFinal: isFinal
        )
        let (ct, tag) = try Self.aesGcmEncryptSplit(key32B: blobKey, nonce12B: nonce12B, plaintext: plainChunk, aad: aad)
        var out = Data()
        out.reserveCapacity(ct.count + tag.count)
        out.append(ct)
        out.append(tag)
        return out
    }

    private static func readExact(_ reader: BinaryReaderPort, count: Int) throws -> Data {
        if count == 0 { return Data() }
        var buf = Data()
        buf.reserveCapacity(count)
        while buf.count < count {
            let piece = try reader.read(maxBytes: count - buf.count)
            if piece.isEmpty { break }
            buf.append(piece)
        }
        return buf
    }

    public func encryptLpb2Stream(
        plan: LPB2UploadPlan,
        reader: BinaryReaderPort,
        writer: BinaryWriterPort,
        rdk: Data
    ) throws -> Int64 {
        guard rdk.count == 32 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_LENGTH", detail: "rdk must be 32 bytes")
        }
        let blobKey = Self.hkdfSha256(ikm: rdk, salt: plan.blobSalt, info: S3CryptoConstants.hkdfInfoBlobAead, length: 32)
        try writer.write(plan.headerBytes)
        var totalWritten = Int64(S3CryptoConstants.lpb2HeaderLen)
        var hasher = SHA256()
        var totalRead: Int64 = 0

        if plan.totalPlainSize == 0 {
            let extra = try Self.readExact(reader, count: 1)
            guard extra.isEmpty else {
                throw SyncCoreError.dataIntegrity(code: "LPB2_SOURCE_MISMATCH", detail: "Extra bytes on 0B blob")
            }
            let ctTag = try encryptLpb2Chunk(plan: plan, blobKey: blobKey, chunkIndex: 0, plainChunk: Data())
            try writer.write(ctTag)
            totalWritten += Int64(ctTag.count)
        } else {
            for idx in 0..<plan.chunkCount {
                let expectedLen = Int(min(Int64(plan.plainChunkSize), plan.totalPlainSize - totalRead))
                let plainChunk = try Self.readExact(reader, count: expectedLen)
                guard plainChunk.count == expectedLen else {
                    throw SyncCoreError.dataIntegrity(code: "LPB2_SOURCE_MISMATCH", detail: "Source shorter than plan")
                }
                totalRead += Int64(plainChunk.count)
                hasher.update(data: plainChunk)
                let ctTag = try encryptLpb2Chunk(plan: plan, blobKey: blobKey, chunkIndex: UInt32(idx), plainChunk: plainChunk)
                try writer.write(ctTag)
                totalWritten += Int64(ctTag.count)
            }
            guard (try Self.readExact(reader, count: 1)).isEmpty else {
                throw SyncCoreError.dataIntegrity(code: "LPB2_SOURCE_MISMATCH", detail: "Extra trailing bytes in source")
            }
        }
        let actualSha = bytesToLowerHex(Data(hasher.finalize()))
        guard constantTimeUTF8Equal(actualSha, plan.plainSha256) else {
            throw SyncCoreError.dataIntegrity(code: "LPB2_SOURCE_MISMATCH", detail: "Source SHA-256 mismatches plan")
        }
        guard totalWritten == plan.expectedCiphertextSize else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Ciphertext output size mismatch")
        }
        return totalWritten
    }

    public func encryptLpb2Part(
        plan: LPB2UploadPlan,
        plainPartBytes: Data,
        partNumber: Int,
        chunksPerPart: Int,
        rdk: Data
    ) throws -> Data {
        guard partNumber >= 1 && chunksPerPart >= 1 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Invalid multipart indices")
        }
        let startChunk = Int64(partNumber - 1) * Int64(chunksPerPart)
        guard startChunk < plan.chunkCount else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "partNumber out of range")
        }
        let endChunk = min(startChunk + Int64(chunksPerPart), plan.chunkCount)
        let expectedPlainLen: Int
        if plan.totalPlainSize == 0 {
            expectedPlainLen = 0
        } else {
            let pStart = startChunk * Int64(plan.plainChunkSize)
            let pEnd = min(endChunk * Int64(plan.plainChunkSize), plan.totalPlainSize)
            expectedPlainLen = Int(pEnd - pStart)
        }
        guard plainPartBytes.count == expectedPlainLen else {
            throw SyncCoreError.dataIntegrity(code: "LPB2_SOURCE_MISMATCH", detail: "Part plaintext length mismatch")
        }
        let blobKey = Self.hkdfSha256(ikm: rdk, salt: plan.blobSalt, info: S3CryptoConstants.hkdfInfoBlobAead, length: 32)
        var out = Data()
        if partNumber == 1 {
            out.append(plan.headerBytes)
        }
        var offset = 0
        for idx in startChunk..<endChunk {
            let chunkPlain: Data
            if plan.totalPlainSize == 0 {
                chunkPlain = Data()
            } else {
                let len = min(Int(plan.plainChunkSize), plainPartBytes.count - offset)
                chunkPlain = plainPartBytes.subdata(in: offset..<(offset + len))
                offset += len
            }
            out.append(try encryptLpb2Chunk(plan: plan, blobKey: blobKey, chunkIndex: UInt32(idx), plainChunk: chunkPlain))
        }
        return out
    }

    public func decryptLpb2Stream(
        reader: BinaryReaderPort,
        writer: BinaryWriterPort,
        vaultId: String,
        relKey: String,
        expectedPlainSha256: String,
        expectedPlainSize: Int64,
        expectedPartition: String,
        rdk: Data
    ) throws -> VerifiedBlobResult {
        let vidHex = try requireHex32(vaultId, field: "vault_id")
        let relKeyUtf8 = try validateS3RelKey(relKey)
        let checkedSha = try validateSha256(expectedPlainSha256, code: "INVALID_LPB2")
        guard !expectedPartition.isEmpty, expectedPartition.utf8.allSatisfy({ $0 < 128 }) else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Invalid expectedPartition")
        }
        guard expectedPlainSize >= 0 && expectedPlainSize <= S3CryptoConstants.lpb2MaxBlobBytes else {
            throw SyncCoreError.dataIntegrity(code: "LPB2_SIZE_LIMIT", detail: "expectedPlainSize exceeds 512 MiB")
        }
        guard rdk.count == 32 else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_KEY_LENGTH", detail: "rdk must be 32 bytes")
        }

        // 1. Bind relKey to blinded HMAC of authenticated expectedPlainSha256.
        let expectedRelKey = try computeBlindedBlobRelKey(vaultId: vidHex, plainSha256: checkedSha, rdk: rdk)
        guard constantTimeUTF8Equal(relKey, expectedRelKey) else {
            throw SyncCoreError.dataIntegrity(code: "LPB2_KEY_MISMATCH", detail: "LPB2 rel_key mismatches blinded HMAC")
        }

        // 2. Validate 48B header without allocating based on untrusted header fields.
        let header48B = try Self.readExact(reader, count: S3CryptoConstants.lpb2HeaderLen)
        guard header48B.count == S3CryptoConstants.lpb2HeaderLen,
              header48B.subdata(in: 0..<4) == S3CryptoConstants.lpb2Magic
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Invalid or truncated LPB2 header")
        }
        let plainChunkSize = header48B.readBigEndianUInt32(at: 4)
        let totalPlainSize = header48B.readBigEndianUInt64(at: 8)
        let blobSalt = header48B.subdata(in: 16..<32)
        let noncePrefix = header48B.subdata(in: 32..<40)
        let reserved = header48B.subdata(in: 40..<48)

        guard plainChunkSize == S3CryptoConstants.lpb2PlainChunkSize,
              reserved == S3CryptoConstants.lpb2ReservedBytes
        else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Invalid LPB2 chunk size or non-zero reserved bytes")
        }
        guard totalPlainSize == UInt64(expectedPlainSize) else {
            throw SyncCoreError.dataIntegrity(code: "LPB2_SIZE_MISMATCH", detail: "LPB2 header size mismatches expectedPlainSize")
        }

        let pcs = Int64(S3CryptoConstants.lpb2PlainChunkSize)
        let chunkCount: Int64 = expectedPlainSize == 0 ? 1 : (expectedPlainSize + pcs - 1) / pcs
        guard chunkCount >= 1 && chunkCount <= S3CryptoConstants.lpb2MaxChunks else {
            throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "LPB2 chunk count overflow")
        }

        let vaultId16B = try hexToBytes(vidHex)
        let blobKey = Self.hkdfSha256(ikm: rdk, salt: blobSalt, info: S3CryptoConstants.hkdfInfoBlobAead, length: 32)
        var hasher = SHA256()
        var totalPlainOut: Int64 = 0
        var totalCtIn: Int64 = Int64(S3CryptoConstants.lpb2HeaderLen)

        for idx in 0..<chunkCount {
            let isFinal = idx == chunkCount - 1
            let expectedChunkPlain: Int = expectedPlainSize == 0 ? 0 : Int(min(pcs, expectedPlainSize - totalPlainOut))
            let ctTagLen = expectedChunkPlain + S3CryptoConstants.lpb2TagLen
            let ctTag = try Self.readExact(reader, count: ctTagLen)
            guard ctTag.count == ctTagLen else {
                throw SyncCoreError.dataIntegrity(code: "LPB2_TRUNCATED", detail: "Truncated LPB2 chunk \(idx)")
            }
            totalCtIn += Int64(ctTag.count)
            let ct = ctTag.subdata(in: 0..<expectedChunkPlain)
            let tag = ctTag.subdata(in: expectedChunkPlain..<ctTagLen)
            var nonce12B = noncePrefix
            var idxBE = UInt32(idx).bigEndian
            withUnsafeBytes(of: &idxBE) { nonce12B.append(contentsOf: $0) }
            let aad = Self.lpb2ChunkAad(
                vaultId16B: vaultId16B,
                relKeyUtf8: relKeyUtf8,
                header48B: header48B,
                chunkIndex: UInt32(idx),
                isFinal: isFinal
            )
            let plainChunk = try Self.aesGcmDecryptSplit(key32B: blobKey, nonce12B: nonce12B, ciphertext: ct, tag16B: tag, aad: aad)
            guard plainChunk.count == expectedChunkPlain else {
                throw SyncCoreError.dataIntegrity(code: "INVALID_LPB2", detail: "Decrypted chunk length mismatch")
            }
            if !plainChunk.isEmpty {
                hasher.update(data: plainChunk)
                try writer.write(plainChunk)
                totalPlainOut += Int64(plainChunk.count)
            }
        }

        guard (try Self.readExact(reader, count: 1)).isEmpty else {
            throw SyncCoreError.dataIntegrity(code: "LPB2_TRAILING_BYTES", detail: "Trailing bytes after LPB2 final chunk")
        }
        let expectedCtTotal = Int64(S3CryptoConstants.lpb2HeaderLen) + expectedPlainSize + Int64(S3CryptoConstants.lpb2TagLen) * chunkCount
        guard totalCtIn == expectedCtTotal && totalPlainOut == expectedPlainSize else {
            throw SyncCoreError.dataIntegrity(code: "LPB2_SIZE_MISMATCH", detail: "LPB2 total length mismatch")
        }
        let actualSha = bytesToLowerHex(Data(hasher.finalize()))
        guard constantTimeUTF8Equal(actualSha, checkedSha) else {
            throw SyncCoreError.dataIntegrity(code: "LPB2_SHA256_MISMATCH", detail: "LPB2 decrypted SHA-256 mismatch")
        }
        return VerifiedBlobResult(
            relKey: relKey,
            partition: expectedPartition,
            plainSha256: checkedSha,
            plainSize: totalPlainOut,
            ciphertextSize: totalCtIn,
            chunkCount: chunkCount
        )
    }
}

private func constantTimeBytesEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for (x, y) in zip(a, b) {
        diff |= x ^ y
    }
    return diff == 0
}

private extension Data {
    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        (UInt32(self[offset]) << 24)
            | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8)
            | UInt32(self[offset + 3])
    }

    func readBigEndianUInt64(at offset: Int) -> UInt64 {
        (UInt64(readBigEndianUInt32(at: offset)) << 32)
            | UInt64(readBigEndianUInt32(at: offset + 4))
    }
}
