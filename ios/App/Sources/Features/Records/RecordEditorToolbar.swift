import SwiftUI

struct RecordEditorToolbar: View {
    let editor: DiaryEditorController
    let palette: LifePrismPalette
    let date: Date
    let busy: Bool
    let typing: Bool
    @Binding var format: Bool
    let dismissInput: () -> Void
    let add: ([JournalPhotoSource]) async -> Void
    let open: (RecordEditorPanel) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if format {
                HStack(spacing: 0) {
                    tool("标题", "textformat.size") { editor.insert("## ", placeholder: "小节标题") }
                    tool("粗体", "bold") { editor.insert("**", after: "**", placeholder: "重点") }
                    tool("斜体", "italic") { editor.insert("*", after: "*", placeholder: "强调") }
                    tool("列表", "list.bullet") { editor.insert("- ", placeholder: "条目") }
                    tool("引用", "text.quote") { editor.insert("> ", placeholder: "摘录") }
                    tool("分隔线", "minus") { editor.insert("\n---\n") }
                }
                .foregroundColor(palette.diaryInk)
                .background(palette.diarySurfaceMuted)
            }
            JournalEditorToolbar(busy: busy, typing: typing, dismissInput: dismissInput,
                                 add: add, more: { open(.more) }) {
                Button {
                    format.toggle()
                    editor.editor?.becomeFirstResponder()
                } label: {
                    Text("Aa").font(.system(size: 21, design: .serif))
                        .foregroundColor(format ? palette.diaryAccent : palette.diaryInk)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("格式").accessibilityAddTraits(format ? .isSelected : [])
                Button { open(.time) } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            Image(systemName: "clock")
                            Text("\(day) \(time)").monospacedDigit()
                        }.fixedSize()
                        Text(time).monospacedDigit().fixedSize()
                        Image(systemName: "clock")
                    }
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.accessibilityLabel("发生时间，\(day) \(time)")
            }
            .padding(.horizontal, typing ? 8 : 16)
        }
        .disabled(busy)
        .animation(.easeOut(duration: 0.18), value: format)
    }

    private var day: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "今天" }
        if calendar.isDateInYesterday(date) { return "昨天" }
        let year = calendar.component(.year, from: date)
        let prefix = year == calendar.component(.year, from: Date()) ? "" : "\(year)年"
        return "\(prefix)\(calendar.component(.month, from: date))月\(calendar.component(.day, from: date))日"
    }

    private var time: String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    private func tool(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }.accessibilityLabel(label)
    }
}

struct RecordAudioControls: View {
    let start: Date
    let cancel: () -> Void
    let stop: () -> Void

    var body: some View {
        HStack {
            Button("取消录音", action: cancel)
            Spacer()
            Text(start, style: .timer).monospacedDigit().fixedSize()
            Spacer()
            Button(action: stop) {
                Label("停止", systemImage: "stop.circle.fill").foregroundColor(.red)
            }
        }
        .frame(minHeight: 56)
        .padding(.horizontal, 20)
    }
}
