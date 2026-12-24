import LifePrismBootstrap
import RecordsContext
import SwiftUI

enum RecordEditorPanel: String, Identifiable {
    case type = "记录类型"
    case time = "发生时间"
    case snapshot = "价值 / 承诺快照"
    case more = "更多操作"
    var id: Self { self }
}

enum RecordEditorAction {
    case pickVideo, film, record, delete
}

struct RecordEditorSheets: View {
    let panel: RecordEditorPanel
    let store: AppStore
    let workspace: RecordWorkspace
    let selectedType: CustomRecordType?
    let canDelete: Bool
    @Binding var date: Date
    @Binding var snapshot: String
    @Binding var files: [RecordAttachment]
    let selectType: (CustomRecordType) -> Void
    let perform: (RecordEditorAction) -> Void
    @State private var pendingTime = Date()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch panel {
                case .type: types
                case .time: timePicker
                case .snapshot: snapshots
                case .more: actions
                }
            }
            .navigationTitle(panel.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(panel == .time ? "取消" : "关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if panel == .time {
                        Button("完成") { date = pendingTime; dismiss() }
                    }
                }
            }
        }
        .presentationDetents(panel == .time ? [.height(355), .large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var types: some View {
        List(workspace.types.filter { $0.sourceKind == .manual && !$0.archived }) { option in
            Button {
                selectType(option)
                dismiss()
            } label: {
                HStack {
                    RecordBadge(type: option)
                    Spacer()
                    if option.id == selectedType?.id { Image(systemName: "checkmark") }
                }.frame(minHeight: 36).contentShape(Rectangle())
            }
        }
    }

    private var timePicker: some View {
        VStack(spacing: 0) {
            DatePicker("发生时间", selection: $pendingTime, displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.wheel).labelsHidden()
                .environment(\.locale, Locale(identifier: "zh_CN"))
            Button("现在") { pendingTime = Date() }.frame(minHeight: 44)
        }.onAppear { pendingTime = date }
    }

    private var snapshots: some View {
        let choices = Set(workspace.snapshots + [snapshot]).subtracting([""]).sorted()
        return List([""] + choices, id: \.self) { value in
            Button {
                snapshot = value
                dismiss()
            } label: {
                HStack {
                    Text(value.isEmpty ? "不关联" : value).foregroundColor(.primary)
                    Spacer()
                    if value == snapshot { Image(systemName: "checkmark") }
                }.frame(minHeight: 36).contentShape(Rectangle())
            }
        }
    }

    private var actions: some View {
        List {
            Menu {
                Button("从相册选择") { run(.pickVideo) }
                Button("拍摄视频") { run(.film) }
            } label: { Label("视频", systemImage: "video") }
            Button { run(.record) } label: { Label("录音", systemImage: "mic") }
            NavigationLink {
                snapshots.navigationTitle(RecordEditorPanel.snapshot.rawValue)
            } label: { Label(RecordEditorPanel.snapshot.rawValue, systemImage: "leaf") }
            if !files.isEmpty {
                NavigationLink {
                    order.navigationTitle("整理附件")
                } label: {
                    LabeledContent {
                        Text("\(files.count)")
                    } label: { Label("整理附件", systemImage: "photo.stack") }
                }
            }
            if canDelete {
                Button(role: .destructive) { run(.delete) } label: { Label("删除记录", systemImage: "trash") }
            }
        }
        .environment(\.defaultMinListRowHeight, 50)
    }

    private var order: some View {
        ScrollView {
            VStack(spacing: 14) {
                ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                    RecordMediaView(store: store, file: file)
                    HStack {
                        Text("附件 \(index + 1)").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button { files.swapAt(index, index - 1) } label: {
                            Image(systemName: "arrow.up").frame(width: 44, height: 44)
                        }.disabled(index == 0).accessibilityLabel("附件前移")
                        Button { files.swapAt(index, index + 1) } label: {
                            Image(systemName: "arrow.down").frame(width: 44, height: 44)
                        }.disabled(index + 1 == files.count).accessibilityLabel("附件后移")
                        Button { files.removeAll { $0.id == file.id } } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }.accessibilityLabel("移除附件")
                    }
                    Divider()
                }
            }.padding()
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
    }

    private func run(_ action: RecordEditorAction) {
        perform(action)
        dismiss()
    }
}
