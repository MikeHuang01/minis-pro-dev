import SwiftUI
import UIKit

/// UIKit-backed editor avoids SwiftUI TextEditor feedback loops on iOS 16.
struct SkillFileEditorView: UIViewRepresentable {
    @Binding var text: String
    @Binding var hasChanges: Bool
    let font: UIFont

    init(text: Binding<String>, hasChanges: Binding<Bool>, font: UIFont = .monospacedSystemFont(ofSize: 12, weight: .regular)) {
        _text = text
        _hasChanges = hasChanges
        self.font = font
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: SkillFileEditorView
        var isUpdating = false
        init(_ parent: SkillFileEditorView) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) {
            guard !isUpdating else { return }
            let value = textView.text ?? ""
            if parent.text != value {
                parent.text = value
                parent.hasChanges = true
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.font = font
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.smartDashesType = .no
        view.smartQuotesType = .no
        view.smartInsertDeleteType = .no
        view.isEditable = true
        view.alwaysBounceVertical = true
        view.text = text
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        guard uiView.text != text else { return }
        context.coordinator.isUpdating = true
        uiView.text = text
        context.coordinator.isUpdating = false
    }
}
