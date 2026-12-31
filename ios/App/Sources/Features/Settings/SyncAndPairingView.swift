import DiaryContext
import LifePrismAdapters
import LifePrismBootstrap
import LifePrismShared
import SwiftUI
import SyncContext
import UIKit

struct SyncAndPairingView: View {
    @ObservedObject var store: AppStore
    @State private var browsing: SyncChannel?
    @State private var editingName = false
    @State private var scanning = false
    @State private var pairingDraft = PairingDraft()
    @State private var manualURL = ""
    @State private var showCloud = false
    @State private var offer: S3ConfigOffer?
    @State private var operation: String?
    @State private var notice: String?

    private var palette: LifePrismPalette { store.palette }
    private var channel: SyncChannel { browsing ?? store.activeSyncChannel }
    private var cloud: Bool { channel == .cloud }
    private var paired: Bool { store.pairedCredential != nil }
    private var busy: Bool { store.syncBusy || operation != nil }
    private var status: SyncPresentation { SyncPresentation(channel: channel, store: store) }

    var body: some View {
        List {
            issues
            Section {
                VStack(alignment: .leading, spacing: 15) {
                    Picker("同步方式", selection: channelBinding) {
                        ForEach(SyncChannel.allCases, id: \.self) { method in
                            Text(method.title).tag(method)
                        }
                    }
                    .pickerStyle(.segmented).disabled(busy)
                    .accessibilityIdentifier("sync.method")

                    if status.phase == .disconnected { setup } else { summary }
                    if let notice { SyncWarning(text: notice, palette: palette) }
                    mainAction
                    if !cloud && store.isSyncingLAN {
                        Button("取消同步") { store.cancelActiveSync() }
                            .frame(maxWidth: .infinity, minHeight: 44).buttonStyle(.borderless)
                    }
                }
                .listRowInsets(EdgeInsets(top: 16, leading: 17, bottom: 16, trailing: 17))
                .listRowSeparator(.hidden, edges: .bottom)
                options
            }.listRowBackground(palette.card)
            connections
        }
        .settingsPage(palette, compactTop: true)
        .navigationTitle("设备与同步")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .navigationDestination(isPresented: $showCloud) {
            ObjectStorageSection(store: store, initialOffer: offer)
        }
        .sheet(isPresented: $editingName) { EditDeviceName(store: store) }
        .sheet(isPresented: $scanning) {
            PairingScanner(store: store, draft: $pairingDraft, scanning: $scanning)
        }
        .task {
            await store.refreshStorageStatus()
            await store.refreshNodeCounters()
            await store.probeHostSilentlyIfPaired()
        }
        .onChange(of: store.storageReady) { ready in
            if ready && browsing == .cloud { select(.cloud) }
        }
        .onChange(of: store.pairedCredential?.peerId) { _ in
            manualURL = ""
            if paired && browsing == .lan { select(.lan) }
        }
        .onChange(of: store.storageRevision) { _ in
            notice = nil
            if store.storageReady && store.activeSyncChannel == .cloud { browsing = nil }
        }
    }

    private var channelBinding: Binding<SyncChannel> {
        Binding(get: { channel }, set: { select($0) })
    }

    private func select(_ method: SyncChannel) {
        notice = nil
        if method == .cloud ? store.storageReady : paired {
            store.selectSyncChannel(method)
            browsing = nil
        } else {
            // Setup is local to this page. It must not replace the method used on Home.
            browsing = method
        }
    }

    @ViewBuilder private var issues: some View {
        if store.unresolvedConflictCount > 0 {
            Section {
                NavigationLink {
                    SyncConflictList(store: store)
                } label: {
                    Label("\(store.unresolvedConflictCount) 条日记冲突", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(palette.danger).font(.body.weight(.semibold))
                }.accessibilityIdentifier("sync.conflicts")
            }.listRowBackground(palette.card)
        }
        if let warning = store.keychainWarning {
            Section {
                NavigationLink {
                    PairedComputerView(store: store, manualURL: $manualURL, draft: $pairingDraft)
                } label: { SyncWarning(text: warning, palette: palette) }
            }.listRowBackground(palette.card)
        }
        if let error = store.lastErrorBanner {
            Section {
                HStack {
                    SyncWarning(text: error, palette: palette)
                    Spacer()
                    Button { store.lastErrorBanner = nil } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }.buttonStyle(.borderless).accessibilityLabel("关闭")
                }
            }.listRowBackground(palette.card)
        }
        if store.storageStatus?.canRetryGrant == true && !store.storageStatusUnavailable && (store.storageReady || !cloud) {
            Section {
                NavigationLink {
                    ObjectStorageSection(store: store)
                } label: { SyncWarning(text: "云端授权尚未完成，点此重试连接。", palette: palette) }
            }.listRowBackground(palette.card)
        } else if !cloud && store.storageStatusUnavailable {
            Section {
                Button { select(.cloud) } label: {
                    SyncWarning(text: "无法读取云端连接，点此查看。", palette: palette)
                }
            }.listRowBackground(palette.card)
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(cloud ? "连接云端" : "尚未配对电脑").font(.headline)
            Text(cloud && paired ? "在电脑上点击「授权云端同步」，然后在这里接收邀请。"
                 : "打开电脑端「设备与同步」，点击「添加手机」并扫描二维码。")
                .font(.subheadline).foregroundStyle(palette.mute).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summary: some View {
        let current = status
        return VStack(alignment: .leading, spacing: 8) {
            if current.phase == .working {
                SyncSuccessTime(status: current, palette: palette)
            } else if let reason = current.explanation {
                SyncPhaseLabel(status: current, palette: palette)
                Text(reason).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                SyncSuccessTime(status: current, palette: palette)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        SyncPhaseLabel(status: current, palette: palette).fixedSize()
                        Spacer(minLength: 0)
                        SyncSuccessTime(status: current, palette: palette).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 7) {
                        SyncPhaseLabel(status: current, palette: palette)
                        SyncSuccessTime(status: current, palette: palette)
                    }
                }
            }
            if cloud, let warning = store.storageStatus?.storageWarning {
                Text(warning).font(.footnote).foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var mainAction: some View {
        let current = status
        let running = current.phase == .working || operation != nil || store.receivingStorage || store.isPairing
        let title = operation ?? (store.receivingStorage ? "正在处理授权…" :
            store.isPairing ? "正在配对…" : current.actionTitle)
        return Button { start(current) } label: {
            HStack(spacing: 8) {
                if running { ProgressView().tint(palette.onBrand) }
                Text(title).font(.headline).multilineTextAlignment(.center)
            }
            .padding(.vertical, 11).padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 48)
            .foregroundStyle(palette.onBrand)
            .background(palette.brand.opacity(busy ? 0.74 : 1), in: RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain).disabled(busy).accessibilityIdentifier("sync.action")
    }

    private func start(_ current: SyncPresentation) {
        notice = nil
        switch current.action {
        case .sync:
            Task { await store.runSync(current.channel, overrideBaseURL: manualURL) }
        case .scan:
            store.lastErrorBanner = nil
            scanning = true
        case .cloudSettings:
            offer = nil
            showCloud = true
        case .retryConnection:
            perform("正在连接…") { service in
                try await service.retryGrant()
                await store.notifyLocalMutation(blobsChanged: true)
            }
        case .receive:
            perform("正在查找邀请…") { service in
                guard let incoming = try await service.preview() else {
                    notice = "还没有邀请，请在已配对电脑上点击「授权云端同步」。"
                    return
                }
                if incoming.fullAccess { store.presentInvitation(incoming) }
                else {
                    offer = incoming
                    showCloud = true
                }
            }
        case .reload:
            Task { await store.refreshStorageStatus() }
        }
    }

    private func perform(_ title: String, work: @escaping @MainActor (MobileObjectStorage) async throws -> Void) {
        guard let service = store.objectStorage, !busy else { return }
        operation = title
        notice = nil
        Task { @MainActor in
            do { try await work(service) }
            catch { notice = storageFailureMessage(error) }
            await store.refreshStorageStatus()
            operation = nil
        }
    }

    @ViewBuilder private var options: some View {
        if cloud {
            if let state = store.storageStatus, state.ready {
                if state.writable && state.freeze == "none" && state.restore == "idle" && state.haltReason == nil {
                    Toggle("自动同步", isOn: Binding(get: { state.automatic }, set: { enabled in
                        perform("正在保存…") { try await $0.setAutomatic(enabled) }
                    }))
                    .tint(palette.success).disabled(busy || state.paused || store.storageStatusUnavailable)
                    .frame(minHeight: 32).settingsInsets().accessibilityIdentifier("sync.auto")
                }
            } else if !store.storageStatusUnavailable {
                NavigationLink("手动配置云端") { ObjectStorageSection(store: store, manual: true) }
                    .disabled(busy).settingsInsets()
            }
        } else if paired {
            LANConnectionTest(store: store, manualURL: manualURL).settingsInsets()
        } else {
            NavigationLink("手动配对") { ManualPairingView(store: store, draft: $pairingDraft) }
                .disabled(busy).settingsInsets()
        }
        if cloud ? store.storageReady : paired {
            NavigationLink {
                SyncFrequencyView(palette: palette)
            } label: { Text("同步频率").frame(minHeight: 32) }
            .accessibilityIdentifier("sync.frequency").settingsInsets()
        }
    }

    private var connections: some View {
        Section {
            Button { editingName = true } label: {
                HStack(spacing: 12) {
                    icon("iphone")
                    SettingsValue(title: "本机名称", value: store.localDeviceName, color: palette.mute)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }.contentShape(Rectangle()).frame(minHeight: 33)
            }.buttonStyle(.plain)
                .accessibilityLabel("本机名称").accessibilityValue(store.localDeviceName)
                .accessibilityIdentifier("sync.rename").settingsInsets()
            if paired || cloud {
                NavigationLink {
                    PairedComputerView(store: store, manualURL: $manualURL, draft: $pairingDraft)
                } label: {
                    HStack(spacing: 12) {
                        icon("desktopcomputer")
                        SettingsValue(title: "配对电脑", value: paired ? store.pairedHostDisplayName : "未配对",
                                      color: palette.mute)
                    }.frame(minHeight: 33)
                }.accessibilityIdentifier("sync.pc").settingsInsets()
            }
            if store.storageReady {
                NavigationLink {
                    ObjectStorageSection(store: store)
                } label: {
                    HStack(spacing: 12) {
                        icon("cloud")
                        SettingsValue(title: "云端连接", value: store.storageStatus?.bucket ?? "", color: palette.mute)
                    }.frame(minHeight: 33)
                }.accessibilityIdentifier("sync.cloud").settingsInsets()
            }
        } header: {
            Text("设备与连接").font(.subheadline.weight(.medium)).foregroundStyle(palette.mute)
        }.disabled(busy).listRowBackground(palette.card)
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.body.weight(.medium))
            .foregroundStyle(palette.brand).frame(width: 24).accessibilityHidden(true)
    }
}

struct SyncWarning: View {
    let text: String
    let palette: LifePrismPalette

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.callout).foregroundStyle(palette.danger)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SyncConflictList: View {
    @ObservedObject var store: AppStore
    @State private var presentedConflict: DiaryConflictReview?

    var body: some View {
        List {
            if store.syncConflictReviews.isEmpty {
                Label("暂无待处理冲突", systemImage: "checkmark.circle").foregroundStyle(store.palette.success)
            }
            ForEach(store.syncConflictReviews) { review in
                Button { presentedConflict = review } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(review.conflict.diaryDate) 日记").font(.body.weight(.medium))
                            Text(subtitle(review)).font(.subheadline).foregroundStyle(store.palette.mute)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).listRowBackground(store.palette.card)
            }
        }.settingsPage(store.palette)
        .navigationTitle("日记冲突").navigationBarTitleDisplayMode(.inline)
        .sheet(item: $presentedConflict) { review in
            SyncConflictResolutionSheet(review: review, store: store, palette: store.palette,
                                        onClose: { presentedConflict = nil })
        }
    }

    private func subtitle(_ review: DiaryConflictReview) -> String {
        switch review.currentSnapshot.state {
        case .deleted: return "当前日记已删除"
        case .absent: return "当前暂无日记"
        case .active: return "电脑与手机都有修改"
        }
    }
}

// MARK: - Conflict Resolution Sheet (v6: First-mismatch diff preview + Expand + Strict OCC)

private enum ConflictSideChoice: Hashable {
    case current
    case conflict
}

private struct SyncConflictResolutionSheet: View {
    @ObservedObject var store: AppStore
    let palette: LifePrismPalette
    let onClose: () -> Void

    @State private var activeReview: DiaryConflictReview
    @State private var selectedSide: ConflictSideChoice? = nil
    @State private var expandedSides: Set<ConflictSideChoice> = []
    @State private var showingMergeSheet = false
    @State private var occAlertMessage: String? = nil
    @State private var localError: String? = nil
    @State private var isSaving = false

    init(review: DiaryConflictReview, store: AppStore, palette: LifePrismPalette, onClose: @escaping () -> Void) {
        self._activeReview = State(initialValue: review)
        self.store = store
        self.palette = palette
        self.onClose = onClose
    }

    private var diffPreview: DiaryConflictDiffPreview {
        buildDiaryConflictDiffPreview(review: activeReview)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let occMsg = occAlertMessage {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .foregroundStyle(palette.danger)
                                Text(occMsg)
                                    .font(.subheadline)
                                    .foregroundStyle(palette.danger)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Button("刷新") {
                                Task { await reloadLatestReview() }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.danger)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(palette.card)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(palette.danger.opacity(0.35), lineWidth: 1)
                                    )
                            )
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(palette.danger.opacity(0.1))
                        )
                    }

                    if let localError {
                        Text(localError)
                            .font(.caption)
                            .foregroundStyle(palette.danger)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.danger.opacity(0.1))
                            )
                    }

                    Text(diffPreview.caption)
                        .font(.subheadline)
                        .foregroundStyle(diffPreview.kind == .currentDeleted ? palette.warning : palette.mute)
                        .padding(.horizontal, 4)

                    versionCard(
                        sideKey: .current,
                        title: platformLabel(for: activeReview.current?.updatedBy, fallback: "当前版本"),
                        roleTag: "当前版本",
                        isPrimaryRole: true,
                        timestamp: activeReview.current.map { DateFormatters.localDateTimeString(fromUtcIso: $0.updatedAt) }
                            ?? activeReview.currentSnapshot.deletedAt.map { DateFormatters.localDateTimeString(fromUtcIso: $0) },
                        sideData: diffPreview.currentSide,
                        missingText: activeReview.currentSnapshot.state == .deleted ? "此日记已删除" : "当前暂无日记"
                    )

                    versionCard(
                        sideKey: .conflict,
                        title: platformLabel(for: activeReview.conflict.sourceDevice, fallback: "冲突副本"),
                        roleTag: "冲突副本",
                        isPrimaryRole: false,
                        timestamp: DateFormatters.localDateTimeString(fromUtcIso: activeReview.conflict.sourceUpdatedAt),
                        sideData: diffPreview.conflictSide,
                        missingText: nil
                    )

                    VStack(spacing: 12) {
                        Button {
                            showingMergeSheet = true
                        } label: {
                            Text("编辑合并后保存")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(palette.brand)
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(palette.soft))
                        }
                        .buttonStyle(.plain)
                        .disabled(isSaving)

                        Button {
                            guard let choice = selectedChoice else { return }
                            Task { await submit(choice: choice) }
                        } label: {
                            HStack(spacing: 8) {
                                if isSaving { ProgressView().tint(palette.onBrand) }
                                Text(primarySaveTitle)
                            }
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(selectedSide == nil ? palette.mute : palette.onBrand)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(selectedSide == nil ? palette.line : palette.brand)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedSide == nil || isSaving)
                    }
                    .padding(.top, 4)
                }
                .padding(16)
            }
            .background(palette.base.ignoresSafeArea())
            .navigationTitle(activeReview.conflict.diaryDate)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回", action: onClose).disabled(isSaving)
                }
            }
            .sheet(isPresented: $showingMergeSheet) {
                MergeConflictContentSheet(
                    initialText: initialMergeText,
                    palette: palette,
                    onCancel: { showingMergeSheet = false },
                    onSave: { merged in
                        showingMergeSheet = false
                        Task { await submit(choice: .merge(contentMd: merged)) }
                    }
                )
            }
        }
    }

    private var initialMergeText: String {
        if let cur = activeReview.current?.contentMd, !cur.isEmpty {
            return "\(cur)\n\n\(activeReview.conflict.contentMd)"
        }
        return activeReview.conflict.contentMd
    }

    private var selectedChoice: DiaryConflictResolutionChoice? {
        switch selectedSide {
        case .current: return .keepCurrent
        case .conflict: return .keepConflict
        case nil: return nil
        }
    }

    private var primarySaveTitle: String {
        guard let selectedSide else { return "请先选择要保留的版本" }
        switch selectedSide {
        case .current:
            if activeReview.currentSnapshot.state == .deleted {
                return "保持已删除"
            }
            let label = platformLabel(for: activeReview.current?.updatedBy, fallback: "当前版本")
            return "保留\(label)"
        case .conflict:
            let label = platformLabel(for: activeReview.conflict.sourceDevice, fallback: "冲突副本")
            return "保留\(label)"
        }
    }

    private func versionCard(
        sideKey: ConflictSideChoice,
        title: String,
        roleTag: String,
        isPrimaryRole: Bool,
        timestamp: String?,
        sideData: DiaryDiffPreviewSide?,
        missingText: String?
    ) -> some View {
        let isSelected = selectedSide == sideKey
        let isExpanded = expandedSides.contains(sideKey)

        return VStack(alignment: .leading, spacing: 10) {
            Button {
                selectedSide = sideKey
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 19))
                            .foregroundStyle(isSelected ? palette.brand : palette.mute.opacity(0.65))
                        Text(title)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(palette.ink)
                        Text(roleTag)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(isPrimaryRole ? palette.brand : palette.mute)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(isPrimaryRole ? palette.soft : palette.base))
                        Spacer(minLength: 4)
                        if let timestamp {
                            Text(timestamp)
                                .font(.caption2)
                                .foregroundStyle(palette.mute)
                        }
                    }

                    diffContentBox(sideData: sideData, isExpanded: isExpanded, missingText: missingText)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let sideData, sideData.isTruncated {
                HStack {
                    Spacer()
                    Button(isExpanded ? "收起" : "展开全文") {
                        if isExpanded {
                            expandedSides.remove(sideKey)
                        } else {
                            expandedSides.insert(sideKey)
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.brand)
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isSelected ? palette.soft.opacity(0.45) : palette.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(isSelected ? palette.brand : palette.line, lineWidth: isSelected ? 1.6 : 0.9)
                )
        )
    }

    @ViewBuilder
    private func diffContentBox(
        sideData: DiaryDiffPreviewSide?,
        isExpanded: Bool,
        missingText: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let sideData {
                if !isExpanded, let prefixNote = sideData.prefixNote {
                    Text("… \(prefixNote)")
                        .font(.caption2)
                        .foregroundStyle(palette.mute)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.line.opacity(0.45))
                }

                let rows = isExpanded ? sideData.fullLines : sideData.previewLines
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(rows) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(line.lineNumber)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(palette.mute.opacity(0.75))
                                .frame(width: 24, alignment: .trailing)
                            Group {
                                if line.text.isEmpty {
                                    Text("(空行)")
                                        .italic()
                                        .font(.caption)
                                        .foregroundStyle(palette.mute)
                                } else {
                                    Text(line.text)
                                        .font(.system(size: 14.5, design: .serif))
                                        .foregroundStyle(palette.ink)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(line.isMismatch ? palette.warning.opacity(0.14) : Color.clear)
                        .overlay(
                            Rectangle()
                                .fill(line.isMismatch ? palette.warning : Color.clear)
                                .frame(width: 3),
                            alignment: .leading
                        )
                    }
                }
                .padding(.vertical, 6)
                .textSelection(.enabled)

                if !isExpanded, let suffixNote = sideData.suffixNote {
                    Text("… \(suffixNote)")
                        .font(.caption2)
                        .foregroundStyle(palette.mute)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.line.opacity(0.45))
                }
            } else {
                Text(missingText ?? "暂无正文")
                    .italic()
                    .font(.subheadline)
                    .foregroundStyle(palette.mute)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.base.opacity(0.9))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(palette.line, lineWidth: 0.7)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func platformLabel(for source: String?, fallback: String) -> String {
        store.resolveDeviceLabel(for: source, fallback: fallback)
    }

    private func submit(choice: DiaryConflictResolutionChoice) async {
        isSaving = true
        occAlertMessage = nil
        localError = nil
        let outcome = await store.resolveSyncConflict(review: activeReview, choice: choice)
        isSaving = false
        switch outcome {
        case .resolved:
            onClose()
        case .stale:
            occAlertMessage = "这篇日记刚刚被更新，请刷新后再保存。"
        case .failed(let message):
            localError = message
        }
    }

    private func reloadLatestReview() async {
        await store.refreshNodeCounters()
        if let fresh = store.syncConflictReviews.first(where: { $0.id == activeReview.id }) {
            activeReview = fresh
            selectedSide = nil
            expandedSides.removeAll()
            occAlertMessage = nil
            localError = nil
        } else {
            onClose()
        }
    }
}

private struct MergeConflictContentSheet: View {
    @State private var text: String
    @State private var showEmptyError = false
    let palette: LifePrismPalette
    let onCancel: () -> Void
    let onSave: (String) -> Void

    init(
        initialText: String,
        palette: LifePrismPalette,
        onCancel: @escaping () -> Void,
        onSave: @escaping (String) -> Void
    ) {
        self._text = State(initialValue: initialText)
        self.palette = palette
        self.onCancel = onCancel
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextEditor(text: $text)
                    .font(.system(size: 15.5, design: .serif))
                    .foregroundStyle(palette.ink)
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(palette.card)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(palette.line, lineWidth: 0.8)
                            )
                    )
                    .frame(maxHeight: .infinity)

                if showEmptyError {
                    Text("合并内容不能为空")
                        .font(.caption)
                        .foregroundStyle(palette.danger)
                }

                Button {
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        showEmptyError = true
                    } else {
                        showEmptyError = false
                        onSave(text)
                    }
                } label: {
                    Text("保存")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.onBrand)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.brand))
                }
                .buttonStyle(.plain)
            }
            .padding(16)
            .background(palette.base.ignoresSafeArea())
            .navigationTitle("编辑合并内容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
            }
        }
    }
}
