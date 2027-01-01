import Foundation
import LifePrismAdapters
import LifePrismShared
import LifePrismInfra
@testable import LifePrismBootstrap
import SyncContext
import XCTest

final class PersonalTransferTests: XCTestCase {
    private let id = String(repeating: "7", count: 32)
    private let now: Int64 = 1788000000

    func testManualSyncBypassesRelayIntervalButRequiresSamePeer() async throws {
        XCTAssertFalse(FileTransferService.shouldCheckCloud(manual: false, pending: false, lan: true, elapsed: 1))
        XCTAssertTrue(FileTransferService.shouldCheckCloud(manual: true, pending: false, lan: true, elapsed: 1))
        XCTAssertTrue(FileTransferService.shouldCheckCloud(manual: true, pending: false, lan: false, elapsed: 1))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = InMemoryCredentialStore()
        let app = try AppContainer(paths: LifePrismDataPaths(rootURL: root, excludeFromBackup: false),
                                   credentialStore: credentials, runRecovery: false)
        defer { app.close() }
        let service = app.personalTransfers
        let connected = await service.refresh(thread: "unused")
        XCTAssertFalse(connected)
        let notice = await service.notice
        XCTAssertEqual(notice, TransferIssue.disconnected.localizedDescription)
        try credentials.save(PairedHostCredential(
            hostInstanceId: "win#fixture", clientInstanceId: app.instanceId, baseUrl: "https://127.0.0.1:1",
            pinnedCertFingerprint: "fixture", bearerToken: "fixture", peerId: "paired",
            displayName: "临时电脑", pairedAt: "2026-12-20T00:00:00.000000Z"))
        let changed = await service.refresh(thread: "another-conversation")
        XCTAssertFalse(changed)
        let warning = await service.notice
        XCTAssertEqual(warning, TransferIssue.newPeer.localizedDescription)
    }

    func testChunkedLANWritesBeforeAcknowledgingAndRejectsCorruptData() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let box = try TransferArchive(root: root, local: "mobile", peer: "pc")
        let bytes = Data(repeating: 42, count: 384*1024 + 5)
        let digest = S3CryptoAdapter().sha256Hex(bytes)
        var corrupt = true
        var receipts = 0
        var uploaded = Data()
        let client = TransferLAN { [id, now] data in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let op = body["op"] as? String
            let offset = body["offset"] as? Int ?? 0
            var reply: [String: Any] = ["id": id]
            switch op {
            case "pending": reply = ["ids": [id]]
            case "read":
                reply["kind"] = "file"
                reply["name"] = "样本.bin"
                reply["created"] = now
                reply["total"] = bytes.count
                reply["offset"] = offset
                reply["digest"] = corrupt ? String(repeating: "f", count: 64) : digest
                reply["data"] = bytes.dropFirst(offset).prefix(384*1024).base64EncodedString()
            case "ack":
                XCTAssertEqual(body["digest"] as? String, digest)
                let stored = try XCTUnwrap(box.records().first)
                XCTAssertEqual(try box.bytes(stored), bytes)
                receipts += 1
            case "push":
                XCTAssertEqual(body["digest"] as? String, digest)
                XCTAssertEqual(offset, uploaded.count)
                let segment = try XCTUnwrap(Data(base64Encoded: body["data"] as? String ?? ""))
                XCTAssertLessThanOrEqual(segment.count, 384*1024)
                uploaded.append(segment)
                reply["offset"] = uploaded.count
            default: XCTFail("unexpected operation")
            }
            return try JSONSerialization.data(withJSONObject: reply)
        }
        do { try await client.pull(box, now: now); XCTFail("accepted corrupted bytes") }
        catch TransferIssue.invalid {}
        XCTAssertEqual(receipts, 0)
        XCTAssertTrue(try box.records().isEmpty)
        corrupt = false
        try await client.pull(box, now: now)
        try await client.pull(box, now: now)
        XCTAssertEqual(receipts, 2)
        let reopened = try TransferArchive(root: root, local: "mobile", peer: "pc")
        XCTAssertEqual(try reopened.records().count, 1)
        let item = try XCTUnwrap(reopened.records().first)
        XCTAssertEqual(item.status, .delivered)
        XCTAssertEqual(try item.encoded(bytes), Data("{\"created_at\":1788000000,\"kind\":\"file\",\"name\":\"样本.bin\"}\n".utf8) + bytes)
        let reply = try TransferRecord(id: id, mine: true, kind: .file, created: now, name: item.name,
                                       bytes: bytes, thread: box.thread, now: now)
        try await client.post(reply, bytes: bytes)
        XCTAssertEqual(uploaded, bytes)
        let other = try TransferArchive(root: root, local: "mobile", peer: "other")
        XCTAssertThrowsError(try other.bytes(item))
        XCTAssertThrowsError(try reopened.expire(item, now: now + 604799))
        try reopened.expire(item, now: now + 604800)
        XCTAssertTrue(try reopened.records().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reopened.url(item).path))
    }

    #if canImport(Darwin)
    func testEncryptedLoopbackRelayReceiptAndExpiry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try LoopbackFakeS3Server(bucket: "lifeprism-test")
        defer { server.stop() }
        let config = try S3Config(endpoint: server.endpoint, region: "us-east-1", bucket: "lifeprism-test",
            prefix: "fixture", addressingStyle: .path, tlsMode: .system, allowInsecureLoopbackHTTP: true)
        let client = try S3Client(config: config, credentials: S3Credentials(accessKeyId: "AK1", secretAccessKey: "SK1"))
        defer { client.close() }
        let crypto = S3CryptoAdapter()
        let vault = String(repeating: "c", count: 32)
        let admin = try crypto.generateEd25519Keypair()
        let rdk = try crypto.generateEd25519Keypair().seed32B
        let win = try crypto.generateEd25519Keypair()
        let phone = try crypto.generateEd25519Keypair()
        func device(_ slot: String, _ name: String, _ pub: Data, _ role: SyncRole) throws -> RosterDeviceEntry {
            let cert = try S3TrustVerifier.issueDeviceCert(vaultId: vault, slotId: slot, instanceId: name,
                devicePubkeyB64: pub.base64EncodedString(), role: role, issuedTerm: 1,
                adminSeed32B: admin.seed32B, crypto: crypto)
            return try RosterDeviceEntry(slotId: slot, instanceId: name, role: role,
                devicePubkeyB64: cert.devicePubkeyB64, status: .active, cert: cert)
        }
        let a = try device(String(repeating: "a", count: 32), "win", win.pubkey32B, .windowsPrimary)
        let b = try device(String(repeating: "b", count: 32), "phone", phone.pubkey32B, .mobileClient)
        let roster = try await client.putObject(relKey: S3CryptoConstants.deviceRosterRelKey, body: Data("fixture".utf8))
        func relay(_ local: RosterDeviceEntry, _ peer: RosterDeviceEntry, _ seed: Data) -> TransferRelay {
            TransferRelay(binding: TransferBinding(vault: vault, etag: roster.etag, local: local, peer: peer, keyRef: "fixture"),
                          client: client, seed: seed, rdk: rdk, crypto: crypto, valid: { true })
        }
        let sender = relay(a,b,win.seed32B)
        let receiver = relay(b,a,phone.seed32B)
        try await sender.verify()
        try await receiver.verify()
        let box = try TransferArchive(root: root, local: "win", peer: "phone")
        let inbox = try TransferArchive(root: root, local: "phone", peer: "win")
        let data = Data("合成内容，不应出现在明文对象中".utf8)
        var item = try TransferRecord(id: id, mine: true, kind: .text, created: now, name: "",
                                      bytes: data, thread: box.thread, now: now)
        item.relayed = true
        try box.insert(item, data: data)
        try await sender.publish(item, bytes: data)
        try await sender.publish(item, bytes: data)
        let result = try await client.getObject(relKey: sender.key(id))
        XCTAssertNil(try XCTUnwrap(result?.body).range(of: data))
        let pending = try await sender.received(item, bytes: data)
        XCTAssertFalse(pending)
        try await receiver.pull(inbox, now: now)
        try await receiver.pull(inbox, now: now)
        XCTAssertEqual(try inbox.records().count, 1)
        XCTAssertEqual(try inbox.records().first?.text, String(decoding: data, as: UTF8.self))
        let delivered = try await sender.received(item, bytes: data)
        XCTAssertTrue(delivered)
        try box.expire(item, now: now + 604800)
        try await sender.collect(box, now: now + 604800)
        for key in [sender.key(id),sender.key(id)+".ack"] {
            let removed = try await client.headObject(relKey: key)
            XCTAssertNil(removed)
        }
        let untouched = try await client.headObject(relKey: S3CryptoConstants.deviceRosterRelKey)
        XCTAssertEqual(untouched?.etag, roster.etag)
    }
    #endif
}
