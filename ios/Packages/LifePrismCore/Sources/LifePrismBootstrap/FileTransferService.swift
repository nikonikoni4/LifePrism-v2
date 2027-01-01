import Foundation
import LifePrismAdapters
import LifePrismShared
import SyncContext

struct TransferLAN {
    let call: (Data) async throws -> Data

    struct Request: Encodable {
        let op: String
        var id: String?
        var kind: TransferRecord.Kind?
        var name: String?
        var created: Int64?
        var total: Int?
        var offset: Int?
        var data: Data?
        var digest: String?
    }
    struct Reply: Decodable {
        let ids: [String]?
        let id: String?
        let offset: Int?
        let digest: String?
    }
    struct Chunk: Decodable {
        let id: String
        let kind: TransferRecord.Kind
        let name: String
        let created: Int64
        let total: Int
        let offset: Int
        let data: Data
        let digest: String
    }
    func request<T: Decodable>(_ message: Request) async throws -> T {
        try Task.checkCancellation()
        let data = try await call(JSONEncoder().encode(message))
        try Task.checkCancellation()
        return try JSONDecoder().decode(T.self, from: data)
    }

    func post(_ item: TransferRecord, bytes: Data) async throws {
        for offset in stride(from: 0, to: bytes.count, by: 384*1024) {
            let end = min(offset+384*1024,bytes.count)
            let reply: Reply = try await request(Request(op: "push", id: item.id, kind: item.kind,
                name: item.name, created: item.created, total: bytes.count, offset: offset,
                data: bytes.subdata(in: offset..<end), digest: item.digest))
            guard reply.id == item.id, reply.offset == end else { throw TransferIssue.invalid }
        }
    }

    func pull(_ archive: TransferArchive, now: Int64) async throws {
        let reply: Reply = try await request(Request(op: "pending"))
        guard let ids = reply.ids, ids.count <= 64 else { throw TransferIssue.invalid }
        for id in ids {
            guard TransferRecord.validID(id) else { throw TransferIssue.invalid }
            var bytes = Data()
            var first: Chunk?
            while true {
                let chunk: Chunk = try await request(Request(op: "read", id: id, offset: bytes.count))
                if first == nil { first = chunk }
                guard let initial = first, chunk.id == id, chunk.offset == bytes.count,
                      !chunk.data.isEmpty, chunk.total <= 8*1024*1024, chunk.total >= bytes.count + chunk.data.count,
                      chunk.total == initial.total, chunk.digest == initial.digest, chunk.kind == initial.kind,
                      chunk.name == initial.name, chunk.created == initial.created else { throw TransferIssue.invalid }
                bytes.append(chunk.data)
                if bytes.count == chunk.total {
                    let item = try TransferRecord(id: id, mine: false, kind: chunk.kind, created: chunk.created,
                                                  name: chunk.name, bytes: bytes, thread: archive.thread, now: now)
                    guard item.digest == chunk.digest else { throw TransferIssue.invalid }
                    try archive.insert(item, data: bytes)
                    let ack: Reply = try await request(Request(op: "ack", id: id, digest: item.digest))
                    guard ack.id == id else { throw TransferIssue.invalid }
                    break
                }
                guard chunk.data.count == 384*1024 else { throw TransferIssue.invalid }
            }
        }
    }
}

public actor FileTransferService {
    private weak var owner: AppContainer?
    private var syncing = false
    private var lastCloud = Date.distantPast
    private var verifiedReceipts: [String: [String]] = [:]
    public private(set) var notice: String?
    init(owner: AppContainer) { self.owner = owner }

    private struct Route {
        let archive: TransferArchive
        let lan: PairedHostCredential?
        let cloud: TransferBinding?
    }

    private func route(_ app: AppContainer) throws -> Route {
        let lan = try app.credentialStore.load()
        if let client = lan?.clientInstanceId, client != app.instanceId { throw TransferIssue.changed }
        let binding = try TransferBinding.current(app)
        guard let peer = lan?.hostInstanceId ?? binding?.peer.instanceId else { throw TransferIssue.disconnected }
        return Route(archive: try TransferArchive(root: app.paths.rootURL, local: app.instanceId, peer: peer),
                     lan: lan, cloud: binding?.peer.instanceId == peer ? binding : nil)
    }

    private var archive: TransferArchive {
        get throws {
            guard let owner else { throw TransferIssue.disconnected }
            return try route(owner).archive
        }
    }
    private var now: Int64 { Int64(Date().timeIntervalSince1970) }

    public func list(thread: String?) throws -> (thread: String, items: [TransferRecord]) {
        let box = try archive
        guard thread == nil || box.thread == thread else { throw TransferIssue.newPeer }
        return (box.thread, try box.records().filter { $0.expires > now })
    }

    public func enqueue(thread: String, kind: TransferRecord.Kind, name: String, data: Data) throws {
        let box = try archive
        guard box.thread == thread else { throw TransferIssue.newPeer }
        let item = try TransferRecord(id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            mine: true, kind: kind, created: now, name: name, bytes: data, thread: box.thread, now: now)
        try box.insert(item, data: data)
    }

    public func retry(_ item: TransferRecord) throws {
        let box = try archive
        guard item.thread == box.thread, var current = try box.records().first(where: { $0.id == item.id }),
              current.mine, current.status == .failed, current.expires > now else { throw TransferIssue.invalid }
        current.set(.pending)
        try box.save(current)
    }

    public func attachment(_ item: TransferRecord) throws -> URL {
        guard item.kind != .text, item.expires > now else { throw TransferIssue.invalid }
        let box = try archive
        _ = try box.bytes(item)
        return box.url(item)
    }

    static func shouldCheckCloud(manual: Bool, pending: Bool, lan: Bool, elapsed: TimeInterval) -> Bool {
        manual || pending || elapsed >= (lan ? 120 : 15)
    }

    /// An explicit refresh belongs to the displayed conversation. Do not drop it behind a timer tick.
    @discardableResult
    public func refresh(thread: String? = nil) async -> Bool {
        while syncing {
            guard thread != nil else { return false }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return false }
        }
        guard let app = owner, !Task.isCancelled else { return false }
        syncing = true
        defer { syncing = false }
        do {
            let path = try route(app)
            let box = path.archive
            guard thread == nil || box.thread == thread else { throw TransferIssue.newPeer }
            for item in try box.records() where item.expires <= now { try box.expire(item, now: now) }
            var lanAvailable = false
            if let host = path.lan {
                let http = try HttpSyncClient(baseURLString: host.baseUrl, pinnedCertFingerprint: host.pinnedCertFingerprint,
                                              bearerToken: host.bearerToken, timeoutSeconds: 4)
                defer { http.close() }
                let lan = TransferLAN { data in
                    guard let current = try app.credentialStore.load(), current.peerId == host.peerId,
                          current.hostInstanceId == host.hostInstanceId else { throw TransferIssue.changed }
                    return try await http.personalTransfer(data)
                }
                do {
                    try await lan.pull(box, now: now)
                    lanAvailable = true
                    for var item in try box.records() where item.mine && (item.status == .pending || item.status == .sent) && item.expires > now {
                        try await lan.post(item, bytes: box.bytes(item))
                        item.set(.delivered)
                        try box.save(item)
                    }
                } catch SyncCoreError.network(let status, let code, _) where status == nil && code == "NETWORK_ERROR" {
                    lanAvailable = false
                } catch is CancellationError { return false }
                catch {
                    for var item in try box.records() where item.mine && item.status == .pending {
                        item.set(.failed)
                        try box.save(item)
                    }
                    throw TransferIssue.denied
                }
            }
            try Task.checkCancellation()
            let pending = try box.records().contains { $0.mine && $0.status == .pending }
            if let binding = path.cloud, Self.shouldCheckCloud(
                manual: thread != nil, pending: pending, lan: lanAvailable,
                elapsed: Date().timeIntervalSince(lastCloud)
            ) {
                lastCloud = Date()
                try await syncCloud(app, binding: binding, box: box)
            }
            try Task.checkCancellation()
            notice = !lanAvailable && path.cloud == nil ? "等待电脑上线，请保持双方已开启文件传输。" : nil
            return notice == nil
        } catch is CancellationError { return false }
        catch let problem as TransferIssue { notice = problem.localizedDescription }
        catch { notice = "请检查对象存储连接和设备授权，稍后自动重试。" }
        return false
    }

    private func syncCloud(_ app: AppContainer, binding: TransferBinding, box: TransferArchive) async throws {
        guard let keys = try app.s3KeyStore.load(keyRef: binding.keyRef),
              keys.vaultId == binding.vault, keys.localSlotId == binding.local.slotId,
              let seed = keys.deviceSeed32B else { throw TransferIssue.changed }
        let client = try await app.objectStorage.transferClient(vault: binding.vault)
        defer { client.close() }
        let relay = TransferRelay(binding: binding, client: client, seed: seed, rdk: keys.rdk32B,
                                  crypto: app.s3Crypto) {
            guard try TransferBinding.current(app) == binding else { return false }
            if let peer = try app.credentialStore.load() { return peer.hostInstanceId == binding.peer.instanceId }
            return true
        }
        try await relay.verify()
        var incomplete = false
        for var item in try box.records() where item.mine && item.expires > now && item.status != .delivered {
            do {
                try relay.check()
                let bytes = try box.bytes(item)
                let received = item.relayed ? try await relay.received(item, bytes: bytes) : false
                if received {
                    item.set(.delivered)
                    try box.save(item)
                } else if item.status == .pending {
                    item.relayed = true
                    try box.save(item)
                    try await relay.publish(item, bytes: bytes)
                    item.set(.sent)
                    try box.save(item)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                incomplete = true
                if item.status == .pending { item.set(.failed); try box.save(item) }
            }
        }
        do { try await relay.collect(box, now: now) }
        catch is CancellationError { throw CancellationError() }
        catch { incomplete = true }
        verifiedReceipts = try await relay.pull(box, now: now, verified: verifiedReceipts)
        if incomplete { throw TransferIssue.changed }
    }
}
