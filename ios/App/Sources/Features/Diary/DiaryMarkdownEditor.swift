import SwiftUI
import UIKit

/// UITextView exposes the selected range on iOS 16. Keep the text in the view model.
@MainActor
final class DiaryEditorController: ObservableObject {
    weak var editor: UITextView?

    func insert(_ before: String, after: String = "", placeholder: String = "") {
        guard let editor, editor.markedTextRange == nil else { return }
        editor.becomeFirstResponder()
        let selection = editor.selectedRange
        let text = editor.text as NSString
        guard selection.location != NSNotFound, NSMaxRange(selection) <= text.length else { return }
        let needsNewline = after.isEmpty && selection.location > 0
            && text.character(at: selection.location - 1) != 10 && !before.hasPrefix("\n")
        let prefix = (needsNewline ? "\n" : "") + before
        let body = selection.length == 0 ? placeholder : text.substring(with: selection)
        editor.insertText(prefix + body + after)
        editor.selectedRange = NSRange(location: selection.location + prefix.utf16.count, length: body.utf16.count)
    }
}

struct DiaryMarkdownEditor: UIViewRepresentable {
    let controller: DiaryEditorController
    let text: String
    let ink: Color
    let editable: Bool
    @Binding var focused: Bool
    let onEdit: (String) -> Void
    var accessibilityTitle = "日记正文"

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.accessibilityLabel = accessibilityTitle
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.adjustsFontForContentSizeCategory = true
        let descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body)
        view.font = UIFont(descriptor: descriptor.withDesign(.serif) ?? descriptor, size: 0)
        view.delegate = context.coordinator
        controller.editor = view
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        view.isEditable = editable
        guard view.markedTextRange == nil else { return }
        let color = UIColor(ink)
        if view.textColor != color || !view.text.utf8.elementsEqual(text.utf8) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 6
            let attributes: [NSAttributedString.Key: Any] = [
                .paragraphStyle: paragraph, .foregroundColor: color,
                .font: view.font ?? UIFont.preferredFont(forTextStyle: .body)
            ]
            view.attributedText = NSAttributedString(string: text, attributes: attributes)
            view.typingAttributes = attributes
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let fit = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: max(280, fit.height))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: DiaryMarkdownEditor
        init(_ parent: DiaryMarkdownEditor) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) { parent.onEdit(textView.text) }
        func textViewDidBeginEditing(_ textView: UITextView) { parent.focused = true }
        func textViewDidEndEditing(_ textView: UITextView) { parent.focused = false }
    }
}
