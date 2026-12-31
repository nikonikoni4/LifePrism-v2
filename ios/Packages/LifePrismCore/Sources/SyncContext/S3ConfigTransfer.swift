import Foundation
import LifePrismShared

public struct S3ConfigOffer: Codable, Sendable, Equatable {
    public let grant_id, peer_id, host_id, mobile_id, vault_id: String
    public let config_revision: Int64
    public let endpoint, region, bucket, prefix: String
    public let credentials, decryption: Bool
    public let write: Bool
    public var fullAccess: Bool { credentials && decryption && write }

    private enum CodingKeys: String, CodingKey {
        case grant_id, peer_id, host_id, mobile_id, vault_id, config_revision
        case endpoint, region, bucket, prefix, credentials, decryption, write
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grant_id = try c.decode(String.self, forKey: .grant_id)
        peer_id = try c.decode(String.self, forKey: .peer_id)
        host_id = try c.decode(String.self, forKey: .host_id)
        mobile_id = try c.decode(String.self, forKey: .mobile_id)
        vault_id = try c.decode(String.self, forKey: .vault_id)
        config_revision = try c.decode(Int64.self, forKey: .config_revision)
        endpoint = try c.decode(String.self, forKey: .endpoint)
        region = try c.decode(String.self, forKey: .region)
        bucket = try c.decode(String.self, forKey: .bucket)
        prefix = try c.decode(String.self, forKey: .prefix)
        credentials = try c.decode(Bool.self, forKey: .credentials)
        decryption = try c.decode(Bool.self, forKey: .decryption)
        write = try c.decodeIfPresent(Bool.self, forKey: .write) ?? false
    }

    public func challenge(peer: String, host: String, mobile: String) throws -> Data {
        guard peer_id == peer, host_id == host, mobile_id == mobile,
              !vault_id.isEmpty, config_revision > 0, grant_id.utf8.count == 48 else {
            throw SyncCoreError.validation(code: "INVALID_S3_TRANSFER", detail: "授权与设备不匹配")
        }
        _ = try S3Config(endpoint: endpoint, region: region, bucket: bucket, prefix: prefix)
        let text: [String: String] = ["grant_id": grant_id, "peer_id": peer_id, "host_id": host_id,
            "mobile_id": mobile_id, "vault_id": vault_id, "endpoint": endpoint, "region": region,
            "bucket": bucket, "prefix": prefix]
        var fields = text.mapValues { CanonicalJSON.encodeString($0) }
        fields["config_revision"] = String(config_revision)
        fields["credentials"] = String(credentials)
        fields["decryption"] = String(decryption)
        fields["write"] = String(write)
        let json = fields.keys.sorted().map { CanonicalJSON.encodeString($0) + ":" + (fields[$0] ?? "") }.joined(separator: ",")
        return Data(("LP2-S3-IMPORT|{" + json + "}").utf8)
    }
}

public struct S3ConfigDelivery: Decodable, Sendable {
    public let grant_id: String
    public let access_key_id, secret_access_key, slot_id: String?
    public let rdk, admin_public_key: Data?

    public static func decode(_ data: Data, for offer: S3ConfigOffer) throws -> Self {
        let allowed = Set(["grant_id","access_key_id","secret_access_key","slot_id","rdk","admin_public_key"])
        let invalid = SyncCoreError.validation(code: "INVALID_S3_TRANSFER", detail: "授权内容与预览不匹配")
        guard data.count <= 4096, let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(obj.keys).isSubset(of: allowed) else { throw invalid }
        let result = try JSONDecoder().decode(Self.self, from: data)
        guard result.grant_id == offer.grant_id,
              (result.access_key_id != nil) == offer.credentials,
              (result.secret_access_key != nil) == offer.credentials,
              (result.rdk != nil) == offer.decryption,
              (result.admin_public_key != nil) == offer.decryption,
              (result.slot_id != nil) == (offer.decryption && offer.write) else { throw invalid }
        if offer.decryption && (result.rdk?.count != 32 || result.admin_public_key?.count != 32) { throw invalid }
        return result
    }
}
