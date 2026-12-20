import SwiftUI

/// V3 Chat screen shell with direct full-canvas long-press voice recording trigger:
/// holding anywhere on the screen (>= 0.35s) launches the luminous blue-gradient voice overlay
/// (drag up >= 64pt to cancel). Chat dialogue UI & ASR transcription remain intentionally blank in MVP.
struct ChatPlaceholderView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var voice: VoiceOverlayController

    private var palette: LifePrismPalette { store.palette }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar matching V3 Chat header
            HStack {
                Text(store.activeChatSessionName)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(palette.ink)
                    .lineLimit(1)

                Spacer()

                HStack(spacing: 8) {
                    Button {
                        store.push(.chatSessionsPlaceholder, in: .chat)
                    } label: {
                        ZStack {
                            Circle()
                                .fill(palette.soft)
                                .frame(width: 38, height: 38)
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundColor(palette.brand)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("会话列表")

                    Button {
                        Task { await store.createChatSession() }
                    } label: {
                        ZStack {
                            Circle()
                                .fill(palette.soft)
                                .frame(width: 38, height: 38)
                            Image(systemName: "square.and.pencil")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundColor(palette.brand)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("新建会话")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // Main interactive canvas: long-pressing anywhere activates the blue-gradient voice overlay!
            ZStack {
                ContinuousLongPressSurface(
                    longPressEnabled: true,
                    minimumPressDuration: 0.35,
                    cancelThresholdPoints: 64,
                    onTap: nil,
                    onLongPressBegin: {
                        voice.beginHold(store: store)
                    },
                    onCancelZoneChanged: { inCancel in
                        voice.setCancelZone(inCancel)
                    },
                    onLongPressEnd: { cancelled in
                        voice.finishHold(cancelled: cancelled, store: store)
                    }
                )

                VStack(spacing: 18) {
                    Spacer(minLength: 24)

                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [Color(lpHex: "#31a6ff").opacity(0.22), palette.soft],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 82, height: 82)
                        Image(systemName: "mic.fill")
                            .font(.system(size: 32, weight: .medium))
                            .foregroundColor(palette.brand)
                    }

                    VStack(spacing: 8) {
                        Text("长按屏幕任意处进入语音界面")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(palette.ink)

                        Text("按住 0.35 秒唤起底部渐变蓝色录音浮层与实时声波；上移 64pt 取消，松手结束录音。当前仅开放录音与视觉效果，语音转文字及聊天主体 UI 将在后续阶段补齐。")
                            .font(.system(size: 13.5))
                            .foregroundColor(palette.mute)
                            .multilineTextAlignment(.center)
                            .lineSpacing(4)
                            .padding(.horizontal, 28)
                    }

                    Text("本地会话同步层已就绪（共 \(store.chatSessions.count) 个会话）")
                        .font(.caption.weight(.medium))
                        .foregroundColor(palette.brand)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(palette.soft))

                    Spacer(minLength: 20)
                }
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Bottom quick links matching V3 Chat footer
            VStack(spacing: 0) {
                quickSettingsRow(icon: "sparkles", title: "聊天模型设置", destination: .settingsLlm)
                Divider().padding(.leading, 52)
                quickSettingsRow(icon: "mic", title: "语音转文字设置", destination: .settingsVoice)
            }
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(palette.card)
                    .shadow(color: palette.cardShadow, radius: 6, x: 0, y: 2)
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .background(palette.base.ignoresSafeArea())
        .navigationBarHidden(true)
    }

    private func quickSettingsRow(icon: String, title: String, destination: AppDestination) -> some View {
        Button {
            store.push(destination, in: .chat)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(palette.soft)
                        .frame(width: 30, height: 30)
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(palette.brand)
                }
                Text(title)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundColor(palette.ink)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(palette.mute.opacity(0.65))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
