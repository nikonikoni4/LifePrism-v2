import Foundation
import LifePrismAdapters
import LifePrismShared
import SyncContext

struct TransferBinding: Equatable, Sendable {
    let vault: String
    let etag: String
    let local: RosterDeviceEntry
    let peer: RosterDeviceEntry
    let keyRef: String

    static func current(_ app: AppContainer) throws -> Self? {
        guard let state = try app.s3StateStore.getState(), let vault = state.vaultId,
              state.initState == .ready, !state.readOnlyRestoreOnly, state.remoteHaltReason == nil,
              state.handoverFreezeState == .none, let slot = state.localSlotId, let ref = state.keyRef,
              let cp = try app.s3StateStore.getRosterCheckpoint(vaultId: vault),
              let etag = cp.etag, !etag.isEmpty else { return nil }
        let roster = cp.checkpoint.verifiedRoster
        guard let local = roster.deviceBySlot(slot), local.instanceId == app.instanceId, local.status == .active,
              local.role == .mobileClient, let peer = roster.deviceBySlot(roster.activePrimarySlotId),
              peer.role == .windowsPrimary, peer.status == .active else { return nil }
        return Self(vault: vault, etag: etag, local: local, peer: peer, keyRef: ref)
    }
}

/// The transport namespace is distinct from business data. Every object is signed by its writer.
struct TransferRelay: Sendable {
    let binding: TransferBinding
    let client: S3Client
    let seed: Data
    let rdk: Data
    let crypto: S3CryptoAdapter
    let valid: @Sendable () throws -> Bool
    private var peer: String { binding.peer.slotId }
    private var local: String { binding.local.slotId }

    func check() throws {
        try Task.checkCancellation()
        guard try valid() else { throw TransferIssue.changed }
    }

    func verify() async throws {
        try check()
        guard try await client.headObject(relKey: S3CryptoConstants.deviceRosterRelKey)?.etag == binding.etag,
              try crypto.ed25519PubkeyFromSeed(seed) == Data(base64Encoded: binding.local.devicePubkeyB64)
        else { throw TransferIssue.changed }
    }

    func prefix(incoming: Bool) -> String {
        "transfers/v1/\(binding.vault)/\(incoming ? local : peer)/\(incoming ? peer : local)/"
    }

    func key(_ id: String, incoming: Bool = false) -> String {
        prefix(incoming: incoming) + id + ".lpe"
    }

    private func read(_ key: String, mine: Bool) async throws -> (data: Data, tag: String)? {
        try check()
        let device = mine ? binding.local : binding.peer
        let limit: Int64 = key.hasSuffix(".ack") ? 512 : 8*1024*1024+2048
        guard let got = try await client.getObject(relKey: key, maxBytes: limit) else { return nil }
        guard let tag = got.etag, !tag.isEmpty, let publicKey = Data(base64Encoded: device.devicePubkeyB64) else {
            throw TransferIssue.invalid
        }
        let (_, raw) = try crypto.openLpe2(envelopeBytes: got.body, vaultId: binding.vault, relKey: key,
            expectedSignerKind: S3CryptoConstants.lpe2SignerDevice, expectedSignerSlotIdHex: device.slotId,
            signerPubkey32B: publicKey, rdk: rdk)
        guard raw.count <= limit else { throw TransferIssue.invalid }
        return (raw,tag)
    }

    private func create(_ key: String, _ data: Data) async throws {
        if let existing = try await read(key, mine: true) {
            guard existing.data == data else { throw TransferIssue.invalid }
            return
        }
        let body = try crypto.sealLpe2(plaintext: data, vaultId: binding.vault, relKey: key,
            signerKind: S3CryptoConstants.lpe2SignerDevice, signerSlotIdHex: local, signingSeed32B: seed,
            rdk: rdk, compress: false)
        try check()
        do { _ = try await client.putObject(relKey: key, body: body, ifNoneMatch: "*") }
        catch {
            guard try await read(key, mine: true)?.data == data else { throw error }
        }
    }

    private func receipt(_ raw: Data, _ tag: String) -> Data {
        Data((crypto.sha256Hex(raw) + crypto.sha256Hex(Data(tag.utf8))).utf8)
    }

    func publish(_ item: TransferRecord, bytes: Data) async throws {
        try await create(key(item.id), item.encoded(bytes))
    }

    func received(_ item: TransferRecord, bytes: Data) async throws -> Bool {
        let path = key(item.id)
        guard let ack = try await read(path + ".ack", mine: false) else { return false }
        try check()
        guard let head = try await client.headObject(relKey: path),
              ack.data == receipt(try item.encoded(bytes),head.etag) else { throw TransferIssue.invalid }
        return true
    }

    func collect(_ archive: TransferArchive, now: Int64) async throws {
        let fm = FileManager.default
        for file in try fm.contentsOfDirectory(at: archive.directory, includingPropertiesForKeys: nil)
            where file.pathExtension == "cleanup" {
            let id = file.deletingPathExtension().lastPathComponent
            guard TransferRecord.validID(id),
                  let created = Int64(try String(contentsOf: file, encoding: .utf8)), created > 0,
                  created <= now - 604800 else { continue }
            let path = key(id)
            if let object = try await read(path, mine: true) {
                let (item,_) = try TransferRecord.decode(object.data, id: id, thread: archive.thread, now: created, mine: true)
                guard item.created == created, item.expires <= now else { throw TransferIssue.invalid }
                if let ack = try await read(path + ".ack", mine: false) {
                    guard ack.data == receipt(object.data,object.tag) else { throw TransferIssue.invalid }
                    try check()
                    try await client.deleteTransfer(relKey: path + ".ack", ifMatch: ack.tag)
                }
                try check()
                try await client.deleteTransfer(relKey: path, ifMatch: object.tag)
            }
            try fm.removeItem(at: file)
        }
    }

    @discardableResult
    func pull(_ archive: TransferArchive, now: Int64,
              verified: [String: [String]] = [:]) async throws -> [String: [String]] {
        let root = prefix(incoming: true)
        var current: [String: [String]] = [:]
        var token: String?
        var seen = Set<String>()
        var incomplete = false
        repeat {
            try check()
            let page = try await client.listObjects(prefix: root, continuationToken: token)
            let tags = Dictionary(page.objects.map { ($0.relKey,$0.etag) }, uniquingKeysWith: { _, new in new })
            for entry in page.objects where entry.relKey.hasPrefix(root) && entry.relKey.hasSuffix(".lpe") {
                let path = entry.relKey
                let id = String(path.dropFirst(root.count).dropLast(4))
                guard TransferRecord.validID(id) else { continue }
                do {
                    try check()
                    if let tag = tags[path + ".ack"], !tag.isEmpty, !entry.etag.isEmpty {
                        let versions = [entry.etag,tag]
                        if verified[path] == versions {
                            current[path] = versions
                            continue
                        }
                        if let ack = try await read(path + ".ack", mine: true),
                           ack.data.dropFirst(64) == Data(crypto.sha256Hex(Data(entry.etag.utf8)).utf8) {
                            if current.count < 2048 { current[path] = [entry.etag,ack.tag] }
                            continue
                        }
                    }
                    guard let object = try await read(path, mine: false) else { continue }
                    let (item,data) = try TransferRecord.decode(object.data, id: id, thread: archive.thread, now: now)
                    try check()
                    try archive.insert(item, data: data)
                    try await create(path + ".ack", receipt(object.data,object.tag))
                } catch is CancellationError { throw CancellationError() }
                catch TransferIssue.expired { continue }
                catch { incomplete = true }
            }
            token = page.isTruncated ? page.nextContinuationToken : nil
            if page.isTruncated {
                guard let token, !token.isEmpty, seen.insert(token).inserted else { throw TransferIssue.invalid }
            }
        } while token != nil
        if incomplete { throw TransferIssue.invalid }
        return current
    }
}
