import Foundation
import LifePrismBootstrap
import SwiftUI

extension SyncChannel {
    var title: String { self == .cloud ? "云端" : "局域网" }
    var symbol: String { self == .cloud ? "cloud.fill" : "wifi" }
}

/// Shared by the home widget, the Settings row and the selected method in Device & Sync.
struct SyncPresentation {
    enum Phase: Equatable {
        case disconnected, never, working, synced, pending(Int), failed, partial, cancelled
        case paused, readOnly, restoring, retiring, removed, offline, invalidPairing, unavailable, grantPending

        var title: String {
            switch self {
            case .disconnected: return "尚未连接"
            case .never: return "尚未同步"
            case .working: return "正在同步…"
            case .synced: return "已同步"
            case .pending(let count): return "\(count) 条待上传"
            case .failed: return "同步失败"
            case .partial: return "同步未完成"
            case .cancelled: return "已取消"
            case .paused: return "自动同步已暂停"
            case .readOnly: return "只读"
            case .restoring: return "恢复未完成"
            case .retiring: return "等待电脑确认移除"
            case .removed: return "授权已撤销"
            case .offline: return "无法连接电脑"
            case .invalidPairing: return "配对已失效"
            case .unavailable: return "无法读取连接"
            case .grantPending: return "连接未完成"
            }
        }

        var needsHelp: Bool {
            switch self {
            case .failed, .partial, .paused, .restoring, .removed, .offline, .invalidPairing, .unavailable, .grantPending:
                return true
            default: return false
            }
        }

        var symbol: String {
            if needsHelp { return "exclamationmark.triangle.fill" }
            switch self {
            case .synced: return "checkmark.circle.fill"
            case .pending: return "clock.fill"
            case .retiring: return "pause.circle.fill"
            case .readOnly: return "lock.fill"
            default: return "circle.dashed"
            }
        }

        func color(_ palette: LifePrismPalette) -> Color {
            if needsHelp { return palette.danger }
            switch self {
            case .synced: return palette.success
            case .pending, .retiring: return palette.warning
            default: return palette.brand
            }
        }
    }

    enum Action { case sync, scan, receive, cloudSettings, retryConnection, reload }

    let channel: SyncChannel
    let phase: Phase
    let activity: SyncActivity
    let explanation: String?
    let paired: Bool
    let readOnly: Bool
    let needsAuthorization: Bool
    let halted: Bool

    var action: Action {
        switch phase {
        case .disconnected: return channel == .cloud && paired ? .receive : .scan
        case .invalidPairing: return .scan
        case .retiring, .removed: return .cloudSettings
        case .restoring, .grantPending: return .retryConnection
        case .unavailable: return .reload
        case .paused where needsAuthorization, .failed where needsAuthorization:
            return paired ? .receive : .cloudSettings
        case .paused where halted: return .cloudSettings
        default: return .sync
        }
    }

    var actionTitle: String {
        switch action {
        case .scan: return phase == .invalidPairing ? "重新扫码配对" : "扫码配对"
        case .receive: return phase == .disconnected ? "从电脑导入" : "重新获取授权"
        case .cloudSettings: return phase == .retiring ? "查看移除进度" : "查看云端连接"
        case .retryConnection: return "重试连接"
        case .reload: return "重新读取连接"
        case .sync:
            if phase == .working { return phase.title }
            if readOnly { return "仅拉取更新" }
            switch phase {
            case .failed, .paused, .offline: return "重试同步"
            case .partial, .cancelled: return "继续同步"
            default: return "立即同步"
            }
        }
    }

    @MainActor
    init(channel: SyncChannel, store: AppStore) {
        self.channel = channel
        let cloud = store.storageStatus
        paired = store.pairedCredential != nil
        let isCloud = channel == .cloud
        readOnly = isCloud && cloud?.ready == true && cloud?.writable == false
        let code = cloud?.haltReason ?? cloud?.failureCode
        halted = isCloud && cloud?.haltReason != nil
        needsAuthorization = isCloud && ["UNKNOWN_LOCAL_SLOT", "LOCAL_SLOT_UNAUTHORIZED",
                                       "INVALID_S3_CREDENTIALS"].contains(code ?? "")
        let history = isCloud ? cloud?.activity ?? SyncActivity() : store.lanActivity
        activity = history
        if isCloud ? store.isSyncingCloud : store.isSyncingLAN {
            phase = .working
            explanation = nil
        } else if isCloud && store.storageStatusUnavailable {
            phase = .unavailable
            explanation = "无法读取本机保存的云端连接，请解锁手机后重试。"
        } else if isCloud && cloud?.ready != true && cloud?.canRetryGrant == true {
            phase = .grantPending
            explanation = "已收到电脑授权，尚未完成连接。"
        } else if isCloud ? cloud?.ready != true : !paired {
            phase = .disconnected
            explanation = nil
        } else if isCloud && cloud?.haltReason == "LOCAL_SLOT_REVOKED_OR_RETIRED" {
            phase = .removed
            explanation = "电脑已移除这台手机的写入授权。本机记录仍会保留。"
        } else if isCloud && cloud?.freeze != "none" {
            phase = .retiring
            explanation = "本机已暂停上传，可在云端连接中查看进度。"
        } else if isCloud && cloud?.restore != "idle" {
            phase = .restoring
            explanation = "云端连接已保存，请继续完成恢复。"
        } else if !isCloud && (store.connectionState.isCredentialInvalid || store.keychainWarning != nil) {
            phase = .invalidPairing
            explanation = "请在电脑上重新生成配对二维码。"
        } else if isCloud && cloud?.paused == true {
            phase = .paused
            explanation = code.map { storageFailureMessage(code: $0) } ?? "请检查云端连接后重试。"
        } else if history.outcome == .failed {
            phase = .failed
            if isCloud {
                explanation = code.map { storageFailureMessage(code: $0) } ?? "请检查网络和云端连接后重试。"
            } else {
                explanation = store.lanFailure ?? "请确认手机和电脑在同一局域网后重试。"
            }
        } else if case .partial(let count) = history.outcome {
            phase = .partial
            explanation = count > 0 ? "还有 \(count) 个附件未同步，请继续同步。" : "已保存部分进度，请继续同步。"
        } else if !isCloud && store.connectionState.isUnreachable {
            phase = .offline
            explanation = "请确认手机和电脑在同一局域网，且电脑端已打开。"
        } else {
            explanation = nil
            if readOnly { phase = .readOnly }
            else if isCloud, let count = cloud?.pending, count > 0 { phase = .pending(count) }
            else if history.outcome == .cancelled { phase = .cancelled }
            else { phase = history.lastSuccess == nil ? .never : .synced }
        }
    }
}

private func syncTime(_ date: Date, now: Date, short: Bool) -> String {
    let calendar = Calendar.current
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.calendar = calendar
    if calendar.isDate(date, inSameDayAs: now) {
        formatter.dateFormat = short ? "HH:mm" : "今天 HH:mm"
    } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
              calendar.isDate(date, inSameDayAs: yesterday) {
        formatter.dateFormat = "昨天 HH:mm"
    } else {
        formatter.dateFormat = calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? "M月d日 HH:mm" : "yyyy年M月d日 HH:mm"
    }
    return formatter.string(from: date)
}

struct SyncPhaseLabel: View {
    let status: SyncPresentation
    let palette: LifePrismPalette
    var compact = false

    var body: some View {
        TimelineView(.everyMinute) { clock in
            let phase = status.phase
            let time = phase.needsHelp ? status.activity.problemAt.map {
                syncTime($0, now: clock.date, short: true)
            } : nil
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) { label; timestamp(time) }.fixedSize()
                VStack(alignment: .leading, spacing: 3) { label; timestamp(time) }
            }
        }.accessibilityElement(children: .combine)
    }

    private var label: some View {
        HStack(spacing: 7) {
            if status.phase == .working { ProgressView().tint(palette.brand) }
            else { Image(systemName: status.phase.symbol).accessibilityHidden(true) }
            Text(status.phase.title).fixedSize(horizontal: false, vertical: true)
        }
        .font(compact ? .subheadline.weight(.semibold) : .headline)
        .foregroundStyle(status.phase.color(palette))
    }

    @ViewBuilder private func timestamp(_ text: String?) -> some View {
        if let text {
            Text(text).font(compact ? .caption : .subheadline).monospacedDigit()
                .foregroundStyle(palette.mute).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SyncSuccessTime: View {
    let status: SyncPresentation
    let palette: LifePrismPalette
    var compact = false

    var body: some View {
        TimelineView(.everyMinute) { clock in
            if let date = status.activity.lastSuccess {
                let time = syncTime(date, now: clock.date, short: false)
                ViewThatFits(in: .horizontal) {
                    Text("上次成功  \(time)").fixedSize()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("上次成功")
                        Text(time).fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if status.phase != .disconnected && status.phase != .never {
                Text("尚无成功记录")
            }
        }
        .font(compact ? .caption : .subheadline)
        .monospacedDigit()
        .foregroundStyle(palette.mute)
        .accessibilityElement(children: .combine)
    }
}
