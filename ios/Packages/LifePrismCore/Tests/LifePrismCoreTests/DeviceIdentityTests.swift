import Foundation
import LifePrismInfra
import LifePrismShared
import SyncContext
import XCTest

final class DeviceIdentityTests: XCTestCase {
    private func makeTempDatabase() throws -> (SqliteDatabase, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "lifeprism-device-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("test.db")
        let db = try SqliteDatabase(path: dbURL.path, devicePrefix: "ios")
        return (db, dir)
    }

    func testDeviceNameValidationAndDuplicateDisambiguation() throws {
        XCTAssertEqual(try DeviceNamePolicy.validate("  主力 iPhone  "), "主力 iPhone")
        XCTAssertEqual(try DeviceNamePolicy.validate(String(repeating: "测", count: 64)).unicodeScalars.count, 64)

        for invalid in ["", "   ", "bad\u{0000}name", "bad\nname", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try DeviceNamePolicy.validate(invalid))
        }

        let ts = "2026-12-30T00:00:00.000000Z"
        let devices = [
            KnownDevice(scope: "local", instanceId: "ios#111111aaaaaa", displayName: "My Phone", platform: .ios, updatedAt: ts),
            KnownDevice(scope: "lan", instanceId: "win#222222bbbbbb", displayName: "my phone", platform: .windows, updatedAt: ts),
            KnownDevice(scope: "lan", instanceId: "win#333333cccccc", displayName: "书房台式机", platform: .windows, updatedAt: ts),
        ]
        XCTAssertEqual(DeviceNamePolicy.formatDisplayLabel(for: "ios#111111aaaaaa", knownDevices: devices), "My Phone (111111)")
        XCTAssertEqual(DeviceNamePolicy.formatDisplayLabel(for: "win#222222bbbbbb", knownDevices: devices), "my phone (222222)")
        XCTAssertEqual(DeviceNamePolicy.formatDisplayLabel(for: "win#333333cccccc", knownDevices: devices), "书房台式机")
        XCTAssertEqual(DeviceNamePolicy.formatDisplayLabel(for: "win#unknown00000", knownDevices: devices), "win#unknown00000")
    }

    func testRenamePreservesInstanceIdAndSyncSeq() throws {
        let (db, dir) = try makeTempDatabase()
        defer {
            db.close()
            try? FileManager.default.removeItem(at: dir)
        }

        let store = DeviceIdentityStore(db: db, localPlatform: .ios, defaultDeviceName: "My iPhone")
        let initialId = db.instanceId
        let initialSeq = try db.currentSyncSeq()

        let initial = try store.getLocalProfile()
        XCTAssertEqual(initial.instanceId, initialId)
        XCTAssertEqual(initial.deviceName, "My iPhone")
        XCTAssertEqual(initial.platform, .ios)

        let renamed = try store.renameLocalDevice("  主力 iPhone 16  ")
        XCTAssertEqual(renamed.instanceId, initialId)
        XCTAssertEqual(renamed.deviceName, "主力 iPhone 16")
        XCTAssertEqual(db.instanceId, initialId)
        XCTAssertEqual(try db.currentSyncSeq(), initialSeq)

        _ = try store.upsertKnownDevice(
            scope: DeviceNamePolicy.lanScope,
            instanceId: "win#abcdef123456",
            displayName: "家里主力电脑",
            platform: .windows
        )
        XCTAssertEqual(try store.resolveDisplayLabel(for: "win#abcdef123456"), "家里主力电脑")
        XCTAssertEqual(try store.resolveDisplayLabel(for: initialId), "主力 iPhone 16")
    }
}
