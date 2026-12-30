import ActivityContext
import DiaryContext
import LifePrismBootstrap
import MoodContext
import SwiftUI
import SyncContext

// MARK: - Shared Card Frame

struct HomeCardFrame<Content: View>: View {
    let title: String
    let systemImage: String
    let accentColor: Color
    let tintColor: Color
    let badgeText: String?
    let trailingSubtitle: String?
    let palette: LifePrismPalette
    let onTap: () -> Void
    @ViewBuilder let content: () -> Content

    init(
        title: String,
        systemImage: String,
        accentColor: Color,
        tintColor: Color,
        badgeText: String? = nil,
        trailingSubtitle: String? = nil,
        palette: LifePrismPalette,
        onTap: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.accentColor = accentColor
        self.tintColor = tintColor
        self.badgeText = badgeText
        self.trailingSubtitle = trailingSubtitle
        self.palette = palette
        self.onTap = onTap
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(accentColor)
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(palette.ink)
                    .lineLimit(1)
                if let badge = badgeText, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(palette.mute)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(palette.mute.opacity(0.14))
                        )
                        .fixedSize()
                }
                if let sub = trailingSubtitle, !sub.isEmpty {
                    Rectangle()
                        .fill(palette.line)
                        .frame(width: 1, height: 11)
                    Text(sub)
                        .font(.system(size: 12.5))
                        .foregroundColor(palette.mute)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                ZStack {
                    Circle()
                        .fill(palette.mute.opacity(0.09))
                        .frame(width: 24, height: 24)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(palette.mute)
                }
            }

            content()
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [palette.card, tintColor],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(palette.line.opacity(palette.phase.isDark ? 0.45 : 0.65), lineWidth: 0.7)
                )
                .shadow(color: palette.cardShadow, radius: 10, x: 0, y: 3)
        )
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture(perform: onTap)
    }
}

// MARK: - 1. Today Diary Card

struct HomeDiaryWidgetCard: View {
    let snapshot: HomeSnapshot
    let palette: LifePrismPalette
    let onOpenToday: () -> Void
    let onSelectDate: (String) -> Void

    private var preview: (title: String, excerpt: String) {
        guard let entry = snapshot.todayDiary else {
            return ("今天还没写日记", "轻点开始记录此刻的想法与片段。")
        }
        let parsed = DateFormatters.diaryPreview(from: entry.contentMd)
        if parsed.title.isEmpty {
            return ("暂无正文", "点击继续编辑今天的日记。")
        }
        return parsed
    }

    private var writtenCount7Days: Int {
        snapshot.recentSevenDays.filter(\.written).count
    }

    var body: some View {
        HomeCardFrame(
            title: "今日日记",
            systemImage: "book.closed",
            accentColor: palette.brown,
            tintColor: palette.paper,
            palette: palette,
            onTap: onOpenToday
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Text(preview.title)
                    .font(.system(size: 20, weight: .semibold, design: .serif))
                    .foregroundColor(palette.ink)
                    .lineLimit(1)

                if !preview.excerpt.isEmpty {
                    Text(preview.excerpt)
                        .font(.system(size: 13))
                        .foregroundColor(palette.mute)
                        .lineSpacing(3.5)
                        .lineLimit(2)
                }

                HStack(spacing: 8) {
                    if let entry = snapshot.todayDiary {
                        HStack(spacing: 3) {
                            Text("已写")
                            Text("\(entry.wordCount)")
                                .fontWeight(.semibold)
                                .foregroundColor(palette.ink)
                                .monospacedDigit()
                            Text("字")
                        }
                        Rectangle()
                            .fill(palette.line)
                            .frame(width: 1, height: 10)
                    }
                    HStack(spacing: 3) {
                        Image(systemName: "flame.fill")
                            .font(.system(size: 11))
                            .foregroundColor(palette.brown)
                        Text("连续")
                        Text("\(snapshot.diaryStreak)")
                            .fontWeight(.semibold)
                            .foregroundColor(palette.ink)
                            .monospacedDigit()
                        Text("天")
                    }
                    if let entry = snapshot.todayDiary {
                        Rectangle()
                            .fill(palette.line)
                            .frame(width: 1, height: 10)
                        Text("\(DateFormatters.localClockString(fromUtcIso: entry.updatedAt)) 编辑")
                    }
                }
                .font(.system(size: 12))
                .foregroundColor(palette.mute)
                .padding(.top, 4)

                Divider()
                    .background(palette.brown.opacity(0.22))
                    .padding(.top, 6)

                HStack {
                    Text("近 7 天")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(palette.ink)
                    Spacer()
                    Text("写了 \(writtenCount7Days) 天")
                        .font(.system(size: 12))
                        .foregroundColor(palette.mute)
                }
                .padding(.top, 2)

                HStack(spacing: 0) {
                    ForEach(snapshot.recentSevenDays) { dot in
                        Button {
                            onSelectDate(dot.dateKey)
                        } label: {
                            VStack(spacing: 5) {
                                Text("\(dot.dayNumber)")
                                    .font(.system(size: 12, weight: dot.isToday ? .bold : .regular))
                                    .foregroundColor(dot.isToday ? palette.brown : palette.mute)
                                    .monospacedDigit()

                                ZStack {
                                    if dot.isToday && dot.written {
                                        Circle()
                                            .fill(palette.brown)
                                            .frame(width: 22, height: 22)
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10.5, weight: .bold))
                                            .foregroundColor(palette.card)
                                    } else if dot.written {
                                        Circle()
                                            .fill(palette.brown.opacity(0.18))
                                            .frame(width: 22, height: 22)
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundColor(palette.brown)
                                    } else {
                                        Circle()
                                            .strokeBorder(
                                                palette.brown.opacity(dot.isToday ? 0.85 : 0.42),
                                                style: StrokeStyle(lineWidth: 1, dash: [2.5, 2.5])
                                            )
                                            .frame(width: 22, height: 22)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
        }
    }
}

// MARK: - 2. Today Mood Card

struct HomeMoodWidgetCard: View {
    let snapshot: HomeSnapshot
    let isWide: Bool
    let palette: LifePrismPalette
    let onTap: () -> Void

    private var latestEntry: MoodEntry? {
        snapshot.todayMoods.last
    }

    private var moodAccent: Color {
        if let entry = latestEntry {
            return MoodColorScale.style(for: entry.score).accent
        }
        return Color(lpHex: "#c57553")
    }

    private func label(for entry: MoodEntry) -> String {
        if !entry.moodWords.isEmpty {
            return entry.moodWords.prefix(2).joined(separator: " · ")
        }
        return MoodColorScale.label(for: entry.score)
    }

    var body: some View {
        HomeCardFrame(
            title: "今日心情",
            systemImage: "face.smiling",
            accentColor: Color(lpHex: "#c57553"),
            tintColor: palette.peach,
            palette: palette,
            onTap: onTap
        ) {
            VStack(alignment: .leading, spacing: 6) {
                if let entry = latestEntry {
                    Text(label(for: entry))
                        .font(.system(size: isWide ? 20 : 17.5, weight: .semibold, design: .serif))
                        .foregroundColor(palette.ink)
                        .lineLimit(1)

                    if isWide {
                        let sub = entry.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? entry.factors.joined(separator: " · ")
                            : entry.content.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !sub.isEmpty {
                            Text(sub)
                                .font(.system(size: 13))
                                .foregroundColor(palette.mute)
                                .lineLimit(2)
                        }
                    }

                    Spacer(minLength: isWide ? 2 : 12)

                    HStack(spacing: 6) {
                        Circle()
                            .fill(moodAccent)
                            .frame(width: 7, height: 7)
                        Text("\(entry.score) 分")
                            .fontWeight(.semibold)
                            .foregroundColor(palette.ink)
                            .monospacedDigit()
                        Text("·")
                        Text(DateFormatters.localClockString(fromUtcIso: entry.occurredAt))
                            .monospacedDigit()
                    }
                    .font(.system(size: 12))
                    .foregroundColor(palette.mute)

                    if isWide {
                        Divider()
                            .background(Color(lpHex: "#c57553").opacity(0.2))
                            .padding(.top, 4)

                        HStack {
                            Text("今日心情变化")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(palette.ink)
                            Spacer()
                            Text("共 \(snapshot.todayMoods.count) 次")
                                .font(.system(size: 12))
                                .foregroundColor(palette.mute)
                        }

                        let recent = Array(snapshot.todayMoods.suffix(3))
                        HStack(spacing: 8) {
                            ForEach(recent) { item in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(DateFormatters.localClockString(fromUtcIso: item.occurredAt))
                                        .font(.system(size: 11))
                                        .foregroundColor(palette.mute)
                                        .monospacedDigit()
                                    Text(label(for: item))
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundColor(palette.ink)
                                        .lineLimit(1)
                                    Text("\(item.score) 分")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(MoodColorScale.style(for: item.score).accent)
                                        .monospacedDigit()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(palette.card.opacity(0.75))
                                )
                            }
                        }
                        .padding(.top, 2)
                    }
                } else {
                    Text("今天还没记心情")
                        .font(.system(size: isWide ? 18 : 16.5, weight: .semibold, design: .serif))
                        .foregroundColor(palette.ink)
                        .lineLimit(2)

                    Spacer(minLength: isWide ? 4 : 16)

                    Text("轻点滑动记录此刻心境")
                        .font(.system(size: 12))
                        .foregroundColor(palette.mute)
                        .lineLimit(1)
                }
            }
            .frame(minHeight: isWide ? nil : 96, alignment: .topLeading)
        }
    }
}

// MARK: - 3. Computer Activity Card (Read-only from Windows, 3-layer Sunburst)

struct HomeActivityWidgetCard: View {
    let summary: ActivityDailySummary?
    let sunburst: SunburstTreeResult?
    let palette: LifePrismPalette
    let onTap: () -> Void

    @State private var focusGroupId: String?
    @State private var inspectedNode: SunburstNode?

    private var groups: [SunburstNode] {
        sunburst?.groups ?? []
    }

    private var totalSeconds: Double {
        let treeSec = sunburst?.activeSeconds ?? 0
        return treeSec > 0 ? treeSec : (summary?.totalSeconds ?? 0)
    }

    private var focusedHit: SunburstNodeHit? {
        guard let fid = focusGroupId else { return nil }
        return SunburstTreeBuilder.findNode(in: groups, targetId: fid)
    }

    private func drillToParent() {
        guard let hit = focusedHit else {
            focusGroupId = nil
            inspectedNode = nil
            return
        }
        if hit.ancestorIds.count <= 1 {
            focusGroupId = nil
        } else {
            focusGroupId = hit.ancestorIds[hit.ancestorIds.count - 2]
        }
        inspectedNode = nil
    }

    var body: some View {
        let activeHit = focusedHit
        let focused = activeHit?.node
        let rootNodes: [SunburstNode] = {
            guard let f = focused else { return groups }
            return f.children.isEmpty ? [f] : f.children
        }()
        let rootTotal = focused?.seconds ?? totalSeconds
        let visibleRows = Array(rootNodes.prefix(5))

        HomeCardFrame(
            title: "电脑活动",
            systemImage: "desktopcomputer",
            accentColor: palette.brand,
            tintColor: palette.card,
            trailingSubtitle: totalSeconds > 0 ? DateFormatters.formatDuration(seconds: totalSeconds) : "只读",
            palette: palette,
            onTap: onTap
        ) {
            if totalSeconds > 0, !groups.isEmpty {
                HStack(alignment: .center, spacing: 12) {
                    ActivitySunburstView(
                        rootNodes: rootNodes,
                        totalSeconds: rootTotal,
                        selectedId: inspectedNode?.id,
                        isDrilled: focused != nil,
                        palette: palette,
                        compact: true,
                        onTapNode: { node in
                            inspectedNode = (inspectedNode?.id == node.id) ? nil : node
                        },
                        onCenterTap: {
                            if focused != nil {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    drillToParent()
                                }
                            } else if inspectedNode != nil {
                                inspectedNode = nil
                            } else {
                                onTap()
                            }
                        }
                    )
                    .id(focused?.id ?? "root")
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    .frame(width: 132, height: 132)

                    VStack(alignment: .leading, spacing: 0) {
                        if let f = focused {
                            HStack(spacing: 6) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.22)) {
                                        focusGroupId = nil
                                        inspectedNode = nil
                                    }
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "arrow.uturn.backward")
                                            .font(.system(size: 10, weight: .semibold))
                                        Text("全部")
                                            .font(.system(size: 11, weight: .semibold))
                                    }
                                    .foregroundColor(palette.brand)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Capsule(style: .continuous).fill(palette.soft))
                                }
                                .buttonStyle(.plain)

                                Text(f.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(palette.ink)
                                    .lineLimit(1)
                            }
                            .padding(.bottom, 5)
                        }

                        ForEach(Array(visibleRows.enumerated()), id: \.element.id) { idx, item in
                            let pct = rootTotal > 0 ? (item.seconds / rootTotal) * 100.0 : 0.0
                            let isSelected = inspectedNode?.id == item.id
                            Button {
                                inspectedNode = isSelected ? nil : item
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(Color(lpHex: item.colorHex))
                                        .frame(width: 7.5, height: 7.5)
                                    Text(item.name)
                                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                        .foregroundColor(isSelected ? palette.brand : palette.text)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(TimeFormatting.durationCompact(item.seconds))
                                        .font(.system(size: 11.5))
                                        .foregroundColor(palette.mute)
                                        .monospacedDigit()
                                    Text(String(format: "%.0f%%", pct))
                                        .font(.system(size: 10.5))
                                        .foregroundColor(palette.mute.opacity(0.82))
                                        .monospacedDigit()
                                        .frame(width: 30, alignment: .trailing)
                                }
                                .padding(.vertical, 5.5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if idx < visibleRows.count - 1 {
                                Divider().background(palette.line)
                            }
                        }

                        if rootNodes.count > visibleRows.count {
                            Text("还有 \(rootNodes.count - visibleRows.count) 项，点击图表查看")
                                .font(.system(size: 10.5))
                                .foregroundColor(palette.mute)
                                .padding(.top, 5)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 2)
            } else {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .stroke(palette.line, lineWidth: 9)
                            .frame(width: 52, height: 52)
                        Image(systemName: "laptopcomputer")
                            .font(.system(size: 18))
                            .foregroundColor(palette.mute)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("今日暂无 Windows 活动同步")
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundColor(palette.ink)
                        Text("电脑活动在移动端为只读视图，完成局域网同步后将自动呈现时长分布。")
                            .font(.system(size: 12))
                            .foregroundColor(palette.mute)
                            .lineLimit(2)
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .sheet(item: $inspectedNode) { node in
            SunburstNodeDetailSheet(
                node: node,
                viewTotalSeconds: rootTotal,
                dayTotalSeconds: totalSeconds,
                isCurrentFocus: focused?.id == node.id,
                palette: palette,
                leafActionLabel: "前往概览",
                onDismiss: {
                    inspectedNode = nil
                },
                onDrill: { target in
                    inspectedNode = nil
                    withAnimation(.easeInOut(duration: 0.22)) {
                        focusGroupId = target.id
                    }
                },
                onJumpToBars: {
                    inspectedNode = nil
                    onTap()
                }
            )
            .presentationDetents([.fraction(0.48), .large])
            .presentationDragIndicator(.visible)
        }
    }
}

// MARK: - 4. Compact Summary Card (Commitments / Values / Custom Records)

struct HomeCompactSummaryCard: View {
    let title: String
    let systemImage: String
    let accentColor: Color
    let tintColor: Color
    let headline: String
    let excerpt: String?
    let metaText: String
    let isWide: Bool
    let palette: LifePrismPalette
    let onTap: () -> Void

    var body: some View {
        HomeCardFrame(
            title: title,
            systemImage: systemImage,
            accentColor: accentColor,
            tintColor: tintColor,
            palette: palette,
            onTap: onTap
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Text(headline)
                    .font(.system(size: isWide ? 19 : 17, weight: .semibold, design: .serif))
                    .foregroundColor(palette.ink)
                    .lineLimit(isWide ? 1 : 2)

                if isWide, let ex = excerpt, !ex.isEmpty {
                    Text(ex)
                        .font(.system(size: 13))
                        .foregroundColor(palette.mute)
                        .lineLimit(2)
                }

                Spacer(minLength: isWide ? 2 : 12)

                Text(metaText)
                    .font(.system(size: 12))
                    .foregroundColor(palette.mute)
                    .lineLimit(1)
            }
            .frame(minHeight: isWide ? nil : 96, alignment: .topLeading)
        }
    }
}

// MARK: - 5. Sync & Connection Card (Same component for Sync + Test Connection)

struct HomeSyncWidgetCard: View {
    @ObservedObject var store: AppStore
    let isWide: Bool
    let palette: LifePrismPalette

    private var hasPairedHost: Bool {
        store.pairedCredential != nil
    }

    private var statusDotColor: Color {
        guard hasPairedHost else { return palette.mute }
        if store.isSyncing || store.connectionState.isChecking { return palette.brand }
        switch store.connectionState {
        case .connected: return palette.success
        case .unreachable, .credentialInvalid: return palette.danger
        case .idle, .checking: return palette.mute
        }
    }

    private var statusLabel: String {
        guard hasPairedHost else { return "尚未配对" }
        if store.isSyncing { return "正在同步…" }
        switch store.connectionState {
        case .checking: return "正在检测…"
        case .connected: return "已连接"
        case .unreachable: return "连接断开"
        case .credentialInvalid: return "凭据已失效"
        case .idle: return "等待检测"
        }
    }

    private var statusTextColor: Color {
        guard hasPairedHost else { return palette.ink }
        if store.isSyncing || store.connectionState.isChecking { return palette.ink }
        switch store.connectionState {
        case .connected: return palette.success
        case .unreachable, .credentialInvalid: return palette.danger
        case .idle, .checking: return palette.ink
        }
    }

    private var factText: String? {
        guard hasPairedHost, !store.isSyncing, !store.connectionState.isChecking else { return nil }
        if case .credentialInvalid = store.connectionState { return nil }
        if case .connected = store.connectionState, let summary = store.lastSyncSummary {
            return "拉取 \(summary.pulledRows) · 推送 \(summary.pushedRows)"
        }
        if let lastAt = store.lastSyncAt {
            return "上次同步 \(Self.compactTime(lastAt))"
        }
        return nil
    }

    private var unreachableDetail: String? {
        if case .unreachable(let detail, _) = store.connectionState {
            return detail
        }
        return nil
    }

    private static func compactTime(_ date: Date) -> String {
        if abs(Date().timeIntervalSince(date)) < 60 {
            return "刚刚"
        }
        let cal = Calendar.current
        let comps = cal.dateComponents([.month, .day, .hour, .minute], from: date)
        if cal.isDateInToday(date) {
            return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
        }
        return String(format: "%d月%d日 %02d:%02d", comps.month ?? 1, comps.day ?? 1, comps.hour ?? 0, comps.minute ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                store.openSyncSettings()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(palette.brand)
                    Text("设备同步")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(palette.ink)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    ZStack {
                        Circle()
                            .fill(palette.mute.opacity(0.09))
                            .frame(width: 24, height: 24)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(palette.mute)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开设备同步设置")

            if store.storageReady {
                Text("对象存储").foregroundStyle(palette.mute)
                syncPrimaryAction
            } else if !hasPairedHost {
                statusRow
                Text("配对电脑后即可同步")
                    .font(.system(size: 12.5))
                    .foregroundColor(palette.mute)
                    .lineLimit(2)
                primaryButton(title: "扫码配对", busy: false, disabled: false) {
                    store.openSyncSettings()
                }
            } else if store.connectionState.isCredentialInvalid {
                statusRow
                errorBox("请前往「配对与同步」重新扫码配对")
                primaryButton(title: "前往处理", busy: false, disabled: false) {
                    store.openSyncSettings()
                }
            } else {
                statusRow

                if !isWide, let fact = factText {
                    Text(fact)
                        .font(.system(size: 11.5))
                        .foregroundColor(palette.mute)
                        .monospacedDigit()
                        .lineLimit(1)
                }

                if isWide, let err = unreachableDetail {
                    errorBox(err)
                }

                if isWide {
                    HStack(spacing: 10) {
                        syncPrimaryAction
                            .frame(maxWidth: .infinity)
                        syncSecondaryAction
                            .frame(maxWidth: .infinity)
                    }
                    .padding(.top, 2)
                } else {
                    VStack(spacing: 8) {
                        syncPrimaryAction
                        syncSecondaryAction
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [palette.card, palette.blueTint],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(palette.line.opacity(palette.phase.isDark ? 0.45 : 0.65), lineWidth: 0.7)
                )
                .shadow(color: palette.cardShadow, radius: 10, x: 0, y: 3)
        )
    }

    private var statusRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                Text(statusLabel)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(statusTextColor)
                    .lineLimit(1)
            }
            if isWide, let fact = factText {
                Spacer(minLength: 6)
                Text(fact)
                    .font(.system(size: 12))
                    .foregroundColor(palette.mute)
                    .monospacedDigit()
                    .lineLimit(1)
            } else {
                Spacer(minLength: 0)
            }
        }
    }

    private var syncPrimaryAction: some View {
        primaryButton(
            title: store.isSyncing ? "同步中…" : "立即同步",
            busy: store.isSyncing,
            disabled: store.isSyncing || store.isTestingConnection
        ) {
            Task { await store.runSync() }
        }
    }

    @ViewBuilder
    private var syncSecondaryAction: some View {
        if store.isSyncing {
            Button(role: .destructive) {
                store.cancelActiveSync()
            } label: {
                Text("取消同步")
                    .font(.system(size: isWide ? 14 : 12.5, weight: .semibold))
                    .foregroundColor(palette.danger)
                    .frame(maxWidth: .infinity)
                    .frame(height: isWide ? 44 : 35)
                    .background(
                        RoundedRectangle(cornerRadius: isWide ? 12 : 11, style: .continuous)
                            .fill(palette.danger.opacity(0.12))
                    )
            }
            .buttonStyle(.plain)
        } else {
            let label = store.isTestingConnection
                ? "检测中…"
                : (store.connectionState.isUnreachable ? "重新连接" : "测试连接")
            Button {
                Task { await store.testHostConnection() }
            } label: {
                HStack(spacing: 6) {
                    if store.isTestingConnection {
                        ProgressView()
                            .scaleEffect(0.8)
                            .tint(palette.ink)
                    }
                    Text(label)
                }
                .font(.system(size: isWide ? 14 : 12.5, weight: .medium))
                .foregroundColor(palette.ink)
                .frame(maxWidth: .infinity)
                .frame(height: isWide ? 44 : 35)
                .background(
                    RoundedRectangle(cornerRadius: isWide ? 12 : 11, style: .continuous)
                        .fill(palette.soft)
                )
            }
            .buttonStyle(.plain)
            .disabled(store.isTestingConnection)
            .opacity(store.isTestingConnection ? 0.65 : 1.0)
        }
    }

    private func primaryButton(
        title: String,
        busy: Bool,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if busy {
                    ProgressView()
                        .scaleEffect(0.8)
                        .tint(palette.onBrand)
                }
                Text(title)
            }
            .font(.system(size: isWide ? 14 : 13, weight: .semibold))
            .foregroundColor(palette.onBrand)
            .frame(maxWidth: .infinity)
            .frame(height: isWide ? 44 : 38)
            .background(
                RoundedRectangle(cornerRadius: isWide ? 12 : 11, style: .continuous)
                    .fill(palette.brand)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1.0)
    }

    private func errorBox(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundColor(palette.danger)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.danger.opacity(0.1))
            )
    }
}
