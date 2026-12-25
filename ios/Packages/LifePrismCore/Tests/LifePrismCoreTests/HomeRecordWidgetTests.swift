import Foundation
import LifePrismAdapters
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import MediaContext
import RecordsContext
import XCTest

final class HomeRecordWidgetTests: XCTestCase {
    private func makeContainer() throws -> AppContainer {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lp-home-records-\(UUID().uuidString)")
        let app = try AppContainer(
            paths: LifePrismDataPaths(rootURL: root, excludeFromBackup: false),
            credentialStore: InMemoryCredentialStore(),
            runRecovery: false
        )
        addTeardownBlock {
            app.close()
            try? FileManager.default.removeItem(at: root)
        }
        return app
    }

    private func upsertManualType(
        app: AppContainer,
        id: String,
        name: String,
        icon: String = "Coffee",
        color: String = "#a16b44",
        archived: Bool = false,
        deletedAt: String? = nil,
        fields: [RecordField] = []
    ) throws -> CustomRecordType {
        let ts = formatUtcMicros(app.db.clock.nowUtcMicros())
        return try app.db.inTransaction {
            let type = try CustomRecordType(
                id: id,
                name: name,
                description: "",
                icon: icon,
                color: color,
                sourceKind: .manual,
                archived: archived,
                sortOrder: 0,
                fields: fields,
                createdAt: ts,
                updatedAt: ts,
                updatedBy: app.instanceId,
                deletedAt: deletedAt,
                syncSeq: app.db.nextSyncSeq()
            )
            try app.records.repo.upsertType(type)
            return type
        }
    }

    private func occurrenceUtc(day: String, hour: Int = 12, timeZone: TimeZone) throws -> String {
        let bounds = try localDayUtcBounds(dateString: day, timeZone: timeZone)
        let startUs = try parseUtcMicros(bounds.startUtc)
        return formatUtcMicros(startUs + Int64(hour) * 3_600 * 1_000_000)
    }

    func testHomeLayoutRoundTripWithRepeatableRecordWidgetsAndLegacyCompatibility() throws {
        let app = try makeContainer()
        let coffee = HomeRecordWidgetConfig(
            typeId: "coffee",
            mode: .recent,
            highlightFieldKeys: ["bean", "score", "extra"],
            days: 30
        )
        XCTAssertEqual(coffee.highlightFieldKeys, ["bean", "score"])
        let weight = HomeRecordWidgetConfig(
            typeId: "weight",
            mode: .trend,
            trendFieldKey: "kg",
            highlightFieldKeys: ["fat"],
            days: 90
        )
        let layout = HomeLayoutConfig(
            items: [
                .module(.recentDiary),
                .record(id: "w-1", config: coffee, isWide: false),
                .record(id: "w-2", config: weight, isWide: true),
                .module(.syncConnection),
            ],
            lastBrowseModuleId: "records",
            wideModules: [.recentDiary, .syncConnection]
        )
        try app.homeLayout.saveLayout(layout)
        let reloaded = try app.homeLayout.loadLayout()
        XCTAssertEqual(reloaded, layout)
        XCTAssertEqual(reloaded.enabledModules, [.recentDiary, .syncConnection])
        XCTAssertFalse(reloaded.isWide(.record(id: "w-1", config: coffee, isWide: false)))
        XCTAssertTrue(reloaded.isWide(.record(id: "w-2", config: weight, isWide: true)))
    }

    func testDeletedTypeIsAutoPrunedWhileArchivedTypeStaysReadOnly() throws {
        let app = try makeContainer()
        let tz = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let today = "2026-12-25"
        let deletedTs = formatUtcMicros(app.db.clock.nowUtcMicros())

        _ = try upsertManualType(app: app, id: "snap", name: "随手拍", icon: "Camera", deletedAt: deletedTs)
        let archivedCoffee = try upsertManualType(
            app: app,
            id: "coffee",
            name: "咖啡手记",
            icon: "Coffee",
            archived: false
        )
        _ = try app.records.createManualRecord(
            typeId: archivedCoffee.id,
            occurredAt: try occurrenceUtc(day: today, hour: 14, timeZone: tz),
            contentMd: "耶加雪菲手冲\n干净清爽"
        )
        // Now archive coffee (simulating Windows archive synced to iOS)
        _ = try upsertManualType(app: app, id: "coffee", name: "咖啡手记", icon: "Coffee", archived: true)

        let initial = HomeLayoutConfig(
            items: [
                .module(.recentDiary),
                .record(id: "w-snap", config: HomeRecordWidgetConfig(typeId: "snap", mode: .photos, days: 30), isWide: false),
                .record(id: "w-coffee", config: HomeRecordWidgetConfig(typeId: "coffee", mode: .recent, days: 30), isWide: false),
            ]
        )
        try app.homeLayout.saveLayout(initial)

        let result = try app.loadHomeRecordWidgets(layout: initial, todayKey: today, timeZone: tz)
        XCTAssertTrue(result.didPruneDeletedTypes)
        XCTAssertEqual(result.layout.recordWidgets.map(\.id), ["w-coffee"])
        XCTAssertNil(result.snapshotsById["w-snap"])

        let coffeeSnap = try XCTUnwrap(result.snapshotsById["w-coffee"])
        XCTAssertTrue(coffeeSnap.type.archived)
        XCTAssertEqual(coffeeSnap.headline, "耶加雪菲手冲")

        // Persisted layout was cleaned up automatically.
        let persisted = try app.homeLayout.loadLayout()
        XCTAssertEqual(persisted.recordWidgets.map(\.id), ["w-coffee"])
    }

    func testEvaluatorWindowZeroPreservationPhotosAndDeactivatedFields() throws {
        let app = try makeContainer()
        let tz = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let today = "2026-12-17"

        let distField = try RecordField(fieldKey: "dist", displayName: "距离", kind: .float, unit: "km", active: true, highlight: true)
        let noteField = try RecordField(fieldKey: "note", displayName: "备注", kind: .text, unit: "", active: false, highlight: false)
        let runType = try upsertManualType(
            app: app,
            id: "run",
            name: "晨跑",
            icon: "Footprints",
            color: "#ae5c48",
            fields: [distField, noteField]
        )

        let outOfRange = try app.records.createManualRecord(
            typeId: runType.id,
            occurredAt: try occurrenceUtc(day: "2026-12-10", timeZone: tz),
            fields: ["dist": .double(8)]
        )
        let day11 = try app.records.createManualRecord(
            typeId: runType.id,
            occurredAt: try occurrenceUtc(day: "2026-12-11", timeZone: tz),
            fields: ["dist": .double(6)]
        )
        let day16Zero = try app.records.createManualRecord(
            typeId: runType.id,
            occurredAt: try occurrenceUtc(day: "2026-12-16", timeZone: tz),
            fields: ["dist": .double(0)]
        )
        let day17PhotoOnly = try app.records.createManualRecord(
            typeId: runType.id,
            occurredAt: try occurrenceUtc(day: "2026-12-17", timeZone: tz),
            contentMd: "",
            fields: [:]
        )

        // Attach 2 images to day17 and 1 image to day11
        _ = try app.media.attachBytes(
            ownerType: "custom_record",
            ownerId: day17PhotoOnly.id,
            data: Data([1, 2, 3]),
            mediaKind: .image,
            ext: "jpg",
            mimeType: "image/jpeg",
            sortOrder: 0
        )
        _ = try app.media.attachBytes(
            ownerType: "custom_record",
            ownerId: day17PhotoOnly.id,
            data: Data([4, 5, 6]),
            mediaKind: .image,
            ext: "jpg",
            mimeType: "image/jpeg",
            sortOrder: 1
        )
        _ = try app.media.attachBytes(
            ownerType: "custom_record",
            ownerId: day11.id,
            data: Data([7, 8, 9]),
            mediaKind: .image,
            ext: "jpg",
            mimeType: "image/jpeg",
            sortOrder: 0
        )
        _ = outOfRange

        // 1. Trend mode: ignores day10 (outside 7d) and day17 (no numeric dist), preserves 0!
        let trendLayout = HomeLayoutConfig(items: [
            .record(
                id: "w-trend",
                config: HomeRecordWidgetConfig(typeId: runType.id, mode: .trend, trendFieldKey: "dist", highlightFieldKeys: ["note"], days: 7),
                isWide: true
            ),
            .record(
                id: "w-photo",
                config: HomeRecordWidgetConfig(typeId: runType.id, mode: .photos, highlightFieldKeys: ["note"], days: 7),
                isWide: false
            ),
        ])
        let loaded = try app.loadHomeRecordWidgets(layout: trendLayout, todayKey: today, timeZone: tz)
        let trendSnap = try XCTUnwrap(loaded.snapshotsById["w-trend"])
        XCTAssertNil(trendSnap.issue) // Inactive highlight field is ignored, does NOT break card
        XCTAssertEqual(trendSnap.latestEntry?.id, day16Zero.id)
        XCTAssertEqual(trendSnap.headline, "0")
        XCTAssertEqual(trendSnap.trendValues, [6.0, 0.0])

        // 2. Pure-photo detection & 3-photo strip ordering (most recent entry first, sortOrder ASC)
        let photoSnap = try XCTUnwrap(loaded.snapshotsById["w-photo"])
        XCTAssertTrue(photoSnap.isPurePhoto)
        XCTAssertFalse(photoSnap.isMixedPhoto)
        XCTAssertEqual(photoSnap.latestPhotos.count, 2)
        XCTAssertEqual(photoSnap.recentPhotos.count, 3)
        XCTAssertEqual(photoSnap.recentPhotos[0].ownerId, day17PhotoOnly.id)
        XCTAssertEqual(photoSnap.recentPhotos[1].ownerId, day17PhotoOnly.id)
        XCTAssertEqual(photoSnap.recentPhotos[2].ownerId, day11.id)

        // 3. Deactivated trend field returns explicit issue
        let inactiveDist = try RecordField(fieldKey: "dist", displayName: "距离", kind: .float, unit: "km", active: false, highlight: false)
        _ = try upsertManualType(app: app, id: "run", name: "晨跑", fields: [inactiveDist, noteField])
        let afterDeactivate = try app.loadHomeRecordWidgets(layout: trendLayout, todayKey: today, timeZone: tz)
        XCTAssertEqual(afterDeactivate.snapshotsById["w-trend"]?.issue, .trendFieldDeactivated)
    }
}
