import Foundation
import LifePrismInfra
import LifePrismShared

public final class ValuesService: @unchecked Sendable {
    private static let presetsSeededKey = "values_presets_seeded_v1"
    private static let romans = ["I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X", "XI", "XII"]

    public let db: SqliteDatabase
    public let repo: SqliteValuesRepository

    public var instanceId: String { db.instanceId }

    public init(db: SqliteDatabase, repo: SqliteValuesRepository? = nil) {
        self.db = db
        self.repo = repo ?? SqliteValuesRepository(db: db)
    }

    private static func autoRoman(_ index: Int) -> String {
        if index >= 0 && index < romans.count { return romans[index] }
        return String(index + 1)
    }

    public func ensurePresetsSeeded() throws {
        let already: Bool = try db.inRead { try db.getMeta(Self.presetsSeededKey) != nil }
        if already { return }
        try db.inTransaction {
            if try db.getMeta(Self.presetsSeededKey) != nil { return }
            if try repo.countAllValues() == 0 {
                for (idx, preset) in ValuesPresets.coreValues.enumerated() {
                    let val = try CoreValue(
                        id: preset.id,
                        roman: preset.roman,
                        keyword: preset.keyword,
                        english: preset.english,
                        essence: preset.essence,
                        accent: preset.accent,
                        haloRgb: preset.haloRgb,
                        worldX: preset.worldX,
                        worldY: preset.worldY,
                        worldZ: preset.worldZ,
                        mobileX: preset.mobileX,
                        mobileY: preset.mobileY,
                        sortOrder: Int64(idx),
                        createdAt: SyncProtocolConstants.seedTimestamp,
                        updatedAt: SyncProtocolConstants.seedTimestamp,
                        updatedBy: SyncProtocolConstants.seedActor,
                        deletedAt: nil,
                        receivedFromPeer: nil,
                        syncSeq: 0
                    )
                    try repo.upsertValue(val)
                    for (sIdx, sc) in preset.scenarios.enumerated() {
                        let scenario = try ValueScenario(
                            id: sc.id,
                            valueId: preset.id,
                            kind: sc.kind,
                            context: sc.context,
                            commitment: sc.commitment,
                            practice: sc.practice,
                            quadrant: sc.quadrant,
                            sortOrder: Int64(sIdx),
                            createdAt: SyncProtocolConstants.seedTimestamp,
                            updatedAt: SyncProtocolConstants.seedTimestamp,
                            updatedBy: SyncProtocolConstants.seedActor,
                            deletedAt: nil,
                            receivedFromPeer: nil,
                            syncSeq: 0
                        )
                        try repo.upsertScenario(scenario)
                    }
                }
                for fil in ValuesPresets.filaments {
                    let filament = try ValueFilament(
                        id: fil.id,
                        fromValueId: fil.fromValueId,
                        toValueId: fil.toValueId,
                        tension: fil.tension,
                        createdAt: SyncProtocolConstants.seedTimestamp,
                        updatedAt: SyncProtocolConstants.seedTimestamp,
                        updatedBy: SyncProtocolConstants.seedActor,
                        deletedAt: nil,
                        receivedFromPeer: nil,
                        syncSeq: 0
                    )
                    try repo.upsertFilament(filament)
                }
            }
            try db.setMeta(Self.presetsSeededKey, value: "1")
        }
    }

    public func getUniverse(seedDefaults: Bool = true) throws -> ValueUniverseSnapshot {
        if seedDefaults { try ensurePresetsSeeded() }
        return try db.inRead {
            let values = try repo.listValues(includeDeleted: false)
            let scenarios = try repo.listScenarios(includeDeleted: false)
            let filaments = try repo.listFilaments(includeDeleted: false)

            var byValue: [String: [ValueScenario]] = [:]
            for v in values { byValue[v.id] = [] }
            for sc in scenarios where byValue[sc.valueId] != nil {
                byValue[sc.valueId]?.append(sc)
            }
            let activeIds = Set(values.map(\.id))
            let activeFilaments = filaments.filter { activeIds.contains($0.fromValueId) && activeIds.contains($0.toValueId) }
            return ValueUniverseSnapshot(
                values: values.map { CoreValueWithScenarios(value: $0, scenarios: byValue[$0.id] ?? []) },
                filaments: activeFilaments
            )
        }
    }

    @discardableResult
    public func createValue(
        keyword: String,
        english: String = "",
        essence: String = "",
        roman: String? = nil,
        accent: String = "#2B4C6F",
        haloRgb: String = "",
        worldX: Double = 0.0,
        worldY: Double = 0.0,
        worldZ: Double = 1.0,
        mobileX: Double = 0.0,
        mobileY: Double = 0.0,
        valueId: String? = nil
    ) throws -> CoreValue {
        try ensurePresetsSeeded()
        let cleanAccent = try normalizeValueHexColor(accent)
        let cleanHalo = try normalizeHaloRgb(haloRgb, fallbackHex: cleanAccent)
        let cleanKw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return try db.inTransaction {
            let existing = try repo.listValues(includeDeleted: false)
            let nextOrder = (existing.map(\.sortOrder).max() ?? -1) + 1
            let ts = formatUtcMicros(db.clock.nowUtcMicros())
            let id = try valueId.map { try requireIdentifier($0, label: "value_id") } ?? "val-\(randomShortHex12())"
            let seq = try db.nextSyncSeq()
            let val = try CoreValue(
                id: id,
                roman: roman ?? Self.autoRoman(existing.count),
                keyword: cleanKw,
                english: english.trimmingCharacters(in: .whitespacesAndNewlines),
                essence: essence.trimmingCharacters(in: .whitespacesAndNewlines),
                accent: cleanAccent,
                haloRgb: cleanHalo,
                worldX: worldX,
                worldY: worldY,
                worldZ: worldZ,
                mobileX: mobileX,
                mobileY: mobileY,
                sortOrder: nextOrder,
                createdAt: ts,
                updatedAt: ts,
                updatedBy: instanceId,
                deletedAt: nil,
                receivedFromPeer: nil,
                syncSeq: seq
            )
            try repo.upsertValue(val)
            return val
        }
    }

    @discardableResult
    public func updateValue(
        id: String,
        keyword: String? = nil,
        english: String? = nil,
        essence: String? = nil,
        roman: String? = nil,
        accent: String? = nil,
        haloRgb: String? = nil,
        worldX: Double? = nil,
        worldY: Double? = nil,
        worldZ: Double? = nil,
        mobileX: Double? = nil,
        mobileY: Double? = nil,
        sortOrder: Int64? = nil
    ) throws -> CoreValue {
        try db.inTransaction {
            guard let existing = try repo.fetchValue(id: id), !existing.isDeleted else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "CoreValue not found: \(id)")
            }
            let nextAccent = try accent.map { try normalizeValueHexColor($0) } ?? existing.accent
            let nextHalo: String
            if let haloRgb = haloRgb {
                nextHalo = try normalizeHaloRgb(haloRgb, fallbackHex: nextAccent)
            } else if accent != nil {
                nextHalo = try hexToHaloRgb(nextAccent)
            } else {
                nextHalo = existing.haloRgb
            }
            let ts = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: existing.updatedAt)
            let seq = try db.nextSyncSeq()
            let updated = try existing.with(
                roman: roman,
                keyword: keyword?.trimmingCharacters(in: .whitespacesAndNewlines),
                english: english?.trimmingCharacters(in: .whitespacesAndNewlines),
                essence: essence?.trimmingCharacters(in: .whitespacesAndNewlines),
                accent: nextAccent,
                haloRgb: nextHalo,
                worldX: worldX,
                worldY: worldY,
                worldZ: worldZ,
                mobileX: mobileX,
                mobileY: mobileY,
                sortOrder: sortOrder,
                updatedAt: ts,
                updatedBy: instanceId,
                receivedFromPeer: .some(nil),
                syncSeq: seq
            )
            try repo.upsertValue(updated)
            return updated
        }
    }

    /// Cascades soft-delete to all active scenarios & filaments using per-child `hlcNext(nowUs, child.updatedAt)`.
    @discardableResult
    public func deleteValue(id: String) throws -> Bool {
        try db.inTransaction {
            guard let existing = try repo.fetchValue(id: id), !existing.isDeleted else {
                return false
            }
            let nowUs = db.clock.nowUtcMicros()
            let ts = try hlcNext(nowUs: nowUs, prev: existing.updatedAt)
            let seq = try db.nextSyncSeq()
            let deletedVal = try existing.with(
                updatedAt: ts,
                updatedBy: instanceId,
                deletedAt: .some(ts),
                receivedFromPeer: .some(nil),
                syncSeq: seq
            )
            try repo.upsertValue(deletedVal)

            for sc in try repo.listScenarios(valueId: id, includeDeleted: false) {
                let scTs = try hlcNext(nowUs: nowUs, prev: sc.updatedAt)
                let scSeq = try db.nextSyncSeq()
                let delSc = try sc.with(
                    updatedAt: scTs,
                    updatedBy: instanceId,
                    deletedAt: .some(scTs),
                    receivedFromPeer: .some(nil),
                    syncSeq: scSeq
                )
                try repo.upsertScenario(delSc)
            }

            for fil in try repo.listFilaments(includeDeleted: false)
                where utf8Equal(fil.fromValueId, id) || utf8Equal(fil.toValueId, id)
            {
                let filTs = try hlcNext(nowUs: nowUs, prev: fil.updatedAt)
                let filSeq = try db.nextSyncSeq()
                let delFil = try fil.with(
                    updatedAt: filTs,
                    updatedBy: instanceId,
                    deletedAt: .some(filTs),
                    receivedFromPeer: .some(nil),
                    syncSeq: filSeq
                )
                try repo.upsertFilament(delFil)
            }
            return true
        }
    }

    @discardableResult
    public func createScenario(
        valueId: String,
        kind: ScenarioKind,
        context: String,
        commitment: String,
        practice: String = "",
        quadrant: Int64 = 0,
        scenarioId: String? = nil
    ) throws -> ValueScenario {
        try db.inTransaction {
            guard let parent = try repo.fetchValue(id: valueId), !parent.isDeleted else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "CoreValue not found: \(valueId)")
            }
            let existing = try repo.listScenarios(valueId: valueId, includeDeleted: false)
            let nextOrder = (existing.map(\.sortOrder).max() ?? -1) + 1
            let ts = formatUtcMicros(db.clock.nowUtcMicros())
            let id = try scenarioId.map { try requireIdentifier($0, label: "scenario_id") } ?? "sc-\(randomShortHex12())"
            let seq = try db.nextSyncSeq()
            let sc = try ValueScenario(
                id: id,
                valueId: valueId,
                kind: kind,
                context: context.trimmingCharacters(in: .whitespacesAndNewlines),
                commitment: commitment.trimmingCharacters(in: .whitespacesAndNewlines),
                practice: practice.trimmingCharacters(in: .whitespacesAndNewlines),
                quadrant: quadrant,
                sortOrder: nextOrder,
                createdAt: ts,
                updatedAt: ts,
                updatedBy: instanceId,
                syncSeq: seq
            )
            try repo.upsertScenario(sc)
            return sc
        }
    }

    @discardableResult
    public func deleteScenario(id: String) throws -> Bool {
        try db.inTransaction {
            guard let existing = try repo.fetchScenario(id: id), !existing.isDeleted else { return false }
            let ts = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: existing.updatedAt)
            let seq = try db.nextSyncSeq()
            try repo.upsertScenario(
                try existing.with(
                    updatedAt: ts,
                    updatedBy: instanceId,
                    deletedAt: .some(ts),
                    receivedFromPeer: .some(nil),
                    syncSeq: seq
                )
            )
            return true
        }
    }

    @discardableResult
    public func createFilament(fromValueId: String, toValueId: String, tension: Double = 0.75) throws -> ValueFilament {
        try db.inTransaction {
            let ts = formatUtcMicros(db.clock.nowUtcMicros())
            let id = "fil-\(randomShortHex12())"
            let seq = try db.nextSyncSeq()
            let fil = try ValueFilament(
                id: id,
                fromValueId: fromValueId,
                toValueId: toValueId,
                tension: tension,
                createdAt: ts,
                updatedAt: ts,
                updatedBy: instanceId,
                syncSeq: seq
            )
            try repo.upsertFilament(fil)
            return fil
        }
    }

    @discardableResult
    public func deleteFilament(id: String) throws -> Bool {
        try db.inTransaction {
            guard let existing = try repo.fetchFilament(id: id), !existing.isDeleted else { return false }
            let ts = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: existing.updatedAt)
            let seq = try db.nextSyncSeq()
            try repo.upsertFilament(
                try existing.with(
                    updatedAt: ts,
                    updatedBy: instanceId,
                    deletedAt: .some(ts),
                    receivedFromPeer: .some(nil),
                    syncSeq: seq
                )
            )
            return true
        }
    }
}

public final class CommitmentService: @unchecked Sendable {
    public let db: SqliteDatabase
    public let repo: SqliteValuesRepository

    public var instanceId: String { db.instanceId }

    public init(db: SqliteDatabase, repo: SqliteValuesRepository? = nil) {
        self.db = db
        self.repo = repo ?? SqliteValuesRepository(db: db)
    }

    public func listCommitments(status: CommitmentStatus? = nil) throws -> [Commitment] {
        try db.inRead {
            try repo.listCommitments(status: status, includeDeleted: false)
        }
    }

    @discardableResult
    public func createCommitment(
        content: String,
        valueLabel: String = "",
        status: CommitmentStatus = .active,
        statusNote: String = "",
        commitmentId: String? = nil
    ) throws -> Commitment {
        try db.inTransaction {
            let ts = formatUtcMicros(db.clock.nowUtcMicros())
            let id = try commitmentId.map { try requireIdentifier($0, label: "commitment_id") } ?? "cmt-\(randomShortHex12())"
            let seq = try db.nextSyncSeq()
            let cmt = try Commitment(
                id: id,
                content: content.trimmingCharacters(in: .whitespacesAndNewlines),
                valueLabel: valueLabel.trimmingCharacters(in: .whitespacesAndNewlines),
                status: status,
                statusNote: statusNote.trimmingCharacters(in: .whitespacesAndNewlines),
                createdAt: ts,
                updatedAt: ts,
                updatedBy: instanceId,
                syncSeq: seq
            )
            try repo.upsertCommitment(cmt)
            return cmt
        }
    }

    @discardableResult
    public func updateCommitment(
        id: String,
        content: String? = nil,
        valueLabel: String? = nil,
        status: CommitmentStatus? = nil,
        statusNote: String? = nil
    ) throws -> Commitment {
        try db.inTransaction {
            guard let existing = try repo.fetchCommitment(id: id), !existing.isDeleted else {
                throw SyncCoreError.notFound(code: "NOT_FOUND", detail: "Commitment not found: \(id)")
            }
            let ts = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: existing.updatedAt)
            let seq = try db.nextSyncSeq()
            let updated = try existing.with(
                content: content?.trimmingCharacters(in: .whitespacesAndNewlines),
                valueLabel: valueLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                status: status,
                statusNote: statusNote?.trimmingCharacters(in: .whitespacesAndNewlines),
                updatedAt: ts,
                updatedBy: instanceId,
                receivedFromPeer: .some(nil),
                syncSeq: seq
            )
            try repo.upsertCommitment(updated)
            return updated
        }
    }

    @discardableResult
    public func deleteCommitment(id: String) throws -> Bool {
        try db.inTransaction {
            guard let existing = try repo.fetchCommitment(id: id), !existing.isDeleted else { return false }
            let ts = try hlcNext(nowUs: db.clock.nowUtcMicros(), prev: existing.updatedAt)
            let seq = try db.nextSyncSeq()
            try repo.upsertCommitment(
                try existing.with(
                    updatedAt: ts,
                    updatedBy: instanceId,
                    deletedAt: .some(ts),
                    receivedFromPeer: .some(nil),
                    syncSeq: seq
                )
            )
            return true
        }
    }
}
