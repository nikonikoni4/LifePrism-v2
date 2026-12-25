import Foundation
import LifePrismInfra
import LifePrismShared
import MediaContext
import RecordsContext

public enum HomeRecordPreview {
    /// Extracts a concise single-line title and summary excerpt from lightweight Markdown,
    /// mirroring desktop `Summary.tsx`'s `preview()`.
    public static func parse(_ contentMd: String) -> (title: String, excerpt: String) {
        var text = String(contentMd.prefix(1200)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ("", "") }

        // Replace ![alt](url) -> alt and [label](url) -> label
        text = replacingRegex(in: text, pattern: #"!\[([^\]]*)\]\([^)]*\)"#, template: "$1")
        text = replacingRegex(in: text, pattern: #"\[([^\]]+)\]\([^)]*\)"#, template: "$1")
        // Strip leading markdown block syntax per line
        let lines = text
            .components(separatedBy: .newlines)
            .map { line -> String in
                var s = replacingRegex(in: line, pattern: #"^\s*(?:#{1,6}|>|[-*+])\s+"#, template: "")
                s = s.replacingOccurrences(of: "*", with: "")
                    .replacingOccurrences(of: "~", with: "")
                    .replacingOccurrences(of: "`", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return s
            }
            .filter { !$0.isEmpty }

        guard let first = lines.first else { return ("", "") }
        let rest = Array(lines.dropFirst())
        let cut = sentenceCutIndex(in: first)
        let title = String(first[..<cut])
        let tail = String(first[cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let joined = ([tail] + rest).filter { !$0.isEmpty }.joined(separator: " ")
        return (title, String(joined.prefix(240)))
    }

    private static func replacingRegex(in text: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func sentenceCutIndex(in line: String) -> String.Index {
        let count = line.count
        guard count > 24 else { return line.endIndex }
        let terminators: Set<Character> = ["。", "！", "？", ".", "!", "?"]
        var idx = line.startIndex
        var pos = 0
        while idx < line.endIndex && pos < 24 {
            let ch = line[idx]
            let next = line.index(after: idx)
            if pos >= 4 && terminators.contains(ch) {
                return next
            }
            idx = next
            pos += 1
        }
        return line.index(line.startIndex, offsetBy: min(24, count))
    }
}

public struct HomeRecordWidgetRecentItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let occurredAt: String
    public let localDateKey: String
    public let title: String
    public let firstPhoto: MediaAttachment?

    public init(
        id: String,
        occurredAt: String,
        localDateKey: String,
        title: String,
        firstPhoto: MediaAttachment?
    ) {
        self.id = id
        self.occurredAt = occurredAt
        self.localDateKey = localDateKey
        self.title = title
        self.firstPhoto = firstPhoto
    }
}

public enum HomeRecordWidgetIssue: Sendable, Equatable {
    case trendFieldDeactivated
}

public struct HomeRecordWidgetSnapshot: Sendable, Equatable, Identifiable {
    public var id: String { widgetId }
    public let widgetId: String
    public let config: HomeRecordWidgetConfig
    public let type: CustomRecordType
    public let issue: HomeRecordWidgetIssue?
    public let latestEntry: CustomRecord?
    public let latestLocalDateKey: String?
    public let latestPhotos: [MediaAttachment]
    public let isPurePhoto: Bool
    public let isMixedPhoto: Bool
    public let headline: String
    public let excerpt: String
    public let trendField: RecordField?
    public let highlightsText: String
    public let recentItems: [HomeRecordWidgetRecentItem]
    public let recentPhotos: [MediaAttachment]
    public let trendValues: [Double]

    public init(
        widgetId: String,
        config: HomeRecordWidgetConfig,
        type: CustomRecordType,
        issue: HomeRecordWidgetIssue?,
        latestEntry: CustomRecord?,
        latestLocalDateKey: String?,
        latestPhotos: [MediaAttachment],
        isPurePhoto: Bool,
        isMixedPhoto: Bool,
        headline: String,
        excerpt: String,
        trendField: RecordField?,
        highlightsText: String,
        recentItems: [HomeRecordWidgetRecentItem],
        recentPhotos: [MediaAttachment],
        trendValues: [Double]
    ) {
        self.widgetId = widgetId
        self.config = config
        self.type = type
        self.issue = issue
        self.latestEntry = latestEntry
        self.latestLocalDateKey = latestLocalDateKey
        self.latestPhotos = latestPhotos
        self.isPurePhoto = isPurePhoto
        self.isMixedPhoto = isMixedPhoto
        self.headline = headline
        self.excerpt = excerpt
        self.trendField = trendField
        self.highlightsText = highlightsText
        self.recentItems = recentItems
        self.recentPhotos = recentPhotos
        self.trendValues = trendValues
    }
}

public struct HomeRecordWidgetsLoadResult: Sendable, Equatable {
    public let layout: HomeLayoutConfig
    public let manualTypes: [CustomRecordType]
    public let snapshotsById: [String: HomeRecordWidgetSnapshot]
    public let didPruneDeletedTypes: Bool

    public init(
        layout: HomeLayoutConfig,
        manualTypes: [CustomRecordType],
        snapshotsById: [String: HomeRecordWidgetSnapshot],
        didPruneDeletedTypes: Bool
    ) {
        self.layout = layout
        self.manualTypes = manualTypes
        self.snapshotsById = snapshotsById
        self.didPruneDeletedTypes = didPruneDeletedTypes
    }
}

public enum HomeRecordWidgetEvaluator {
    public static func shiftLocalDate(_ dateString: String, byDays delta: Int) throws -> String {
        let checked = try validateLocalDate(dateString)
        let parts = checked.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else {
            throw SyncCoreError.validation(code: "INVALID_LOCAL_DATE", detail: "Invalid date '\(dateString)'")
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        var comps = DateComponents()
        comps.year = parts[0]
        comps.month = parts[1]
        comps.day = parts[2]
        comps.hour = 12
        guard let base = cal.date(from: comps),
              let shifted = cal.date(byAdding: .day, value: delta, to: base)
        else {
            throw SyncCoreError.validation(code: "INVALID_LOCAL_DATE", detail: "Cannot shift '\(dateString)'")
        }
        let out = cal.dateComponents([.year, .month, .day], from: shifted)
        return String(format: "%04d-%02d-%02d", out.year ?? 1970, out.month ?? 1, out.day ?? 1)
    }

    public static func activePhotos(
        forEntryId entryId: String,
        mediaByOwnerId: [String: [MediaAttachment]]
    ) -> [MediaAttachment] {
        (mediaByOwnerId[entryId] ?? [])
            .filter { $0.ownerType == "custom_record" && $0.mediaKind == .image && !$0.isDeleted }
            .sorted {
                if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
                return utf8LessThan($0.id, $1.id)
            }
    }

    public static func evaluate(
        widgetId: String,
        config: HomeRecordWidgetConfig,
        type: CustomRecordType,
        entries: [CustomRecord],
        mediaByOwnerId: [String: [MediaAttachment]],
        todayKey: String,
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> HomeRecordWidgetSnapshot {
        let activeFields = type.fields.filter(\.active)
        let activeHighlightFields = config.highlightFieldKeys.compactMap { key in
            activeFields.first(where: { $0.fieldKey == key })
        }

        let trendField: RecordField?
        if config.mode == .trend {
            if let key = config.trendFieldKey,
               let match = activeFields.first(where: { $0.fieldKey == key && $0.kind != .text }) {
                trendField = match
            } else {
                return HomeRecordWidgetSnapshot(
                    widgetId: widgetId,
                    config: config,
                    type: type,
                    issue: .trendFieldDeactivated,
                    latestEntry: nil,
                    latestLocalDateKey: nil,
                    latestPhotos: [],
                    isPurePhoto: false,
                    isMixedPhoto: false,
                    headline: "趋势字段已停用",
                    excerpt: "",
                    trendField: nil,
                    highlightsText: "",
                    recentItems: [],
                    recentPhotos: [],
                    trendValues: []
                )
            }
        } else {
            trendField = nil
        }

        let startDay = try shiftLocalDate(todayKey, byDays: 1 - config.days)
        let fromUs = try parseUtcMicros(try localDayUtcBounds(dateString: startDay, timeZone: timeZone).startUtc)
        let untilUs = try parseUtcMicros(try localDayUtcBounds(dateString: todayKey, timeZone: timeZone).endUtc)

        struct DatedEntry {
            let record: CustomRecord
            let micros: Int64
            let localDateKey: String
        }

        let matched: [DatedEntry] = entries.compactMap { entry in
            guard !entry.isDeleted,
                  entry.typeId == type.id,
                  entry.sourceKind == type.sourceKind,
                  let us = try? parseUtcMicros(entry.occurredAt),
                  us >= fromUs && us < untilUs
            else { return nil }
            if let tf = trendField, entry.fields[tf.fieldKey]?.numericValue == nil {
                return nil
            }
            let dayKey = todayLocalDateString(
                date: Date(timeIntervalSince1970: Double(us) / 1_000_000.0),
                timeZone: timeZone
            )
            return DatedEntry(record: entry, micros: us, localDateKey: dayKey)
        }.sorted { lhs, rhs in
            if lhs.micros != rhs.micros { return lhs.micros > rhs.micros }
            return utf8LessThan(rhs.record.id, lhs.record.id)
        }

        func highlightParts(for entry: CustomRecord, excluding excludedKey: String? = nil) -> [String] {
            activeHighlightFields.compactMap { field in
                if field.fieldKey == excludedKey { return nil }
                guard let value = entry.fields[field.fieldKey] else { return nil }
                let raw = String(value.displayText.prefix(80))
                guard !raw.isEmpty else { return nil }
                let unitSuffix = field.unit.isEmpty ? "" : " \(field.unit)"
                return "\(field.displayName) \(raw)\(unitSuffix)"
            }
        }

        func describeEntry(_ entry: CustomRecord) -> (title: String, excerpt: String, extraHighlights: String, photos: [MediaAttachment]) {
            let parts = highlightParts(for: entry)
            let parsed = HomeRecordPreview.parse(entry.contentMd)
            let photos = activePhotos(forEntryId: entry.id, mediaByOwnerId: mediaByOwnerId)
            let fallbackTitle = photos.isEmpty ? "无正文记录" : "\(photos.count) 张照片"
            let title = !parsed.title.isEmpty ? parsed.title : (parts.first ?? fallbackTitle)
            let remaining = parts.filter { $0 != title }.joined(separator: " · ")
            return (title, parsed.excerpt, remaining, photos)
        }

        let latest = matched.first
        let latestPhotos = latest.map { activePhotos(forEntryId: $0.record.id, mediaByOwnerId: mediaByOwnerId) } ?? []
        let hasText = latest.map { !$0.record.contentMd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let isPurePhoto = latest != nil && !latestPhotos.isEmpty && !hasText && config.mode != .trend
        let isMixedPhoto = latest != nil && !latestPhotos.isEmpty && hasText && config.mode != .trend

        let headline: String
        let excerpt: String
        let highlightsText: String

        if let latest = latest {
            if let tf = trendField, let val = latest.record.fields[tf.fieldKey] {
                headline = val.displayText
                excerpt = tf.displayName
                highlightsText = highlightParts(for: latest.record, excluding: tf.fieldKey).joined(separator: " · ")
            } else {
                let info = describeEntry(latest.record)
                headline = info.title
                excerpt = info.excerpt
                highlightsText = info.extraHighlights
            }
        } else {
            headline = "近 \(config.days) 天暂无\(trendField != nil ? "数值" : "记录")"
            excerpt = ""
            highlightsText = ""
        }

        let recentItems: [HomeRecordWidgetRecentItem] = matched.prefix(3).map { item in
            let info = describeEntry(item.record)
            return HomeRecordWidgetRecentItem(
                id: item.record.id,
                occurredAt: item.record.occurredAt,
                localDateKey: item.localDateKey,
                title: info.title,
                firstPhoto: info.photos.first
            )
        }

        var collectedPhotos: [MediaAttachment] = []
        for item in matched {
            let photos = activePhotos(forEntryId: item.record.id, mediaByOwnerId: mediaByOwnerId)
            for photo in photos {
                collectedPhotos.append(photo)
                if collectedPhotos.count == 3 { break }
            }
            if collectedPhotos.count == 3 { break }
        }

        let trendValues: [Double]
        if let tf = trendField {
            trendValues = matched.compactMap { $0.record.fields[tf.fieldKey]?.numericValue }.reversed()
        } else {
            trendValues = []
        }

        return HomeRecordWidgetSnapshot(
            widgetId: widgetId,
            config: config,
            type: type,
            issue: nil,
            latestEntry: latest?.record,
            latestLocalDateKey: latest?.localDateKey,
            latestPhotos: latestPhotos,
            isPurePhoto: isPurePhoto,
            isMixedPhoto: isMixedPhoto,
            headline: headline,
            excerpt: excerpt,
            trendField: trendField,
            highlightsText: highlightsText,
            recentItems: recentItems,
            recentPhotos: collectedPhotos,
            trendValues: trendValues
        )
    }
}

public extension AppContainer {
    /// Loads and evaluates all configured custom record home widgets in a single read pass.
    /// When the database read succeeds and confirms a bound type was deleted, prunes the orphan
    /// widget from the device-local layout so deleted modules never linger on Home.
    func loadHomeRecordWidgets(
        layout: HomeLayoutConfig,
        todayKey: String,
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> HomeRecordWidgetsLoadResult {
        let (prunedLayout, prunedCount, manualTypes, snapshots): (
            HomeLayoutConfig, Int, [CustomRecordType], [String: HomeRecordWidgetSnapshot]
        ) = try db.inRead {
            let allTypes = try records.listTypes(includeArchived: true)
            let manual = allTypes.filter { $0.sourceKind == .manual }
            let byId = Dictionary(uniqueKeysWithValues: manual.map { ($0.id, $0) })
            let (cleaned, pruned) = layout.pruningDeletedRecordWidgets(existingManualTypeIds: Set(byId.keys))

            let widgets = cleaned.recordWidgets
            guard !widgets.isEmpty else {
                return (cleaned, pruned, manual, [:])
            }

            let maxDays = widgets.map(\.config.days).max() ?? 30
            let earliestDay = try HomeRecordWidgetEvaluator.shiftLocalDate(todayKey, byDays: 1 - maxDays)
            let startUtc = try localDayUtcBounds(dateString: earliestDay, timeZone: timeZone).startUtc
            let endBounds = try localDayUtcBounds(dateString: todayKey, timeZone: timeZone)
            let endUtc = formatUtcMicros(try parseUtcMicros(endBounds.endUtc) - 1)

            let boundTypeIds = Set(widgets.map(\.config.typeId))
            let entries = try records.repo
                .listRecords(sourceKind: .manual, startTime: startUtc, endTime: endUtc, includeDeleted: false)
                .filter { boundTypeIds.contains($0.typeId) }

            let ownerIds = entries.map(\.id)
            let attachments = try media.repo.listActive(ownerType: "custom_record", ownerIds: ownerIds)
            let mediaByOwnerId = Dictionary(grouping: attachments, by: \.ownerId)

            var out: [String: HomeRecordWidgetSnapshot] = [:]
            for widget in widgets {
                guard let type = byId[widget.config.typeId] else { continue }
                out[widget.id] = try HomeRecordWidgetEvaluator.evaluate(
                    widgetId: widget.id,
                    config: widget.config,
                    type: type,
                    entries: entries,
                    mediaByOwnerId: mediaByOwnerId,
                    todayKey: todayKey,
                    timeZone: timeZone
                )
            }
            return (cleaned, pruned, manual, out)
        }

        if prunedCount > 0 {
            try? homeLayout.saveLayout(prunedLayout)
        }

        return HomeRecordWidgetsLoadResult(
            layout: prunedLayout,
            manualTypes: manualTypes,
            snapshotsById: snapshots,
            didPruneDeletedTypes: prunedCount > 0
        )
    }
}
