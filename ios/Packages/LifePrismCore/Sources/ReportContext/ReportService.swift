import Foundation
import LifePrismInfra
import LifePrismShared

public struct DailyOverviewReport: Sendable, Equatable {
    public let dateString: String
    public let hasDiary: Bool
    public let diaryWordCount: Int64
    public let diaryPreview: String?
    public let moodEntryCount: Int
    public let averageMoodScore: Double?
    public let latestMoodScore: Int64?
    public let customRecordCount: Int
    public let activeCommitmentCount: Int
    public let computerActivitySeconds: Double

    public init(
        dateString: String,
        hasDiary: Bool,
        diaryWordCount: Int64,
        diaryPreview: String?,
        moodEntryCount: Int,
        averageMoodScore: Double?,
        latestMoodScore: Int64?,
        customRecordCount: Int,
        activeCommitmentCount: Int,
        computerActivitySeconds: Double
    ) {
        self.dateString = dateString
        self.hasDiary = hasDiary
        self.diaryWordCount = diaryWordCount
        self.diaryPreview = diaryPreview
        self.moodEntryCount = moodEntryCount
        self.averageMoodScore = averageMoodScore
        self.latestMoodScore = latestMoodScore
        self.customRecordCount = customRecordCount
        self.activeCommitmentCount = activeCommitmentCount
        self.computerActivitySeconds = computerActivitySeconds
    }
}

public struct PeriodOverviewReport: Sendable, Equatable {
    public let startDate: String
    public let endDate: String
    public let diaryDaysCount: Int
    public let totalDiaryWords: Int64
    public let moodEntryCount: Int
    public let averageMoodScore: Double?
    public let customRecordCount: Int
    public let computerActivitySeconds: Double

    public init(
        startDate: String,
        endDate: String,
        diaryDaysCount: Int,
        totalDiaryWords: Int64,
        moodEntryCount: Int,
        averageMoodScore: Double?,
        customRecordCount: Int,
        computerActivitySeconds: Double
    ) {
        self.startDate = startDate
        self.endDate = endDate
        self.diaryDaysCount = diaryDaysCount
        self.totalDiaryWords = totalDiaryWords
        self.moodEntryCount = moodEntryCount
        self.averageMoodScore = averageMoodScore
        self.customRecordCount = customRecordCount
        self.computerActivitySeconds = computerActivitySeconds
    }
}

/// Pure read-only cross-table aggregation service matching Windows `contexts/report` exception (zero local writes).
public final class ReportService: @unchecked Sendable {
    public let db: SqliteDatabase

    public init(db: SqliteDatabase) {
        self.db = db
    }

    public func dailyOverview(
        dateString: String,
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> DailyOverviewReport {
        let checkedDate = try validateLocalDate(dateString)
        let bounds = try localDayUtcBounds(dateString: checkedDate, timeZone: timeZone)
        let startUs = try parseUtcMicros(bounds.startUtc)
        let endUs = try parseUtcMicros(bounds.endUtc)

        return try db.inRead {
            let diaryInfo: (Int64, String)? = try db.queryOne(
                "SELECT word_count, content_md FROM diary WHERE date = ? AND deleted_at IS NULL",
                params: [.text(checkedDate)]
            ) { ($0.int64(0), $0.text(1)) }

            let moodScores: [Int64] = try db.queryAll(
                """
                SELECT score FROM mood_entries
                WHERE deleted_at IS NULL AND occurred_at >= ? AND occurred_at < ?
                ORDER BY occurred_at DESC
                """,
                params: [.text(bounds.startUtc), .text(bounds.endUtc)]
            ) { $0.int64(0) }

            let avgMood: Double? = moodScores.isEmpty
                ? nil
                : Double(moodScores.reduce(0, +)) / Double(moodScores.count)

            let recordCount: Int64 = try db.queryOne(
                """
                SELECT COUNT(*) FROM custom_records
                WHERE deleted_at IS NULL AND occurred_at >= ? AND occurred_at < ?
                """,
                params: [.text(bounds.startUtc), .text(bounds.endUtc)]
            ) { $0.int64(0) } ?? 0

            let activeCommitments: Int64 = try db.queryOne(
                "SELECT COUNT(*) FROM commitments WHERE deleted_at IS NULL AND status = 'active'"
            ) { $0.int64(0) } ?? 0

            let actRanges: [(String, String)] = try db.queryAll(
                """
                SELECT started_at, ended_at FROM window_activity
                WHERE deleted_at IS NULL AND ended_at > ? AND started_at < ?
                """,
                params: [.text(bounds.startUtc), .text(bounds.endUtc)]
            ) { ($0.text(0), $0.text(1)) }

            var totalActSec = 0.0
            for (sStr, eStr) in actRanges {
                let s = max(startUs, try parseUtcMicros(sStr))
                let e = min(endUs, try parseUtcMicros(eStr))
                if e > s {
                    totalActSec += Double(e - s) / 1_000_000.0
                }
            }

            let preview = diaryInfo.map { info in
                String(info.1.prefix(120))
            }

            return DailyOverviewReport(
                dateString: checkedDate,
                hasDiary: diaryInfo != nil,
                diaryWordCount: diaryInfo?.0 ?? 0,
                diaryPreview: preview,
                moodEntryCount: moodScores.count,
                averageMoodScore: avgMood,
                latestMoodScore: moodScores.first,
                customRecordCount: Int(recordCount),
                activeCommitmentCount: Int(activeCommitments),
                computerActivitySeconds: totalActSec
            )
        }
    }

    public func periodOverview(
        startDate: String,
        endDate: String,
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws -> PeriodOverviewReport {
        let cleanStart = try validateLocalDate(startDate)
        let cleanEnd = try validateLocalDate(endDate)
        let startBounds = try localDayUtcBounds(dateString: cleanStart, timeZone: timeZone)
        let endBounds = try localDayUtcBounds(dateString: cleanEnd, timeZone: timeZone)
        let startUs = try parseUtcMicros(startBounds.startUtc)
        let endUs = try parseUtcMicros(endBounds.endUtc)

        return try db.inRead {
            let diaryStats: (Int64, Int64) = try db.queryOne(
                """
                SELECT COUNT(*), COALESCE(SUM(word_count), 0)
                FROM diary
                WHERE deleted_at IS NULL AND date >= ? AND date <= ?
                """,
                params: [.text(cleanStart), .text(cleanEnd)]
            ) { ($0.int64(0), $0.int64(1)) } ?? (0, 0)

            let moodScores: [Int64] = try db.queryAll(
                """
                SELECT score FROM mood_entries
                WHERE deleted_at IS NULL AND occurred_at >= ? AND occurred_at < ?
                """,
                params: [.text(startBounds.startUtc), .text(endBounds.endUtc)]
            ) { $0.int64(0) }
            let avgMood: Double? = moodScores.isEmpty
                ? nil
                : Double(moodScores.reduce(0, +)) / Double(moodScores.count)

            let recordCount: Int64 = try db.queryOne(
                """
                SELECT COUNT(*) FROM custom_records
                WHERE deleted_at IS NULL AND occurred_at >= ? AND occurred_at < ?
                """,
                params: [.text(startBounds.startUtc), .text(endBounds.endUtc)]
            ) { $0.int64(0) } ?? 0

            let actRanges: [(String, String)] = try db.queryAll(
                """
                SELECT started_at, ended_at FROM window_activity
                WHERE deleted_at IS NULL AND ended_at > ? AND started_at < ?
                """,
                params: [.text(startBounds.startUtc), .text(endBounds.endUtc)]
            ) { ($0.text(0), $0.text(1)) }

            var totalActSec = 0.0
            for (sStr, eStr) in actRanges {
                let s = max(startUs, try parseUtcMicros(sStr))
                let e = min(endUs, try parseUtcMicros(eStr))
                if e > s {
                    totalActSec += Double(e - s) / 1_000_000.0
                }
            }

            return PeriodOverviewReport(
                startDate: cleanStart,
                endDate: cleanEnd,
                diaryDaysCount: Int(diaryStats.0),
                totalDiaryWords: diaryStats.1,
                moodEntryCount: moodScores.count,
                averageMoodScore: avgMood,
                customRecordCount: Int(recordCount),
                computerActivitySeconds: totalActSec
            )
        }
    }
}
