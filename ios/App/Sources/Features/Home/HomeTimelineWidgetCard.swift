import ActivityContext
import LifePrismBootstrap
import SwiftUI
import TimeBlocksContext

/// Compact vertical recent-window timeline card for Home (Scheme A: standard full-width row,
/// read-only display inside the card, whole card taps directly into `TimeTimelineView`).
struct HomeTimelineWidgetCard: View {
    let todayKey: String
    let timeBlocks: [TimeBlock]
    let activitySegments: [ActivityTimelineSegment]
    let activityCategories: [ActivityCategory]
    let palette: LifePrismPalette
    let onTap: () -> Void

    private var isDark: Bool { palette.phase.isDark }

    var body: some View {
        TimelineView(.everyMinute) { context in
            let snap = HomeTimelineSlicer.build(
                timeBlocks: timeBlocks,
                activitySegments: activitySegments,
                categories: activityCategories,
                dateString: todayKey,
                now: context.date
            )
            HomeCardFrame(
                title: "时间线",
                systemImage: "clock",
                accentColor: palette.brand,
                tintColor: palette.card,
                trailingSubtitle: snap.window.subtitle,
                palette: palette,
                onTap: onTap
            ) {
                Group {
                    if snap.isEmpty {
                        emptyStateView(hours: HomeTimelineConstants.defaultWindowHours)
                    } else {
                        verticalTimelineCanvas(snap: snap)
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Empty State

    private func emptyStateView(hours: Int) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.soft)
                    .frame(width: 32, height: 32)
                Image(systemName: "clock")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(palette.brand)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("近 \(hours) 小时暂无记录")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(palette.ink)
                Text("轻点查看全天时间线")
                    .font(.system(size: 12))
                    .foregroundColor(palette.mute)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(surfaceColor)
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(
                            palette.line.opacity(isDark ? 0.65 : 0.9),
                            style: StrokeStyle(lineWidth: 0.8, dash: [4, 3])
                        )
                )
        )
    }

    // MARK: - Compact Vertical Timeline Canvas (Scheme A)

    private func verticalTimelineCanvas(snap: HomeTimelineSnapshot) -> some View {
        let hourCount = snap.window.hourCount
        let hourH: CGFloat = 44
        let totalH = CGFloat(hourCount) * hourH

        return GeometryReader { geo in
            let width = max(120, geo.size.width)
            let isNarrow = width <= 280
            let rulerW: CGFloat = isNarrow ? 34 : 38
            let trackW = max(60, width - rulerW)
            let showBoth = snap.hasVisibleTimeBlocks && snap.hasVisiblePcActivity
            let tbWidth = showBoth ? trackW * 0.40 : (snap.hasVisibleTimeBlocks ? trackW : 0)
            let pcLeft = showBoth ? rulerW + tbWidth : rulerW
            let pcWidth = showBoth ? max(40, trackW - tbWidth) : (snap.hasVisiblePcActivity ? trackW : 0)
            let nowY = max(
                0,
                min(totalH, CGFloat(snap.window.nowHourFloat - Double(snap.window.startHour)) * hourH)
            )

            ZStack(alignment: .topLeading) {
                // 1. Left ruler column background
                Rectangle()
                    .fill(palette.card.opacity(isDark ? 0.35 : 0.55))
                    .frame(width: rulerW, height: totalH)
                    .overlay(alignment: .trailing) {
                        Rectangle()
                            .fill(gridLineColor)
                            .frame(width: 0.7)
                    }

                // 2. Full-row soft washes behind manual time blocks in dual-track mode
                if showBoth {
                    ForEach(snap.timeBlocks) { item in
                        let swatch = TimeBlockSwatch.resolve(item.color)
                        let top = CGFloat(item.visibleStartHour - Double(snap.window.startHour)) * hourH
                        let h = max(10, CGFloat(item.visibleEndHour - item.visibleStartHour) * hourH)
                        Rectangle()
                            .fill(swatch.washFill(isDark: isDark))
                            .frame(width: trackW, height: h)
                            .offset(x: rulerW, y: top)
                    }
                }

                // 3. Hour gridlines & integer clock ticks (suppressing collisions with 'now' tag)
                ForEach(0...hourCount, id: \.self) { idx in
                    let hr = snap.window.startHour + idx
                    let y = CGFloat(idx) * hourH

                    if idx > 0 && idx < hourCount {
                        Rectangle()
                            .fill(gridLineColor)
                            .frame(width: trackW, height: 0.7)
                            .offset(x: rulerW, y: y)
                    }

                    if HomeTimelineWindow.shouldShowHourTick(
                        hour: hr,
                        window: snap.window,
                        hourHeight: Double(hourH)
                    ) {
                        let tickTop: CGFloat = idx == 0 ? 3 : (idx == hourCount ? totalH - 12 : y - 5.5)
                        Text(String(format: "%02d:00", hr))
                            .font(.system(size: isNarrow ? 8.5 : 9.5, weight: .medium, design: .monospaced))
                            .foregroundColor(palette.mute)
                            .frame(width: rulerW - 5, alignment: .trailing)
                            .offset(x: 0, y: tickTop)
                    }
                }

                // 4. Subtle unelapsed future band below the red 'now' line
                if totalH - nowY > 2 {
                    FutureVeilView(lineColor: palette.line.opacity(isDark ? 0.22 : 0.32))
                        .frame(width: trackW, height: totalH - nowY)
                        .offset(x: rulerW, y: nowY)
                }

                // 5. Manual time block column (40% when dual-track, 100% when time-blocks only)
                if snap.hasVisibleTimeBlocks {
                    ForEach(snap.timeBlocks) { item in
                        timeBlockPill(
                            item: item,
                            windowStart: Double(snap.window.startHour),
                            hourH: hourH,
                            areaLeft: rulerW,
                            areaWidth: tbWidth,
                            isNarrow: isNarrow
                        )
                    }
                }

                // 6. Computer activity 1-hour thumbnail bars (60% when dual-track, 100% when PC only)
                if snap.hasVisiblePcActivity {
                    ForEach(snap.pcHours) { row in
                        let idx = row.hour - snap.window.startHour
                        pcActivityRow(
                            row: row,
                            width: pcWidth,
                            height: hourH,
                            showBoth: showBoth
                        )
                        .offset(x: pcLeft, y: CGFloat(idx) * hourH)
                    }
                }

                // 7. Current time red indicator line + red clock tag
                Rectangle()
                    .fill(Color.red.opacity(0.62))
                    .frame(width: trackW, height: 1.5)
                    .offset(x: rulerW, y: nowY - 0.75)

                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
                    .shadow(color: Color.red.opacity(0.28), radius: 2)
                    .offset(x: rulerW - 3.5, y: nowY - 3.5)

                Text(snap.window.nowLabel)
                    .font(.system(size: isNarrow ? 8 : 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.red)
                    .frame(width: rulerW - 6, alignment: .trailing)
                    .offset(x: 0, y: max(2, min(totalH - 11, nowY - 5)))
            }
            .frame(width: width, height: totalH, alignment: .topLeading)
        }
        .frame(height: totalH)
        .background(surfaceColor)
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(palette.line.opacity(isDark ? 0.55 : 0.8), lineWidth: 0.7)
        )
    }

    private func timeBlockPill(
        item: HomeTimelineBlockSlice,
        windowStart: Double,
        hourH: CGFloat,
        areaLeft: CGFloat,
        areaWidth: CGFloat,
        isNarrow: Bool
    ) -> some View {
        let swatch = TimeBlockSwatch.resolve(item.color)
        let top = CGFloat(item.visibleStartHour - windowStart) * hourH + 1.5
        let h = max(18, CGFloat(item.visibleEndHour - item.visibleStartHour) * hourH - 3)
        let laneW = areaWidth / CGFloat(max(1, item.laneCount))
        let x = areaLeft + CGFloat(item.lane) * laneW + 3
        let cardW = max(18, laneW - 5)
        let topRadius: CGFloat = item.clippedTop ? 2 : 8
        let bottomRadius: CGFloat = item.clippedBottom ? 2 : 8
        let shape = TimelineBlockShape(topRadius: topRadius, bottomRadius: bottomRadius)

        return ZStack(alignment: .leading) {
            shape.fill(swatch.cardFill(isDark: isDark))
            shape.stroke(
                isDark ? Color.white.opacity(0.14) : Color.white.opacity(0.75),
                lineWidth: 0.7
            )
            Rectangle()
                .fill(swatch.accentColor)
                .frame(width: 3)

            Text(item.content)
                .font(.system(size: isNarrow ? 10 : 11, weight: .semibold))
                .foregroundColor(swatch.inkColor(isDark: isDark))
                .lineLimit(1)
                .padding(.leading, 7)
                .padding(.trailing, 4)
        }
        .clipShape(shape)
        .shadow(color: Color.black.opacity(isDark ? 0.22 : 0.05), radius: 2, x: 0, y: 1)
        .frame(width: cardW, height: h)
        .offset(x: x, y: top)
    }

    private func pcActivityRow(
        row: HomeTimelinePcHourRow,
        width: CGFloat,
        height: CGFloat,
        showBoth: Bool
    ) -> some View {
        let innerW = max(8, width - 5)
        let innerH = max(16, height - 6)
        let nameThreshold = showBoth ? 24.0 : 14.0

        return HStack(spacing: 2) {
            ForEach(row.categories) { cat in
                let segW = max(3, innerW * CGFloat(cat.pct / 100.0) - 2)
                let showName = cat.pct >= nameThreshold && segW >= 24

                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(TimeCategoryLookup.thumbGlassGradient(softHex: cat.softColor, isDark: isDark))
                        .overlay(
                            LinearGradient(
                                colors: [Color.white.opacity(isDark ? 0.12 : 0.28), .clear],
                                startPoint: .top,
                                endPoint: .center
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(Color.white.opacity(isDark ? 0.14 : 0.42), lineWidth: 0.6)
                        )

                    if showName {
                        Text(cat.name)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.white)
                            .shadow(color: Color.black.opacity(0.22), radius: 1, x: 0, y: 1)
                            .lineLimit(1)
                            .padding(.horizontal, 3)
                    }
                }
                .frame(width: segW, height: innerH)
            }

            if row.emptyPct > 1.0 {
                DiagonalHatchView(isDark: isDark)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(palette.line.opacity(0.48), lineWidth: 0.6)
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: innerH)
            }
        }
        .padding(.leading, 2)
        .padding(.trailing, 3)
        .padding(.vertical, 3)
        .frame(width: width, height: height, alignment: .leading)
    }

    private var surfaceColor: Color {
        switch palette.phase {
        case .day: return Color(lpHex: "#f4f7fa").opacity(0.74)
        case .dawn: return Color(lpHex: "#f3f2f8").opacity(0.72)
        case .dusk: return Color(lpHex: "#f8f0ec").opacity(0.72)
        case .night: return Color(lpHex: "#161e27").opacity(0.65)
        }
    }

    private var gridLineColor: Color {
        isDark ? Color(lpHex: "#e2ecf8").opacity(0.11) : Color(lpHex: "#1e374c").opacity(0.085)
    }
}

private struct TimelineBlockShape: Shape {
    let topRadius: CGFloat
    let bottomRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let tr = min(topRadius, min(rect.width, rect.height) / 2)
        let br = min(bottomRadius, min(rect.width, rect.height) / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + tr, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        path.addArc(
            center: CGPoint(x: rect.maxX - tr, y: rect.minY + tr),
            radius: tr,
            startAngle: .degrees(-90),
            endAngle: .degrees(0),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        path.addArc(
            center: CGPoint(x: rect.maxX - br, y: rect.maxY - br),
            radius: br,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.minX + br, y: rect.maxY))
        path.addArc(
            center: CGPoint(x: rect.minX + br, y: rect.maxY - br),
            radius: br,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tr))
        path.addArc(
            center: CGPoint(x: rect.minX + tr, y: rect.minY + tr),
            radius: tr,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

private struct FutureVeilView: View {
    let lineColor: Color

    var body: some View {
        Canvas { context, size in
            var path = Path()
            let step: CGFloat = 8
            var x: CGFloat = -size.height
            while x < size.width + size.height {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += step
            }
            context.stroke(path, with: .color(lineColor), lineWidth: 1)
        }
    }
}
