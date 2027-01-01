import Foundation
import LifePrismAdapters
import LifePrismShared

enum TransferIssue: Error, LocalizedError {
    case invalid, disconnected, changed, denied, tooLarge, newPeer, expired
    var errorDescription: String? {
        switch self {
        case .invalid: return "内容或文件名无效，请检查后重试。"
        case .disconnected: return "请先配对电脑或连接同一个云端。"
        case .changed: return "设备授权已变化，请先同步设备。"
        case .denied: return "请检查配对，并在电脑上启用文件传输。"
        case .tooLarge: return "文字最多 64 KiB，单个附件最多 8 MiB。"
        case .newPeer: return "设备已切换，请重新打开传输助手。"
        case .expired: return "消息已过期。"
        }
    }
}

public struct TransferRecord: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable { case text, file, image }
    public enum Status: String, Codable, Sendable { case pending, sent, delivered, failed }
    public let id: String
    public let mine: Bool
    public let kind: Kind
    public let created: Int64
    public let name: String
    public let text: String?
    public let size: Int
    public let digest: String
    public private(set) var status: Status
    public var expires: Int64 { created + 604800 }
    var relayed = false
    let thread: String

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    init(id: String, mine: Bool, kind: Kind, created: Int64, name: String, bytes: Data,
         thread: String, now: Int64) throws {
        guard bytes.count <= 8*1024*1024, kind != .text || bytes.count <= 65536 else { throw TransferIssue.tooLarge }
        guard created > now - 604800 else { throw TransferIssue.expired }
        guard Self.validID(id), !bytes.isEmpty, created > 0, created <= now + 300 else { throw TransferIssue.invalid }
        if kind == .text {
            guard name.isEmpty, let value = String(data: bytes, encoding: .utf8),
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TransferIssue.invalid }
            text = value
        } else {
            guard !name.isEmpty, name.utf8.count <= 255, !name.hasSuffix("."),
                  name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                  name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)) == nil,
                  name.range(of: #"(?i)^(con|aux|prn|nul|lpt[1-9]|com[1-9])(\.|$)"#, options: .regularExpression) == nil
            else { throw TransferIssue.invalid }
            if kind == .image && !Self.isImage(bytes) { throw TransferIssue.invalid }
            text = nil
        }
        self.id = id
        self.mine = mine
        self.kind = kind
        self.created = created
        self.thread = thread
        self.name = name
        self.size = bytes.count
        self.digest = S3CryptoAdapter().sha256Hex(bytes)
        self.status = mine ? .pending : .delivered
    }

    public static func isImage(_ bytes: Data) -> Bool {
        bytes.starts(with: [137,80,78,71,13,10,26,10]) || bytes.starts(with: [255,216,255])
        || bytes.starts(with: Data("GIF87a".utf8)) || bytes.starts(with: Data("GIF89a".utf8))
        || (bytes.starts(with: Data("RIFF".utf8)) && bytes.dropFirst(8).starts(with: Data("WEBP".utf8)))
    }

    mutating func set(_ value: Status) {
        if mine && status != .delivered { status = value }
    }

    func encoded(_ bytes: Data) throws -> Data {
        let header = try CanonicalJSON.encodeValue(.object(dict: [
            "created_at": .int(created), "name": .string(name), "kind": .string(kind.rawValue)
        ]))
        return Data((header + "\n").utf8) + bytes
    }

    static func decode(_ data: Data, id: String, thread: String, now: Int64, mine: Bool = false) throws -> (TransferRecord, Data) {
        struct Header: Decodable { let created_at: Int64; let name: String; let kind: Kind }
        guard let index = data.prefix(1024).firstIndex(of: 10) else { throw TransferIssue.invalid }
        let header = try JSONDecoder().decode(Header.self, from: data[..<index])
        let bytes = Data(data[(index+1)...])
        let item = try Self(id: id, mine: mine, kind: header.kind, created: header.created_at,
                            name: header.name, bytes: bytes, thread: thread, now: now)
        guard try item.encoded(bytes) == data else { throw TransferIssue.invalid }
        return (item,bytes)
    }
}

/// Actor-owned directories are partitioned by the two installation identities, independent of route.
struct TransferArchive: Sendable {
    let directory: URL
    let thread: String
    init(root: URL, local: String, peer: String) throws {
        thread = S3CryptoAdapter().sha256Hex(Data((local + "\n" + peer).utf8))
        directory = root.appendingPathComponent("personal-transfers").appendingPathComponent(thread)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func records() throws -> [TransferRecord] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try files.filter { $0.pathExtension == "json" }.map { url in
            let item = try JSONDecoder().decode(TransferRecord.self, from: Data(contentsOf: url))
            guard TransferRecord.validID(item.id), item.thread == thread,
                  item.id == url.deletingPathExtension().lastPathComponent else { throw TransferIssue.invalid }
            return item
        }.sorted { ($0.created,$0.id) < ($1.created,$1.id) }
    }

    private func metadata(_ item: TransferRecord) -> URL { directory.appendingPathComponent(item.id + ".json") }
    private func folder(_ item: TransferRecord) -> URL { directory.appendingPathComponent(item.id) }
    func url(_ item: TransferRecord) -> URL {
        folder(item).appendingPathComponent(item.kind == .text ? "content" : item.name)
    }

    func bytes(_ item: TransferRecord) throws -> Data {
        guard item.thread == thread else { throw TransferIssue.changed }
        let data = try Data(contentsOf: url(item))
        guard data.count == item.size, S3CryptoAdapter().sha256Hex(data) == item.digest else { throw TransferIssue.invalid }
        return data
    }

    func save(_ item: TransferRecord) throws {
        guard item.thread == thread else { throw TransferIssue.changed }
        try JSONEncoder().encode(item).write(to: metadata(item), options: .atomic)
    }

    func insert(_ item: TransferRecord, data: Data) throws {
        guard item.thread == thread, S3CryptoAdapter().sha256Hex(data) == item.digest else { throw TransferIssue.invalid }
        if FileManager.default.fileExists(atPath: metadata(item).path) {
            let old = try JSONDecoder().decode(TransferRecord.self, from: Data(contentsOf: metadata(item)))
            guard old == item, try bytes(item) == data else { throw TransferIssue.invalid }
            return
        }
        try FileManager.default.createDirectory(at: folder(item), withIntermediateDirectories: true)
        try data.write(to: url(item), options: .atomic)
        do { try save(item) } catch { try? FileManager.default.removeItem(at: url(item)); throw error }
    }

    func expire(_ item: TransferRecord, now: Int64) throws {
        guard item.thread == thread, item.expires <= now else { throw TransferIssue.invalid }
        if item.mine && item.relayed {
            let key = directory.appendingPathComponent(item.id + ".cleanup")
            try Data(String(item.created).utf8).write(to: key, options: .atomic)
        }
        if FileManager.default.fileExists(atPath: url(item).path) { try FileManager.default.removeItem(at: url(item)) }
        if (try? FileManager.default.contentsOfDirectory(atPath: folder(item).path).isEmpty) == true {
            try FileManager.default.removeItem(at: folder(item))
        }
        try FileManager.default.removeItem(at: metadata(item))
    }
}
