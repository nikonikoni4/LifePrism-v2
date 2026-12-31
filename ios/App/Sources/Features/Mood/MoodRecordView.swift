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
    let initialEntryID: String?
    @State private var positioned = false
    let back: () -> Void
    let add: () -> Void
    let edit: (MoodEntry) -> Void
    let manage: () -> Void

    @State private var confirmDeleteEntry: MoodEntry?
    @State private var lightboxSelection: MoodLightboxSelection?
    @State private var calendarOpen = false
    @State private var date = Date()

    private let ink = Color(lpHex: "263331")
    private let mute = Color(lpHex: "61716f")
    private let accent = Color(lpHex: "4e6a68")
    private let paper = Color(lpHex: "f8f8f6")

    var body: some View {
        let entries = vm.filteredEntries
        return VStack(spacing: 0) {
            header
            if let error = vm.errorBanner {
                Text(error).font(.footnote).foregroundColor(.red).padding(.horizontal)
            }
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        filters.padding(.bottom, 22)
                        if entries.count > 1 {
                            trend(Array(entries.prefix(12).reversed()))
                        }
                        HStack {
                            Text("\(entries.count) 条记录")
                            Spacer()
                            if vm.hasActiveFilter {
                                Button("查看全部") { vm.clearFilters() }
                                    .frame(minHeight: 44)
                            }
                        }
                        .font(.footnote)
                        .foregroundColor(mute)
                        .frame(minHeight: 46)
                        Divider()
                        if entries.isEmpty {
                            VStack(spacing: 18) {
                                if vm.isLoading { ProgressView() }
                                else {
                                    Text(vm.hasActiveFilter ? "没有符合条件的心情记录" : "还没有心情记录")
                                        .foregroundColor(mute)
                                    Button("记一笔心情", action: add)
                                        .padding(.horizontal, 22).frame(height: 44)
                                        .foregroundColor(paper).background(ink, in: Capsule())
                                }
                            }
                            .padding(.vertical, 70)
                        } else {
                            LazyVStack(spacing: 0) {
                                ForEach(entries) { entry in
                                    entryRow(entry)
                                        .background(entry.id == initialEntryID ? accent.opacity(0.07) : .clear,
                                                    in: RoundedRectangle(cornerRadius: 12))
                                        .id(entry.id)
                                    Divider()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 32)
                }
                .scrollDismissesKeyboard(.interactively)
                .task(id: entries.count) {
                    guard !positioned, let initialEntryID, entries.contains(where: { $0.id == initialEntryID }) else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(initialEntryID, anchor: .top)
                    positioned = true
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundColor(ink)
        .background(
            LinearGradient(colors: [Color(lpHex: "eff5f2"), paper, Color(lpHex: "f4f2f5")],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
                .ignoresSafeArea()
        )
        .sheet(isPresented: $calendarOpen) {
            VStack {
                DatePicker("筛选日期", selection: $date, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .environment(\.locale, Locale(identifier: "zh_CN"))
                HStack {
                    Button("全部日期") { vm.filterDate = ""; calendarOpen = false }
                    Spacer()
                    Button("确定") {
                        vm.filterDate = DateFormatters.localDateString(from: date)
                        calendarOpen = false
                    }
                }
                .padding()
            }
            .tint(accent)
            .padding()
            .presentationDetents([.height(465), .large])
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $lightboxSelection) { selection in
            PhotoLightboxSheet(items: selection.items, initialIndex: selection.startIndex,
                               onClose: { lightboxSelection = nil })
        }
        .alert("确认删除这条心情记录？", isPresented: Binding(
            get: { confirmDeleteEntry != nil },
            set: { if !$0 { confirmDeleteEntry = nil } }
        ), presenting: confirmDeleteEntry) { entry in
            Button("删除", role: .destructive) { Task { await vm.deleteEntry(entry, store: store) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("这条记录及配图将一起删除，下次局域网同步时同步到 Windows。")
        }
    }

    private var header: some View {
        ZStack {
            Text("心情记录").font(.headline)
            HStack(spacing: 0) {
                Button(action: back) {
                    Image(systemName: "chevron.left").font(.system(size: 20, weight: .medium))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("返回")
                Spacer()
                Button(action: manage) {
                    Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("管理词库")
                Button(action: add) {
                    Image(systemName: "plus").font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("再记一笔")
            }
            .foregroundColor(accent)
        }
        .frame(height: 52)
        .padding(.horizontal, 8)
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                    TextField("搜索心情、因素或备注", text: $vm.filterKeyword)
                        .submitLabel(.search)
                    if !vm.filterKeyword.isEmpty {
                        Button { vm.filterKeyword = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 42)
                .background(accent.opacity(0.075), in: RoundedRectangle(cornerRadius: 11))
                Button {
                    date = min(DateFormatters.dateFromLocalString(vm.filterDate) ?? Date(), Date())
                    calendarOpen = true
                } label: {
                    let day = DateFormatters.chineseHeroDate(vm.filterDate)
                    Label(vm.filterDate.isEmpty ? "日期" : "\(day.month)月\(day.day)日", systemImage: "calendar")
                        .fixedSize().frame(minHeight: 44)
                }
            }
            if let tag = vm.filterWord ?? vm.filterFactor {
                Button {
                    vm.filterWord = nil
                    vm.filterFactor = nil
                } label: {
                    Label(tag, systemImage: "xmark.circle").font(.footnote)
                }
            }
        }
        .font(.system(size: 14))
        .foregroundColor(mute)
        .padding(.top, 8)
    }

    private func trend(_ entries: [MoodEntry]) -> some View {
        let sum = entries.reduce(0) { $0 + Int($1.score) }
        let average = Int((Double(sum) / Double(entries.count)).rounded())
        return VStack(spacing: 8) {
            HStack {
                Text("心情轨迹 · 最近 \(entries.count) 次")
                Spacer()
                Text("均分 \(average)")
            }
            .font(.footnote)
            .foregroundColor(mute)
            Canvas { context, size in
                let points = entries.enumerated().map { index, entry in
                    CGPoint(x: 7 + (size.width - 14) * CGFloat(index) / CGFloat(entries.count - 1),
                            y: 7 + (size.height - 14) * CGFloat(100 - entry.score) / 100)
                }
                var line = Path()
                line.addLines(points)
                var fill = line
                fill.addLine(to: CGPoint(x: size.width - 7, y: size.height))
                fill.addLine(to: CGPoint(x: 7, y: size.height))
                fill.closeSubpath()
                context.fill(fill, with: .linearGradient(
                    Gradient(colors: [accent.opacity(0.22), .clear]), startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: size.height)
                ))
                context.stroke(line, with: .color(accent.opacity(0.7)), lineWidth: 1.5)
                for (point, entry) in zip(points, entries) {
                    let dot = Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8))
                    context.fill(dot, with: .color(MoodColorScale.style(for: entry.score).accent))
                    context.stroke(dot, with: .color(paper), lineWidth: 1.5)
                }
            }
            .frame(height: 86)
            .accessibilityLabel(entries.map { String($0.score) }.joined(separator: "，"))
        }
    }

    private func entryRow(_ entry: MoodEntry) -> some View {
        let style = MoodColorScale.style(for: entry.score)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(style.accent).frame(width: 7, height: 7)
                Text(DateFormatters.localDateTimeString(fromUtcIso: entry.occurredAt)).font(.footnote)
                Spacer()
                Menu {
                    Button { edit(entry) } label: { Label("编辑心情", systemImage: "pencil") }
                    Button(role: .destructive) { confirmDeleteEntry = entry } label: {
                        Label("删除记录", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("记录操作")
            }
            .foregroundColor(mute)
            HStack(alignment: .center, spacing: 12) {
                Text("\(entry.score)").font(.system(size: 32, design: .serif))
                if entry.moodWords.isEmpty {
                    Text(MoodScene.descriptor(entry.score).label)
                } else {
                    ChipFlowLayout(spacing: 8) {
                        ForEach(entry.moodWords, id: \.self) { word in
                            Button(word) { vm.filterWord = word; vm.filterFactor = nil }
                        }
                    }
                }
            }
            .font(.system(size: 18, weight: .medium, design: .serif))
            if !entry.content.isEmpty {
                Text(entry.content).font(.system(size: 16, design: .serif)).lineSpacing(5)
            }
            MoodRecordPhotos(store: store, entryId: entry.id, accent: accent, mute: mute) {
                lightboxSelection = $0
            }
            if !entry.factors.isEmpty {
                ChipFlowLayout(spacing: 9) {
                    ForEach(entry.factors, id: \.self) { factor in
                        Button("# \(factor)") { vm.filterFactor = factor; vm.filterWord = nil }
                            .font(.footnote)
                            .foregroundColor(accent)
                    }
                }
            }
        }
        .padding(.bottom, 18)
    }
}

/// The lazy timeline loads media for rows on screen, never as part of editing a draft.
private struct MoodRecordPhotos: View {
    @ObservedObject var store: AppStore
    let entryId: String
    let accent: Color
    let mute: Color
    let show: (MoodLightboxSelection) -> Void
    @State private var gallery = MediaGallery<UIImage>()
    @State private var activeRefresh: JournalMediaRefresh?

    var body: some View {
        JournalPhotoCollageView(
            attachments: gallery.items, thumbnails: gallery.previews, localPresentShas: gallery.present,
            surfaceColor: accent.opacity(0.06), muteColor: mute, allowDelete: false,
            compact: true, maxVisibleCount: 4,
            onTapPhoto: { index in
                guard let start = gallery.lightboxIndex(index) else { return }
                show(MoodLightboxSelection(items: gallery.lightboxItems, startIndex: start))
            }
        )
        .task(id: "\(entryId)-\(store.dataVersion)-\(store.blobRefreshToken)") {
            let refresh = JournalMediaRefresh()
            activeRefresh = refresh
            defer { if activeRefresh === refresh { activeRefresh = nil } }
            do {
                let result = try await MoodViewModel.loadGallery(ownerId: entryId, cached: gallery.previews, store: store)
                guard !Task.isCancelled, activeRefresh === refresh else { return }
                gallery = refresh.merging(result)
            } catch is CancellationError {
                return
            } catch {
                store.logs.append("Load timeline photos: \(error.localizedDescription)")
            }
        }
        .onReceive(store.journalMediaChanges) { change in
            guard change.item.ownerType == "mood_entry", change.item.ownerId == entryId else { return }
            activeRefresh?.changes.append(change)
            change.apply(to: &gallery)
        }
    }
}
