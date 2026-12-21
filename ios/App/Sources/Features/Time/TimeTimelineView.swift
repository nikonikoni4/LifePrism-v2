import ActivityContext
import LifePrismShared
import SwiftUI
import TimeBlocksContext
import UIKit

/// Native iOS「时间线」view matching the confirmed frosted-glass prototype:
/// - Floating frosted glass top bar & single-row date/mode toolbar
/// - Graphical calendar date picker with record dots
/// - 24h vertical timeline with frosted glass 时段记录 cards (create/edit/delete + tap/long-press-drag)
/// - Windows-softened PC activity layer in 缩略 (no Sunburst in slot sheet) and 详情 (read-only detail modal) modes
/// - Adaptive full-width layout when no PC activity exists
struct TimeTimelineView: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedDate: String
    @State private var blocks: [TimeBlock] = []
    @State private var positionedBlocks: [PositionedTimeBlock] = []
    @State private var dayEvents: [DayActivityEvent] = []
    @State private var categoryLookup = TimeCategoryLookup(categories: [])
    @State private var isLoading = false
    @State private var loadError: String?

    // View options
    @State private var isThumbnailMode = true
    @State private var showPcLayer = true
    @State private var hourGranularity = 1
    @State private var categoryLevel: TimelineCategoryLevel = .main
    @State private var maxCategories = 3
    @State private var minDurationMin = 3
    @State private var hourHeight: CGFloat = 72

    // Sheets & Modals
    @State private var showingDatePicker = false
    @State private var showingViewOptions = false
    @State private var editorMode: TimeBlockEditorMode?
    @State private var activeSlotSheet: ThumbSlotBlock?
    @State private var activeDetailEvent: DayActivityEvent?

    // Long-press drag-to-create preview state
    @State private var dragRangeMinutes: (start: Int, end: Int)?

    // Auto-scroll tracking
    @State private var autoScrolledDate: String = ""

    private var palette: LifePrismPalette { store.palette }
    private var isDark: Bool { palette.phase.isDark }
    private var today: String { todayLocalDateString() }
    private var hasPcData: Bool { !dayEvents.isEmpty }
    private var showPc: Bool { hasPcData && showPcLayer }

    private static let floatingHeaderHeight: CGFloat = 96

    init(store: AppStore, initialDate: String?) {
        self.store = store
        let resolved = initialDate.flatMap { (try? validateLocalDate($0)) } ?? todayLocalDateString()
        _selectedDate = State(initialValue: resolved)
    }

    var body: some View {
        ZStack(alignment: .top) {
            TimeAmbientCanvasBackground(isDark: isDark)

            if let err = loadError {
                errorStateView(err)
                    .padding(.top, Self.floatingHeaderHeight + 24)
            } else {
                timelineScrollCanvas
            }

            floatingGlassHeader
        }
        .navigationBarHidden(true)
        .task(id: "\(selectedDate)-\(store.dataVersion)") {
            await loadDayData()
        }
        .sheet(isPresented: $showingDatePicker) {
            TimeDatePickerSheet(
                store: store,
                selectedDate: $selectedDate,
                onDismiss: { showingDatePicker = false }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingViewOptions) {
            TimeViewOptionsSheet(
                palette: palette,
                hasPcData: hasPcData,
                showPcLayer: $showPcLayer,
                isThumbnailMode: $isThumbnailMode,
                hourGranularity: $hourGranularity,
                categoryLevel: $categoryLevel,
                maxCategories: $maxCategories,
                minDurationMin: $minDurationMin,
                hourHeight: $hourHeight,
                onDismiss: { showingViewOptions = false }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $editorMode) { mode in
            TimeBlockEditorSheet(
                store: store,
                mode: mode,
                onSaved: { message in
                    editorMode = nil
                    store.showToast(message)
                },
                onDismiss: { editorMode = nil }
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $activeSlotSheet) { slot in
            TimeThumbnailSlotSheet(
                slot: slot,
                events: dayEvents,
                lookup: categoryLookup,
                palette: palette,
                onSelectEvent: { ev in
                    activeSlotSheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        activeDetailEvent = ev
                    }
                },
                onDismiss: { activeSlotSheet = nil }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $activeDetailEvent) { ev in
            TimeEventDetailSheet(
                event: ev,
                lookup: categoryLookup,
                palette: palette,
                onDismiss: { activeDetailEvent = nil }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Floating Frosted Glass Header

    private var floatingGlassHeader: some View {
        VStack(spacing: 4) {
            // Row 1: Navigation Bar
            ZStack {
                Text("时间线")
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundColor(palette.ink)

                HStack {
                    Button {
                        dismiss()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 15.5, weight: .semibold))
                            Text("返回")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .foregroundColor(palette.brand)
                        .frame(minWidth: 44, minHeight: 40, alignment: .leading)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    HStack(spacing: 6) {
                        Button {
                            showingViewOptions = true
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundColor(palette.brand)
                                .frame(width: 38, height: 38)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("视图设置")

                        Button {
                            openDefaultCreate()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(palette.onBrand)
                                .frame(width: 34, height: 34)
                                .background(
                                    Circle()
                                        .fill(palette.brand)
                                        .shadow(color: palette.brand.opacity(0.28), radius: 6, x: 0, y: 2)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("新建时段记录")
                    }
                }
            }
            .frame(height: 44)
            .padding(.horizontal, 10)

            // Row 2: Single-Row Compact Date Stepper & Mode Controls
            HStack(spacing: 6) {
                // Date stepper pill
                HStack(spacing: 0) {
                    Button {
                        selectedDate = DateFormatters.shiftDateString(selectedDate, byDays: -1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(palette.mute)
                            .frame(width: 28, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("前一天")

                    Button {
                        showingDatePicker = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "calendar")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(palette.brand)
                            Text(TimeFormatting.shortMonthDay(selectedDate))
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(palette.ink)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 6)
                        .frame(height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("选择日期，当前 \(selectedDate)")

                    Button {
                        let next = DateFormatters.shiftDateString(selectedDate, byDays: 1)
                        if next <= today { selectedDate = next }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(selectedDate >= today ? palette.mute.opacity(0.32) : palette.mute)
                            .frame(width: 28, height: 30)
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedDate >= today)
                    .accessibilityLabel("后一天")
                }
                .padding(.horizontal, 2)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(palette.card.opacity(isDark ? 0.45 : 0.65))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(palette.line.opacity(0.7), lineWidth: 0.8)
                        )
                )

                Spacer(minLength: 4)

                if selectedDate != today {
                    Button {
                        selectedDate = today
                    } label: {
                        Text("今")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(palette.brand)
                            .padding(.horizontal, 9)
                            .frame(height: 28)
                            .background(Capsule(style: .continuous).fill(palette.soft))
                    }
                    .buttonStyle(.plain)
                }

                if hasPcData {
                    let chipLabel = isThumbnailMode
                        ? "\(hourGranularity)h·\(categoryLevel.shortLabel)"
                        : "≥\(minDurationMin)m"
                    Button {
                        showingViewOptions = true
                    } label: {
                        Text(chipLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(palette.text)
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(palette.card.opacity(isDark ? 0.55 : 0.8))
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .stroke(palette.line.opacity(0.7), lineWidth: 0.7)
                                    )
                            )
                    }
                    .buttonStyle(.plain)

                    // Segmented toggle: 缩略 | 详情
                    HStack(spacing: 2) {
                        modeToggleSegment(title: "缩略", active: isThumbnailMode) {
                            isThumbnailMode = true
                        }
                        modeToggleSegment(title: "详情", active: !isThumbnailMode) {
                            isThumbnailMode = false
                        }
                    }
                    .padding(2)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.card.opacity(isDark ? 0.45 : 0.65))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(palette.line.opacity(0.7), lineWidth: 0.7)
                            )
                    )
                } else {
                    let zoomPct = Int(((hourHeight / 72.0) * 100.0).rounded())
                    Button {
                        showingViewOptions = true
                    } label: {
                        Text("缩放 \(zoomPct)%")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(palette.text)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(palette.card.opacity(isDark ? 0.55 : 0.8))
                                    .overlay(
                                        Capsule(style: .continuous)
                                            .stroke(palette.line.opacity(0.7), lineWidth: 0.7)
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
        .background(
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(palette.line.opacity(0.75))
                        .frame(height: 0.6)
                }
                .ignoresSafeArea(edges: .top)
        )
    }

    private func modeToggleSegment(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: active ? .semibold : .medium))
                .foregroundColor(active ? palette.ink : palette.mute)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(active ? palette.card : Color.clear)
                        .shadow(color: active ? Color.black.opacity(0.08) : .clear, radius: 2, x: 0, y: 1)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 24H Timeline Scrollable Canvas

    private var timelineScrollCanvas: some View {
        let totalHeight = 24.0 * hourHeight
        let isBothEmpty = !isLoading && !hasPcData && positionedBlocks.isEmpty

        return GeometryReader { outerGeo in
            let rulerWidth: CGFloat = outerGeo.size.width <= 340 ? 38 : 44
            let trackWidth = max(120, outerGeo.size.width - rulerWidth - 8)
            let splitRatio: CGFloat = showPc ? 0.38 : 1.0
            let tbAreaWidth = trackWidth * splitRatio
            let pcAreaWidth = max(60, trackWidth - tbAreaWidth - 4)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: Self.floatingHeaderHeight)

                        if isBothEmpty {
                            emptyDayBanner
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                        }

                        ZStack(alignment: .topLeading) {
                            // Invisible hourly scroll anchors
                            VStack(spacing: 0) {
                                ForEach(0..<24, id: \.self) { hr in
                                    Color.clear
                                        .frame(height: hourHeight)
                                        .id("hour-\(hr)")
                                }
                            }
                            .frame(width: 1)
                            .allowsHitTesting(false)

                            // 1. Non-interactive background: Gridlines, Frosted Left Ruler, Current Time & Row Washes
                            gridAndRulerLayer(rulerWidth: rulerWidth, totalHeight: totalHeight)

                            if selectedDate == today {
                                currentTimeIndicator(rulerWidth: rulerWidth)
                            }

                            if showPc {
                                ForEach(positionedBlocks) { pos in
                                    let swatch = TimeBlockSwatch.resolve(pos.block.color)
                                    let top = CGFloat(pos.startHour) * hourHeight
                                    let height = max(24, CGFloat(pos.endHour - pos.startHour) * hourHeight)
                                    Rectangle()
                                        .fill(swatch.washFill(isDark: isDark))
                                        .frame(width: outerGeo.size.width - rulerWidth, height: height)
                                        .offset(x: rulerWidth, y: top)
                                        .allowsHitTesting(false)
                                }
                            }

                            // 2. Non-overlapping interactive columns so ScrollView pans smoothly everywhere
                            HStack(alignment: .top, spacing: 0) {
                                Color.clear
                                    .frame(width: rulerWidth, height: totalHeight)
                                    .allowsHitTesting(false)

                                // Left / Full-Width Time Block Column
                                ZStack(alignment: .topLeading) {
                                    TimelineBlankLaneSurface(
                                        onTap: { localY in
                                            let rawHour = max(0, min(23, Int(floor(localY / hourHeight))))
                                            let sMin = rawHour * 60
                                            let eMin = min(1440, sMin + 60)
                                            editorMode = .create(
                                                dateString: selectedDate,
                                                startMinutes: sMin,
                                                endMinutes: eMin
                                            )
                                        },
                                        onLongPressDragChanged: { anchorY, currentY in
                                            let aMin = snapTo15(y: anchorY)
                                            let cMin = snapTo15(y: currentY)
                                            let lo = min(aMin, cMin)
                                            let hi = min(1440, max(lo + 15, max(aMin, cMin)))
                                            dragRangeMinutes = (lo, hi)
                                        },
                                        onLongPressDragEnded: { cancelled in
                                            let range = dragRangeMinutes
                                            dragRangeMinutes = nil
                                            if !cancelled, let range = range {
                                                editorMode = .create(
                                                    dateString: selectedDate,
                                                    startMinutes: range.start,
                                                    endMinutes: max(range.start + 15, range.end)
                                                )
                                            }
                                        }
                                    )
                                    .frame(width: tbAreaWidth, height: totalHeight)

                                    ForEach(positionedBlocks) { pos in
                                        timeBlockCard(
                                            pos: pos,
                                            areaLeft: 2,
                                            areaWidth: tbAreaWidth - 2
                                        )
                                    }

                                    if let range = dragRangeMinutes {
                                        dragPreviewOverlay(
                                            startMin: range.start,
                                            endMin: range.end,
                                            left: 4,
                                            width: tbAreaWidth - 8
                                        )
                                    }
                                }
                                .frame(width: tbAreaWidth, height: totalHeight, alignment: .topLeading)

                                // Right Computer Activity Column (Read-only, Windows softened colors)
                                if showPc {
                                    Color.clear
                                        .frame(width: 4, height: totalHeight)
                                        .allowsHitTesting(false)

                                    pcActivityLayer(width: pcAreaWidth)
                                        .frame(width: pcAreaWidth, height: totalHeight, alignment: .topLeading)
                                }
                            }
                            .frame(width: outerGeo.size.width, height: totalHeight, alignment: .topLeading)
                        }
                        .frame(width: outerGeo.size.width, height: totalHeight, alignment: .topLeading)
                        .padding(.bottom, 24)
                    }
                }
                .task(id: "\(selectedDate)-\(isLoading)") {
                    guard !isLoading, autoScrolledDate != selectedDate else { return }
                    autoScrolledDate = selectedDate
                    let targetHour = computeAutoScrollHour()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        proxy.scrollTo("hour-\(targetHour)", anchor: .top)
                    }
                }
            }
        }
    }

    private var emptyDayBanner: some View {
        HStack(spacing: 12) {
            Text("这一天还没有记录")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(palette.ink)
            Spacer()
            Button {
                editorMode = .create(dateString: selectedDate, startMinutes: 9 * 60, endMinutes: 10 * 60 + 30)
            } label: {
                Label("新建时段记录", systemImage: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(palette.onBrand)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(Capsule(style: .continuous).fill(palette.brand))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(palette.line.opacity(0.8), lineWidth: 0.8)
                )
        )
    }

    private func errorStateView(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28))
                .foregroundColor(palette.danger)
            Text("加载失败")
                .font(.headline)
                .foregroundColor(palette.ink)
            Text(message)
                .font(.subheadline)
                .foregroundColor(palette.mute)
                .multilineTextAlignment(.center)
            Button {
                Task { await loadDayData() }
            } label: {
                Text("重试")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(palette.onBrand)
                    .padding(.horizontal, 22)
                    .frame(height: 40)
                    .background(Capsule(style: .continuous).fill(palette.brand))
            }
            .buttonStyle(.plain)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .padding(.horizontal, 20)
    }

    private func gridAndRulerLayer(rulerWidth: CGFloat, totalHeight: CGFloat) -> some View {
        let intervals = TimeTimelineMath.scaleIntervals(for: hourHeight)
        let majorSteps = stride(from: 0.0, through: 24.0001, by: intervals.major).map { ($0 * 1000).rounded() / 1000 }
        let minorSteps = stride(from: 0.0, to: 24.0, by: intervals.minor).map { ($0 * 1000).rounded() / 1000 }

        return ZStack(alignment: .topLeading) {
            // Left frosted ruler backdrop
            Rectangle()
                .fill(.ultraThinMaterial)
                .frame(width: rulerWidth, height: totalHeight)
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(palette.line)
                        .frame(width: 0.8)
                }

            // Minor lines
            ForEach(minorSteps, id: \.self) { t in
                let isMajor = abs(t.truncatingRemainder(dividingBy: intervals.major)) < 0.001
                if !isMajor {
                    Rectangle()
                        .fill(palette.line.opacity(0.45))
                        .frame(height: 0.6)
                        .padding(.leading, rulerWidth)
                        .offset(y: CGFloat(t) * hourHeight)
                }
            }

            // Major lines + labels
            ForEach(majorSteps, id: \.self) { t in
                let y = CGFloat(t) * hourHeight
                Rectangle()
                    .fill(palette.line.opacity(0.95))
                    .frame(height: 0.8)
                    .padding(.leading, rulerWidth)
                    .offset(y: y)

                Text(TimeFormatting.clockHHMM(minutes: t * 60.0))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(palette.mute)
                    .frame(width: rulerWidth - 5, alignment: .trailing)
                    .offset(y: max(0, y - 6))
            }
        }
        .allowsHitTesting(false)
    }

    private func currentTimeIndicator(rulerWidth: CGFloat) -> some View {
        let nowMins = Double(TimeFormatting.minutesOfDay(from: Date()))
        let y = CGFloat(nowMins / 60.0) * hourHeight
        return ZStack(alignment: .leading) {
            Rectangle()
                .fill(Color.red.opacity(0.42))
                .frame(height: 1.5)
                .padding(.leading, rulerWidth)
            Circle()
                .fill(Color.red)
                .frame(width: 7, height: 7)
                .shadow(color: Color.red.opacity(0.28), radius: 2)
                .offset(x: rulerWidth - 3.5)
        }
        .offset(y: y - 3.5)
        .allowsHitTesting(false)
    }

    private func snapTo15(y: CGFloat) -> Int {
        let rawMins = Double(y / hourHeight) * 60.0
        let snapped = Int((rawMins / 15.0).rounded()) * 15
        return max(0, min(1440, snapped))
    }

    private func dragPreviewOverlay(startMin: Int, endMin: Int, left: CGFloat, width: CGFloat) -> some View {
        let top = CGFloat(startMin) / 60.0 * hourHeight
        let height = max(24, CGFloat(endMin - startMin) / 60.0 * hourHeight)
        return ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(palette.brand.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(palette.brand, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                )

            Text("\(TimeFormatting.clockHHMM(minutes: Double(startMin))) → \(TimeFormatting.clockHHMM(minutes: Double(endMin)))")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(palette.onBrand)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule(style: .continuous).fill(palette.brand))
                .padding(.top, 5)
        }
        .frame(width: width, height: height)
        .offset(x: left, y: top)
        .allowsHitTesting(false)
    }

    private func timeBlockCard(
        pos: PositionedTimeBlock,
        areaLeft: CGFloat,
        areaWidth: CGFloat
    ) -> some View {
        let swatch = TimeBlockSwatch.resolve(pos.block.color)
        let top = CGFloat(pos.startHour) * hourHeight + 1
        let height = max(24, CGFloat(pos.endHour - pos.startHour) * hourHeight - 2)
        let laneW = areaWidth / CGFloat(max(1, pos.laneCount))
        let x = areaLeft + CGFloat(pos.lane) * laneW
        let cardW = max(28, laneW - 4)
        let compact = height < 42

        return Button {
            editorMode = .edit(dateString: selectedDate, block: pos.block)
        } label: {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(swatch.cardFill(isDark: isDark))
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(
                        isDark ? swatch.accentColor.opacity(0.35) : Color.white.opacity(0.75),
                        lineWidth: 0.9
                    )

                // Left accent stripe
                Rectangle()
                    .fill(swatch.accentColor)
                    .frame(width: 3.5)

                VStack(alignment: .leading, spacing: 2) {
                    Text(pos.block.content)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(swatch.inkColor(isDark: isDark))
                        .lineLimit(compact ? 1 : 3)
                        .multilineTextAlignment(.leading)

                    if !compact {
                        Text("\(TimeFormatting.clockHHMM(minutes: pos.startHour * 60))–\(TimeFormatting.clockHHMM(minutes: pos.endHour * 60))")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundColor(swatch.subColor(isDark: isDark))
                            .lineLimit(1)
                    }
                }
                .padding(.leading, 9)
                .padding(.trailing, 6)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .shadow(color: Color.black.opacity(isDark ? 0.22 : 0.06), radius: 4, x: 0, y: 1.5)
        }
        .buttonStyle(.plain)
        .frame(width: cardW, height: height)
        .offset(x: x, y: top)
        .accessibilityLabel("编辑时段记录 \(pos.block.content)")
    }

    // MARK: - Computer Activity Layer (Thumbnail & Detail)

    @ViewBuilder
    private func pcActivityLayer(width: CGFloat) -> some View {
        if isThumbnailMode {
            let slots = TimeTimelineMath.computeThumbBlocks(
                events: dayEvents,
                lookup: categoryLookup,
                granularity: hourGranularity,
                level: categoryLevel
            )
            VStack(spacing: 0) {
                ForEach(slots) { slot in
                    thumbnailSlotRow(slot: slot, width: width, height: hourHeight * CGFloat(hourGranularity))
                }
            }
            .frame(width: width, alignment: .topLeading)
        } else {
            let filtered = dayEvents.filter { $0.durationSec >= Double(minDurationMin * 60) }
            ZStack(alignment: .topLeading) {
                if filtered.isEmpty {
                    VStack(spacing: 6) {
                        Text("当前过滤条件下暂无活动")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(palette.ink)
                        Text("可在右上角调整时长过滤条件。")
                            .font(.system(size: 12))
                            .foregroundColor(palette.mute)
                    }
                    .padding(14)
                    .frame(width: width)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(.ultraThinMaterial)
                    )
                    .offset(y: 8 * hourHeight)
                } else {
                    ForEach(0..<24, id: \.self) { hr in
                        let sM = Double(hr * 60)
                        let eM = Double((hr + 1) * 60)
                        let hrEvents = filtered.filter {
                            TimeTimelineMath.overlapMinutes($0.startMin, $0.endMin, sM, eM) > 0
                        }
                        if !hrEvents.isEmpty {
                            detailHourRow(events: hrEvents, hour: hr, width: width, height: hourHeight)
                                .offset(y: CGFloat(hr) * hourHeight)
                        }
                    }
                }
            }
            .frame(width: width, height: 24.0 * hourHeight, alignment: .topLeading)
        }
    }

    private func thumbnailSlotRow(slot: ThumbSlotBlock, width: CGFloat, height: CGFloat) -> some View {
        let topCats = Array(slot.categories.prefix(maxCategories))
        let rest = Array(slot.categories.dropFirst(maxCategories))
        let otherPct = rest.reduce(0.0) { $0 + $1.pct }
        let otherSoftColor = rest.first?.softColor ?? ActivityColorTransform.softenColor("#9CA3AF", mode: .thumbnail)
        let innerWidth = max(10, width - 4)
        let innerHeight = max(18, height - 6)

        return Button {
            activeSlotSheet = slot
        } label: {
            HStack(spacing: 2) {
                ForEach(topCats) { cat in
                    let segW = max(3, innerWidth * CGFloat(cat.pct / 100.0) - 2)
                    let showFull = cat.pct > 20 && segW >= 46
                    let showNameOnly = !showFull && cat.pct > 11 && segW >= 26
                    let showPct = showFull && innerHeight >= 58

                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(TimeCategoryLookup.thumbGlassGradient(softHex: cat.softColor, isDark: isDark))
                            .overlay(
                                LinearGradient(
                                    colors: [Color.white.opacity(isDark ? 0.14 : 0.34), .clear],
                                    startPoint: .top,
                                    endPoint: .center
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(Color.white.opacity(isDark ? 0.16 : 0.45), lineWidth: 0.8)
                            )

                        if showFull {
                            VStack(spacing: 1) {
                                Text(cat.name)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .lineLimit(1)
                                Text(TimeFormatting.durationCompact(cat.durationSec))
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .opacity(0.92)
                                if showPct {
                                    Text("\(Int(cat.pct.rounded()))%")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .opacity(0.84)
                                }
                            }
                            .foregroundColor(.white)
                            .shadow(color: Color.black.opacity(0.18), radius: 1, x: 0, y: 1)
                            .padding(.horizontal, 4)
                        } else if showNameOnly {
                            Text(cat.name)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(.white)
                                .shadow(color: Color.black.opacity(0.18), radius: 1, x: 0, y: 1)
                                .lineLimit(1)
                                .padding(.horizontal, 2)
                        }
                    }
                    .frame(width: segW, height: innerHeight)
                }

                if otherPct > 0.5 {
                    let otherW = max(3, innerWidth * CGFloat(otherPct / 100.0) - 2)
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(TimeCategoryLookup.thumbGlassGradient(softHex: otherSoftColor, isDark: isDark))
                        if otherPct > 16 && otherW >= 32 {
                            Text("其他")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(.white)
                        }
                    }
                    .frame(width: otherW, height: innerHeight)
                }

                if slot.emptyPct > 0.5 {
                    DiagonalHatchView(isDark: isDark)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(palette.line.opacity(0.45), lineWidth: 0.6)
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: innerHeight)
                }
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 3)
            .frame(width: width, height: height, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(format: "查看 %02d:00 至 %02d:00 活动分布", slot.startHour, slot.endHour))
    }

    private func detailHourRow(events: [DayActivityEvent], hour: Int, width: CGFloat, height: CGFloat) -> some View {
        let sM = Double(hour * 60)
        let eM = Double((hour + 1) * 60)
        let barHeight = max(20, height - 10)

        return ZStack(alignment: .leading) {
            ForEach(events) { ev in
                let ovStart = max(ev.startMin, sM)
                let ovEnd = min(ev.endMin, eM)
                let leftFrac = (ovStart - sM) / 60.0
                let widthFrac = max(0.025, min(1.0 - leftFrac, (ovEnd - ovStart) / 60.0))
                let rawColor = categoryLookup.info(for: ev.categoryId)?.color ?? "#E5E7EB"
                let soft = categoryLookup.info(for: ev.categoryId) != nil
                    ? ActivityColorTransform.softenColor(rawColor, mode: .detail)
                    : "#E5E7EB"
                let fillColor = isDark
                    ? Color(lpHex: ActivityColorTransform.adjustBrightness(soft, delta: -55)).opacity(0.76)
                    : Color(lpHex: soft).opacity(0.78)
                let borderColor = isDark
                    ? Color(lpHex: soft).opacity(0.36)
                    : Color(lpHex: ActivityColorTransform.adjustBrightness(soft, delta: -15))
                let textColor = isDark ? Color(lpHex: "#f1f5f9") : Color(lpHex: "#374151")
                let barW = max(5, width * CGFloat(widthFrac))

                Button {
                    activeDetailEvent = ev
                } label: {
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(fillColor)
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(borderColor, lineWidth: 0.9)
                            )
                        if barW >= 32 {
                            Text(ev.shortAppName)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(textColor)
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                        }
                    }
                }
                .buttonStyle(.plain)
                .frame(width: barW, height: barHeight)
                .offset(x: width * CGFloat(leftFrac))
                .accessibilityLabel("查看活动 \(ev.shortAppName) \(ev.title)")
            }
        }
        .frame(width: width, height: height, alignment: .leading)
    }

    // MARK: - Data Loading & Helpers

    private struct DayDataPayload: Sendable {
        let blocks: [TimeBlock]
        let positioned: [PositionedTimeBlock]
        let events: [DayActivityEvent]
        let lookup: TimeCategoryLookup
    }

    private func loadDayData() async {
        let day = selectedDate
        isLoading = true
        loadError = nil
        do {
            let payload: DayDataPayload = try await store.runOnStorage { c in
                let bounds = try localDayUtcBounds(dateString: day)
                let tb = try c.timeBlocks.listBlocks(startUtc: bounds.startUtc, endUtc: bounds.endUtc)
                let pos = try layoutTimeBlocksForDay(tb, dateString: day)
                let segs = try c.activity.listTimeline(startUtc: bounds.startUtc, endUtc: bounds.endUtc)
                let cats = try c.activity.listCategories()
                let evs = DayActivityEvent.fromSegments(segs, dateString: day)
                let lookup = TimeCategoryLookup(categories: cats)
                return DayDataPayload(blocks: tb, positioned: pos, events: evs, lookup: lookup)
            }
            guard selectedDate == day else { return }
            self.blocks = payload.blocks
            self.positionedBlocks = payload.positioned
            self.dayEvents = payload.events
            self.categoryLookup = payload.lookup
            self.isLoading = false
        } catch {
            guard selectedDate == day else { return }
            self.loadError = error.localizedDescription
            self.isLoading = false
        }
    }

    private func openDefaultCreate() {
        let nowMins = selectedDate == today ? TimeFormatting.minutesOfDay(from: Date()) : 9 * 60
        let roundedStart = min(23 * 60, (nowMins / 30) * 30)
        editorMode = .create(
            dateString: selectedDate,
            startMinutes: roundedStart,
            endMinutes: min(1440, roundedStart + 60)
        )
    }

    private func computeAutoScrollHour() -> Int {
        let earliestBlock = positionedBlocks.map { Int(floor($0.startHour)) }.min()
        let earliestEvent = dayEvents.map { Int(floor($0.startMin / 60.0)) }.min()
        if let candidate = [earliestBlock, earliestEvent].compactMap({ $0 }).min() {
            return max(0, min(18, candidate == 0 ? 7 : max(0, candidate - 1)))
        }
        return 7
    }
}
