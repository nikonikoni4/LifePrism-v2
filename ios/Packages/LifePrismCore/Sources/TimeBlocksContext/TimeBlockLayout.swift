import Foundation
import LifePrismShared

public struct PositionedTimeBlock: Sendable, Equatable, Identifiable {
    public let block: TimeBlock
    /// Clipped start position in hours within the local day `[0.0, 24.0]`.
    public let startHour: Double
    /// Clipped end position in hours within the local day `[0.0, 24.0]`.
    public let endHour: Double
    public let lane: Int
    public let laneCount: Int

    public var id: String { block.id }

    public init(block: TimeBlock, startHour: Double, endHour: Double, lane: Int, laneCount: Int) {
        self.block = block
        self.startHour = startHour
        self.endHour = endHour
        self.lane = lane
        self.laneCount = laneCount
    }
}

/// Clips overlapping time blocks to a single local civil day and greedily assigns side-by-side lanes per overlapping cluster.
/// Mirrors `desktop/renderer/features/activity/timeBlockModel.ts` `layoutTimeBlocksForDay`.
public func layoutTimeBlocksForDay(
    _ blocks: [TimeBlock],
    dateString: String,
    timeZone: TimeZone = .autoupdatingCurrent
) throws -> [PositionedTimeBlock] {
    let bounds = try localDayUtcBounds(dateString: dateString, timeZone: timeZone)
    let dayStartUs = try parseUtcMicros(bounds.startUtc)
    let dayEndUs = try parseUtcMicros(bounds.endUtc)
    let spanUs = Double(max(1, dayEndUs - dayStartUs))

    struct ClippedItem {
        let block: TimeBlock
        let startHour: Double
        let endHour: Double
    }

    var clipped: [ClippedItem] = []
    clipped.reserveCapacity(blocks.count)
    for block in blocks where !block.isDeleted {
        guard let sUs = try? parseUtcMicros(block.startedAt),
              let eUs = try? parseUtcMicros(block.endedAt)
        else { continue }
        let cStart = max(dayStartUs, sUs)
        let cEnd = min(dayEndUs, eUs)
        guard cEnd > cStart else { continue }
        clipped.append(
            ClippedItem(
                block: block,
                startHour: (Double(cStart - dayStartUs) / spanUs) * 24.0,
                endHour: (Double(cEnd - dayStartUs) / spanUs) * 24.0
            )
        )
    }

    clipped.sort { lhs, rhs in
        if lhs.startHour != rhs.startHour { return lhs.startHour < rhs.startHour }
        if lhs.endHour != rhs.endHour { return lhs.endHour > rhs.endHour }
        return utf8LessThan(lhs.block.id, rhs.block.id)
    }

    var clusters: [(items: [ClippedItem], maxEnd: Double)] = []
    for item in clipped {
        if let lastIdx = clusters.indices.last, item.startHour < clusters[lastIdx].maxEnd {
            clusters[lastIdx].items.append(item)
            clusters[lastIdx].maxEnd = max(clusters[lastIdx].maxEnd, item.endHour)
        } else {
            clusters.append((items: [item], maxEnd: item.endHour))
        }
    }

    var out: [PositionedTimeBlock] = []
    out.reserveCapacity(clipped.count)
    for cluster in clusters {
        var laneEnds: [Double] = []
        var placed: [(item: ClippedItem, lane: Int)] = []
        for item in cluster.items {
            if let existingLane = laneEnds.firstIndex(where: { $0 <= item.startHour + 1e-6 }) {
                laneEnds[existingLane] = item.endHour
                placed.append((item, existingLane))
            } else {
                let newLane = laneEnds.count
                laneEnds.append(item.endHour)
                placed.append((item, newLane))
            }
        }
        let laneCount = max(1, laneEnds.count)
        for entry in placed {
            out.append(
                PositionedTimeBlock(
                    block: entry.item.block,
                    startHour: entry.item.startHour,
                    endHour: entry.item.endHour,
                    lane: entry.lane,
                    laneCount: laneCount
                )
            )
        }
    }
    return out
}
