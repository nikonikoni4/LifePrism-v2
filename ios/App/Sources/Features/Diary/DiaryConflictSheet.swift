import DiaryContext
import LifePrismShared
import SwiftUI
import UIKit

struct DiaryConflictsSheet: View {
    let conflicts: [DiaryConflictCopy]
    let palette: LifePrismPalette
    let onResolve: (String) -> Void
    let onClose: () -> Void

    @State private var copiedId: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if conflicts.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "checkmark.seal")
                                .font(.system(size: 32))
                                .foregroundColor(palette.success)
                            Text("当前没有待处理的日记冲突副本")
                                .font(.subheadline)
                                .foregroundColor(palette.diaryMute)
                        }
                        .padding(.top, 60)
                    } else {
                        Text("多端离线编辑同一天日记时，较旧版本会保留为冲突副本，不会静默丢失。可复制需要的段落后标记已解决。")
                            .font(.caption)
                            .foregroundColor(palette.diaryMute)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        ForEach(conflicts) { conflict in
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text(conflict.diaryDate)
                                        .font(.system(size: 16, weight: .semibold, design: .serif))
                                        .foregroundColor(palette.diaryInk)
                                    Spacer()
                                    Text(conflict.sourceDevice)
                                        .font(.caption2.monospaced())
                                        .foregroundColor(palette.diaryMute)
                                }

                                Text("来源时间：\(DateFormatters.localDateTimeString(fromUtcIso: conflict.sourceUpdatedAt))")
                                    .font(.caption)
                                    .foregroundColor(palette.diaryMute)

                                Divider().background(palette.diaryBorder)

                                Text(conflict.contentMd.isEmpty ? "(空正文)" : conflict.contentMd)
                                    .font(.system(size: 14.5, design: .serif))
                                    .foregroundColor(palette.diaryInk)
                                    .lineSpacing(5)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                HStack(spacing: 10) {
                                    Button {
                                        UIPasteboard.general.string = conflict.contentMd
                                        copiedId = conflict.id
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                            if copiedId == conflict.id { copiedId = nil }
                                        }
                                    } label: {
                                        Label(copiedId == conflict.id ? "已复制全文" : "复制全文", systemImage: "doc.on.doc")
                                            .font(.caption.weight(.medium))
                                    }
                                    .buttonStyle(.bordered)

                                    Spacer()

                                    Button {
                                        onResolve(conflict.id)
                                    } label: {
                                        Text("标记已解决")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(palette.diaryAccent)
                                }
                                .padding(.top, 4)
                            }
                            .padding(14)
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(palette.diarySurface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .stroke(palette.diaryBorder, lineWidth: 0.8)
                                    )
                            )
                        }
                    }
                }
                .padding(16)
            }
            .background(palette.diaryCanvas.ignoresSafeArea())
            .navigationTitle("日记并发冲突副本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onClose)
                }
            }
        }
    }
}
