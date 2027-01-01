import LifePrismShared
import MoodContext
import SwiftUI

struct MoodView: View {
    @ObservedObject var store: AppStore
    @StateObject private var vm: MoodViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private let initialMode: MoodScreenMode
    private let initialDay: String?
    private let initialEntryID: String?
    @State private var sourceTab: AppTab?
    @State private var fromTimeline = false
    @State private var showingLexiconSheet = false
    @State private var showingComposer = false
    @State private var confirmLeave = false
    @State private var leavingForRecords = false
    @State private var scene = MoodScene.curtain
    @GestureState private var dragging = false
    @State private var lastTouch = Date.distantPast
    @State private var interacted = false
    @State private var sealedAt = Date.distantPast
    @StateObject private var sound = MoodSound()
    @AppStorage("lifeprism.mood.soundEnabled") private var soundEnabled = true

    init(store: AppStore, initialMode: MoodScreenMode, initialDay: String?, initialEntryID: String? = nil) {
        self.store = store
        self.initialMode = initialMode
        self.initialDay = initialDay
        self.initialEntryID = initialEntryID
        self._vm = StateObject(wrappedValue: MoodViewModel(initialMode: initialMode, initialDay: initialDay))
    }

    private var wash: MoodWash { MoodWash(scene, score: vm.score) }
    private var busy: Bool { vm.isSaving || vm.isAttachingPhoto }
    private var timelineExitsModule: Bool { initialDay != nil || initialMode == .record }
    private var backSwipe: BackSwipePolicy {
        guard !busy, !showingComposer, !showingLexiconSheet, !confirmLeave else { return .blocked }
        if vm.mode == .record {
            return timelineExitsModule ? .pop : .handle(leaveTimeline)
        }
        if vm.hasDraft || fromTimeline { return .handle(backFromPresent) }
        return .pop
    }
    private var paused: Bool {
        scenePhase != .active || sourceTab != store.selectedTab || showingComposer || showingLexiconSheet || confirmLeave
    }

    var body: some View {
        Group {
            if vm.mode == .record {
                MoodRecordView(store: store, vm: vm, initialEntryID: initialEntryID, back: leaveTimeline, add: newFromTimeline,
                               edit: editEntry, manage: { showingLexiconSheet = true })
            } else {
                present
            }
        }
        .customBackNavigation(backSwipe)
        .environment(\.colorScheme, .light)
        .preference(key: PageColorScheme.self, value: .light)
        .onAppear { if sourceTab == nil { sourceTab = store.selectedTab } }
        .onDisappear { sound.stop() }
        .onChange(of: store.selectedTab) { _ in sound.stop() }
        .onChange(of: scenePhase) { if $0 != .active { sound.stop() } }
        .task(id: "\(store.dataVersion)-\(store.blobRefreshToken)") {
            await vm.load(store: store)
        }
        .sheet(isPresented: $showingComposer) {
            MoodComposer(store: store, vm: vm, close: { showingComposer = false }, save: { save() })
                .preferredColorScheme(.light)
        }
        .alert("保存当前心情？", isPresented: $confirmLeave) {
            Button("保存") { save(thenLeave: true) }
            Button("放弃修改", role: .destructive) {
                vm.cancelEditing(store: store)
                leavePresent(records: leavingForRecords)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(vm.editingEntry == nil ? "放弃后会清理这次新记录的草稿图片。" : "已有记录的图片增删已单独保存。")
        }
        .sheet(isPresented: $showingLexiconSheet) {
            MoodLexiconSheet(
                words: vm.words,
                factors: vm.factors,
                palette: .forPhase(.day),
                onCreateWord: { name, color, score in
                    Task { await vm.createWord(name: name, colorHex: color, suggestedScore: score, store: store) }
                },
                onUpdateWord: { id, name, color, score in
                    Task { await vm.updateWord(id: id, name: name, colorHex: color, suggestedScore: score, store: store) }
                },
                onDeleteWord: { id in
                    Task { await vm.deleteWord(id: id, store: store) }
                },
                onCreateFactor: { name in
                    Task { await vm.createFactor(name: name, store: store) }
                },
                onUpdateFactor: { id, name in
                    Task { await vm.updateFactor(id: id, name: name, store: store) }
                },
                onDeleteFactor: { id in
                    Task { await vm.deleteFactor(id: id, store: store) }
                },
                onClose: {
                    showingLexiconSheet = false
                }
            )
            .preferredColorScheme(.light)
        }
    }

    private var present: some View {
        ZStack {
            MoodSensoryCanvas(
                scene: scene, wash: wash, score: vm.score, showCue: !interacted,
                paused: paused, sealedAt: sealedAt,
                dragging: dragging, lastTouch: lastTouch
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            VStack(spacing: 0) {
                header
                if let error = vm.errorBanner {
                    Text(error).font(.footnote).foregroundColor(.red).padding(.horizontal)
                }
                if vm.occurredAtTouched {
                    let day = DateFormatters.localDateString(from: vm.occurredAtDate)
                    if day != todayLocalDateString() {
                        Text("\(DateFormatters.chineseShortDate(day)) · 补记")
                            .font(.footnote).foregroundColor(.secondary).padding(.top, 14)
                    }
                }
                ZStack(alignment: .bottom) {
                    scoreControl
                    readout
                }
                actions
            }
            .foregroundColor(Color(lpHex: "292925"))
            .buttonStyle(.plain)
            .disabled(busy)
        }
        .background(wash.top.ignoresSafeArea())
        .accessibilityIdentifier("mood.present")
        .preference(key: TopToastPlacement.self, value: true)
    }

    // Draw edge to edge, but never start a score gesture in either toolbar.
    private var scoreControl: some View {
        GeometryReader { proxy in
            let bounds = proxy.frame(in: .local)
            let edgeGuard: CGFloat = bounds.width > 120 ? 24 : 0
            Color.clear
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($dragging) { _, active, _ in active = true }
                    .onChanged { value in
                        let x = value.location.x + edgeGuard
                        let fraction = (Double(x / max(1, bounds.width)) - 0.1) / 0.8
                        adjustScore((100 * min(1, max(0, fraction))).rounded())
                        if value.time.timeIntervalSince(lastTouch) > 0.32 { lastTouch = value.time }
                    }
                    .onEnded { value in lastTouch = value.time })
                // Exclude the edge from hit testing before the zero-distance drag starts.
                .padding(.leading, edgeGuard)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("心情分数，\(scene.rawValue)")
        .accessibilityValue("\(vm.clampedScoreInt) 分，\(MoodScene.descriptor(vm.clampedScoreInt).label)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjustScore(min(100, vm.score + 1))
            case .decrement: adjustScore(max(0, vm.score - 1))
            @unknown default: break
            }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Button(action: backFromPresent) {
                Image(systemName: "chevron.left").font(.system(size: 20, weight: .medium))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("返回")
            ForEach(MoodScene.allCases, id: \.self) { option in
                let selected = scene == option
                Button {
                    scene = option
                    interacted = false
                } label: {
                    Text(option.rawValue)
                        .font(.system(size: 15, weight: selected ? .semibold : .regular))
                        .tracking(2)
                        .opacity(selected ? 1 : 0.68)
                        .frame(width: 55, height: 44)
                        .overlay(alignment: .bottom) {
                            if selected { Rectangle().frame(width: 19, height: 1) }
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
            Button { requestLeave(records: true) } label: {
                Label("记录", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 14))
                    .frame(minWidth: 68, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("心情记录")
            Button { showingLexiconSheet = true } label: {
                Image(systemName: "slider.horizontal.3")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("管理词库")
        }
        .padding(.horizontal, 6)
        .frame(height: 56)
        .opacity(dragging ? 0.35 : 1)
    }

    private var readout: some View {
        let descriptor = MoodScene.descriptor(vm.clampedScoreInt)
        return VStack(spacing: 12) {
            HStack(spacing: 18) {
                Text("\(vm.clampedScoreInt)")
                    .font(.system(size: 61, weight: .regular, design: .serif))
                    .monospacedDigit()
                Rectangle().fill(.black.opacity(0.19)).frame(width: 1, height: 28)
                Text(vm.selectedWords.first ?? descriptor.label).lineLimit(1).minimumScaleFactor(0.7).tracking(4).font(.system(size: 25, weight: .medium, design: .serif))
            }
            Text(interacted ? descriptor.whisper : scene.hint)
                .font(.system(size: 13)).tracking(0.6)
                .multilineTextAlignment(.center)
                .foregroundColor(Color(lpHex: "544e46"))
                .padding(.horizontal)
        }
        .padding(.bottom, 24)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var actions: some View {
        HStack(spacing: 0) {
            Button {
                soundEnabled.toggle()
                if soundEnabled { sound.glide(score: vm.score) } else { sound.stop() }
            } label: {
                Image(systemName: soundEnabled ? "speaker.wave.2" : "speaker.slash")
                    .font(.system(size: 18))
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(soundEnabled ? "关闭环境声" : "开启环境声")

            Button {
                if !vm.occurredAtTouched && !vm.hasDraft && !vm.writing { vm.occurredAtDate = Date() }
                showingComposer = true
            } label: {
                Text(vm.hasDraft || vm.writing ? "继续记录" : "记录此刻")
                    .font(.system(size: 15, weight: .medium)).tracking(2)
                    .foregroundColor(.white)
                    .frame(width: 132, height: 46)
                    .background(Color(lpHex: "2a2926"), in: RoundedRectangle(cornerRadius: 10))
            }
            Button { save() } label: {
                Group {
                    if vm.isSaving { ProgressView() }
                    else { Text(vm.editingEntry == nil ? "直接保存" : "更新记录").font(.system(size: 13.5)) }
                }
                .frame(maxWidth: .infinity, minHeight: 46)
                .contentShape(Rectangle())
            }
        }
        .padding(.bottom, 32)
        .opacity(dragging ? 0.25 : 1)
        .animation(.easeOut(duration: 0.16), value: dragging)
    }

    private func adjustScore(_ next: Double) {
        guard !busy else { return }
        if soundEnabled && (vm.score != next || !interacted) { sound.glide(score: next) }
        interacted = true
        vm.score = next
    }

    private func newFromTimeline() {
        fromTimeline = true
        interacted = false
        vm.prepareNewEntry(day: vm.filterDate)
    }

    private func editEntry(_ entry: MoodEntry) {
        fromTimeline = true
        interacted = true
        Task {
            await vm.beginEditing(entry, store: store)
            showingComposer = true
        }
    }

    private func leaveTimeline() {
        if timelineExitsModule {
            dismiss()
        } else {
            fromTimeline = false
            vm.prepareNewEntry(day: nil)
        }
    }

    private func backFromPresent() {
        requestLeave(records: fromTimeline)
    }

    private func requestLeave(records: Bool) {
        if vm.hasDraft {
            leavingForRecords = records
            confirmLeave = true
        } else {
            leavePresent(records: records)
        }
    }

    private func leavePresent(records: Bool) {
        if records { vm.mode = .record }
        else { dismiss() }
    }

    private func save(thenLeave: Bool = false) {
        guard !busy else { return }
        let score = vm.score
        let day = DateFormatters.localDateString(from: vm.occurredAtDate)
        if vm.occurredAtTouched && day > todayLocalDateString() {
            vm.errorBanner = "请选择今天或更早的日期。"
            return
        }
        let returnToRecords = fromTimeline || initialDay != nil
        Task {
            guard await vm.saveEntry(store: store) else { return }
            showingComposer = false
            sealedAt = Date()
            if soundEnabled && sourceTab == store.selectedTab { sound.seal(score: score) }
            if !vm.filterDate.isEmpty || initialDay != nil { vm.filterDate = day }
            if thenLeave { leavePresent(records: leavingForRecords) }
            else if returnToRecords { vm.mode = .record }
        }
    }
}

// MARK: - iOS 16 Native Flow Layout for Wrap Chips

struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 8

    private func chipSize(_ subview: LayoutSubview, limit: CGFloat) -> CGSize {
        let size = subview.sizeThatFits(.unspecified)
        guard size.width > limit, limit > 0 else { return size }
        return subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = chipSize(subview, limit: maxWidth)
            if currentX + size.width > maxWidth && currentX > 0 {
                currentY += rowHeight + spacing
                currentX = 0
                rowHeight = 0
            }
            maxRowWidth = max(maxRowWidth, currentX + size.width)
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxRowWidth, height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = chipSize(subview, limit: bounds.width)
            if currentX + size.width > bounds.maxX && currentX > bounds.minX {
                currentY += rowHeight + spacing
                currentX = bounds.minX
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
