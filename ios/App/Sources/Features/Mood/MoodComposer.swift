import LifePrismShared
import SwiftUI

struct MoodComposer: View {
    @ObservedObject var store: AppStore
    @ObservedObject var vm: MoodViewModel
    let close: () -> Void
    let save: () -> Void

    @State private var creatingWord = false
    @State private var creatingFactor = false
    @State private var newTag = ""
    @State private var factorsExpanded = false
    @State private var allLabels = false
    @State private var choosingTime = false
    @State private var pendingTime = Date()
    @State private var lightboxIndex: Int?
    @FocusState private var typing: Bool

    private let paper = Color(lpHex: "fbfaf6")
    private let ink = Color(lpHex: "2d302c")
    private let mute = Color(lpHex: "666b60")
    private let accent = Color(lpHex: "496659")
    private var busy: Bool { vm.isAttachingPhoto || vm.isSaving }
    private var compactHeight: PresentationDetent {
        if vm.writing { return .fraction(0.68) }
        if factorsExpanded { return .fraction(0.82) }
        return .height(390)
    }

    var body: some View {
        VStack(spacing: 0) {
            header.disabled(busy)
            if let error = vm.errorBanner {
                Text(error).font(.footnote).foregroundColor(.red).padding(.vertical, 4)
            }
            if vm.writing {
                noteBody
                JournalEditorToolbar(
                    busy: vm.isAttachingPhoto, typing: typing, dismissInput: { typing = false },
                    add: { await vm.attachDraftPhotos($0, store: store) }
                ) { timeButton }
                .disabled(vm.isSaving)
            } else {
                tagsBody.disabled(busy)
            }
        }
        .interactiveDismissDisabled(busy)
        .buttonStyle(.plain)
        .padding(.horizontal, 22)
        .padding(.top, 14)
        .foregroundColor(ink)
        .background(paper.ignoresSafeArea())
        .presentationDragIndicator(.visible)
        .presentationDetents([compactHeight, .large])
        .sheet(isPresented: $choosingTime) { timePicker }
        .fullScreenCover(isPresented: Binding(
            get: { lightboxIndex != nil },
            set: { if !$0 { lightboxIndex = nil } }
        )) {
            PhotoLightboxSheet(items: vm.draftGallery.lightboxItems, initialIndex: lightboxIndex ?? 0) {
                lightboxIndex = nil
            }
        }
        .alert("添加心情词", isPresented: $creatingWord) {
            TextField("输入心情词", text: $newTag)
            Button("取消", role: .cancel) {}
            Button("添加并选中") {
                let word = newTag
                Task { await vm.quickAddWord(name: word, store: store) }
            }
        }
        .alert("添加影响因素", isPresented: $creatingFactor) {
            TextField("输入影响因素", text: $newTag)
            Button("取消", role: .cancel) {}
            Button("添加并选中") {
                let factor = newTag
                Task { await vm.quickAddFactor(name: factor, store: store) }
            }
        }
    }

    private var header: some View {
        ZStack {
            HStack(spacing: 0) {
                if vm.writing {
                    Button {
                        typing = false
                        vm.writing = false
                    } label: {
                        Image(systemName: "chevron.left").font(.system(size: 19, weight: .medium))
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .padding(.leading, -12)
                    .accessibilityLabel("返回选词")
                } else {
                    scoreButton
                }
                Spacer()
                Button {
                    typing = false
                    save()
                } label: {
                    Group {
                        if vm.isSaving { ProgressView() }
                        else if vm.writing { Text(vm.editingEntry == nil ? "保存" : "更新") }
                        else { Text(vm.editingEntry == nil ? "直接保存" : "更新记录") }
                    }
                    .font(.system(size: vm.writing ? 15 : 14, weight: vm.writing ? .semibold : .regular))
                    .foregroundColor(accent)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
                }
            }
            if vm.writing { scoreButton }
        }
        .frame(height: 52)
    }

    private var scoreButton: some View {
        Button {
            typing = false
            close()
        } label: {
            HStack(spacing: 5) {
                if vm.writing {
                    Circle().fill(MoodColorScale.style(for: vm.clampedScoreInt).accent).frame(width: 7, height: 7)
                } else {
                    Image(systemName: "chevron.left").font(.system(size: 16))
                }
                Text("\(vm.clampedScoreInt) · \(MoodScene.descriptor(vm.clampedScoreInt).label)")
                if vm.writing { Image(systemName: "chevron.down").font(.system(size: 11)) }
            }
            .font(.system(size: 15, weight: .medium))
            .foregroundColor(Color(lpHex: "514f45"))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityHint("回到画布修改分数，保留当前内容")
    }

    private var tagsBody: some View {
        VStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("此刻的感受")
                        .font(.system(size: 23, weight: .semibold, design: .serif))
                        .padding(.top, 12).padding(.bottom, 20)
                    chips(words: true)
                    Button {
                        factorsExpanded.toggle()
                    } label: {
                        HStack(spacing: 10) {
                            Text("影响因素").fixedSize()
                            Spacer(minLength: 0)
                            if !factorsExpanded {
                                Text(vm.selectedFactors.joined(separator: " · ")).lineLimit(1)
                                    .font(.system(size: 13)).foregroundColor(accent)
                            }
                            Image(systemName: factorsExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 14))
                        }
                        .font(.system(size: 15))
                        .foregroundColor(mute)
                        .frame(height: 54)
                        .contentShape(Rectangle())
                    }
                    .padding(.top, 16)
                    .accessibilityValue(factorsExpanded ? "已展开" : "已收起")
                    if factorsExpanded {
                        chips(words: false).padding(.bottom, 8)
                    }
                }
            }
            Button { vm.writing = true } label: {
                HStack(spacing: 9) {
                    Text("下一步").tracking(1)
                    Image(systemName: "arrow.right")
                }
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(Color(lpHex: "2d3933"), in: RoundedRectangle(cornerRadius: 15))
            }
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private func chips(words: Bool) -> some View {
        let names = words ? vm.words.map(\.name) : vm.factors.map(\.name)
        let selection = words ? vm.selectedWords : vm.selectedFactors
        // Keep historical labels even when they have since been removed from the lexicon.
        let extras = selection.filter { value in !names.contains { utf8Equal($0, value) } }
        let items = names + extras
        let grid = words && items.allSatisfy { $0.count <= 3 }
        if grid {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 44), spacing: 9), count: 4), spacing: 11) {
                chipButtons(items, selection: selection, words: words, grid: true)
            }
        } else {
            ChipFlowLayout(spacing: 8) {
                chipButtons(items, selection: selection, words: words, grid: false)
            }
        }
    }

    @ViewBuilder
    private func chipButtons(_ items: [String], selection: [String], words: Bool, grid: Bool) -> some View {
        ForEach(items, id: \.self) { name in
            let chosen = selection.contains { utf8Equal($0, name) }
            Button {
                if words { vm.toggleWord(name) } else { vm.toggleFactor(name) }
            } label: {
                Text(name)
                    .font(.system(size: 15)).tracking(0.6).lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, grid ? 5 : 14)
                    .frame(minWidth: 44, maxWidth: grid ? .infinity : nil, minHeight: 44)
                    .foregroundColor(chosen ? .white : ink)
                    .background(chosen ? accent : Color(lpHex: "efeee8"), in: Capsule())
                    .overlay(Capsule().strokeBorder(ink.opacity(0.08)))
                    .contentShape(Capsule())
            }
            .accessibilityAddTraits(chosen ? .isSelected : [])
        }
        Button {
            newTag = ""
            if words { creatingWord = true } else { creatingFactor = true }
        } label: {
            Image(systemName: "plus").font(.system(size: 16)).foregroundColor(mute)
                .frame(minWidth: 44, maxWidth: grid ? .infinity : nil, minHeight: 44)
                .overlay(Capsule().strokeBorder(mute.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                .contentShape(Capsule())
        }
        .accessibilityLabel(words ? "添加心情词" : "添加影响因素")
    }

    private var noteBody: some View {
        let labels = vm.selectedWords + vm.selectedFactors
        let gallery = vm.draftGallery
        return GeometryReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    if !labels.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text((allLabels ? labels : Array(labels.prefix(3))).joined(separator: "  ·  "))
                            if labels.count > 3 {
                                Button(allLabels ? "收起" : "+\(labels.count - 3)") { allLabels.toggle() }
                                    .fixedSize()
                            }
                        }
                        .font(.system(size: 14)).foregroundColor(accent).lineSpacing(5)
                    }
                    if !gallery.items.isEmpty {
                        JournalPhotoCollageView(
                            attachments: gallery.items, thumbnails: gallery.previews, localPresentShas: gallery.present,
                            surfaceColor: ink.opacity(0.05), muteColor: mute, allowDelete: true, compact: true,
                            onTapPhoto: { lightboxIndex = gallery.lightboxIndex($0) },
                            onDelete: { item in Task { await vm.deleteDraftMedia(item, store: store) } }
                        )
                        .disabled(busy)
                    }
                    ZStack(alignment: .topLeading) {
                        if vm.note.isEmpty {
                            Text("写下此刻的感受…")
                                .foregroundColor(mute.opacity(0.68))
                                .padding(.top, 8).allowsHitTesting(false)
                        }
                        TextEditor(text: $vm.note)
                            .focused($typing)
                            .scrollContentBackground(.hidden)
                            .padding(.horizontal, -5)
                            .accessibilityLabel("心情备注")
                            .disabled(vm.isSaving)
                    }
                    .font(.system(size: 18, design: .serif))
                    .lineSpacing(6)
                    .frame(minHeight: gallery.items.isEmpty ? max(154, proxy.size.height - 76) : 164)
                }
                .padding(.top, 14)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var timeButton: some View {
        let day = DateFormatters.localDateString(from: vm.occurredAtDate)
        let title = day == todayLocalDateString() ? "今天" : DateFormatters.chineseShortDate(day).replacingOccurrences(of: " ", with: "")
        let parts = Calendar.current.dateComponents([.hour, .minute], from: vm.occurredAtDate)
        let time = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        return Button {
            typing = false
            pendingTime = vm.occurredAtDate
            choosingTime = true
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "clock")
                Text("\(title) \(time)").monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityHint("修改发生时间")
    }

    private var timePicker: some View {
        let endOfToday = Calendar.current.dateInterval(of: .day, for: Date())?.end.addingTimeInterval(-1) ?? Date()
        return NavigationStack {
            DatePicker("发生时间", selection: $pendingTime, in: ...endOfToday, displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.wheel).labelsHidden()
                .environment(\.locale, Locale(identifier: "zh_CN"))
                .navigationTitle("发生时间")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { choosingTime = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") {
                            if pendingTime != vm.occurredAtDate {
                                vm.occurredAtDate = pendingTime
                                vm.occurredAtTouched = true
                            }
                            choosingTime = false
                        }
                    }
                }
        }
        .presentationDetents([.height(310), .large])
    }
}
