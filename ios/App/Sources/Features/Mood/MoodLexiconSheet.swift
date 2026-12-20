import MoodContext
import SwiftUI

struct MoodLexiconSheet: View {
    let words: [MoodWord]
    let factors: [MoodFactor]
    let palette: LifePrismPalette
    let onCreateWord: (String, String, Int64) -> Void
    let onUpdateWord: (String, String, String, Int64) -> Void
    let onDeleteWord: (String) -> Void
    let onCreateFactor: (String) -> Void
    let onUpdateFactor: (String, String) -> Void
    let onDeleteFactor: (String) -> Void
    let onClose: () -> Void

    @State private var tab: Int = 0
    @State private var newWordName = ""
    @State private var newWordColor = "#93c5fd"
    @State private var newWordScore: Double = 60
    @State private var editingWord: MoodWord?

    @State private var newFactorName = ""
    @State private var editingFactorId: String?
    @State private var editingFactorText = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("词库", selection: $tab) {
                    Text("心情词 (\(words.count))").tag(0)
                    Text("影响因素 (\(factors.count))").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if tab == 0 {
                    wordsManagerList
                } else {
                    factorsManagerList
                }
            }
            .navigationTitle("个人情绪词库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成", action: onClose)
                }
            }
        }
    }

    private var wordsManagerList: some View {
        List {
            Section(editingWord == nil ? "新增心情词" : "编辑心情词") {
                TextField("名称（如：松弛、专注）", text: $newWordName)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("建议情绪分")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("\(Int(newWordScore.rounded())) 分")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                    }
                    Slider(value: $newWordScore, in: 0...100, step: 1)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(MoodColorScale.lexiconColorSwatches, id: \.self) { hex in
                            let selected = hex == newWordColor
                            Button {
                                newWordColor = hex
                            } label: {
                                Circle()
                                    .fill(Color(lpHex: hex))
                                    .frame(width: 26, height: 26)
                                    .overlay(
                                        Circle()
                                            .stroke(selected ? palette.brand : Color.gray.opacity(0.25), lineWidth: selected ? 2.5 : 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                HStack {
                    if editingWord != nil {
                        Button("取消编辑") {
                            resetWordEditor()
                        }
                        .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(editingWord == nil ? "添加心情词" : "保存修改") {
                        let cleaned = newWordName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleaned.isEmpty else { return }
                        let scoreVal = Int64(newWordScore.rounded())
                        if let editing = editingWord {
                            onUpdateWord(editing.id, cleaned, newWordColor, scoreVal)
                        } else {
                            onCreateWord(cleaned, newWordColor, scoreVal)
                        }
                        resetWordEditor()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.brand)
                    .disabled(newWordName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Section("已有心情词") {
                ForEach(words) { word in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(Color(lpHex: word.color))
                            .frame(width: 12, height: 12)
                        Text(word.name)
                            .font(.body)
                        Spacer()
                        Text("\(word.suggestedScore) 分")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                        Button {
                            editingWord = word
                            newWordName = word.name
                            newWordColor = word.color
                            newWordScore = Double(word.suggestedScore)
                        } label: {
                            Image(systemName: "pencil")
                                .foregroundColor(palette.brand)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .onDelete { offsets in
                    for idx in offsets {
                        onDeleteWord(words[idx].id)
                    }
                }
            }
        }
    }

    private var factorsManagerList: some View {
        List {
            Section("新增影响因素") {
                HStack {
                    TextField("如：睡眠、运动、天气…", text: $newFactorName)
                    Button("添加") {
                        let cleaned = newFactorName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleaned.isEmpty else { return }
                        onCreateFactor(cleaned)
                        newFactorName = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.brand)
                    .disabled(newFactorName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Section("已有影响因素") {
                ForEach(factors) { factor in
                    if editingFactorId == factor.id {
                        HStack {
                            TextField("因素名称", text: $editingFactorText)
                            Button("保存") {
                                let cleaned = editingFactorText.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !cleaned.isEmpty {
                                    onUpdateFactor(factor.id, cleaned)
                                }
                                editingFactorId = nil
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    } else {
                        HStack {
                            Text(factor.name)
                            Spacer()
                            Button {
                                editingFactorId = factor.id
                                editingFactorText = factor.name
                            } label: {
                                Image(systemName: "pencil")
                                    .foregroundColor(palette.brand)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .onDelete { offsets in
                    for idx in offsets {
                        onDeleteFactor(factors[idx].id)
                    }
                }
            }
        }
    }

    private func resetWordEditor() {
        editingWord = nil
        newWordName = ""
        newWordColor = "#93c5fd"
        newWordScore = 60
    }
}
