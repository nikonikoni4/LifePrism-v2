#if targetEnvironment(simulator)
import Foundation

/// Development-only, one explicitly paired phone and computer. No account, object store or LAN access.
enum TransferSample: String {
    case photo = "湖畔日落.png"
    case document = "湖畔徒步路线.pdf"
}

struct TransferPacket: Equatable, Identifiable {
    enum Content: Equatable {
        case text(String)
        case attachment(TransferSample, Data)
    }

    static let lifetime: TimeInterval = 7 * 24 * 60 * 60
    static let maxBytes = 8 * 1024 * 1024
    static let maxTextBytes = 65_536
    let id: UUID
    let createdAt: Date
    let content: Content

    var expiresAt: Date { createdAt.addingTimeInterval(Self.lifetime) }

    func valid(at now: Date) -> Bool {
        guard createdAt <= now, now < expiresAt else { return false }
        switch content {
        case .text(let text):
            return text.utf8.count <= Self.maxTextBytes && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .attachment(let file, let data):
            guard data.count <= Self.maxBytes else { return false }
            switch file {
            case .photo: return data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
            case .document: return data.starts(with: "%PDF-".utf8)
            }
        }
    }
}

enum TransferReply {
    case waiting
    case relayed
    case acknowledged(TransferPacket)
    case failed
}

protocol PersonalTransferPort: AnyObject {
    func submit(_ packet: TransferPacket, at now: Date) -> TransferReply
    func purge(at now: Date)
}

/// The receiver and temporary relay hold distinct copies. Only the receiver can acknowledge.
final class MemoryTransferPeer: PersonalTransferPort {
    enum Route { case direct, offline, relay, loseNextReceipt }
    var route: Route = .direct
    private(set) var received: [UUID: TransferPacket] = [:]
    private(set) var staged: [UUID: TransferPacket] = [:]

    func submit(_ packet: TransferPacket, at now: Date) -> TransferReply {
        purge(at: now)
        guard packet.valid(at: now) else { return .failed }
        if let existing = staged[packet.id], existing != packet { return .failed }
        switch route {
        case .offline:
            return staged[packet.id] == nil ? .waiting : .relayed
        case .relay:
            staged[packet.id] = packet
            return .relayed
        case .direct, .loseNextReceipt:
            if let existing = received[packet.id], existing != packet { return .failed }
            let stored = received[packet.id] ?? staged[packet.id] ?? packet
            received[packet.id] = stored
            staged.removeValue(forKey: packet.id)
            if route == .loseNextReceipt {
                route = .direct
                return .failed
            }
            return .acknowledged(stored)
        }
    }

    func purge(at now: Date) {
        received = received.filter { $0.value.expiresAt > now }
        staged = staged.filter { $0.value.expiresAt > now }
    }
}

struct PersonalTransferSession {
    struct Message: Identifiable {
        enum Delivery { case waiting, relayed, received, failed }
        let packet: TransferPacket
        let fromPhone: Bool
        var delivery: Delivery
        var id: UUID { packet.id }
    }

    let port: any PersonalTransferPort
    private(set) var messages: [Message] = []

    @discardableResult
    mutating func receive(_ packet: TransferPacket, at now: Date) -> Bool {
        guard packet.valid(at: now) else { return false }
        if let existing = messages.first(where: { $0.id == packet.id }) {
            return !existing.fromPhone && existing.packet == packet
        }
        messages.append(Message(packet: packet, fromPhone: false, delivery: .received))
        return true
    }

    mutating func send(_ content: TransferPacket.Content, at now: Date) {
        let packet = TransferPacket(id: UUID(), createdAt: now, content: content)
        messages.append(Message(packet: packet, fromPhone: true, delivery: .waiting))
        retry(packet.id, at: now)
    }

    mutating func retry(_ id: UUID, at now: Date) {
        purge(at: now)
        guard let index = messages.firstIndex(where: { $0.id == id && $0.fromPhone && $0.delivery != .received }) else { return }
        let packet = messages[index].packet
        switch port.submit(packet, at: now) {
        case .waiting: messages[index].delivery = .waiting
        case .relayed: messages[index].delivery = .relayed
        case .acknowledged(let receipt): messages[index].delivery = receipt == packet ? .received : .failed
        case .failed: messages[index].delivery = .failed
        }
    }

    mutating func refresh(at now: Date) {
        purge(at: now)
        for message in messages where message.delivery == .waiting || message.delivery == .relayed {
            retry(message.id, at: now)
        }
    }

    private mutating func purge(at now: Date) {
        messages.removeAll { $0.packet.expiresAt <= now }
        port.purge(at: now)
    }
}
#endif
