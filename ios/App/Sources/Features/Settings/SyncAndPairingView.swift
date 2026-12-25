import DiaryContext
import LifePrismAdapters
import LifePrismShared
import SwiftUI
import UIKit

struct SyncAndPairingView: View {
    @ObservedObject var store: AppStore

    @State private var showingQRScanner = false
    @State private var reviewingModels = false
    @State private var showingUnpairConfirm = false
    @State private var presentedConflict: DiaryConflictReview?
    @State private var deviceName = ""

    private var palette: LifePrismPalette { store.palette }
    private var hasPairedHost: Bool { store.pairedCredential != nil }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 22) {
                if let warning = store.keychainWarning {
                    notice(text: warning, color: palette.warning, icon: "exclamationmark.triangle.fill")
                }
                if let error = store.lastErrorBanner {
                    notice(text: error, color: palette.danger, icon: "exclamationmark.circle.fill")
                }

                if !store.syncConflictReviews.isEmpty {
                    conflictSection
                }
                connectionSection
                syncSection
                if store.syncConflictReviews.isEmpty {
                    conflictSection
                }
                modelImportSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 30)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(palette.base.ignoresSafeArea())
        .navigationTitle("配对与同步")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if deviceName.isEmpty { deviceName = UIDevice.current.name }
            Task { await store.refreshNodeCounters() }
        }
        .sheet(isPresented: $showingQRScanner) {
            QRScannerSheet(
                onScanned: { code in
                    showingQRScanner = false
                    Task { _ = await store.pairFromQRPayload(code, deviceDisplayName: deviceName) }
                },
                onCancel: { showingQRScanner = false }
            )
        }
        .sheet(item: $presentedConflict) { review in
            SyncConflictResolutionSheet(
                review: review,
                store: store,
                palette: palette,
                onClose: { presentedConflict = nil }
            )
        }
        .sheet(isPresented: $reviewingModels) { ProviderImportView(store: store) }
        .alert("确认解除本地配对？", isPresented: $showingUnpairConfirm) {
            Button("解除配对", role: .destructive) { Task { await store.unpairAsync() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("解除后会清除本机保存的同步凭据。重新使用时，需要在电脑端重新生成二维码并扫码。")
        }
    }

    // MARK: - 1. Sync connection configuration

    private var connectionSection: some View {
        settingsSection(title: "同步连接配置", symbol: "link") {
            if let credential = store.pairedCredential {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(palette.brand)
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("已配对电脑")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.ink)
                        Text(credential.displayName.isEmpty ? "Windows 电脑" : credential.displayName)
                            .font(.subheadline)
                            .foregroundStyle(palette.mute)
                    }
                    Spacer()
                    Circle().fill(connectionDotColor).frame(width: 9, height: 9)
                }
                .padding(.horizontal, 16)
                .padding(.top, 15)

                Divider().padding(.leading, 58)
                actionRow(title: "重新扫码配对", symbol: "qrcode.viewfinder", tint: palette.brand) {
                    store.lastErrorBanner = nil
                    showingQRScanner = true
                }
                Divider().padding(.leading, 58)
                actionRow(title: "解除配对", symbol: "link.badge.minus", tint: palette.danger) {
                    showingUnpairConfirm = true
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(palette.brand)
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("尚未连接电脑")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.ink)
                        Text("扫描电脑端显示的二维码完成配对")
                            .font(.subheadline)
                            .foregroundStyle(palette.mute)
                    }
                    Spacer()
                }
                .padding(16)

                Button {
                    store.lastErrorBanner = nil
                    showingQRScanner = true
                } label: {
                    HStack(spacing: 8) {
                        if store.isPairing { ProgressView().tint(palette.onBrand) }
                        Image(systemName: "qrcode.viewfinder")
                        Text(store.isPairing ? "正在配对…" : "扫码配对")
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.onBrand)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(RoundedRectangle(cornerRadius: 14).fill(palette.brand))
                }
                .buttonStyle(.plain)
                .disabled(store.isPairing)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

    // MARK: - 2. Sync

    private var syncSection: some View {
        settingsSection(title: "同步", symbol: "arrow.triangle.2.circlepath") {
            if !hasPairedHost {
                emptyRow("完成电脑配对后，可以在这里同步")
            } else {
                Button { Task { await store.runSync() } } label: {
                    HStack(spacing: 8) {
                        if store.isSyncing { ProgressView().tint(palette.onBrand) }
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text(store.isSyncing ? "正在同步…" : "立即同步")
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.onBrand)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(RoundedRectangle(cornerRadius: 14).fill(palette.brand))
                }
                .buttonStyle(.plain)
                .disabled(store.isSyncing || store.isTestingConnection)
                .padding(.horizontal, 16)
                .padding(.top, 15)

                Divider().padding(.leading, 58)
                actionRow(
                    title: store.lastConnectionTest?.ok == false ? "重新连接" : "测试连接",
                    symbol: store.lastConnectionTest?.ok == false ? "arrow.clockwise" : "antenna.radiowaves.left.and.right",
                    tint: palette.brand
                ) { Task { await store.testHostConnection() } }
                .disabled(store.isTestingConnection || store.isSyncing)

                if let test = store.lastConnectionTest {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: test.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .foregroundStyle(test.ok ? palette.success : palette.danger)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(test.summary)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(test.ok ? palette.success : palette.danger)
                            if let detail = test.detail {
                                Text(detail)
                                    .font(.caption)
                                    .foregroundStyle(palette.mute)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 11).fill((test.ok ? palette.success : palette.danger).opacity(0.1)))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }

                if let summary = store.lastSyncSummary {
                    Text("上次同步 · 拉取 \(summary.pulledRows) · 推送 \(summary.pushedRows)")
                        .font(.caption)
                        .foregroundStyle(palette.mute)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 14)
                }
            }
        }
    }

    // MARK: - 3. Conflict handling

    private var conflictSection: some View {
        settingsSection(title: "冲突处理", symbol: "square.split.2x1") {
            if store.syncConflictReviews.isEmpty {
                emptyRow("当前没有待处理冲突", symbol: "checkmark.circle")
            } else {
                VStack(spacing: 0) {
                    ForEach(store.syncConflictReviews) { review in
                        Button { presentedConflict = review } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(palette.warning)
                                    .frame(width: 30)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(review.conflict.diaryDate)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(palette.ink)
                                    Text("电脑版本与手机版本内容不同")
                                        .font(.caption)
                                        .foregroundStyle(palette.mute)
                                }
                                Spacer()
                                Text("处理")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(palette.brand)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.mute)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if review.id != store.syncConflictReviews.last?.id {
                            Divider().padding(.leading, 58)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 4. Model configuration import

    private var modelImportSection: some View {
        settingsSection(title: "导入模型配置", symbol: "square.and.arrow.down") {
            Button { reviewingModels = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "square.and.arrow.down")
                        .foregroundStyle(palette.brand)
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("从电脑导入模型配置")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(palette.ink)
                        Text("需在电脑端单独授权，密钥不会随日常同步传输")
                            .font(.caption)
                            .foregroundStyle(palette.mute)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.mute)
                }
                .padding(16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var connectionDotColor: Color {
        guard let test = store.lastConnectionTest else { return palette.brand }
        return test.ok ? palette.success : palette.danger
    }

    private func settingsSection<Content: View>(
        title: String,
        symbol: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.mute)
                .padding(.leading, 4)
            VStack(spacing: 0, content: content)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(palette.card))
        }
    }

    private func actionRow(title: String, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(tint).frame(width: 30)
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(palette.ink)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.mute.opacity(0.7))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func emptyRow(_ title: String, symbol: String = "info.circle") -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(palette.mute).frame(width: 30)
            Text(title).font(.subheadline).foregroundStyle(palette.mute)
            Spacer()
        }
        .padding(16)
    }

    private func notice(text: String, color: Color, icon: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text)
                .font(.caption)
                .foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(color.opacity(0.1)))
    }
}

private struct SyncConflictResolutionSheet: View {
    let review: DiaryConflictReview
    @ObservedObject var store: AppStore
    let palette: LifePrismPalette
    let onClose: () -> Void

    @State private var selectedVersion: ConflictVersion = .current
    @State private var mergeText: String
    @State private var editingMerge = false
    @State private var isSaving = false

    init(review: DiaryConflictReview, store: AppStore, palette: LifePrismPalette, onClose: @escaping () -> Void) {
        self.review = review
        self.store = store
        self.palette = palette
        self.onClose = onClose
        _mergeText = State(initialValue: [review.current?.contentMd, review.conflict.contentMd]
            .compactMap { $0 }
            .joined(separator: "\n\n"))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("选择要保留的版本，或者编辑合并后保存。保存前会再次检查当前正文是否被同步更新。")
                        .font(.subheadline)
                        .foregroundStyle(palette.mute)

                    versionCard(
                        title: platformLabel(for: review.current?.updatedBy, fallback: "当前版本"),
                        content: review.current?.contentMd ?? "当前没有可用正文",
                        version: .current
                    )
                    versionCard(
                        title: platformLabel(for: review.conflict.sourceDevice, fallback: "冲突版本"),
                        content: review.conflict.contentMd,
                        version: .conflict
                    )

                    if editingMerge {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("合并后的内容")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.ink)
                            TextEditor(text: $mergeText)
                                .font(.system(size: 15, design: .serif))
                                .foregroundStyle(palette.ink)
                                .frame(minHeight: 180)
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 12).fill(palette.base))
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 15).fill(palette.card))
                    }

                    Button {
                        editingMerge.toggle()
                        if editingMerge { selectedVersion = .merge }
                    } label: {
                        Label(editingMerge ? "继续编辑合并内容" : "编辑合并后保存", systemImage: "pencil.and.outline")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.brand)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(RoundedRectangle(cornerRadius: 12).fill(palette.soft))
                    }
                    .buttonStyle(.plain)

                    Button { Task { await saveSelection() } } label: {
                        HStack(spacing: 8) {
                            if isSaving { ProgressView().tint(palette.onBrand) }
                            Text("保存选择")
                        }
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.onBrand)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(RoundedRectangle(cornerRadius: 14).fill(palette.brand))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSaving)
                }
                .padding(16)
            }
            .background(palette.base.ignoresSafeArea())
            .navigationTitle("处理冲突 · \(review.conflict.diaryDate)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: onClose) }
            }
        }
    }

    private func versionCard(title: String, content: String, version: ConflictVersion) -> some View {
        Button {
            selectedVersion = version
            editingMerge = false
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Image(systemName: selectedVersion == version ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selectedVersion == version ? palette.brand : palette.mute)
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.ink)
                    Spacer()
                }
                Text(content)
                    .font(.system(size: 14.5, design: .serif))
                    .foregroundStyle(palette.ink)
                    .lineSpacing(4)
                    .lineLimit(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(palette.card)
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .stroke(selectedVersion == version ? palette.brand : palette.line, lineWidth: selectedVersion == version ? 1.5 : 0.8)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func platformLabel(for source: String?, fallback: String) -> String {
        guard let source else { return fallback }
        if utf8Equal(source, store.instanceId) { return "手机版本" }
        if let host = store.pairedCredential?.hostInstanceId, utf8Equal(source, host) {
            return "电脑版本"
        }
        return fallback
    }

    private func saveSelection() async {
        isSaving = true
        let choice: DiaryConflictResolutionChoice
        switch selectedVersion {
        case .current: choice = .keepCurrent
        case .conflict: choice = .keepConflict
        case .merge: choice = .merge(contentMd: mergeText)
        }
        let success = await store.resolveSyncConflict(id: review.id, choice: choice)
        isSaving = false
        if success { onClose() }
    }
}

private enum ConflictVersion: Equatable {
    case current
    case conflict
    case merge
}
