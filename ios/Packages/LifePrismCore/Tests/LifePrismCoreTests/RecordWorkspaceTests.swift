import Foundation
import LifePrismAdapters
import LifePrismBootstrap
import LifePrismInfra
import LifePrismShared
import MediaContext
import RecordsContext
import SyncContext
import XCTest

final class RecordWorkspaceTests: XCTestCase {
    private func fixture() throws -> (AppContainer, CustomRecordType) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lp-records-\(UUID().uuidString)")
        let app = try AppContainer(paths: LifePrismDataPaths(rootURL: root, excludeFromBackup: false),
                                   credentialStore: InMemoryCredentialStore(), runRecovery: false)
        addTeardownBlock {
            app.close()
            try FileManager.default.removeItem(at: root)
        }
        let field = try RecordField(fieldKey: "pages", displayName: "页数", kind: .integer, unit: "页",
                                    active: true, highlight: true)
        let ts = formatUtcMicros(app.db.clock.nowUtcMicros())
        let type = try app.db.inTransaction {
            let type = try CustomRecordType(id: "books", name: "读书", description: "", icon: "BookOpen", color: "#2B4C6F",
                sourceKind: .manual, archived: false, sortOrder: 1, fields: [field], createdAt: ts, updatedAt: ts,
                updatedBy: app.instanceId, syncSeq: app.db.nextSyncSeq())
            try app.records.repo.upsertType(type)
            return type
        }
        return (app, type)
    }

    func testManualWritesReserveSpaceForSyncEnvelopeAndDeletion() throws {
        let (app, _) = try fixture()
        let type = try app.records.createManualType(
            name: "文本", fields: [NewRecordFieldSpec(displayName: "摘录")]
        )
        let field = try XCTUnwrap(type.fields.first).fieldKey
        let saved = try app.records.createManualRecord(typeId: type.id, fields: [field: .string("保留原文")])
        // One backslash becomes four bytes after encoding fields_json and its outer string.
        let escaped = String(repeating: "\\", count: SyncProtocolConstants.maxChangesPayloadBytes / 4)
        let oversized: [String: RecordFieldValue] = [field: .string(escaped)]
        let before = try app.syncStore.currentSyncSeq()
        XCTAssertThrowsError(try app.records.createManualRecord(typeId: type.id, fields: oversized))
        XCTAssertThrowsError(try app.records.updateManualRecord(id: saved.id, fields: oversized)) { error in
            XCTAssertEqual((error as? SyncCoreError)?.code, "RECORD_SYNC_PAYLOAD_TOO_LARGE")
            XCTAssertTrue(error.localizedDescription.contains(saved.id))
            XCTAssertTrue(error.localizedDescription.contains("缩小字段"))
        }
        XCTAssertEqual(try app.syncStore.currentSyncSeq(), before)
        XCTAssertEqual(try app.records.repo.fetchRecord(id: saved.id)?.fields[field], .string("保留原文"))

        // Reproduce an old client whose local save predated the wire budget.
        try app.db.inTransaction {
            try app.records.repo.upsertRecord(saved.with(fields: oversized, syncSeq: app.db.nextSyncSeq()))
        }
        let legacy = try XCTUnwrap(app.records.getRecordSnapshot(id: saved.id).latest)
        XCTAssertEqual(legacy.fields[field], .string(escaped))
        XCTAssertThrowsError(try app.syncStore.getChangesPage(
            sinceSeq: before, targetPeerId: "win#wire", forPush: true
        )) { error in
            XCTAssertEqual((error as? SyncCoreError)?.code, "PAYLOAD_TOO_LARGE")
            XCTAssertTrue(error.localizedDescription.contains(saved.id))
        }
        let repaired = try app.records.updateManualRecord(id: saved.id, fields: [field: .string("已缩小")])
        let page = try app.syncStore.getChangesPage(sinceSeq: before, targetPeerId: "win#wire", forPush: true)
        XCTAssertEqual(page.batch.tables["custom_records"], [try repaired.toSyncRow()])
    }

    func testRecordExactlyAtWriteBudgetCanBeDeletedAndPushedIntact() throws {
        let (app, _) = try fixture()
        let type = try app.records.createManualType(
            name: "文本", fields: [NewRecordFieldSpec(displayName: "摘录")]
        )
        let field = try XCTUnwrap(type.fields.first).fieldKey
        let seed = try app.records.createManualRecord(
            typeId: type.id, contentMd: "中文😀", fields: [field: .string("a")]
        )
        let base = try seed.toSyncRow().estimatedWireBytes()
        let extra = SyncProtocolConstants.maxCustomRecordWireBytes - base
        let text = "a" + String(repeating: "\\", count: extra / 4) + String(repeating: "x", count: extra % 4)
        let saved = try app.records.updateManualRecord(id: seed.id, fields: [field: .string(text)])
        XCTAssertEqual(try saved.toSyncRow().estimatedWireBytes(), SyncProtocolConstants.maxCustomRecordWireBytes)
        XCTAssertThrowsError(try app.records.updateManualRecord(id: saved.id, contentMd: saved.contentMd + "x"))
        XCTAssertEqual(try app.syncStore.currentSyncSeq(), saved.syncSeq)
        let result = try app.records.deleteManualRecord(id: saved.id)
        XCTAssertTrue(result.deleted)
        let page = try app.syncStore.getChangesPage(sinceSeq: saved.syncSeq, targetPeerId: "win#wire", forPush: true)
        let wire = try XCTUnwrap(page.encodedWireData)
        XCTAssertLessThanOrEqual(wire.count, SyncProtocolConstants.maxChangesPayloadBytes)
        let tombstone = try XCTUnwrap(page.batch.tables["custom_records"]?.first)
        XCTAssertEqual(tombstone.pk, saved.id)
        XCTAssertNotNil(tombstone.deletedAt)
        XCTAssertEqual(tombstone.payloadValue(for: "fields_json"), .string(try saved.encodeFieldsJSON()))
    }

    func testOnlyNewMobileTypesRequireVersionSevenIdentifiers() throws {
        let (app, oldType) = try fixture()
        XCTAssertThrowsError(try app.records.createManualType(
            name: "错误版本", typeId: "018fa029-5dc0-4c91-b62d-adedcd1b3142"
        ))
        XCTAssertThrowsError(try app.records.createManualType(
            name: "错误变体", typeId: "018fa029-5dc0-7c91-062d-adedcd1b3142"
        ))
        let id = "018fa029-5dc0-7c91-b62d-adedcd1b3142"
        XCTAssertEqual(try app.records.createManualType(name: "新类型", typeId: id).id, id)
        XCTAssertEqual(try app.records.createManualRecord(typeId: oldType.id, contentMd: "旧类型").typeId, oldType.id)
    }

    func testRangeAcrossMonthsReverseAndSingleDay() {
        var range = RecordInterval()
        range.select("2027-01-02")
        XCTAssertNil(range.end)
        range.select("2026-12-31")
        XCTAssertTrue(range.includes("2026-12-31"))
        XCTAssertTrue(range.includes("2027-01-01"))
        XCTAssertTrue(range.includes("2027-01-02"))
        XCTAssertFalse(range.includes("2027-01-03"))
        range.select("2028-02-29")
        range.select("2028-02-29")
        XCTAssertEqual(range, RecordInterval(day: "2028-02-29"))
    }

    func testGroupingByLocalDayAndChronologicalOrder() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 28800))
        let points = [RecordPoint(date: Date(timeIntervalSince1970: 60000), value: 6),
                      RecordPoint(date: Date(timeIntervalSince1970: 57000), value: 1),
                      RecordPoint(date: Date(timeIntervalSince1970: 57600), value: 2)]
        XCTAssertEqual(RecordPoint.series(points, mode: .points, timeZone: zone).map(\.value), [1,2,6])
        XCTAssertEqual(RecordPoint.series(points, mode: .mean, timeZone: zone).map(\.value), [1,4])
        XCTAssertEqual(RecordPoint.series(points, mode: .sum, timeZone: zone).map(\.value), [1,8])
    }

    func testWorkspaceLoadsOnlyRequestedDaysAndReportsEarlierRows() throws {
        let (app, type) = try fixture()
        let now = Date()
        let today = todayLocalDateString(date: now)
        let oldDate = Calendar.autoupdatingCurrent.date(byAdding: .day, value: -10, to: now)!
        let oldDay = todayLocalDateString(date: oldDate)
        func occurrence(_ day: String) throws -> String {
            let bounds = try localDayUtcBounds(dateString: day)
            return formatUtcMicros(try parseUtcMicros(bounds.startUtc) + 12 * 60 * 60 * 1_000_000)
        }
        _ = try app.records.createManualRecord(typeId: type.id, occurredAt: occurrence(oldDay), fields: ["pages": .int(1)])
        _ = try app.records.createManualRecord(typeId: type.id, occurredAt: occurrence(today), fields: ["pages": .int(2)])

        let recentDate = Calendar.autoupdatingCurrent.date(byAdding: .day, value: -6, to: now)!
        let recentStart = todayLocalDateString(date: recentDate)
        let workspace = try app.recordWorkspace(startDay: recentStart, endDay: today)
        XCTAssertEqual(workspace.rows.count, 1)
        XCTAssertEqual(workspace.rows.first?.record.fields["pages"], .int(2))
        XCTAssertEqual(workspace.counts[type.id], 2)
        XCTAssertTrue(workspace.hasEarlier)
        XCTAssertEqual(try app.recordWorkspace(startDay: oldDay, endDay: oldDay).rows.count, 1)
    }

    func testMediaOnlyRecordAndTextEditPreserveStagedFile() throws {
        let (app, type) = try fixture()
        let file = app.paths.dbURL.deletingLastPathComponent().appendingPathComponent("sample.jpg")
        let content = Data([7, 4, 1])
        try content.write(to: file)
        var draft = RecordDraft(instanceId: app.instanceId, type: type)
        draft.attachments = [.add(file, .image, "jpg", "image/jpeg")]
        try app.saveRecord(draft)
        let row = try XCTUnwrap(app.recordWorkspace().rows.first)
        let item = try XCTUnwrap(row.media.first)
        XCTAssertEqual(try app.mediaBlobs.readBytes(item.sha256), content)
        var update = RecordDraft(instanceId: app.instanceId, type: type, original: row)
        update.content = "更新正文"
        try app.saveRecord(update)
        let updated = try XCTUnwrap(app.recordWorkspace().rows.first)
        XCTAssertEqual(updated.media, [item])
        XCTAssertEqual(updated.record.contentMd, "更新正文")
    }

    func testValidationRollbackAndStaleAttachments() throws {
        let (app, type) = try fixture()
        var draft = RecordDraft(instanceId: app.instanceId, type: type)
        XCTAssertThrowsError(try app.saveRecord(draft))
        draft.values["pages"] = "12.5"
        XCTAssertThrowsError(try app.saveRecord(draft))
        draft.values["pages"] = "12"
        draft.attachments = [.keep("not-owned")]
        XCTAssertThrowsError(try app.saveRecord(draft))
        XCTAssertTrue(try app.recordWorkspace().rows.isEmpty)
        draft.attachments = []
        let saved = try app.saveRecord(draft)
        let original = try XCTUnwrap(app.recordWorkspace().rows.first)
        XCTAssertEqual(original.record.fields["pages"], .int(12))
        let a = try app.media.attachBytes(ownerType: "custom_record", ownerId: saved.id, data: Data([1]),
                                          mediaKind: .audio, ext: "m4a", mimeType: "audio/mp4", transcriptText: "林中")
        var stale = RecordDraft(instanceId: app.instanceId, type: type, original: original)
        stale.content = "stale"
        XCTAssertThrowsError(try app.saveRecord(stale))
        XCTAssertThrowsError(try app.deleteRecord(original, instanceId: app.instanceId))
        let b = try app.media.attachBytes(ownerType: "custom_record", ownerId: saved.id, data: Data([2]),
                                          mediaKind: .image, ext: "jpg", mimeType: "image/jpeg", sortOrder: 1)
        let row = try XCTUnwrap(app.recordWorkspace().rows.first)
        XCTAssertTrue(row.matches("林中"))
        XCTAssertEqual(row.record, saved)
        var edit = RecordDraft(instanceId: app.instanceId, type: type, original: row)
        edit.attachments = [.keep(b.id), .keep(a.id)]
        edit.content = "顺序"
        try app.saveRecord(edit)
        XCTAssertThrowsError(try app.saveRecord(edit))
        let updated = try XCTUnwrap(app.recordWorkspace().rows.first)
        XCTAssertEqual(updated.media.map(\.id), [b.id, a.id])
        XCTAssertTrue(updated.matches("林中"))
        try app.deleteRecord(updated, instanceId: app.instanceId)
        XCTAssertTrue(try app.recordWorkspace().rows.isEmpty)
        XCTAssertTrue(try app.media.listActiveMedia(ownerType: "custom_record", ownerId: row.id).isEmpty)
    }

    func testCreateManualTypeWithInitialFieldsValidationAndRecordSave() throws {
        let (app, _) = try fixture()
        var usedKeys = Set<String>()
        XCTAssertEqual(makeRecordFieldKey(displayName: "Rating", kind: .float, used: &usedKeys), "rating")
        XCTAssertEqual(makeRecordFieldKey(displayName: "Rating", kind: .float, used: &usedKeys), "rating_2")
        XCTAssertEqual(makeRecordFieldKey(displayName: "评分", kind: .float, used: &usedKeys), "float")
        XCTAssertEqual(makeRecordFieldKey(displayName: "constructor", kind: .text, used: &usedKeys), "text")

        // Validation guards
        XCTAssertThrowsError(try app.records.createManualType(name: "   "))
        XCTAssertThrowsError(try app.records.createManualType(name: "读书")) // duplicate of fixture type
        XCTAssertThrowsError(try app.records.createManualType(name: "保留", typeId: "quick-note"))
        XCTAssertThrowsError(try app.records.createManualType(name: "非法图标", icon: "NotAnIcon"))
        XCTAssertThrowsError(try app.records.createManualType(
            name: "超额重点",
            fields: [
                NewRecordFieldSpec(displayName: "一", kind: .text, highlight: true),
                NewRecordFieldSpec(displayName: "二", kind: .integer, highlight: true),
                NewRecordFieldSpec(displayName: "三", kind: .float, highlight: true),
            ]
        ))
        XCTAssertThrowsError(try app.records.createManualType(
            name: "重名字段",
            fields: [
                NewRecordFieldSpec(displayName: "评分", kind: .float),
                NewRecordFieldSpec(displayName: " 评分 ", kind: .integer),
            ]
        ))

        // Valid creation with mixed initial fields (text unit auto-cleared)
        let created = try app.records.createManualType(
            name: " 探店笔记 ",
            description: " 咖啡与甜品 ",
            icon: "Coffee",
            color: "#a16b44",
            fields: [
                NewRecordFieldSpec(displayName: "店名", kind: .text, unit: "忽略单位", highlight: true),
                NewRecordFieldSpec(displayName: "评分", kind: .float, unit: "分", highlight: true),
                NewRecordFieldSpec(displayName: "人均", kind: .integer, unit: "元", highlight: false),
            ]
        )
        XCTAssertEqual(created.name, "探店笔记")
        XCTAssertEqual(created.description, "咖啡与甜品")
        XCTAssertEqual(created.sourceKind, .manual)
        XCTAssertFalse(created.archived)
        XCTAssertNil(created.receivedFromPeer)
        XCTAssertGreaterThan(created.syncSeq, 0)
        XCTAssertEqual(created.fields.count, 3)
        XCTAssertEqual(created.fields[0].unit, "")
        XCTAssertEqual(created.fields[1].unit, "分")
        XCTAssertEqual(created.fields[2].kind, .integer)
        XCTAssertTrue(created.fields.allSatisfy(\.active))

        // Immediately write a record using the newly created type
        var draft = RecordDraft(instanceId: app.instanceId, type: created)
        draft.content = "安静的木桌"
        draft.values[created.fields[0].fieldKey] = "白鸟咖啡"
        draft.values[created.fields[1].fieldKey] = "4.8"
        draft.values[created.fields[2].fieldKey] = "38"
        let saved = try app.saveRecord(draft)
        XCTAssertEqual(saved.typeId, created.id)
        XCTAssertGreaterThan(saved.syncSeq, created.syncSeq)

        let ws = try app.recordWorkspace()
        XCTAssertTrue(ws.types.contains(where: { $0.id == created.id }))
        let row = try XCTUnwrap(ws.rows.first(where: { $0.id == saved.id }))
        XCTAssertEqual(row.record.fields[created.fields[0].fieldKey], .string("白鸟咖啡"))
        XCTAssertEqual(row.record.fields[created.fields[1].fieldKey], .double(4.8))
        XCTAssertEqual(row.record.fields[created.fields[2].fieldKey], .int(38))
    }
}
