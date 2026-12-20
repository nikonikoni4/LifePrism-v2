import MediaContext
import MoodContext
import SwiftUI

private struct MoodLightboxSelection: Identifiable {
    let id = UUID()
    let items: [PhotoLightboxItem]
    let startIndex: Int
}

struct MoodRecordView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var vm: MoodViewModel
    @State private var confirmDeleteEntry: MoodEntry?
    @State private var lightboxSelection: MoodLightboxSelection?

    private var palette: LifePrismPalette { store.palette }

    private var recentChartEntries: [MoodEntry] {
        Array(vm.filteredEntries.prefix(16).reversed())
    }

    private var averageScore: Int? {
        let list = vm.filteredEntries
        guard !list.isEmpty else { return nil }
        let sum = list.reduce(Int64(0)) { $0 + $1.score }
        return Int((Double(sum) / Double(list.count)).rounded())
    }

    private var topWords: [(String, Int)] {
        var counts: [String: Int] = [:]
        for entry in vm.entries {
            for w in entry.moodWords {
                counts[w, default: 0] += 1
            }
        }
        return counts.sorted { $0.value > $1.value }.prefix(6).map { ($0.key, $0.value) }
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 14) {
                // 1. Compact Trend Chart Card
                trendSummaryCard

                // 2. Search + Tag Filter Strip
                searchAndFilters

                // 3. Timeline List
                if vm.filteredEntries.isEmpty {
                    emptyStateCard
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(vm.filteredEntries) { entry in
                            moodEntryCard(entry)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 26)
        }
        .scrollDismissesKeyboard(.interactively)
        .fullScreenCover(item: $lightboxSelection) { sel in
            PhotoLightboxSheet(
                items: sel.items,
                initialIndex: sel.startIndex,
                onClose: { lightboxSelection = nil }
            )
        }
        .alert("确认删除这条心情记录？", isPresented: Binding(
            get: { confirmDeleteEntry != nil },
            set: { if !$0 { confirmDeleteEntry = nil } }
        )) {
            Button("删除", role: .destructive) {
                if let entry = confirmDeleteEntry {
                    confirmDeleteEntry = nil
                    Task { await vm.deleteEntry(entry, store: store) }
                }
            }
            Button("取消", role: .cancel) {
                confirmDeleteEntry = nil
            }
        } message: {
            Text("删除后会在下次局域网同步时同步到 Windows。")
        }
    }

    private var trendSummaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("心情轨迹")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(palette.ink)
                    Text("共 \(vm.filteredEntries.count) 条记录")
                        .font(.caption)
                        .foregroundColor(palette.mute)
                }
                Spacer()
                if let avg = averageScore {
                    let style = MoodColorScale.style(for: Int64(avg))
                    HStack(spacing: 5) {
                        Circle()
                            .fill(style.accent)
                            .frame(width: 8, height: 8)
                        Text("均分 \(avg)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(palette.ink)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(palette.soft))
                }
            }

            if recentChartEntries.count >= 2 {
                Canvas { context, size in
                    let padX: CGFloat = 10
                    let padY: CGFloat = 12
                    let w = max(1, size.width - padX * 2)
                    let h = max(1, size.height - padY * 2)

                    // Midline (50)
                    var mid = Path()
                    mid.move(to: CGPoint(x: padX, y: padY + h * 0.5))
                    mid.addLine(to: CGPoint(x: size.width - padX, y: padY + h * 0.5))
                    context.stroke(
                        mid,
                        with: .color(palette.line),
                        style: StrokeStyle(lineWidth: 0.8, dash: [4, 4])
                    )

                    let count = recentChartEntries.count
                    var points: [CGPoint] = []
                    for (idx, entry) in recentChartEntries.enumerated() {
                        let x = padX + (CGFloat(idx) / CGFloat(max(1, count - 1))) * w
                        let y = padY + (1.0 - CGFloat(entry.score) / 100.0) * h
                        points.append(CGPoint(x: x, y: y))
                    }

                    var line = Path()
                    if let first = points.first {
                        line.move(to: first)
                        for pt in points.dropFirst() {
                            line.addLine(to: pt)
                        }
                    }
                    context.stroke(line, with: .color(palette.brand.opacity(0.65)), lineWidth: 2)

                    for (idx, pt) in points.enumerated() {
                        let c = MoodColorScale.style(for: recentChartEntries[idx].score).accent
                        let dotRect = CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9)
                        context.fill(Path(ellipseIn: dotRect), with: .color(c))
                        context.stroke(Path(ellipseIn: dotRect), with: .color(palette.card), lineWidth: 1.5)
                    }
                }
                .frame(height: 92)
            } else {
                Text("记录两条以上心情后将展示趋势折线")
                    .font(.caption)
                    .foregroundColor(palette.mute)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(palette.card)
                .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
        )
    }

    private var searchAndFilters: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(palette.mute)
                TextField("搜索备注、心情词或影响因素…", text: $vm.filterKeyword)
                    .font(.system(size: 14.5))
                if !vm.filterKeyword.isEmpty {
                    Button {
                        vm.filterKeyword = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(palette.mute)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(palette.card)
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(palette.line, lineWidth: 0.8)
                    )
            )

            if !topWords.isEmpty || vm.hasActiveFilter {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if vm.hasActiveFilter {
                            Button {
                                vm.clearFilters()
                            } label: {
                                Label("清除筛选", systemImage: "xmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(palette.danger)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(palette.danger.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                        }

                        if !vm.filterDate.isEmpty {
                            Text("日期：\(vm.filterDate)")
                                .font(.caption.weight(.medium))
                                .foregroundColor(palette.brand)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(palette.soft))
                        }

                        ForEach(topWords, id: \.0) { word, count in
                            let active = vm.filterWord == word
                            Button {
                                vm.filterWord = active ? nil : word
                            } label: {
                                Text("\(word) · \(count)")
                                    .font(.caption.weight(active ? .semibold : .regular))
                                    .foregroundColor(active ? palette.onBrand : palette.text)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule().fill(active ? palette.brand : palette.card)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func moodEntryCard(_ entry: MoodEntry) -> some View {
        let style = MoodColorScale.style(for: entry.score)
        let entryMedia = vm.entryAttachments[entry.id] ?? []

        return VStack(alignment: .leading, spacing: 10) {
            if !entryMedia.isEmpty {
                JournalPhotoCollageView(
                    attachments: entryMedia,
                    thumbnails: vm.entryThumbnails,
                    localPresentShas: vm.entryLocalPresentShas,
                    surfaceColor: palette.soft,
                    muteColor: palette.mute,
                    allowDelete: false,
                    compact: true,
                    maxVisibleCount: 4,
                    onTapPhoto: { imgIdx in
                        let items = vm.lightboxItems(for: entry.id)
                        if !items.isEmpty {
                            let start = vm.lightboxIndex(for: entry.id, imageAttachmentIndex: imgIdx)
                            lightboxSelection = MoodLightboxSelection(items: items, startIndex: start)
                        }
                    }
                )
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 3) {
                    ZStack {
                        Circle()
                            .fill(style.accent.opacity(0.16))
                            .frame(width: 46, height: 46)
                        Text("\(entry.score)")
                            .font(.system(size: 16, weight: .bold, design: .serif))
                            .foregroundColor(style.accent)
                            .monospacedDigit()
                    }
                    Text(style.label)
                        .font(.system(size: 10))
                        .foregroundColor(palette.mute)
                        .lineLimit(1)
                }
                .frame(width: 54)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(DateFormatters.localDateTimeString(fromUtcIso: entry.occurredAt))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(palette.mute)
                            .monospacedDigit()
                        Spacer()
                        Button {
                            Task { await vm.beginEditing(entry, store: store) }
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 13))
                                .foregroundColor(palette.brand)
                                .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain)

                        Button {
                            confirmDeleteEntry = entry
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 13))
                                .foregroundColor(palette.danger.opacity(0.85))
                                .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain)
                    }

                    if !entry.moodWords.isEmpty {
                        ChipFlowLayout(spacing: 6) {
                            ForEach(entry.moodWords, id: \.self) { w in
                                Text(w)
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(palette.ink)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(palette.soft))
                            }
                        }
                    }

                    if !entry.factors.isEmpty {
                        Text(entry.factors.map { "#\($0)" }.joined(separator: "  "))
                            .font(.caption)
                            .foregroundColor(palette.mute)
                    }

                    if !entry.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(entry.content)
                            .font(.system(size: 14))
                            .foregroundColor(palette.text)
                            .lineSpacing(4)
                            .padding(.top, 2)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(palette.card)
                .shadow(color: palette.cardShadow, radius: 6, x: 0, y: 2)
        )
    }

    private var emptyStateCard: some View {
        VStack(spacing: 10) {
            Image(systemName: vm.hasActiveFilter ? "line.3.horizontal.decrease.circle" : "face.smiling")
                .font(.system(size: 32, weight: .light))
                .foregroundColor(palette.mute)
            Text(vm.hasActiveFilter ? "未找到符合条件的心情记录" : "还没有心情记录")
                .font(.subheadline.weight(.medium))
                .foregroundColor(palette.ink)
            Text(vm.hasActiveFilter ? "可以清除筛选条件查看全部记录" : "切换到「心境」滑动记录此刻感受")
                .font(.caption)
                .foregroundColor(palette.mute)
            if vm.hasActiveFilter {
                Button("清除筛选") {
                    vm.clearFilters()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(palette.card)
        )
    }
}
