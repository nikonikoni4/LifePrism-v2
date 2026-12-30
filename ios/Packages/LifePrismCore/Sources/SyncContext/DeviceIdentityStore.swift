import Foundation
import LifePrismInfra
import LifePrismShared

public enum DevicePlatform: String, Codable, Sendable, Equatable {
    case windows
    case ios
    case unknown
}

public struct LocalDeviceProfile: Codable, Sendable, Equatable {
    public let instanceId: String
    public let deviceName: String
    public let platform: DevicePlatform

    public init(instanceId: String, deviceName: String, platform: DevicePlatform) {
        self.instanceId = instanceId
        self.deviceName = deviceName
        self.platform = platform
    }
}

public struct KnownDevice: Codable, Sendable, Equatable, Identifiable {
    public let scope: String
    public let instanceId: String
    public let displayName: String
    public let platform: DevicePlatform
    public let lastSeenAt: String?
    public let updatedAt: String

    public var id: String { "\(scope)::\(instanceId)" }

    public init(
        scope: String,
        instanceId: String,
        displayName: String,
        platform: DevicePlatform,
        lastSeenAt: String? = nil,
        updatedAt: String
    ) {
        self.scope = scope
        self.instanceId = instanceId
        self.displayName = displayName
        self.platform = platform
        self.lastSeenAt = lastSeenAt
        self.updatedAt = updatedAt
    }
}

public enum DeviceNamePolicy {
    public static let maxLength: Int = 64
    public static let maxLegacyLength: Int = 128
    public static let localScope: String = "local"
    public static let lanScope: String = "lan"

    public static func validate(_ raw: String) throws -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw SyncCoreError.validation(code: "INVALID_DEVICE_NAME", detail: "设备名称不能为空")
        }
        guard cleaned.unicodeScalars.count <= maxLength else {
            throw SyncCoreError.validation(
                code: "INVALID_DEVICE_NAME",
                detail: "设备名称长度不能超过 \(maxLength) 个字符"
            )
        }
        for scalar in cleaned.unicodeScalars {
            if scalar.value < 32 || scalar.value == 127 {
                throw SyncCoreError.validation(
                    code: "INVALID_DEVICE_NAME",
                    detail: "设备名称不能包含控制字符"
                )
            }
        }
        return cleaned
    }

    public static func normalizeDefault(_ raw: String?, fallback: String = "iPhone") -> String {
        let safeFallback = (try? validate(fallback)) ?? "iPhone"
        guard let raw else { return safeFallback }
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLength))
        for scalar in raw.unicodeScalars {
            if scalar.value < 32 || scalar.value == 127 {
                scalars.append(UnicodeScalar(32))
            } else {
                scalars.append(scalar)
            }
        }
        let sanitized = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { return safeFallback }
        let clipped = String(sanitized.unicodeScalars.prefix(maxLength))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clipped.isEmpty ? safeFallback : clipped
    }

    public static func shortSuffix(for instanceId: String) -> String {
        let trimmed = instanceId.trimmingCharacters(in: .whitespacesAndNewlines)
        if let idx = trimmed.firstIndex(of: "#") {
            let after = trimmed[trimmed.index(after: idx)...]
            if !after.isEmpty {
                return String(after.prefix(6))
            }
        }
        return String(trimmed.prefix(6))
    }

    private static func scopePriority(_ scope: String) -> Int {
        if scope == localScope { return 0 }
        if scope == lanScope { return 1 }
        return 2
    }

    public static func deduplicate(_ devices: [KnownDevice]) -> [KnownDevice] {
        var bestByInstance: [String: KnownDevice] = [:]
        for item in devices {
            if let existing = bestByInstance[item.instanceId] {
                let itemPri = scopePriority(item.scope)
                let existingPri = scopePriority(existing.scope)
                if itemPri < existingPri || (itemPri == existingPri && utf8LessThan(existing.updatedAt, item.updatedAt)) {
                    bestByInstance[item.instanceId] = item
                }
            } else {
                bestByInstance[item.instanceId] = item
            }
        }
        return bestByInstance.values.sorted { a, b in
            let pa = scopePriority(a.scope)
            let pb = scopePriority(b.scope)
            if pa != pb { return pa < pb }
            let na = a.displayName.lowercased()
            let nb = b.displayName.lowercased()
            if na != nb { return utf8LessThan(na, nb) }
            return utf8LessThan(a.instanceId, b.instanceId)
        }
    }

    public static func formatDisplayLabel(
        for instanceId: String,
        knownDevices: [KnownDevice]
    ) -> String {
        let canonical = deduplicate(knownDevices)
        guard let target = canonical.first(where: { utf8Equal($0.instanceId, instanceId) }) else {
            return instanceId
        }
        let targetFold = target.displayName.lowercased()
        let duplicates = canonical.filter { $0.displayName.lowercased() == targetFold }.count
        if duplicates > 1 {
            return "\(target.displayName) (\(shortSuffix(for: instanceId)))"
        }
        return target.displayName
    }
}

/// Manages local device display name and local-only `sync_known_devices` directory
/// without touching immutable `instance_id`, sync cursors, or `sync_seq`.
public final class DeviceIdentityStore: @unchecked Sendable {
    private static let metaKey = "device_name"

    private let db: SqliteDatabase
    private let localPlatform: DevicePlatform
    private let defaultDeviceName: String

    public init(
        db: SqliteDatabase,
        localPlatform: DevicePlatform = .ios,
        defaultDeviceName: String? = nil
    ) {
        self.db = db
        self.localPlatform = localPlatform
        let fallback = localPlatform == .windows ? "Windows PC" : "iPhone"
        self.defaultDeviceName = DeviceNamePolicy.normalizeDefault(defaultDeviceName, fallback: fallback)
    }

    public var instanceId: String { db.instanceId }

    public func refreshLocalInstanceId() throws {
        try db.inTransaction {
            guard try db.getMeta("instance_id") == db.instanceId else {
                throw SyncCoreError.dataIntegrity(code: "INSTANCE_ID_MISMATCH", detail: "Database identity changed")
            }
            try db.execute("DELETE FROM sync_known_devices WHERE scope = 'local' AND instance_id <> ?",
                           params: [.text(db.instanceId)])
            let profile = try getLocalProfile()
            try upsertInTx(KnownDevice(scope: DeviceNamePolicy.localScope, instanceId: profile.instanceId,
                                       displayName: profile.deviceName, platform: profile.platform,
                                       updatedAt: formatUtcMicros(db.clock.nowUtcMicros())))
        }
    }

    public func getLocalProfile() throws -> LocalDeviceProfile {
        let stored: String? = try db.inRead {
            try db.getMeta(Self.metaKey)
        }
        if let stored, let cleaned = try? DeviceNamePolicy.validate(stored) {
            return LocalDeviceProfile(
                instanceId: db.instanceId,
                deviceName: cleaned,
                platform: localPlatform
            )
        }
        let now = formatUtcMicros(db.clock.nowUtcMicros())
        try db.inTransaction {
            try db.setMeta(Self.metaKey, value: defaultDeviceName)
            try upsertInTx(
                KnownDevice(
                    scope: DeviceNamePolicy.localScope,
                    instanceId: db.instanceId,
                    displayName: defaultDeviceName,
                    platform: localPlatform,
                    lastSeenAt: now,
                    updatedAt: now
                )
            )
        }
        return LocalDeviceProfile(
            instanceId: db.instanceId,
            deviceName: defaultDeviceName,
            platform: localPlatform
        )
    }

    public func renameLocalDevice(_ rawName: String) throws -> LocalDeviceProfile {
        let cleaned = try DeviceNamePolicy.validate(rawName)
        let now = formatUtcMicros(db.clock.nowUtcMicros())
        try db.inTransaction {
            try db.setMeta(Self.metaKey, value: cleaned)
            try upsertInTx(
                KnownDevice(
                    scope: DeviceNamePolicy.localScope,
                    instanceId: db.instanceId,
                    displayName: cleaned,
                    platform: localPlatform,
                    lastSeenAt: now,
                    updatedAt: now
                )
            )
        }
        return LocalDeviceProfile(
            instanceId: db.instanceId,
            deviceName: cleaned,
            platform: localPlatform
        )
    }

    @discardableResult
    public func upsertKnownDevice(
        scope: String,
        instanceId: String,
        displayName: String,
        platform: DevicePlatform,
        lastSeenAt: String? = nil
    ) throws -> KnownDevice {
        let checkedScope = try requireIdentifier(scope, label: "scope")
        let checkedInstance = try requireIdentifier(instanceId, label: "instance_id")
        let cleanedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedName.isEmpty, cleanedName.unicodeScalars.count <= DeviceNamePolicy.maxLegacyLength else {
            throw SyncCoreError.validation(code: "INVALID_DEVICE_NAME", detail: "设备名称无效")
        }
        for scalar in cleanedName.unicodeScalars where scalar.value < 32 || scalar.value == 127 {
            throw SyncCoreError.validation(code: "INVALID_DEVICE_NAME", detail: "设备名称不能包含控制字符")
        }
        let now = formatUtcMicros(db.clock.nowUtcMicros())
        let entry = KnownDevice(
            scope: checkedScope,
            instanceId: checkedInstance,
            displayName: cleanedName,
            platform: platform,
            lastSeenAt: lastSeenAt ?? now,
            updatedAt: now
        )
        try db.inTransaction {
            try upsertInTx(entry)
        }
        return entry
    }

    @discardableResult
    public func recordS3DeviceName(
        vaultId: String,
        instanceId: String,
        deviceName: String,
        role: SyncRole
    ) throws -> KnownDevice {
        let checkedVault = try requireHex32(vaultId, field: "vault_id")
        let platform: DevicePlatform = role == .windowsPrimary ? .windows : .ios
        return try upsertKnownDevice(
            scope: "s3:\(checkedVault)",
            instanceId: instanceId,
            displayName: deviceName,
            platform: platform
        )
    }

    public func listKnownDevices(scope: String? = nil) throws -> [KnownDevice] {
        _ = try getLocalProfile()
        let rows: [KnownDevice] = try db.inRead {
            if let scope {
                return try db.queryAll(
                    """
                    SELECT scope, instance_id, display_name, platform, last_seen_at, updated_at
                    FROM sync_known_devices
                    WHERE scope = ?
                    ORDER BY updated_at DESC, instance_id ASC
                    """,
                    params: [.text(scope)]
                ) { stmt in
                    KnownDevice(
                        scope: stmt.text(0),
                        instanceId: stmt.text(1),
                        displayName: stmt.text(2),
                        platform: DevicePlatform(rawValue: stmt.text(3)) ?? .unknown,
                        lastSeenAt: stmt.optionalText(4),
                        updatedAt: stmt.text(5)
                    )
                }
            }
            return try db.queryAll(
                """
                SELECT scope, instance_id, display_name, platform, last_seen_at, updated_at
                FROM sync_known_devices
                ORDER BY updated_at DESC, instance_id ASC
                """
            ) { stmt in
                KnownDevice(
                    scope: stmt.text(0),
                    instanceId: stmt.text(1),
                    displayName: stmt.text(2),
                    platform: DevicePlatform(rawValue: stmt.text(3)) ?? .unknown,
                    lastSeenAt: stmt.optionalText(4),
                    updatedAt: stmt.text(5)
                )
            }
        }
        return DeviceNamePolicy.deduplicate(rows)
    }

    public func resolveDisplayLabel(for instanceId: String) throws -> String {
        let known = try listKnownDevices()
        return DeviceNamePolicy.formatDisplayLabel(for: instanceId, knownDevices: known)
    }

    private func upsertInTx(_ device: KnownDevice) throws {
        try db.execute(
            """
            INSERT INTO sync_known_devices(
                scope, instance_id, display_name, platform, last_seen_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(scope, instance_id) DO UPDATE SET
                display_name = excluded.display_name,
                platform = excluded.platform,
                last_seen_at = COALESCE(excluded.last_seen_at, sync_known_devices.last_seen_at),
                updated_at = excluded.updated_at
            """,
            params: [
                .text(device.scope),
                .text(device.instanceId),
                .text(device.displayName),
                .text(device.platform.rawValue),
                device.lastSeenAt.map(SqliteValue.text) ?? .null,
                .text(device.updatedAt),
            ]
        )
    }
}
